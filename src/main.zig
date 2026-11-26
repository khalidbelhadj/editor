//! Demo: shows the source code of font.zig, scrollable.

const std = @import("std");
const kit = @import("kit");

/// The file to show, built into the program at compile time.
const font_zig_source = @embedFile("kit/font.zig");

const background_color: kit.Color = .{ 23.0 / 255.0, 23.0 / 255.0, 23.0 / 255.0, 1 }; // #171717
const text_color: kit.Color = .{ 0.93, 0.93, 0.93, 1 };
const scrollbar_color: kit.Color = .{ 1, 1, 1, 0.18 };

const page_padding_in_points = 32;
const scrollbar_width_in_points = 8;
const scrollbar_min_height_in_points = 32;

pub fn main() !void {
    var app = try kit.App.init(.{
        .title = "src/kit/font.zig",
        .width_in_points = 1000,
        .height_in_points = 900,
        .background_color = background_color,
    });
    defer app.deinit();

    var code_font = try app.loadFont("assets/fonts/dm-mono/DMMono-Regular.ttf", 13);
    defer app.freeFont(&code_font);

    const line_count: f32 = @floatFromInt(std.mem.count(u8, font_zig_source, "\n") + 1);
    const content_height_in_points = line_count * code_font.line_height_in_points + 2 * page_padding_in_points;
    var scroll: kit.Scroll = .{};

    while (try app.beginFrame()) |renderer| {
        const max_scroll_offset = @max(0, content_height_in_points - app.window_height_in_points);
        scroll.update(app.scroll_delta_y_in_points, max_scroll_offset, app.seconds_since_last_frame);

        const text_top = page_padding_in_points - scroll.offset_in_points;
        renderer.drawText(&code_font, font_zig_source, page_padding_in_points, text_top, text_color);

        drawScrollbar(renderer, app.window_width_in_points, app.window_height_in_points, content_height_in_points, scroll.offset_in_points);
        try app.endFrame();
    }
}

/// A plain rectangle on the right edge. Its height shows how much of the content
/// is visible, and its position shows where in the content you are.
fn drawScrollbar(
    renderer: *kit.Renderer,
    window_width: f32,
    window_height: f32,
    content_height: f32,
    scroll_offset: f32,
) void {
    if (content_height <= window_height) return; // everything fits, nothing to scroll

    const visible_fraction = window_height / content_height;
    const scrollbar_height = @max(window_height * visible_fraction, scrollbar_min_height_in_points);
    const scrolled_fraction = scroll_offset / (content_height - window_height);
    const scrollbar_top = scrolled_fraction * (window_height - scrollbar_height);

    renderer.drawRect(.{
        .x = window_width - scrollbar_width_in_points,
        .y = scrollbar_top,
        .width = scrollbar_width_in_points,
        .height = scrollbar_height,
    }, .{ .fill_color = scrollbar_color });
}
