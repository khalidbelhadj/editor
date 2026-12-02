//! Panes: the editor's window split into rectangles, each showing a buffer (C-x 3 splits
//! side by side, C-x 2 one above the other). They're arranged in a tree, like Emacs's
//! windows: each split divides its space between two halves, each a pane or another split.
//!
//!   +-----------+-----------+
//!   |           |  pane 2   |
//!   |  pane 1   +-----------+
//!   |           |  pane 3   |
//!   +-----------+-----------+
//!
//! A pane showing a file has its own view of it (cursor, mark, scroll, search), so the
//! same file can be open in two panes at different places. Other views (the git status,
//! a diff, ...) are shared: two panes showing one move together.

const std = @import("std");
const core = @import("core");
const editor_module = @import("editor.zig");
const OpenBuffer = editor_module.OpenBuffer;
const TextView = @import("text_view.zig").TextView;
const minimap = @import("minimap.zig");

/// One rectangle of the window, showing one open buffer (`shows`), like an Emacs window.
/// When that buffer is a file, the pane has its own `TextView` of it (cursor, mark,
/// scroll), so two panes can show one file at different places; for anything else, it
/// only points at the shared buffer. It also keeps its minimap's mouse state.
///
/// There's one per pane on screen: the editor makes the first when it starts and another
/// each time the window is split (C-x 3, C-x 2), allocated so the tree and
/// `Editor.selected` can point at it. The layout tree owns it from then on, and closing
/// the pane (C-x 0) frees it.
pub const Pane = struct {
    allocator: std.mem.Allocator,
    shows: *OpenBuffer,
    /// When it shows a file: this pane's own view of it.
    text_view: ?TextView = null,
    /// This pane's minimap's mouse state.
    minimap: minimap.Minimap = .{},

    pub fn create(allocator: std.mem.Allocator, shows: *OpenBuffer, font: *const core.Font) !*Pane {
        const self = try allocator.create(Pane);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .shows = shows };
        try self.show(shows, font);
        return self;
    }

    pub fn destroy(self: *Pane) void {
        if (self.text_view) |*view| view.deinit();
        self.allocator.destroy(self);
    }

    /// Shows `buffer` here. A file gets this pane's own view of it, starting where the
    /// file was last left (by this pane or another).
    pub fn show(self: *Pane, buffer: *OpenBuffer, font: *const core.Font) !void {
        if (self.text_view != null and self.shows == buffer) return;
        if (self.text_view) |*view| view.deinit();
        self.text_view = null;
        self.shows = buffer;
        if (buffer.view == .text) {
            self.text_view = try TextView.init(self.allocator, &buffer.view.text, font);
            // What `fold-on-open` names, folded once its syntax tree's ready.
            self.text_view.?.folds_on_open_pending = true;
        }
    }
};

/// Which way a split divides its space: two halves side by side (C-x 3), or one above the
/// other (C-x 2).
pub const Direction = enum { side_by_side, stacked };

/// A node of the tree: a pane, or a split into two halves.
pub const Layout = union(enum) {
    pane: *Pane,
    split: Split,

    /// A node that divides its space in two, which way and how much to each side, with
    /// the two halves below it in the tree (each a pane or another split).
    pub const Split = struct {
        direction: Direction,
        /// How much of the space the first half gets.
        ratio: f32 = 0.5,
        first: *Layout,
        second: *Layout,
    };
};

/// The width of the line between two panes.
pub const divider_width = 1;

pub fn createLeaf(allocator: std.mem.Allocator, pane: *Pane) !*Layout {
    const node = try allocator.create(Layout);
    node.* = .{ .pane = pane };
    return node;
}

/// Frees the tree and every pane in it.
pub fn destroy(allocator: std.mem.Allocator, node: *Layout) void {
    switch (node.*) {
        .pane => |pane| pane.destroy(),
        .split => |split_node| {
            destroy(allocator, split_node.first);
            destroy(allocator, split_node.second);
        },
    }
    allocator.destroy(node);
}

/// Every pane, in reading order (left to right, top to bottom): the order C-x o goes in.
pub fn panesInOrder(node: *const Layout, list: *std.ArrayList(*Pane), allocator: std.mem.Allocator) !void {
    switch (node.*) {
        .pane => |pane| try list.append(allocator, pane),
        .split => |split_node| {
            try panesInOrder(split_node.first, list, allocator);
            try panesInOrder(split_node.second, list, allocator);
        },
    }
}

/// A pane and the rectangle it fills on screen, worked out by `place`. Made fresh each
/// frame, for drawing the panes and sending the mouse to the right one.
pub const Placed = struct { pane: *Pane, rect: core.Rect };

/// The line between a split's two halves, which can be dragged to resize them.
pub const Divider = struct {
    rect: core.Rect,
    /// The split it divides, and the space that split has.
    split_node: *Layout,
    area: core.Rect,

    /// Where the mouse can grab it: a few points either side of the line, since it's
    /// only a point wide.
    pub fn grabRect(self: Divider) core.Rect {
        const reach = 3;
        return switch (self.split_node.split.direction) {
            .side_by_side => .{ .x = self.rect.x - reach, .y = self.rect.y, .width = self.rect.width + 2 * reach, .height = self.rect.height },
            .stacked => .{ .x = self.rect.x, .y = self.rect.y - reach, .width = self.rect.width, .height = self.rect.height + 2 * reach },
        };
    }

    /// Moves the line to the mouse (`x` or `y`, whichever way it moves), leaving each
    /// half at least `minimum` points.
    pub fn dragTo(self: Divider, mouse_position: f32, minimum: f32) void {
        const split_node = &self.split_node.split;
        const start, const length = switch (split_node.direction) {
            .side_by_side => .{ self.area.x, self.area.width },
            .stacked => .{ self.area.y, self.area.height },
        };
        const room = length - divider_width;
        if (room <= 2 * minimum) return;
        const first_length = std.math.clamp(mouse_position - start, minimum, room - minimum);
        split_node.ratio = first_length / room;
    }
};

