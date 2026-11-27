//! A minimap, like VS Code's: the file's real text in a tiny font, faint and in its
//! syntax colours, so the shape of the code is recognisable. It's laid over the right
//! edge of the view in place of the scrollbar; the box over the part that's on screen
//! works like the scrollbar's handle. A file too long to fit scrolls the map along with
//! the view.
//!
//! The column only draws and reports clicks. Whoever owns it says what's on screen
//! (`Column.view_first_line`, `view_line_count`) and does the scrolling.

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const SyntaxTree = @import("syntax_tree.zig").SyntaxTree;
const Buffer = @import("buffer.zig").Buffer;
const text_view = @import("text_view.zig");

/// A run of lines to colour in, like a change in a diff.
pub const Band = struct {
    /// [start_line, end_line). Empty marks a point between two lines (where lines were
    /// deleted, or will be inserted), drawn as a thin line.
    start_line: usize,
    end_line: usize,
    color: kit.Color,
};

/// What one column shows.
pub const Column = struct {
    /// The file's lines (without line breaks).
    lines: Lines,
    /// The file's syntax tree, to colour the lines (uncoloured without).
    syntax: ?struct { tree: *SyntaxTree, buffer: *const Buffer } = null,
    /// The tiny font the map's text is drawn in. Its line height is the map's.
    font: *const kit.Font,
    bands: []const Band = &.{},
    /// What's on screen in the view, in lines (fractional while scrolling).
    view_first_line: f32,
    view_line_count: f32,

    pub const Lines = union(enum) {
        /// Each line already split out.
        slices: []const []const u8,
        /// One text with the position each line starts at (like a buffer's line index).
        text_and_line_starts: struct { text: []const u8, line_starts: []const usize },

        fn count(self: Lines) usize {
            return switch (self) {
                .slices => |slices| slices.len,
                .text_and_line_starts => |source| source.line_starts.len,
            };
        }

        fn line(self: Lines, index: usize) []const u8 {
            return switch (self) {
                .slices => |slices| slices[index],
                .text_and_line_starts => |source| {
                    const start = source.line_starts[index];
                    const end = if (index + 1 < source.line_starts.len) source.line_starts[index + 1] - 1 else source.text.len;
                    return source.text[start..@max(start, end)];
                },
            };
        }
    };

    fn lineCount(self: *const Column) f32 {
        return @floatFromInt(self.lines.count());
    }

    /// How far the map is scrolled: none while the whole file fits; otherwise in step with
    /// the view, so the map's top and bottom are reached when the view's are.
    fn lineHeight(self: *const Column) f32 {
        return self.font.line_height_in_points;
    }

    fn mapOffset(self: *const Column, area: kit.Rect) f32 {
        const content_height = self.lineCount() * self.lineHeight();
        if (content_height <= area.height) return 0;
        const scrollable_lines = @max(1, self.lineCount() - self.view_line_count);
        const fraction = std.math.clamp(self.view_first_line / scrollable_lines, 0, 1);
        return fraction * (content_height - area.height);
    }
};

/// One minimap column's mouse state.
pub const Minimap = struct {
    is_dragging: bool = false,

    /// Call before scrolling the view. While the mouse is pressed in the column (and
    /// dragged, even outside it), returns the line under the mouse, to centre the view on.
    pub fn handleMouse(self: *Minimap, area: kit.Rect, column: *const Column, mouse: kit.Mouse) ?f32 {
        if (!mouse.left_button_is_down) self.is_dragging = false;
        if (mouse.left_button_was_pressed and contains(area, mouse)) self.is_dragging = true;
        if (!self.is_dragging) return null;
        const y = std.math.clamp(mouse.y_in_points - area.y, 0, area.height);
        const line_height = column.lineHeight();
        const content_height = column.lineCount() * line_height;
        // The whole file fits: the line under the mouse.
        if (content_height <= area.height) return y / line_height;
        // The map scrolls too, so going by the line under the mouse would chase itself.
        // Instead, the mouse's height in the column picks the same fraction of the file.
        return y / area.height * column.lineCount();
    }

    pub fn isDragging(self: *const Minimap) bool {
        return self.is_dragging;
    }
};

