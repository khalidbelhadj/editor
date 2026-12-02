//! Small drawing pieces shared by more than one view: text in columns and colours (the
//! minibuffer, dired), and shapes the canvas views draw with (the graph view, call links).

const std = @import("std");
const core = @import("core");
const directory = @import("directory.zig");
const theme = @import("theme.zig");

/// The width of one character. Our code font is monospaced, so every character
/// is this wide, and columns line up by counting characters.
pub fn characterWidth(font: *const core.Font) f32 {
    return font.measureLineWidth("m");
}

/// "drwxr-xr-x" with each letter in its own colour: d blue, r yellow, w red, x green.
pub fn drawPermissions(renderer: *core.Renderer, font: *const core.Font, x: f32, y: f32, entry: directory.Entry) void {
    var permissions_buffer: [10]u8 = undefined;
    const permissions = directory.formatPermissions(&permissions_buffer, entry);
    const character_width = characterWidth(font);
    for (permissions, 0..) |letter, index| {
        const color = switch (letter) {
            'd' => theme.permission_directory,
            'r' => theme.permission_read,
            'w' => theme.permission_write,
            'x' => theme.permission_execute,
            else => theme.dim_text,
        };
        const letter_x = x + @as(f32, @floatFromInt(index)) * character_width;
        renderer.drawText(font, permissions[index .. index + 1], letter_x, y, color);
    }
}

/// Text with some characters in another colour: those where `highlighted[i]` is true
/// (positions past the end of `highlighted` aren't). Draws runs of same-coloured
/// characters, one column per character, since the font is monospaced.
pub fn drawTextWithHighlights(
    renderer: *core.Renderer,
    font: *const core.Font,
    text: []const u8,
    x: f32,
    y: f32,
    color: core.Color,
    highlight_color: core.Color,
    highlighted: []const bool,
) void {
    const character_width = characterWidth(font);
    var run_start: usize = 0;
    while (run_start < text.len) {
        const run_is_highlighted = run_start < highlighted.len and highlighted[run_start];
        var run_end = run_start + 1;
        while (run_end < text.len) : (run_end += 1) {
            const is_highlighted = run_end < highlighted.len and highlighted[run_end];
            if (is_highlighted != run_is_highlighted) break;
        }
        const run_x = x + @as(f32, @floatFromInt(run_start)) * character_width;
        renderer.drawText(font, text[run_start..run_end], run_x, y, if (run_is_highlighted) highlight_color else color);
        run_start = run_end;
    }
}

/// Text right-aligned so it ends at column `x + column_count` characters.
pub fn drawRightAligned(renderer: *core.Renderer, font: *const core.Font, text: []const u8, x: f32, column_count: usize, y: f32, color: core.Color) void {
    const padding_columns: f32 = @floatFromInt(column_count -| text.len);
    renderer.drawText(font, text, x + padding_columns * characterWidth(font), y, color);
}


// ---- Shapes ----
// Lines, dots, arcs and curves, in screen points. The renderer only draws rects and
// straight lines; these are built from those.

/// A curved arrow is drawn as straight pieces about this long (in screen points), and
/// at least and at most this many of them.
const curve_piece_length = 3;
const min_curve_segments = 12;
const max_curve_segments = 400;

/// A point `radius` from a centre, at `degrees` (0 is right, 90 up, 180 left), on screen.
pub fn pointOnRing(center_x: f32, center_y: f32, radius: f32, degrees: f32) struct { f32, f32 } {
    const radians = std.math.degreesToRadians(degrees);
    return .{ center_x + radius * @cos(radians), center_y - radius * @sin(radians) };
}

/// Part of a circle, from one angle to another, drawn as short straight pieces.
pub fn drawArc(renderer: *core.Renderer, center_x: f32, center_y: f32, radius: f32, from_degrees: f32, to_degrees: f32, thickness: f32, color: core.Color) void {
    const pieces: usize = @intFromFloat(@max(2, @ceil(@abs(to_degrees - from_degrees) / 2)));
    var previous = pointOnRing(center_x, center_y, radius, from_degrees);
    for (1..pieces + 1) |piece| {
        const angle = from_degrees + (to_degrees - from_degrees) * @as(f32, @floatFromInt(piece)) / @as(f32, @floatFromInt(pieces));
        const point = pointOnRing(center_x, center_y, radius, angle);
        renderer.drawLine(previous[0], previous[1], point[0], point[1], thickness, color);
        previous = point;
    }
}

