//! Batched 2D renderer. Each frame: beginFrame(), draw rects, images and text, uploadAndDraw().
//! Rects that share a texture are drawn together in one GPU draw call.

const std = @import("std");
const profiler = @import("profiler.zig");
const c = @import("c");
const platform = @import("platform.zig");
const Font = @import("font.zig").Font;
const reportSdlFailure = platform.reportSdlFailure;

const shader_source = @embedFile("shaders/rect.metal");

/// Straight (non-premultiplied) red, green, blue, alpha, each 0..1.
pub const Color = [4]f32;

/// A rectangle in points.
pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn translated(self: Rect, delta_x: f32, delta_y: f32) Rect {
        return .{ .x = self.x + delta_x, .y = self.y + delta_y, .width = self.width, .height = self.height };
    }
};

/// How `drawRect` draws a rect: its fill, rounded corners, border and edge softness.
/// Made on the spot for each call; only `fill_color` has no default.
pub const RectStyle = struct {
    fill_color: Color,
    /// Top-left, top-right, bottom-right, bottom-left.
    corner_radii: [4]f32 = .{ 0, 0, 0, 0 },
    border_width: f32 = 0,
    border_color: Color = .{ 0, 0, 0, 0 },
    /// Fades the edge out over this many points. 0 = a crisp edge.
    edge_softness: f32 = 0,
};

/// The same corner radius on all four corners.
pub fn allCornerRadii(radius: f32) [4]f32 {
    return .{ radius, radius, radius, radius };
}

/// A picture that lives on the GPU. Make one with `loadImage`.
pub const Image = struct {
    texture: *c.SDL_GPUTexture,
    width_in_pixels: u32,
    height_in_pixels: u32,
};

/// One rect as the shader sees it. Must match `struct GpuRect` in rect.metal byte for byte.
pub const GpuRect = extern struct {
    /// Left, top, right, bottom, in points.
    bounds: [4]f32,
    fill_color: [4]f32,
    border_color: [4]f32,
    corner_radii: [4]f32,
    border_width: f32,
    edge_softness: f32,
    /// 0 = rounded rect, 1 = line with round ends (see `drawLine`), 2 = ribbon (see `drawRibbon`),
    /// 3 = horizontal gradient (see `drawHorizontalGradient`).
    shape: f32 = 0,
    unused_padding: f32 = 0,
    /// Which part of the texture to show: left, top, right, bottom, each 0..1 (a "UV" range).
    texture_region: [4]f32,
};

/// Values that stay the same for a whole draw call. Must match `struct DrawUniforms` in rect.metal.
const DrawUniforms = extern struct {
    target_size_in_pixels: [2]f32,
    pixels_per_point: f32,
    /// Where this draw call's rects start in the shared rect buffer.
    first_rect_index: u32,
};

comptime {
    std.debug.assert(@sizeOf(GpuRect) == 96);
    std.debug.assert(@sizeOf(DrawUniforms) == 16);
}

/// A run of consecutive rects that all use the same texture and clip. Drawn with one draw call.
const DrawBatch = struct {
    texture: *c.SDL_GPUTexture,
    first_rect_index: u32,
    rect_count: u32,
    /// Only this part of the window is drawn to (null: all of it).
    clip: ?Rect,
};