/// Where each pane goes in `area`, with a divider between the halves of each split.
pub fn place(node: *Layout, area: core.Rect, list: *std.ArrayList(Placed), dividers: *std.ArrayList(Divider), allocator: std.mem.Allocator) !void {
    switch (node.*) {
        .pane => |pane| try list.append(allocator, .{ .pane = pane, .rect = area }),
        .split => |split_node| {
            const first, const divider, const second = divide(area, split_node.direction, split_node.ratio);
            try place(split_node.first, first, list, dividers, allocator);
            try dividers.append(allocator, .{ .rect = divider, .split_node = node, .area = area });
            try place(split_node.second, second, list, dividers, allocator);
        },
    }
}

/// Splits `area` in two at `ratio`, with a divider between (on whole points, so edges are
/// crisp).
fn divide(area: core.Rect, direction: Direction, ratio: f32) struct { core.Rect, core.Rect, core.Rect } {
    switch (direction) {
        .side_by_side => {
            const first_width = @round((area.width - divider_width) * ratio);
            const divider_x = area.x + first_width;
            return .{
                .{ .x = area.x, .y = area.y, .width = first_width, .height = area.height },
                .{ .x = divider_x, .y = area.y, .width = divider_width, .height = area.height },
                .{ .x = divider_x + divider_width, .y = area.y, .width = area.x + area.width - divider_x - divider_width, .height = area.height },
            };
        },
        .stacked => {
            const first_height = @round((area.height - divider_width) * ratio);
            const divider_y = area.y + first_height;
            return .{
                .{ .x = area.x, .y = area.y, .width = area.width, .height = first_height },
                .{ .x = area.x, .y = divider_y, .width = area.width, .height = divider_width },
                .{ .x = area.x, .y = divider_y + divider_width, .width = area.width, .height = area.y + area.height - divider_y - divider_width },
            };
        },
    }
}

/// Splits `target`'s space between it and `new_pane` (which goes right of it or below).
pub fn split(allocator: std.mem.Allocator, root: *Layout, target: *Pane, new_pane: *Pane, direction: Direction) !void {
    const node = find(root, target) orelse return error.PaneNotFound;
    const first = try createLeaf(allocator, target);
    errdefer allocator.destroy(first);
    const second = try createLeaf(allocator, new_pane);
    node.* = .{ .split = .{ .direction = direction, .first = first, .second = second } };
}

/// Takes `target` out of the tree (its space goes to its neighbour) and destroys it.
/// The root itself can't be removed (there's always a pane).
pub fn remove(allocator: std.mem.Allocator, root: *Layout, target: *Pane) bool {
    const parent = findParent(root, target) orelse return false;
    const split_node = parent.split;
    const leaf, const sibling = if (split_node.first.* == .pane and split_node.first.pane == target)
        .{ split_node.first, split_node.second }
    else
        .{ split_node.second, split_node.first };
    // The sibling takes the parent's place in the tree.
    parent.* = sibling.*;
    allocator.destroy(sibling);
    target.destroy();
    allocator.destroy(leaf);
    return true;
}

/// The pane next to `target` on one side, level with its middle (the nearest, if a few
/// are), or null if it's at that edge of the window.
pub fn paneBeside(allocator: std.mem.Allocator, root: *Layout, target: *Pane, side: enum { left, right }) ?*Pane {
    var placed: std.ArrayList(Placed) = .empty;
    defer placed.deinit(allocator);
    var dividers: std.ArrayList(Divider) = .empty;
    defer dividers.deinit(allocator);
    // Any size will do: only where the panes are next to each other matters.
    place(root, .{ .x = 0, .y = 0, .width = 10_000, .height = 10_000 }, &placed, &dividers, allocator) catch return null;
    const target_rect = for (placed.items) |item| {
        if (item.pane == target) break item.rect;
    } else return null;
    const middle_y = target_rect.y + target_rect.height / 2;
    var best: ?Placed = null;
    for (placed.items) |item| {
        if (item.pane == target or middle_y < item.rect.y or middle_y >= item.rect.y + item.rect.height) continue;
        switch (side) {
            .right => if (item.rect.x >= target_rect.x + target_rect.width and (best == null or item.rect.x < best.?.rect.x)) {
                best = item;
            },
            .left => if (item.rect.x + item.rect.width <= target_rect.x and (best == null or item.rect.x > best.?.rect.x)) {
                best = item;
            },
        }
    }
    return if (best) |item| item.pane else null;
}

fn find(node: *Layout, target: *Pane) ?*Layout {
    switch (node.*) {
        .pane => |pane| return if (pane == target) node else null,
        .split => |split_node| return find(split_node.first, target) orelse find(split_node.second, target),
    }
}

/// The split directly holding `target`'s leaf.
fn findParent(node: *Layout, target: *Pane) ?*Layout {
    switch (node.*) {
        .pane => return null,
        .split => |split_node| {
            for ([_]*Layout{ split_node.first, split_node.second }) |child| {
                if (child.* == .pane and child.pane == target) return node;
            }
            return findParent(split_node.first, target) orelse findParent(split_node.second, target);
        },
    }
}

test "every Pane field is saved in a session, or deliberately left out" {
    @import("session.zig").expectEveryFieldDecided(Pane, &.{ "shows", "text_view" }, &.{ "allocator", "minimap" });
}
