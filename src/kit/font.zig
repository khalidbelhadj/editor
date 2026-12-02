//! Fonts: load a .ttf file, draw its letters once into a single texture (the glyph
//! atlas), and remember where each letter landed and how to place it.

const std = @import("std");
const c = @import("c");
const draw = @import("draw.zig");
const reportSdlFailure = @import("platform.zig").reportSdlFailure;

/// The characters we bake: printable ASCII, from space (32) to '~' (126).
const first_baked_character = 32;
const baked_character_count = 95;
/// The atlas is a square texture this many pixels wide and tall.
const atlas_size_in_pixels = 1024;

/// One letter's image in the atlas, and how to place it.
pub const Glyph = struct {
    /// Where this letter's image sits in the atlas (a UV range: left, top, right, bottom).
    atlas_region: [4]f32,
    /// From the pen position on the baseline to the image's top-left corner.
    offset_from_pen_in_pixels: [2]f32,
    size_in_pixels: [2]f32,
    /// How far to move the pen after this letter.
    advance_in_pixels: f32,
};

/// One font file loaded at one size (`App.loadFont`): the same .ttf at another size, or
/// in bold, is another `Font`. Whoever loads it owns it and frees it with `App.freeFont`;
/// the editor loads a handful at start-up (code, bold code, titles, the minimap).
///
/// It holds the glyph atlas (every printable ASCII letter drawn once into one GPU
/// texture), where each letter sits in it and how to place it, the line's measurements,
/// and the font file itself, kept for kerning between letters.
pub const Font = struct {
    atlas: draw.Image,
    glyphs: [baked_character_count]Glyph,
    /// The screen density the letters were drawn for (2 on Retina).
    pixels_per_point: f32,
    /// From the top of a line down to the baseline the letters sit on.
    ascent_in_points: f32,
    /// From the top of one line to the top of the next.
    line_height_in_points: f32,
    /// Converts the font's internal units to pixels, for kerning.
    font_units_to_pixels: f32,
    /// stb_truetype's view of the font. It points into `file_contents`, which must stay alive.
    stb_font_info: c.stbtt_fontinfo,
    file_contents: []u8,

    /// Loads a .ttf file and bakes its letters at `size_in_points`.
    pub fn loadFromFile(
        gpu_device: *c.SDL_GPUDevice,
        file_path: [*:0]const u8,
        size_in_points: f32,
        pixels_per_point: f32,
    ) !Font {
        // 1. Read the whole font file into memory.
        var file_length: usize = 0;
        const file_memory = c.SDL_LoadFile(file_path, &file_length) orelse return reportSdlFailure("SDL_LoadFile");
        errdefer c.SDL_free(file_memory);
        const file_contents = @as([*]u8, @ptrCast(file_memory))[0..file_length];

        var stb_font_info: c.stbtt_fontinfo = undefined;
        if (c.stbtt_InitFont(&stb_font_info, file_contents.ptr, 0) == 0) return error.InvalidFontFile;

        // 2. Draw every letter into one grayscale image, packed side by side.
        //    Each byte says how much of that pixel the letter covers (0..255).
        const size_in_pixels = size_in_points * pixels_per_point;
        const coverage_bitmap = try std.heap.page_allocator.alloc(u8, atlas_size_in_pixels * atlas_size_in_pixels);
        defer std.heap.page_allocator.free(coverage_bitmap);

        var pack_context: c.stbtt_pack_context = undefined;
        const pixels_between_letters = 1; // so smooth sampling never bleeds into a neighbor
        if (c.stbtt_PackBegin(&pack_context, coverage_bitmap.ptr, atlas_size_in_pixels, atlas_size_in_pixels, 0, pixels_between_letters, null) == 0)
            return error.FontPackingFailed;
        var packed_characters: [baked_character_count]c.stbtt_packedchar = undefined;
        // A negative size means "em size": the way font sizes work in every other app.
        const all_letters_fit = c.stbtt_PackFontRange(
            &pack_context,
            file_contents.ptr,
            0,
            -size_in_pixels,
            first_baked_character,
            baked_character_count,
            &packed_characters,
        );
        c.stbtt_PackEnd(&pack_context);
        if (all_letters_fit == 0) return error.FontAtlasTooSmall;

        // 3. Make the atlas white pixels whose alpha is the letter's shape, and upload it.
        //    The shader multiplies by the text color, so white can become any color.
        const atlas_pixels = try std.heap.page_allocator.alloc(u8, atlas_size_in_pixels * atlas_size_in_pixels * 4);
        defer std.heap.page_allocator.free(atlas_pixels);
        for (coverage_bitmap, 0..) |coverage, pixel_index| {
            atlas_pixels[pixel_index * 4 ..][0..4].* = .{ 255, 255, 255, coverage };
        }
        const atlas_texture = try draw.createTextureFromPixels(
            gpu_device,
            atlas_size_in_pixels,
            atlas_size_in_pixels,
            atlas_pixels.ptr,
            atlas_size_in_pixels * 4,
        );

        // 4. Remember where each letter is and how to place it.
        var glyphs: [baked_character_count]Glyph = undefined;
        const one_pixel_in_uv: f32 = 1.0 / @as(f32, atlas_size_in_pixels);
        for (packed_characters, &glyphs) |packed_character, *glyph| {
            const left: f32 = @floatFromInt(packed_character.x0);
            const top: f32 = @floatFromInt(packed_character.y0);
            const right: f32 = @floatFromInt(packed_character.x1);
            const bottom: f32 = @floatFromInt(packed_character.y1);
            glyph.* = .{
                .atlas_region = .{ left * one_pixel_in_uv, top * one_pixel_in_uv, right * one_pixel_in_uv, bottom * one_pixel_in_uv },
                .offset_from_pen_in_pixels = .{ packed_character.xoff, packed_character.yoff },
                .size_in_pixels = .{ right - left, bottom - top },
                .advance_in_pixels = packed_character.xadvance,
            };
        }

        // Line spacing, from the font's own measurements (in font units).
        var ascent_in_font_units: c_int = 0;
        var descent_in_font_units: c_int = 0;
        var line_gap_in_font_units: c_int = 0;
        c.stbtt_GetFontVMetrics(&stb_font_info, &ascent_in_font_units, &descent_in_font_units, &line_gap_in_font_units);
        const font_units_to_pixels = c.stbtt_ScaleForMappingEmToPixels(&stb_font_info, size_in_pixels);
        const font_units_to_points = font_units_to_pixels / pixels_per_point;
        const line_height_in_font_units = ascent_in_font_units - descent_in_font_units + line_gap_in_font_units;

        return .{
            .atlas = .{ .texture = atlas_texture, .width_in_pixels = atlas_size_in_pixels, .height_in_pixels = atlas_size_in_pixels },
            .glyphs = glyphs,
            .pixels_per_point = pixels_per_point,
            .ascent_in_points = @as(f32, @floatFromInt(ascent_in_font_units)) * font_units_to_points,
            .line_height_in_points = @as(f32, @floatFromInt(line_height_in_font_units)) * font_units_to_points,
            .font_units_to_pixels = font_units_to_pixels,
            .stb_font_info = stb_font_info,
            .file_contents = file_contents,
        };
    }

    pub fn deinit(self: *Font, gpu_device: *c.SDL_GPUDevice) void {
        c.SDL_ReleaseGPUTexture(gpu_device, self.atlas.texture);
        c.SDL_free(self.file_contents.ptr);
    }

    /// The glyph for a character, or null if it isn't one we baked.
    pub fn glyphFor(self: *const Font, character: u8) ?*const Glyph {
        const is_baked = character >= first_baked_character and character < first_baked_character + baked_character_count;
        if (!is_baked) return null;
        return &self.glyphs[character - first_baked_character];
    }

    /// A tab is drawn as wide as this many spaces.
    pub const spaces_per_tab = 4;

    pub fn tabWidthInPixels(self: *const Font) f32 {
        return self.glyphFor(' ').?.advance_in_pixels * spaces_per_tab;
    }

    /// Spacing adjustment between two letters, in pixels. Pairs like "AV" sit closer together.
    pub fn kerningBetween(self: *const Font, left_character: u8, right_character: u8) f32 {
        const kerning_in_font_units = c.stbtt_GetCodepointKernAdvance(&self.stb_font_info, left_character, right_character);
        return @as(f32, @floatFromInt(kerning_in_font_units)) * self.font_units_to_pixels;
    }

    /// Where each byte of a line is drawn, as an x distance (in points) from where the line
    /// starts: `x_offsets[i]` is the left edge of byte i, and `x_offsets[text.len]` is the
    /// end of the line. `x_offsets` needs room for text.len + 1 numbers.
    ///
    /// This places characters exactly the way drawText does (advances, kerning, tabs, and
    /// zero width for characters the font doesn't have), so anything positioned with it
    /// (a cursor, a highlight, a mouse click) lines up with the drawn text, in any font.
    pub fn layoutLine(self: *const Font, text: []const u8, x_offsets: []f32) void {
        var pen_in_pixels: f32 = 0;
        var previous_character: ?u8 = null;
        for (text, 0..) |character, index| {
            if (character == '\t') {
                x_offsets[index] = pen_in_pixels / self.pixels_per_point;
                pen_in_pixels += self.tabWidthInPixels();
                previous_character = null;
                continue;
            }
            const glyph = self.glyphFor(character) orelse {
                x_offsets[index] = pen_in_pixels / self.pixels_per_point;
                continue;
            };
            if (previous_character) |previous| pen_in_pixels += self.kerningBetween(previous, character);
            x_offsets[index] = pen_in_pixels / self.pixels_per_point;
            pen_in_pixels += glyph.advance_in_pixels;
            previous_character = character;
        }
        x_offsets[text.len] = pen_in_pixels / self.pixels_per_point;
    }

    /// The widest any one byte of text can be drawn, in points (the widest character, or a
    /// tab): a line of n bytes is never wider than n of these.
    pub fn widestCharacterInPoints(self: *const Font) f32 {
        var widest_in_pixels = self.tabWidthInPixels();
        for (self.glyphs) |glyph| widest_in_pixels = @max(widest_in_pixels, glyph.advance_in_pixels);
        return widest_in_pixels / self.pixels_per_point;
    }

    /// Width of one line of text, in points. Useful for centering.
    pub fn measureLineWidth(self: *const Font, text: []const u8) f32 {
        var width_in_pixels: f32 = 0;
        var previous_character: ?u8 = null;
        for (text) |character| {
            const glyph = self.glyphFor(character) orelse continue;
            if (previous_character) |previous| width_in_pixels += self.kerningBetween(previous, character);
            width_in_pixels += glyph.advance_in_pixels;
            previous_character = character;
        }
        return width_in_pixels / self.pixels_per_point;
    }
};