/// The thing everything on screen is drawn with: one for the whole app, made and owned by
/// `App` (`App.renderer`) and handed to the app's frame function every frame.
///
/// Rects, lines, images and text all become rects in one list (text is a rect per
/// letter), collected between `beginFrame` and `uploadAndDraw`, then sent to the GPU in
/// batches, one draw call per run of rects sharing a texture and clip. It holds the GPU
/// objects that live as long as the app (the shader pipeline, the rect buffers, a sampler
/// and a white texture) and the frame being collected: its rects, batches, current clip
/// and counts for the profiler.
pub const Renderer = struct {
    gpu_device: *c.SDL_GPUDevice,
    pipeline: *c.SDL_GPUGraphicsPipeline,
    /// GPU memory the vertex shader reads rects from.
    rect_buffer: *c.SDL_GPUBuffer,
    /// CPU-writable memory. Rects are written here, then copied into `rect_buffer`.
    rect_upload_buffer: *c.SDL_GPUTransferBuffer,
    /// How textures are read: smooth (linear) filtering, edges clamped.
    texture_sampler: *c.SDL_GPUSampler,
    /// A 1x1 white texture. Plain rects read it, which leaves their color unchanged.
    white_texture: *c.SDL_GPUTexture,

    /// The part of the screen being drawn, in points. Anything outside it is skipped.
    visible_area: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// This frame's screen pixels per point (2 on Retina), for snapping rects to pixels.
    pixels_per_point: f32 = 1,
    /// While set, drawing only shows inside this rect (see `setClip`).
    clip: ?Rect = null,
    /// This frame's rects, written straight into `rect_upload_buffer` while it's mapped.
    frame_rects: []GpuRect = &.{},
    rect_count: u32 = 0,
    batches: [max_batches_per_frame]DrawBatch = undefined,
    batch_count: u32 = 0,
    /// What this frame has drawn so far, by kind, for the profiler.
    draw_counts: profiler.DrawCounts = .{},

    /// Rects past this are ignored. Every letter of text is a rect, so this adds up fast.
    pub const max_rects_per_frame: u32 = 65536;
    /// Each texture change starts a new batch.
    const max_batches_per_frame = 2048;

    pub fn init(gpu_device: *c.SDL_GPUDevice, swapchain_format: c.SDL_GPUTextureFormat) !Renderer {
        const vertex_shader = try compileShader(gpu_device, "rect_vertex", c.SDL_GPU_SHADERSTAGE_VERTEX, .{
            .uniform_buffer_count = 1,
            .storage_buffer_count = 1,
        });
        defer c.SDL_ReleaseGPUShader(gpu_device, vertex_shader);
        const fragment_shader = try compileShader(gpu_device, "rect_fragment", c.SDL_GPU_SHADERSTAGE_FRAGMENT, .{
            .sampler_count = 1,
        });
        defer c.SDL_ReleaseGPUShader(gpu_device, fragment_shader);

        // How the shader's output combines with what's already on screen.
        // Premultiplied alpha: new pixel = shader color + old pixel * (1 - shader alpha).
        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetDescription);
        color_target.format = swapchain_format;
        color_target.blend_state = .{
            .src_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE,
            .dst_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = c.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .alpha_blend_op = c.SDL_GPU_BLENDOP_ADD,
            .color_write_mask = 0,
            .enable_blend = true,
            .enable_color_write_mask = false,
            .padding1 = 0,
            .padding2 = 0,
        };

        var pipeline_info = std.mem.zeroes(c.SDL_GPUGraphicsPipelineCreateInfo);
        pipeline_info.vertex_shader = vertex_shader;
        pipeline_info.fragment_shader = fragment_shader;
        pipeline_info.primitive_type = c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST;
        pipeline_info.target_info.color_target_descriptions = &color_target;
        pipeline_info.target_info.num_color_targets = 1;
        const pipeline = c.SDL_CreateGPUGraphicsPipeline(gpu_device, &pipeline_info) orelse
            return reportSdlFailure("SDL_CreateGPUGraphicsPipeline");
        errdefer c.SDL_ReleaseGPUGraphicsPipeline(gpu_device, pipeline);

        const rect_buffer_size = max_rects_per_frame * @sizeOf(GpuRect);
        const rect_buffer = c.SDL_CreateGPUBuffer(gpu_device, &.{
            .usage = c.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ,
            .size = rect_buffer_size,
            .props = 0,
        }) orelse return reportSdlFailure("SDL_CreateGPUBuffer");
        errdefer c.SDL_ReleaseGPUBuffer(gpu_device, rect_buffer);

        const rect_upload_buffer = c.SDL_CreateGPUTransferBuffer(gpu_device, &.{
            .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
            .size = rect_buffer_size,
            .props = 0,
        }) orelse return reportSdlFailure("SDL_CreateGPUTransferBuffer");
        errdefer c.SDL_ReleaseGPUTransferBuffer(gpu_device, rect_upload_buffer);

        var sampler_info = std.mem.zeroes(c.SDL_GPUSamplerCreateInfo);
        sampler_info.min_filter = c.SDL_GPU_FILTER_LINEAR;
        sampler_info.mag_filter = c.SDL_GPU_FILTER_LINEAR;
        sampler_info.mipmap_mode = c.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST;
        sampler_info.address_mode_u = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        sampler_info.address_mode_v = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        sampler_info.address_mode_w = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        const texture_sampler = c.SDL_CreateGPUSampler(gpu_device, &sampler_info) orelse
            return reportSdlFailure("SDL_CreateGPUSampler");
        errdefer c.SDL_ReleaseGPUSampler(gpu_device, texture_sampler);

        const one_white_pixel = [4]u8{ 255, 255, 255, 255 };
        const white_texture = try createTextureFromPixels(gpu_device, 1, 1, &one_white_pixel, 4);

        return .{
            .gpu_device = gpu_device,
            .pipeline = pipeline,
            .rect_buffer = rect_buffer,
            .rect_upload_buffer = rect_upload_buffer,
            .texture_sampler = texture_sampler,
            .white_texture = white_texture,
        };
    }

    pub fn deinit(self: *Renderer) void {
        c.SDL_ReleaseGPUTexture(self.gpu_device, self.white_texture);
        c.SDL_ReleaseGPUSampler(self.gpu_device, self.texture_sampler);
        c.SDL_ReleaseGPUTransferBuffer(self.gpu_device, self.rect_upload_buffer);
        c.SDL_ReleaseGPUBuffer(self.gpu_device, self.rect_buffer);
        c.SDL_ReleaseGPUGraphicsPipeline(self.gpu_device, self.pipeline);
    }

    /// Loads a PNG file and uploads it to the GPU.
    pub fn loadImage(self: *Renderer, file_path: [*:0]const u8) !Image {
        const loaded_surface = c.SDL_LoadPNG(file_path) orelse return reportSdlFailure("SDL_LoadPNG");
        defer c.SDL_DestroySurface(loaded_surface);

        // Whatever layout the PNG uses, convert to 4 bytes per pixel: red, green, blue, alpha.
        const rgba_surface = c.SDL_ConvertSurface(loaded_surface, c.SDL_PIXELFORMAT_RGBA32) orelse
            return reportSdlFailure("SDL_ConvertSurface");
        defer c.SDL_DestroySurface(rgba_surface);

        const width_in_pixels: u32 = @intCast(rgba_surface.*.w);
        const height_in_pixels: u32 = @intCast(rgba_surface.*.h);
        const pixels: [*]const u8 = @ptrCast(rgba_surface.*.pixels.?);
        const bytes_per_row: usize = @intCast(rgba_surface.*.pitch);
        const texture = try createTextureFromPixels(self.gpu_device, width_in_pixels, height_in_pixels, pixels, bytes_per_row);
        return .{ .texture = texture, .width_in_pixels = width_in_pixels, .height_in_pixels = height_in_pixels };
    }

    pub fn freeImage(self: *Renderer, image: Image) void {
        c.SDL_ReleaseGPUTexture(self.gpu_device, image.texture);
    }

    /// Starts a frame: maps the upload buffer so rects can be written straight into it.
    /// Rects that fall completely outside `visible_area` will be skipped.
    pub fn beginFrame(self: *Renderer, visible_area: Rect, pixels_per_point: f32) !void {
        self.visible_area = visible_area;
        self.clip = null;
        self.pixels_per_point = pixels_per_point;
        // cycle = true: if the GPU is still reading last frame's rects, SDL hands us
        // a fresh buffer instead of making us wait or overwriting data in use.
        const cycle_if_in_use = true;
        const mapped_memory = c.SDL_MapGPUTransferBuffer(self.gpu_device, self.rect_upload_buffer, cycle_if_in_use) orelse
            return reportSdlFailure("SDL_MapGPUTransferBuffer");
        const rects: [*]GpuRect = @ptrCast(@alignCast(mapped_memory));
        self.frame_rects = rects[0..max_rects_per_frame];
        self.rect_count = 0;
        self.batch_count = 0;
        self.draw_counts = .{};
    }

    /// What this frame has drawn so far, by kind, for the profiler.
    pub fn drawCounts(self: *const Renderer) profiler.DrawCounts {
        var counts = self.draw_counts;
        counts.batches = self.batch_count;
        return counts;
    }

    pub fn drawRect(self: *Renderer, rect: Rect, style: RectStyle) void {
        const has_square_corners = std.mem.allEqual(f32, &style.corner_radii, 0);
        const bounds: [4]f32 = .{ rect.x, rect.y, rect.x + rect.width, rect.y + rect.height };
        self.appendRect(self.white_texture, .{
            // Square, sharp rects get their edges snapped to whole pixels. Otherwise an
            // edge between two pixels is drawn half-covered (that's the antialiasing), and
            // two rects meeting there (like one highlighted line under another) blend to
            // a visibly darker seam. Rounded or blurred rects keep their smooth edges.
            .bounds = if (has_square_corners and style.edge_softness == 0) self.snappedToPixels(bounds) else bounds,
            .fill_color = style.fill_color,
            .border_color = style.border_color,
            .corner_radii = style.corner_radii,
            .border_width = style.border_width,
            .edge_softness = style.edge_softness,
            .texture_region = .{ 0, 0, 1, 1 },
        });
    }

    /// A straight line from (x1, y1) to (x2, y2) with round ends, `thickness` points wide.
    /// Icons are made of these.
    pub fn drawLine(self: *Renderer, x1: f32, y1: f32, x2: f32, y2: f32, thickness: f32, color: Color) void {
        const reach = thickness * 0.5 + 1; // the round ends and the antialiased edge
        self.appendRect(self.white_texture, .{
            // The quad the shader runs over: the line's bounding box, grown to fit the ends.
            .bounds = .{ @min(x1, x2) - reach, @min(y1, y2) - reach, @max(x1, x2) + reach, @max(y1, y2) + reach },
            .fill_color = color,
            .border_color = .{ 0, 0, 0, 0 },
            .corner_radii = .{ x1, y1, x2, y2 },
            .border_width = thickness,
            .edge_softness = 0,
            .shape = 1,
            .texture_region = .{ 0, 0, 1, 1 },
        });
    }

    /// A rect fading smoothly from `left_color` at its left edge to `right_color` at its right.
    pub fn drawHorizontalGradient(self: *Renderer, rect: Rect, left_color: Color, right_color: Color) void {
        self.appendRect(self.white_texture, .{
            .bounds = .{ rect.x, rect.y, rect.x + rect.width, rect.y + rect.height },
            .fill_color = right_color,
            .border_color = left_color,
            .corner_radii = .{ 0, 0, 0, 0 },
            .border_width = 0,
            .edge_softness = 0,
            .shape = 3,
            .texture_region = .{ 0, 0, 1, 1 },
        });
    }

    /// The edges of a ribbon: where its top and bottom are at its left and right ends.
    pub const RibbonEdges = struct { left_top: f32, left_bottom: f32, right_top: f32, right_bottom: f32 };

    /// A band from `x` to `x + width` whose top and bottom curve smoothly (an S-curve)
    /// from their heights on the left to their heights on the right, like the ribbons
    /// joining the two sides of a diff. Never thinner than `min_thickness`. The shader
    /// works out the curve for each pixel, so the edges are smooth at any steepness.
    /// Where it's as thin as `min_thickness` it's `thin_color`, fading to `color` as it
    /// widens (pass the same colour twice for no fade).
    pub fn drawRibbon(self: *Renderer, x: f32, width: f32, edges: RibbonEdges, min_thickness: f32, color: Color, thin_color: Color) void {
        const top = @min(edges.left_top, edges.right_top) - min_thickness;
        const bottom = @max(edges.left_bottom, edges.right_bottom) + min_thickness;
        self.appendRect(self.white_texture, .{
            // The quad the shader runs over: the whole ribbon.
            .bounds = .{ x, top, x + width, bottom },
            .fill_color = color,
            .border_color = thin_color,
            .corner_radii = .{ edges.left_top, edges.left_bottom, edges.right_top, edges.right_bottom },
            .border_width = min_thickness,
            .edge_softness = 0,
            .shape = 2,
            .texture_region = .{ 0, 0, 1, 1 },
        });
    }

    /// Rounds each edge to the nearest whole screen pixel. Rects that share an edge round
    /// it the same way, so they meet exactly, with no gap and no overlap.
    fn snappedToPixels(self: *const Renderer, bounds: [4]f32) [4]f32 {
        var snapped: [4]f32 = undefined;
        for (bounds, &snapped) |edge, *snapped_edge| snapped_edge.* = @round(edge * self.pixels_per_point) / self.pixels_per_point;
        return snapped;
    }

    /// Draws a whole image stretched to fill `rect`, with optional rounded corners.
    pub fn drawImage(self: *Renderer, image: Image, rect: Rect, corner_radii: [4]f32) void {
        self.appendRect(image.texture, .{
            .bounds = .{ rect.x, rect.y, rect.x + rect.width, rect.y + rect.height },
            .fill_color = .{ 1, 1, 1, 1 }, // white = show the image's own colors
            .border_color = .{ 0, 0, 0, 0 },
            .corner_radii = corner_radii,
            .border_width = 0,
            .edge_softness = 0,
            .texture_region = .{ 0, 0, 1, 1 }, // the whole image
        });
    }

    /// A soft drop shadow: the same rounded rect, moved down and blurred.
    /// Draw it before the rect it belongs to, so the rect covers it.
    pub fn drawShadow(self: *Renderer, rect: Rect, corner_radii: [4]f32, blur: f32, offset_y: f32, color: Color) void {
        self.drawRect(rect.translated(0, offset_y), .{
            .fill_color = color,
            .corner_radii = corner_radii,
            .edge_softness = blur,
        });
    }

    /// Draws text with its top-left corner at (x, y). '\n' starts a new line.
    /// Limits what's drawn from now on to `rect` (null: the whole window again). Anything
    /// that pokes outside it, like the end of a long line, is cut off at its edge. The GPU
    /// does the cutting (a "scissor" rect), so it's exact and costs nothing per pixel;
    /// anything entirely outside is skipped before it reaches the GPU at all.
    pub fn setClip(self: *Renderer, rect: ?Rect) void {
        self.clip = rect;
    }

    /// The part of the window drawing can show in right now: the window, cut down to the clip.
    fn drawableArea(self: *const Renderer) Rect {
        const view = self.visible_area;
        const clip = self.clip orelse return view;
        const left = @max(view.x, clip.x);
        const top = @max(view.y, clip.y);
        const right = @min(view.x + view.width, clip.x + clip.width);
        const bottom = @min(view.y + view.height, clip.y + clip.height);
        return .{ .x = left, .y = top, .width = @max(0, right - left), .height = @max(0, bottom - top) };
    }

    /// Lines above or below the visible area are skipped without looking at their letters.
    pub fn drawText(self: *Renderer, font: *const Font, text: []const u8, x: f32, y: f32, color: Color) void {
        // Work in pixels, so each line and letter can be snapped to the pixel grid (keeps it sharp).
        const pixels_per_point = font.pixels_per_point;
        const ascent_in_pixels = @round(font.ascent_in_points * pixels_per_point);
        const line_height_in_pixels = @round(font.line_height_in_points * pixels_per_point);
        const drawable = self.drawableArea();
        const visible_top_in_pixels = drawable.y * pixels_per_point;
        const visible_bottom_in_pixels = (drawable.y + drawable.height) * pixels_per_point;

        var line_top_in_pixels = @round(y * pixels_per_point);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| : (line_top_in_pixels += line_height_in_pixels) {
            const line_bottom_in_pixels = line_top_in_pixels + line_height_in_pixels;
            if (line_top_in_pixels > visible_bottom_in_pixels) break; // this line and all after it are below the window
            if (line_bottom_in_pixels < visible_top_in_pixels) continue; // above the window
            self.drawTextLine(font, line, x * pixels_per_point, line_top_in_pixels + ascent_in_pixels, color);
        }
    }

    /// One line of text at `scale` times its size, for zoomed views: the font's letters,
    /// stretched. Away from scale 1 it's a little softer than `drawText` (the letters
    /// aren't drawn for that size, or snapped to pixels).
    /// Text too small to read, as a bar per word at its x-height: its shape, not its letters.
    fn drawTextAsBars(self: *Renderer, font: *const Font, line: []const u8, x: f32, y: f32, scale: f32, color: Color) void {
        const character_width = font.measureLineWidth("m") * scale;
        const line_height = font.line_height_in_points * scale;
        const bar: Color = .{ color[0], color[1], color[2], color[3] * 0.6 };
        var start: ?usize = null;
        var column: usize = 0;
        var word_column: usize = 0;
        for (line, 0..) |character, index| {
            const is_blank = character == ' ' or character == '\t';
            if (!is_blank and start == null) {
                start = index;
                word_column = column;
            }
            if (is_blank or index == line.len - 1) if (start != null) {
                const end_column = if (is_blank) column else column + 1;
                self.drawRect(.{ .x = x + @as(f32, @floatFromInt(word_column)) * character_width, .y = y + line_height * 0.35, .width = @as(f32, @floatFromInt(end_column - word_column)) * character_width, .height = line_height * 0.35 }, .{ .fill_color = bar });
                start = null;
            };
            column += if (character == '\t') Font.spaces_per_tab else 1;
        }
    }

    pub fn drawTextScaled(self: *Renderer, font: *const Font, line: []const u8, x: f32, y: f32, scale: f32, color: Color) void {
        if (scale == 1) return self.drawText(font, line, x, y, color);
        const drawable = self.drawableArea();
        if (y > drawable.y + drawable.height or y + font.line_height_in_points * scale < drawable.y) return;
        // Too small to read (a line under 6 pixels tall): each word becomes a faint bar,
        // one rect without the font's texture, so a zoomed-out view stays cheap to draw.
        if (font.line_height_in_points * scale * self.pixels_per_point < 6) return self.drawTextAsBars(font, line, x, y, scale, color);
        // Font measurements are in pixels: this turns them into points at this scale.
        const pixels_to_points = scale / font.pixels_per_point;
        const baseline = y + font.ascent_in_points * scale;
        var pen_x = x;
        var previous_character: ?u8 = null;
        for (line) |character| {
            if (pen_x > drawable.x + drawable.width) break; // the rest is off the right edge
            if (character == '\t') {
                pen_x += font.tabWidthInPixels() * pixels_to_points;
                previous_character = null;
                continue;
            }
            const glyph = font.glyphFor(character) orelse continue;
            if (previous_character) |previous| pen_x += font.kerningBetween(previous, character) * pixels_to_points;
            previous_character = character;
            if (glyph.size_in_pixels[0] > 0) {
                const left = pen_x + glyph.offset_from_pen_in_pixels[0] * pixels_to_points;
                const top = baseline + glyph.offset_from_pen_in_pixels[1] * pixels_to_points;
                self.appendRect(font.atlas.texture, .{
                    .bounds = .{ left, top, left + glyph.size_in_pixels[0] * pixels_to_points, top + glyph.size_in_pixels[1] * pixels_to_points },
                    .fill_color = color,
                    .border_color = .{ 0, 0, 0, 0 },
                    .corner_radii = .{ 0, 0, 0, 0 },
                    .border_width = 0,
                    .edge_softness = 0,
                    .texture_region = glyph.atlas_region,
                });
            }
            pen_x += glyph.advance_in_pixels * pixels_to_points;
        }
    }

    /// Draws one line of text whose baseline (the line the letters sit on) is at `baseline_y_in_pixels`.
    /// Each letter is a small rect showing that letter's spot in the font's atlas.
    fn drawTextLine(self: *Renderer, font: *const Font, line: []const u8, start_x_in_pixels: f32, baseline_y_in_pixels: f32, color: Color) void {
        const pixels_per_point = font.pixels_per_point;
        const drawable = self.drawableArea();
        const visible_right_in_pixels = (drawable.x + drawable.width) * pixels_per_point;
        var pen_x_in_pixels = start_x_in_pixels;
        var previous_character: ?u8 = null;

        for (line) |character| {
            if (pen_x_in_pixels > visible_right_in_pixels) break; // the rest of the line is off the right edge
            if (character == '\t') {
                pen_x_in_pixels += font.tabWidthInPixels();
                previous_character = null;
                continue;
            }
            const glyph = font.glyphFor(character) orelse continue;
            if (previous_character) |previous| pen_x_in_pixels += font.kerningBetween(previous, character);
            previous_character = character;

            const has_image = glyph.size_in_pixels[0] > 0; // a space only moves the pen
            if (has_image) {
                const left = @round(pen_x_in_pixels) + glyph.offset_from_pen_in_pixels[0];
                const top = baseline_y_in_pixels + glyph.offset_from_pen_in_pixels[1];
                const right = left + glyph.size_in_pixels[0];
                const bottom = top + glyph.size_in_pixels[1];
                self.appendRect(font.atlas.texture, .{
                    .bounds = .{
                        left / pixels_per_point,
                        top / pixels_per_point,
                        right / pixels_per_point,
                        bottom / pixels_per_point,
                    },
                    .fill_color = color,
                    .border_color = .{ 0, 0, 0, 0 },
                    .corner_radii = .{ 0, 0, 0, 0 },
                    .border_width = 0,
                    .edge_softness = 0,
                    .texture_region = glyph.atlas_region,
                });
            }
            pen_x_in_pixels += glyph.advance_in_pixels;
        }
    }

    /// Adds a rect to this frame, starting a new batch whenever the texture changes.
    /// Rects completely outside the visible area are skipped.
    fn appendRect(self: *Renderer, texture: *c.SDL_GPUTexture, rect: GpuRect) void {
        if (self.rect_count == max_rects_per_frame) return;

        // A blurred edge reaches past the rect's bounds, so count that as part of the rect.
        const blur_reach = rect.edge_softness;
        const view = self.drawableArea();
        const is_outside_view = rect.bounds[2] + blur_reach < view.x or // left of the view
            rect.bounds[0] - blur_reach > view.x + view.width or // right of it
            rect.bounds[3] + blur_reach < view.y or // above it
            rect.bounds[1] - blur_reach > view.y + view.height; // below it
        if (is_outside_view) return;

        const continues_current_batch = self.batch_count > 0 and
            self.batches[self.batch_count - 1].texture == texture and
            sameClip(self.batches[self.batch_count - 1].clip, self.clip);
        if (!continues_current_batch) {
            if (self.batch_count == max_batches_per_frame) return;
            self.batches[self.batch_count] = .{ .texture = texture, .first_rect_index = self.rect_count, .rect_count = 0, .clip = self.clip };
            self.batch_count += 1;
        }

        self.frame_rects[self.rect_count] = rect;
        self.rect_count += 1;
        self.batches[self.batch_count - 1].rect_count += 1;
        if (profiler.enabled) {
            const counts = &self.draw_counts;
            if (texture != self.white_texture) {
                counts.glyphs += 1;
            } else if (rect.shape == 0) {
                counts.rects += 1;
            } else if (rect.shape == 1) {
                counts.lines += 1;
            } else {
                counts.other += 1;
            }
        }
    }

    /// Uploads this frame's rects to the GPU and draws them, after clearing to `background_color`.
    pub fn uploadAndDraw(self: *Renderer, frame: *const platform.Frame, background_color: Color) void {
        c.SDL_UnmapGPUTransferBuffer(self.gpu_device, self.rect_upload_buffer);
        self.frame_rects = &.{};

        const swapchain_texture = frame.swapchain_texture orelse return; // minimized: nothing to draw into

        // 1. Copy pass: upload buffer -> GPU rect buffer.
        if (self.rect_count > 0) {
            const copy_pass = c.SDL_BeginGPUCopyPass(frame.command_buffer);
            const cycle_if_in_use = true; // don't overwrite rects last frame's draw may still be reading
            c.SDL_UploadToGPUBuffer(
                copy_pass,
                &.{ .transfer_buffer = self.rect_upload_buffer, .offset = 0 },
                &.{ .buffer = self.rect_buffer, .offset = 0, .size = self.rect_count * @sizeOf(GpuRect) },
                cycle_if_in_use,
            );
            c.SDL_EndGPUCopyPass(copy_pass);
        }

        // 2. Render pass: clear the screen, then one draw call per batch.
        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color_target.texture = swapchain_texture;
        color_target.clear_color = .{ .r = background_color[0], .g = background_color[1], .b = background_color[2], .a = background_color[3] };
        color_target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color_target.store_op = c.SDL_GPU_STOREOP_STORE;

        const render_pass = c.SDL_BeginGPURenderPass(frame.command_buffer, &color_target, 1, null);
        c.SDL_BindGPUGraphicsPipeline(render_pass, self.pipeline);
        c.SDL_BindGPUVertexStorageBuffers(render_pass, 0, &self.rect_buffer, 1);

        const vertices_per_rect = 6; // two triangles
        for (self.batches[0..self.batch_count]) |batch| {
            const uniforms: DrawUniforms = .{
                .target_size_in_pixels = .{ @floatFromInt(frame.width_in_pixels), @floatFromInt(frame.height_in_pixels) },
                .pixels_per_point = frame.pixels_per_point,
                .first_rect_index = batch.first_rect_index,
            };
            c.SDL_PushGPUVertexUniformData(frame.command_buffer, 0, &uniforms, @sizeOf(DrawUniforms));
            c.SDL_BindGPUFragmentSamplers(render_pass, 0, &.{ .texture = batch.texture, .sampler = self.texture_sampler }, 1);
            c.SDL_SetGPUScissor(render_pass, &scissorFor(batch.clip, frame));
            // One instance per rect: the vertex shader runs 6 times for each.
            c.SDL_DrawGPUPrimitives(render_pass, vertices_per_rect, batch.rect_count, 0, 0);
        }
        c.SDL_EndGPURenderPass(render_pass);
    }
};