pub fn contains(area: kit.Rect, mouse: kit.Mouse) bool {
    return mouse.x_in_points >= area.x and mouse.x_in_points < area.x + area.width and
        mouse.y_in_points >= area.y and mouse.y_in_points < area.y + area.height;
}

/// Draws the column over whatever is already there: a backing, bands, the visible
/// lines, then the box over what's on screen (brighter while it's being dragged).
pub fn draw(renderer: *kit.Renderer, area: kit.Rect, column: *const Column, is_dragging: bool) void {
    const map_offset = column.mapOffset(area);
    const line_height = column.lineHeight();
    renderer.setClip(area);
    defer renderer.setClip(null);
    renderer.drawRect(area, .{ .fill_color = theme.minimap_background });

    for (column.bands) |band| {
        const top = area.y + @as(f32, @floatFromInt(band.start_line)) * line_height - map_offset;
        const height = @as(f32, @floatFromInt(band.end_line - band.start_line)) * line_height;
        if (top + height < area.y or top > area.y + area.height) continue;
        // An empty band (deleted or inserted on the other side) is a thin line.
        renderer.drawRect(.{ .x = area.x, .y = top, .width = area.width, .height = @max(height, 1) }, .{ .fill_color = band.color });
    }

    // Only the lines in the column.
    const line_count = column.lines.count();
    const first_line: usize = @intFromFloat(@max(0, map_offset / line_height));
    const last_line = @min(line_count, first_line + @as(usize, @intFromFloat(area.height / line_height)) + 2);
    // The colours of every line shown, from the tree, in one go.
    var kinds: []const syntax.TokenKind = &.{};
    var kinds_start: usize = 0;
    if (column.syntax) |source| if (first_line < last_line) {
        kinds_start = source.buffer.lineStart(first_line);
        kinds = source.tree.highlight(source.buffer, kinds_start, source.buffer.lineEnd(last_line - 1));
    };
    for (first_line..last_line) |line_index| {
        const y = area.y + @as(f32, @floatFromInt(line_index)) * line_height - map_offset;
        const line = column.lines.line(line_index);
        var line_kinds: ?[]const syntax.TokenKind = null;
        if (column.syntax) |source| {
            const start = source.buffer.lineStart(line_index) - kinds_start;
            if (start + line.len <= kinds.len) line_kinds = kinds[start..][0..line.len];
        }
        drawLine(renderer, column, line, line_kinds, area.x + 4, y);
    }

    // The part on screen in the view: the scrollbar's handle.
    const box_top = area.y + column.view_first_line * line_height - map_offset;
    const box_height = @max(column.view_line_count * line_height, 8);
    renderer.drawRect(.{ .x = area.x, .y = box_top, .width = area.width, .height = box_height }, .{
        .fill_color = if (is_dragging) theme.minimap_visible_box_dragging else theme.minimap_visible_box,
    });
}

/// One line of tiny text in its syntax colours, made faint.
fn drawLine(renderer: *kit.Renderer, column: *const Column, line: []const u8, kinds: ?[]const syntax.TokenKind, x: f32, y: f32) void {
    const colours = kinds orelse return renderer.drawText(column.font, line, x, y, faint(theme.text));
    // The font is monospaced, so each run starts its character count across.
    const character_width = column.font.measureLineWidth("m");
    var run_start: usize = 0;
    while (run_start < line.len) {
        var run_end = run_start + 1;
        while (run_end < line.len and colours[run_end] == colours[run_start]) run_end += 1;
        const run_x = x + @as(f32, @floatFromInt(run_start)) * character_width;
        renderer.drawText(column.font, line[run_start..run_end], run_x, y, faint(text_view.colorFor(colours[run_start])));
        run_start = run_end;
    }
}

fn faint(color: kit.Color) kit.Color {
    var result = color;
    result[3] = theme.minimap_text_alpha;
    return result;
}
