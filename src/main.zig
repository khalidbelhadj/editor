//! Demo: three rectangles, one for each thing the renderer can do.

const kit = @import("kit");

pub fn main() !void {
    var app = try kit.App.init(.{ .title = "kit", .width = 960, .height = 640 });
    defer app.deinit();

    while (try app.beginFrame()) |r| {
        drawScene(r);
        try app.endFrame();
    }
}

fn drawScene(r: *kit.Renderer) void {
    // 1. A plain rectangle.
    r.rect(.{ .x = 80, .y = 220, .w = 200, .h = 200 }, .{
        .color = .{ 0.90, 0.36, 0.40, 1 },
    });

    // 2. Rounded corners and a border.
    r.rect(.{ .x = 380, .y = 220, .w = 200, .h = 200 }, .{
        .color = .{ 0.26, 0.50, 0.90, 1 },
        .radii = kit.draw.radius(32),
        .border_width = 6,
        .border_color = .{ 0.12, 0.25, 0.55, 1 },
    });

    // 3. A soft shadow, drawn first so the rectangle sits on top of it.
    const card: kit.Rect = .{ .x = 680, .y = 220, .w = 200, .h = 200 };
    r.shadow(card, kit.draw.radius(24), 20, 12, .{ 0, 0, 0, 0.35 });
    r.rect(card, .{
        .color = .{ 0.30, 0.76, 0.56, 1 },
        .radii = kit.draw.radius(24),
    });
}