fn sameClip(a: ?Rect, b: ?Rect) bool {
    if (a == null and b == null) return true;
    const first = a orelse return false;
    const second = b orelse return false;
    return first.x == second.x and first.y == second.y and first.width == second.width and first.height == second.height;
}

/// A clip rect in screen pixels, rounded outwards and kept inside the window (no clip:
/// the whole window).
fn scissorFor(clip: ?Rect, frame: *const platform.Frame) c.SDL_Rect {
    const width: i32 = @intCast(frame.width_in_pixels);
    const height: i32 = @intCast(frame.height_in_pixels);
    const rect = clip orelse return .{ .x = 0, .y = 0, .w = width, .h = height };
    const scale = frame.pixels_per_point;
    const left = std.math.clamp(@as(i32, @intFromFloat(@floor(rect.x * scale))), 0, width);
    const top = std.math.clamp(@as(i32, @intFromFloat(@floor(rect.y * scale))), 0, height);
    const right = std.math.clamp(@as(i32, @intFromFloat(@ceil((rect.x + rect.width) * scale))), left, width);
    const bottom = std.math.clamp(@as(i32, @intFromFloat(@ceil((rect.y + rect.height) * scale))), top, height);
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

/// Creates a texture and copies red-green-blue-alpha pixels into it.
/// `bytes_per_row` is the distance from one row of `pixels` to the next.
pub fn createTextureFromPixels(
    gpu_device: *c.SDL_GPUDevice,
    width_in_pixels: u32,
    height_in_pixels: u32,
    pixels: [*]const u8,
    bytes_per_row: usize,
) !*c.SDL_GPUTexture {
    const texture = c.SDL_CreateGPUTexture(gpu_device, &.{
        .type = c.SDL_GPU_TEXTURETYPE_2D,
        .format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM,
        .usage = c.SDL_GPU_TEXTUREUSAGE_SAMPLER,
        .width = width_in_pixels,
        .height = height_in_pixels,
        .layer_count_or_depth = 1,
        .num_levels = 1,
        .sample_count = c.SDL_GPU_SAMPLECOUNT_1,
        .props = 0,
    }) orelse return reportSdlFailure("SDL_CreateGPUTexture");
    errdefer c.SDL_ReleaseGPUTexture(gpu_device, texture);

    // 1. Copy the pixels into upload memory, row by row, with no gaps between rows.
    const packed_bytes_per_row: usize = @as(usize, width_in_pixels) * 4;
    const upload_buffer = c.SDL_CreateGPUTransferBuffer(gpu_device, &.{
        .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
        .size = @intCast(packed_bytes_per_row * height_in_pixels),
        .props = 0,
    }) orelse return reportSdlFailure("SDL_CreateGPUTransferBuffer");
    defer c.SDL_ReleaseGPUTransferBuffer(gpu_device, upload_buffer); // freed once the GPU is done with it

    const mapped_memory = c.SDL_MapGPUTransferBuffer(gpu_device, upload_buffer, false) orelse
        return reportSdlFailure("SDL_MapGPUTransferBuffer");
    const upload_bytes: [*]u8 = @ptrCast(mapped_memory);
    for (0..height_in_pixels) |row| {
        const destination_row = upload_bytes[row * packed_bytes_per_row ..][0..packed_bytes_per_row];
        const source_row = pixels[row * bytes_per_row ..][0..packed_bytes_per_row];
        @memcpy(destination_row, source_row);
    }
    c.SDL_UnmapGPUTransferBuffer(gpu_device, upload_buffer);

    // 2. Have the GPU copy the upload memory into the texture, using a one-off command buffer.
    const command_buffer = c.SDL_AcquireGPUCommandBuffer(gpu_device) orelse
        return reportSdlFailure("SDL_AcquireGPUCommandBuffer");
    const copy_pass = c.SDL_BeginGPUCopyPass(command_buffer);
    c.SDL_UploadToGPUTexture(
        copy_pass,
        &.{ .transfer_buffer = upload_buffer, .offset = 0, .pixels_per_row = width_in_pixels, .rows_per_layer = height_in_pixels },
        &.{ .texture = texture, .mip_level = 0, .layer = 0, .x = 0, .y = 0, .z = 0, .w = width_in_pixels, .h = height_in_pixels, .d = 1 },
        false,
    );
    c.SDL_EndGPUCopyPass(copy_pass);
    if (!c.SDL_SubmitGPUCommandBuffer(command_buffer)) return reportSdlFailure("SDL_SubmitGPUCommandBuffer");

    return texture;
}

/// How many samplers, uniform buffers and storage buffers one shader function uses, for
/// `compileShader` to tell SDL.
const ShaderResourceCounts = struct {
    sampler_count: u32 = 0,
    uniform_buffer_count: u32 = 0,
    storage_buffer_count: u32 = 0,
};

/// Compiles one function from rect.metal. SDL needs to know how many of each
/// resource the function uses so it can bind them to the right slots.
fn compileShader(
    gpu_device: *c.SDL_GPUDevice,
    function_name: [*:0]const u8,
    stage: c.SDL_GPUShaderStage,
    resource_counts: ShaderResourceCounts,
) !*c.SDL_GPUShader {
    const shader_info: c.SDL_GPUShaderCreateInfo = .{
        .code_size = shader_source.len,
        .code = shader_source.ptr,
        .entrypoint = function_name,
        .format = c.SDL_GPU_SHADERFORMAT_MSL,
        .stage = stage,
        .num_samplers = resource_counts.sampler_count,
        .num_storage_textures = 0,
        .num_storage_buffers = resource_counts.storage_buffer_count,
        .num_uniform_buffers = resource_counts.uniform_buffer_count,
        .props = 0,
    };
    return c.SDL_CreateGPUShader(gpu_device, &shader_info) orelse reportSdlFailure("SDL_CreateGPUShader");
}