/// A line of short dashes, on screen.
pub fn drawDashedLine(renderer: *core.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, color: core.Color) void {
    const dash = 3;
    const length = @sqrt((end_x - start_x) * (end_x - start_x) + (end_y - start_y) * (end_y - start_y));
    if (length < 1) return;
    var along: f32 = 0;
    while (along < length) : (along += 2 * dash) {
        const from = along / length;
        const to = @min(along + dash, length) / length;
        renderer.drawLine(start_x + (end_x - start_x) * from, start_y + (end_y - start_y) * from, start_x + (end_x - start_x) * to, start_y + (end_y - start_y) * to, 1, color);
    }
}

/// Part way from one colour to another (0: all `from`, 1: all `to`).
pub fn mixColors(from: core.Color, to: core.Color, amount: f32) core.Color {
    var mixed: core.Color = undefined;
    for (&mixed, from, to) |*channel, start, end| channel.* = start + (end - start) * amount;
    return mixed;
}

/// A round dot with a border, centred at (x, y) on screen.
pub fn drawDot(renderer: *core.Renderer, x: f32, y: f32, radius: f32, fill_color: core.Color, border_color: core.Color) void {
    renderer.drawRect(.{ .x = x - radius, .y = y - radius, .width = 2 * radius, .height = 2 * radius }, .{
        .fill_color = fill_color,
        .corner_radii = @splat(radius),
        .border_width = 1.5,
        .border_color = border_color,
    });
}

/// An S-curve from one point to another, leaving and arriving level: a cubic Bézier,
/// drawn as short straight pieces. Going backwards (right to left), it loops out further,
/// so it still leaves and arrives the right way. The graph's arrows and the lines from a
/// file to a graph beside it.
///
///   start ──╮
///           ╰── end
pub fn drawCurveOfThickness(renderer: *core.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, thickness: f32, color: core.Color) void {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    if (start_y == end_y and end_x >= start_x) return renderer.drawLine(start_x, start_y, end_x, end_y, thickness, color);
    const pull = @max(@abs(end_x - start_x) / 2, 20);
    const start = [2]f32{ start_x, start_y };
    const end = [2]f32{ end_x, end_y };
    const control_1 = [2]f32{ start_x + pull, start_y };
    const control_2 = [2]f32{ end_x - pull, end_y };
    // Enough pieces that none is longer than a few points, however long or sharply bent
    // the curve is (its control polygon's length is at least the curve's).
    const polygon_length = pointDistance(start, control_1) + pointDistance(control_1, control_2) + pointDistance(control_2, end);
    const segments: usize = @intFromFloat(std.math.clamp(@ceil(polygon_length / curve_piece_length), min_curve_segments, max_curve_segments));
    var previous = start;
    for (1..segments + 1) |segment| {
        const t = @as(f32, @floatFromInt(segment)) / @as(f32, @floatFromInt(segments));
        const point = cubicBezier(start, control_1, control_2, end, t);
        renderer.drawLine(previous[0], previous[1], point[0], point[1], thickness, color);
        previous = point;
    }
}

/// How far apart two points are.
pub fn pointDistance(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
}

/// The point `t` of the way along a cubic Bézier curve (0 is `p0`, 1 is `p3`), pulled
/// towards the control points `p1` and `p2` on the way.
pub fn cubicBezier(p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, t: f32) [2]f32 {
    const u = 1 - t;
    const a = u * u * u;
    const b = 3 * u * u * t;
    const c = 3 * u * t * t;
    const d = t * t * t;
    return .{
        a * p0[0] + b * p1[0] + c * p2[0] + d * p3[0],
        a * p0[1] + b * p1[1] + c * p2[1] + d * p3[1],
    };
}
