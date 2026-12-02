//! The app's icons, all in one place and all drawn the same way.
//!
//! Each icon is a few straight lines on a 24 x 24 grid, 2 units thick with round ends:
//! the same grid and stroke the Lucide icon set uses (lucide.dev), so an icon made of
//! straight lines can be copied from there by its coordinates. Lines are drawn by the
//! GPU as shapes, not pictures, so icons are sharp at any size and take any color.

const draw = @import("draw.zig");

/// Which icon to draw (with `drawIcon`). Each is a few lines on the 24 x 24 grid, listed
/// in `linesOf` below.
pub const Icon = enum {
    chevron_right,
    chevron_down,
    pause,
    maximize,
    minimize,
    check,
};

/// The standard sizes, in points. Pick one of these rather than a one-off number,
/// so icons line up across the app.
pub const Size = enum(u8) {
    small = 12,
    medium = 16,
    large = 20,

    pub fn points(self: Size) f32 {
        return @floatFromInt(@intFromEnum(self));
    }
};

/// One line from (x1, y1) to (x2, y2) on the 24 x 24 grid.
const Line = [4]f32;

fn linesOf(icon: Icon) []const Line {
    return switch (icon) {
        // Lucide "chevron-right": 9,6 -> 15,12 -> 9,18
        .chevron_right => &.{ .{ 9, 6, 15, 12 }, .{ 15, 12, 9, 18 } },
        // Lucide "chevron-down": 6,9 -> 12,15 -> 18,9
        .chevron_down => &.{ .{ 6, 9, 12, 15 }, .{ 12, 15, 18, 9 } },
        // Lucide "pause", as two bars: 9,5 -> 9,19 and 15,5 -> 15,19
        .pause => &.{ .{ 9, 5, 9, 19 }, .{ 15, 5, 15, 19 } },
        // Lucide "maximize-2": corners at the top right and bottom left, with lines to them
        .maximize => &.{ .{ 15, 3, 21, 3 }, .{ 21, 3, 21, 9 }, .{ 9, 21, 3, 21 }, .{ 3, 21, 3, 15 }, .{ 21, 3, 14, 10 }, .{ 3, 21, 10, 14 } },
        // Lucide "minimize-2": the same, with the corners pointing in
        // Lucide "check": 20,6 -> 9,17 -> 4,12
        .check => &.{ .{ 20, 6, 9, 17 }, .{ 9, 17, 4, 12 } },
        .minimize => &.{ .{ 4, 14, 10, 14 }, .{ 10, 14, 10, 20 }, .{ 20, 10, 14, 10 }, .{ 14, 10, 14, 4 }, .{ 14, 10, 21, 3 }, .{ 3, 21, 10, 14 } },
    };
}

const grid_size = 24;
const stroke_width = 2;

/// Draws `icon` in a square of `size` points with its top-left corner at (x, y).
pub fn drawIcon(renderer: *draw.Renderer, icon: Icon, x: f32, y: f32, size: Size, color: draw.Color) void {
    drawIconInPoints(renderer, icon, x, y, size.points(), color);
}

/// `drawIcon` at any size, for zoomed views (elsewhere, use the standard sizes).
pub fn drawIconInPoints(renderer: *draw.Renderer, icon: Icon, x: f32, y: f32, size_in_points: f32, color: draw.Color) void {
    const scale = size_in_points / grid_size;
    for (linesOf(icon)) |line| {
        renderer.drawLine(
            x + line[0] * scale,
            y + line[1] * scale,
            x + line[2] * scale,
            y + line[3] * scale,
            stroke_width * scale,
            color,
        );
    }
}
