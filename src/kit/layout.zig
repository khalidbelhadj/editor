//! Laying out a line of things (across a row, or down a column) in the space there is,
//! like a simple flexbox. Each item has the size it would like, the least it can do with,
//! how much of any spare room it takes, and when it gives way if there isn't enough:
//!
//!   [chevron]  [Editor.runCommandWithOptions]  ----spare----  [editor.zig]
//!    fixed      shrinks last                    grows          shrinks first, can go
//!
//! When things don't fit, the items with the highest `shrink_order` shrink first, down to
//! their minimum, then the next, and so on. Spare room is shared out by `grow`. An item
//! shrunk to nothing takes no gap either. Lengths aren't rounded (text measured to fit
//! needs its exact width): round when drawing edges, if they need to be crisp.
//!
//!   var items = [_]layout.Item{ .{ .size = 18 }, .{ .size = 140, .minimum = 40, .shrink_order = 1 }, ... };
//!   layout.line(&items, available_width, 4);
//!   // items[i].start and items[i].length: where each goes, from the line's start.

const std = @import("std");

pub const Item = struct {
    /// The size it would like.
    size: f32,
    /// The least it can be given. 0 lets it go entirely (then it's skipped).
    minimum: f32 = 0,
    /// Its share of spare room (0: none).
    grow: f32 = 0,
    /// When it gives way if there isn't room: higher shrinks first; 0 never shrinks.
    shrink_order: u8 = 0,

    /// Where it goes, set by `line`: from the line's start, and how long.
    start: f32 = 0,
    length: f32 = 0,

    pub fn isShown(self: Item) bool {
        return self.length > 0;
    }
};

/// Places `items` one after another in `available` points, `gap` apart.
pub fn line(items: []Item, available: f32, gap: f32) void {
    for (items) |*item| item.length = item.size;
    // Too much: shrink, highest shrink_order first, each group down to its minimums.
    var order: u8 = 255;
    while (order > 0) : (order -= 1) {
        const overflow = totalLength(items, gap) - available;
        if (overflow <= 0) break;
        var shrinkable: f32 = 0;
        for (items) |item| {
            if (item.shrink_order == order) shrinkable += item.length - item.minimum;
        }
        if (shrinkable <= 0) continue;
        // Shrink each in proportion to how much it can give (all of it if needed).
        const fraction = @min(1, overflow / shrinkable);
        for (items) |*item| {
            if (item.shrink_order != order) continue;
            item.length -= (item.length - item.minimum) * fraction;
        }
    }
    // Spare room: shared out by grow.
    const spare = available - totalLength(items, gap);
    if (spare > 0) {
        var total_grow: f32 = 0;
        for (items) |item| {
            if (item.isShown()) total_grow += item.grow;
        }
        if (total_grow > 0) {
            for (items) |*item| {
                if (item.isShown()) item.length += spare * item.grow / total_grow;
            }
        }
    }
    var position: f32 = 0;
    for (items) |*item| {
        item.start = position;
        if (item.isShown()) position += item.length + gap;
    }
}

/// How long the shown items are, with gaps between them.
fn totalLength(items: []const Item, gap: f32) f32 {
    var total: f32 = 0;
    var shown: f32 = 0;
    for (items) |item| {
        if (item.length <= 0) continue;
        total += item.length;
        shown += 1;
    }
    return total + @max(0, shown - 1) * gap;
}

test "items keep their size when they fit, and spare room goes to growers" {
    var items = [_]Item{ .{ .size = 20 }, .{ .size = 50, .shrink_order = 1 }, .{ .size = 0, .grow = 1 }, .{ .size = 30, .shrink_order = 2 } };
    line(&items, 200, 4);
    try std.testing.expectEqual(20, items[0].length);
    try std.testing.expectEqual(50, items[1].length);
    try std.testing.expectEqual(30, items[3].length);
    // The spacer starts out at nothing, so it's not shown, and takes no room.
    try std.testing.expectEqual(78, items[3].start);
}

test "the highest shrink order gives way first, then the next" {
    var items = [_]Item{ .{ .size = 20 }, .{ .size = 100, .minimum = 30, .shrink_order = 1 }, .{ .size = 60, .shrink_order = 2 } };
    // 20 + 100 + 60 + 2 gaps of 4 = 188: 38 too many for 150. The last shrinks to 22.
    line(&items, 150, 4);
    try std.testing.expectEqual(100, items[1].length);
    try std.testing.expectEqual(22, items[2].length);
    // 70 too many for 118: the last goes entirely (and its gap), then the middle shrinks.
    line(&items, 118, 4);
    try std.testing.expect(!items[2].isShown());
    try std.testing.expectEqual(94, items[1].length);
    // Never below a minimum.
    line(&items, 10, 4);
    try std.testing.expectEqual(30, items[1].length);
}
