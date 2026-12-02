//! Where the graph's boxes go: the two ways of laying them out.
//!
//! In columns (`layOut`, and `a` to do it again): every box in the column after the
//! furthest box calling it, so arrows point right, each box level with the line calling
//! it where there's room. An arrow skipping columns gets a lane of its own through them.
//!
//!   ┌ main ─┐     ┌ run ─────┐     ┌ draw ┐
//!   │ run() ├────>│ draw()   ├────>│      │
//!   └───────┘  ╲  └──────────┘  ╭─>└──────┘
//!               ╰───────────────╯   (a lane through the middle column)
//!
//! Of a selection (g, h and f, `layOutSelection`): the selected boxes, or all of them, in
//! a grid, a hierarchy (columns by call depth) or layers settled by force. Boxes glide to
//! where these put them (`glideToLayout`).
//!
//! Making room for open boxes (`makeRoomForOpenBoxes`): each box keeps its home, where
//! it was put; one in the way of an open box (or one sized up by hand) is pushed down, or
//! right, just far enough to clear it, and goes home again when the box closes. Like
//! unfolding code: what's below moves down to make room, and back up after. Inside a
//! tray, a struct's methods are always packed together, with no holes (`packTray`).
//!
//!   ┌ frame ┐          ┌ frame ──────────┐
//!   └───────┘          │ ...open code... │
//!   ┌ draw ┐    ──>    └─────────────────┘
//!   └──────┘           ┌ draw ┐  (pushed down, home where it was)
//!                      └──────┘
//!
//! These are functions taking the graph, rather than methods, only because Zig keeps a
//! struct in one file: `GraphView` makes them methods again (`self.layOut(...)`).

const std = @import("std");
const core = @import("core");
const graph_view = @import("graph_view.zig");
const GraphView = graph_view.GraphView;

// From the graph view: its types, helpers and sizes, shared with these.
const headerHeight = GraphView.headerHeight;
const sizeNode = GraphView.sizeNode;
const column_gap = graph_view.column_gap;
const row_gap = graph_view.row_gap;
const tray_gap = graph_view.tray_gap;
const tray_padding = graph_view.tray_padding;

// ---- In columns (a) ----

/// How much room an arrow's lane takes in a column it passes through.
const waypoint_height = 2;

/// Something taking a place in a column while laying out: a box, or a waypoint. Its
/// anchor is how far down it where arrows arrive.
const Slot = struct { column: usize, width: f32, height: f32, anchor: f32, x: f32 = 0, y: f32 = 0 };

/// Part of an arrow, from one column's slot to the next's: `offset` is how far down the
/// first slot it leaves from.
const Link = struct { from: usize, to: usize, offset: f32 };

/// Sizes every box, and when asked (`a`), lays them out: in columns left to right,
/// each function in the column after the furthest one calling it. Down each column,
/// a box sits level with the line calling it, so most arrows run straight across;
/// where two would overlap, the later one moves down. An arrow that skips columns
/// gets a waypoint in each one it crosses, which takes a place there like a thin,
/// invisible box: so the arrow gets a lane of its own, rather than running under a box.
pub fn layOut(graph: *GraphView, code_font: *const core.Font, title_font: *const core.Font) !void {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    for (graph.nodes.items) |*node| sizeNode(node, code_font, title_font, graph.fits_boxes);
    if (!graph.needs_arranging) return;
    graph.needs_arranging = false;
    const allocator = graph.allocator;

    // ---- 1. Each box's column ----

    const columns = try assignColumns(graph);
    defer allocator.free(columns);
    // A struct's methods share its tray: one column (the leftmost of theirs).
    for (graph.nodes.items, 0..) |node, index| {
        if (!node.is_visible) continue;
        const container = node.container orelse continue;
        for (graph.nodes.items, 0..) |other, other_index| {
            if (other.is_visible and other.container == container) columns[index] = @min(columns[index], columns[other_index]);
        }
    }
    var column_count: usize = 0;
    for (graph.nodes.items, columns) |node, column| {
        if (node.is_visible) column_count = @max(column_count, column + 1);
    }

    // ---- 2. A slot for each box, or each tray ----

    // A slot per box in the graph (`node_slots` says which), anchored by the middle
    // of its header (where arrows arrive).
    var slots: std.ArrayList(Slot) = .empty;
    defer slots.deinit(allocator);
    const node_slots = try allocator.alloc(usize, graph.nodes.items.len);
    defer allocator.free(node_slots);
    const header_middle = headerHeight(code_font) / 2;
    // A tray is one slot, its methods stacked in it: each one's distance down it.
    const member_offsets = try allocator.alloc(f32, graph.nodes.items.len);
    defer allocator.free(member_offsets);
    @memset(member_offsets, 0);
    for (graph.nodes.items, columns, node_slots, 0..) |node, column, *node_slot, index| {
        if (!node.is_visible) continue;
        const container = node.container orelse {
            node_slot.* = slots.items.len;
            try slots.append(allocator, .{ .column = column, .width = node.width, .height = node.height, .anchor = header_middle });
            continue;
        };
        const earlier_member = for (graph.nodes.items[0..index], 0..) |earlier, earlier_index| {
            if (earlier.is_visible and earlier.container == container) break earlier_index;
        } else null;
        if (earlier_member) |member| {
            // Under the tray's methods so far.
            const slot = &slots.items[node_slots[member]];
            node_slot.* = node_slots[member];
            member_offsets[index] = slot.height - tray_padding + tray_gap;
            slot.height += tray_gap + node.height;
            slot.width = @max(slot.width, node.width + 2 * tray_padding);
            continue;
        }
        node_slot.* = slots.items.len;
        const tray_top = tray_padding + graph.trayTopHeight(code_font, container);
        member_offsets[index] = tray_top;
        const tray_width = @max(node.width, graph.fieldColumns(code_font, container).width) + 2 * tray_padding;
        try slots.append(allocator, .{ .column = column, .width = tray_width, .height = tray_top + node.height + tray_padding, .anchor = tray_top + header_middle });
    }

    // ---- 3. The arrows, cut into links between neighbouring columns ----

    // Waypoints, and the links between neighbouring columns' slots (each arrow, cut
    // into one link per column it crosses): each knows how far down its first slot
    // it leaves from (the calling line, for a box).
    var links: std.ArrayList(Link) = .empty;
    defer links.deinit(allocator);
    var waypoint_slots: std.ArrayList(usize) = .empty;
    defer waypoint_slots.deinit(allocator);
    graph.waypoints.clearRetainingCapacity();
    for (graph.edges.items) |*edge| {
        edge.first_waypoint = graph.waypoints.items.len;
        edge.waypoint_count = 0;
        if (!graph.edgeIsShown(edge.*)) continue;
        const caller = &graph.nodes.items[edge.from];
        _, const leaves_at = graph.arrowStart(edge.*, code_font);
        var previous = node_slots[edge.from];
        var offset = leaves_at - caller.y + member_offsets[edge.from];
        // Between two methods in one tray: nothing to lay out.
        if (node_slots[edge.from] == node_slots[edge.to]) continue;
        var column = columns[edge.from] + 1;
        while (column < columns[edge.to]) : (column += 1) {
            const slot = slots.items.len;
            try slots.append(allocator, .{ .column = column, .width = 0, .height = waypoint_height, .anchor = waypoint_height / 2 });
            try links.append(allocator, .{ .from = previous, .to = slot, .offset = offset });
            try graph.waypoints.append(allocator, .{});
            try waypoint_slots.append(allocator, slot);
            edge.waypoint_count += 1;
            previous = slot;
            offset = waypoint_height / 2;
        }
        try links.append(allocator, .{ .from = previous, .to = node_slots[edge.to], .offset = offset });
    }

    // ---- 4. Column by column, each slot level with its links ----

    // Column by column: each slot wants its anchor level with where its links leave
    // the column before (on average); they go down in that order, moved down only to
    // clear the one above. The first column just stacks.
    const wanted = try allocator.alloc(f32, slots.items.len);
    defer allocator.free(wanted);
    const column_xs = try allocator.alloc(f32, column_count);
    defer allocator.free(column_xs);
    const column_widths = try allocator.alloc(f32, column_count);
    defer allocator.free(column_widths);
    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(allocator);
    var column_x: f32 = 0;
    for (0..column_count) |column| {
        order.clearRetainingCapacity();
        for (slots.items, 0..) |slot, index| {
            if (slot.column == column) try order.append(allocator, index);
        }
        var stack_y: f32 = 0;
        for (order.items) |index| {
            const slot = slots.items[index];
            wanted[index] = if (averageLinkedY(links.items, slots.items, index)) |y| y - slot.anchor else stack_y;
            stack_y += slot.height + row_gap;
        }
        std.mem.sort(usize, order.items, wanted, struct {
            fn lessThan(wanted_y: []f32, a: usize, b: usize) bool {
                return wanted_y[a] < wanted_y[b];
            }
        }.lessThan);
        var next_free_y: f32 = -std.math.inf(f32);
        var width: f32 = 0;
        for (order.items) |index| {
            const slot = &slots.items[index];
            slot.x = column_x;
            slot.y = @round(@max(wanted[index], next_free_y));
            next_free_y = slot.y + slot.height + row_gap;
            width = @max(width, slot.width);
        }
        column_xs[column] = column_x;
        column_widths[column] = width;
        column_x += width + column_gap;
    }

    // ---- 5. Every box and waypoint where its slot went ----

    // From the top of the canvas.
    var top: f32 = std.math.inf(f32);
    for (slots.items) |slot| top = @min(top, slot.y);
    for (graph.nodes.items, node_slots, member_offsets) |*node, node_slot, member_offset| {
        if (!node.is_visible) continue;
        node.x = slots.items[node_slot].x + if (node.container != null) @as(f32, tray_padding) else 0;
        node.y = slots.items[node_slot].y + member_offset - top;
    }
    for (graph.waypoints.items, waypoint_slots.items) |*waypoint, slot_index| {
        const slot = slots.items[slot_index];
        waypoint.* = .{ .left_x = column_xs[slot.column], .right_x = column_xs[slot.column] + column_widths[slot.column], .y = slot.y - top + slot.anchor };
    }
}

/// Each box's column: one past the furthest column pointing at it (so arrows point
/// right); then boxes that point at others move right, to just before the nearest of
/// them, so arrows skip as few columns as they can. The caller frees the result.
fn assignColumns(graph: *const GraphView) ![]usize {
    const node_count = graph.nodes.items.len;
    const columns = try graph.allocator.alloc(usize, node_count);
    @memset(columns, 0);
    // Each pass is repeated until nothing moves (at most once per box, so a cycle
    // can't loop forever).
    for (0..node_count) |_| {
        var moved = false;
        for (graph.edges.items) |edge| {
            if (!graph.edgeIsShown(edge)) continue;
            if (columns[edge.to] < columns[edge.from] + 1) {
                columns[edge.to] = columns[edge.from] + 1;
                moved = true;
            }
        }
        if (!moved) break;
    }
    for (0..node_count) |_| {
        var moved = false;
        for (columns, 0..) |*column, index| {
            var nearest_target: ?usize = null;
            for (graph.edges.items) |edge| {
                if (!graph.edgeIsShown(edge) or edge.from != index or columns[edge.to] <= column.*) continue;
                nearest_target = @min(nearest_target orelse columns[edge.to], columns[edge.to]);
            }
            if (nearest_target) |target_column| if (target_column - 1 > column.*) {
                column.* = target_column - 1;
                moved = true;
            };
        }
        if (!moved) break;
    }
    return columns;
}

/// Where the links into `index` from the column before leave from, on average (null if
/// none do).
fn averageLinkedY(links: []const Link, slots: []const Slot, index: usize) ?f32 {
    var total: f32 = 0;
    var count: f32 = 0;
    for (links) |link| {
        if (link.to != index or slots[link.from].column >= slots[index].column) continue;
        total += slots[link.from].y + link.offset;
        count += 1;
    }
    return if (count > 0) total / count else null;
}


// ---- Layouts of a selection (g, h, f) ----

/// Between things a grid layout puts side by side, and how fast boxes glide to a layout.
const grid_gap = 32;

/// The layered layout (f): how many rounds it settles for, and how far each round pulls a
/// box towards the height of what it's linked to.
const layered_rounds = 40;

const layered_pull = 0.5;

/// Between layers (columns) and between boxes stacked in one, in the f and h layouts:
/// roomier than the graph's usual gaps.
const layer_gap = 120;

const stack_gap = 32;

const layout_glide_speed = 14;

/// Which layout g, h and f put boxes in: a grid, a hierarchy, or layers settled by
/// force (see the top of the file).
pub const LayoutKind = enum { grid, hierarchy, force };

/// A thing a layout places: a box outside any tray, or a whole tray (its methods, and
/// itself if it was added on its own). Canvas points.
const Unit = struct {
    node: ?usize = null,
    container: ?usize = null,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

/// g or h: lays the selected boxes (or all of them) out as a grid or a hierarchy,
/// starting where their top-left was. A tray moves as one, unless the selection is
/// only methods of one tray: then they're laid out inside it. Returns how many things
/// it placed.
pub fn layOutSelection(graph: *GraphView, kind: LayoutKind) !usize {
    var units: std.ArrayList(Unit) = .empty;
    defer units.deinit(graph.allocator);
    var any_selected = false;
    for (graph.nodes.items) |node| any_selected = any_selected or (node.is_visible and node.is_selected);
    for (graph.pinned_trays.items) |pinned| any_selected = any_selected or pinned.is_selected;
    // Every selected box in one tray, and nothing else selected: those methods are laid
    // out themselves, inside their tray (which grows round them), not the tray as one.
    const inside_tray: ?usize = inside: {
        if (!any_selected) break :inside null;
        for (graph.pinned_trays.items) |pinned| if (pinned.is_selected) break :inside null;
        var found: ?usize = null;
        for (graph.nodes.items) |node| {
            if (!node.is_visible or !node.is_selected) continue;
            const container = node.container orelse break :inside null;
            if (found) |earlier| if (earlier != container) break :inside null;
            found = container;
        }
        break :inside found;
    };
    for (graph.nodes.items, 0..) |node, index| {
        if (!node.is_visible or (any_selected and !node.is_selected)) continue;
        if (node.container != null and inside_tray == null) {
            try addTrayUnit(graph, &units, node.container.?);
        } else {
            try units.append(graph.allocator, .{ .node = index, .x = node.x, .y = node.y, .width = node.width, .height = node.height });
        }
    }
    for (graph.pinned_trays.items) |pinned| {
        if (any_selected and !pinned.is_selected) continue;
        try addTrayUnit(graph, &units, pinned.container);
    }
    if (units.items.len < 2) return units.items.len;

    var left: f32 = std.math.inf(f32);
    var top: f32 = std.math.inf(f32);
    for (units.items) |unit| {
        left = @min(left, unit.x);
        top = @min(top, unit.y);
    }
    const targets = try graph.allocator.alloc([2]f32, units.items.len);
    defer graph.allocator.free(targets);
    switch (kind) {
        .grid => gridTargets(graph, units.items, targets, left, top),
        .hierarchy => try hierarchyTargets(graph, units.items, targets, left, top),
        .force => try layeredTargets(graph, units.items, targets, left),
    }
    for (units.items, targets) |unit, target| moveUnitTo(graph, unit, target);
    return units.items.len;
}

/// A tray as a unit, once (its rect from the last frame).
fn addTrayUnit(graph: *GraphView, units: *std.ArrayList(Unit), container: usize) !void {
    for (units.items) |unit| {
        if (unit.container == container) return;
    }
    const tray = for (graph.trays.items) |tray| {
        if (tray.container == container) break tray;
    } else return;
    try units.append(graph.allocator, .{ .container = container, .x = tray.x, .y = tray.y, .width = tray.width, .height = tray.height });
}

/// In reading order (as they are now: top to bottom, then left to right), in about
/// as many columns as rows; each column as wide as its widest, each row as tall as
/// its tallest.
fn gridTargets(graph: *GraphView, units: []Unit, targets: [][2]f32, left: f32, top: f32) void {
    std.mem.sort(Unit, units, {}, struct {
        fn before(_: void, a: Unit, b: Unit) bool {
            // Rows: things within half a box's height of each other count as level.
            if (@abs(a.y - b.y) > 40) return a.y < b.y;
            return a.x < b.x;
        }
    }.before);
    const count = units.len;
    const column_count: usize = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(count)))));
    const row_count = (count + column_count - 1) / column_count;
    var column_widths: [64]f32 = @splat(0);
    var row_heights: [64]f32 = @splat(0);
    for (units, 0..) |unit, at| {
        const column = @min(at % column_count, 63);
        const row = @min(at / column_count, 63);
        column_widths[column] = @max(column_widths[column], unit.width);
        row_heights[row] = @max(row_heights[row], unit.height);
    }
    _ = row_count;
    _ = graph;
    for (units, targets, 0..) |_, *target, at| {
        const column = @min(at % column_count, 63);
        const row = @min(at / column_count, 63);
        var x = left;
        for (column_widths[0..column]) |width| x += width + grid_gap;
        var y = top;
        for (row_heights[0..row]) |height| y += height + grid_gap;
        target.* = .{ x, y };
    }
}

/// Columns by call depth among the units (a unit's column is one past the furthest
/// unit calling it), each column top to bottom as they are now, centred on each other.
fn hierarchyTargets(graph: *GraphView, units: []Unit, targets: [][2]f32, left: f32, top: f32) !void {
    const count = units.len;
    const unit_of_node = try graph.allocator.alloc(?usize, graph.nodes.items.len);
    defer graph.allocator.free(unit_of_node);
    @memset(unit_of_node, null);
    for (units, 0..) |unit, at| {
        if (unit.node) |node| unit_of_node[node] = at;
        if (unit.container) |container| for (graph.nodes.items, 0..) |node, node_index| {
            if (node.is_visible and node.container == container) unit_of_node[node_index] = at;
        };
    }
    const ranks = try graph.allocator.alloc(usize, count);
    defer graph.allocator.free(ranks);
    @memset(ranks, 0);
    // Longest path from the units nothing calls (at most `count` rounds, for cycles).
    for (0..count) |_| {
        var changed = false;
        for (graph.edges.items) |edge| {
            if (!graph.edgeIsShown(edge)) continue;
            const from = unit_of_node[edge.from] orelse continue;
            const to = unit_of_node[edge.to] orelse continue;
            if (from == to or ranks[to] >= ranks[from] + 1 or ranks[from] + 1 >= count) continue;
            ranks[to] = ranks[from] + 1;
            changed = true;
        }
        if (!changed) break;
    }
    var column_count: usize = 0;
    for (ranks) |rank| column_count = @max(column_count, rank + 1);
    // Each column's width and height, then x; units stacked down it in their order now.
    const order = try graph.allocator.alloc(usize, count);
    defer graph.allocator.free(order);
    for (order, 0..) |*slot, at| slot.* = at;
    std.mem.sort(usize, order, units, struct {
        fn before(all: []Unit, a: usize, b: usize) bool {
            return all[a].y < all[b].y;
        }
    }.before);
    const widths = try graph.allocator.alloc(f32, column_count);
    defer graph.allocator.free(widths);
    const heights = try graph.allocator.alloc(f32, column_count);
    defer graph.allocator.free(heights);
    @memset(widths, 0);
    @memset(heights, 0);
    for (units, ranks) |unit, rank| {
        widths[rank] = @max(widths[rank], unit.width);
        heights[rank] += unit.height + stack_gap;
    }
    var tallest: f32 = 0;
    for (heights) |height| tallest = @max(tallest, height);
    const next_y = try graph.allocator.alloc(f32, column_count);
    defer graph.allocator.free(next_y);
    for (next_y, heights) |*y, height| y.* = top + (tallest - height) / 2;
    for (order) |at| {
        const rank = ranks[at];
        var x = left;
        for (widths[0..rank]) |width| x += width + layer_gap;
        targets[at] = .{ x, @round(next_y[rank]) };
        next_y[rank] += units[at].height + stack_gap;
    }
}

/// Pairs of units with a call between them (each pair once).
fn unitLinks(graph: *GraphView, units: []const Unit) !std.ArrayList([2]usize) {
    var links: std.ArrayList([2]usize) = .empty;
    errdefer links.deinit(graph.allocator);
    const unit_of_node = try graph.allocator.alloc(?usize, graph.nodes.items.len);
    defer graph.allocator.free(unit_of_node);
    @memset(unit_of_node, null);
    for (units, 0..) |unit, at| {
        if (unit.node) |node| unit_of_node[node] = at;
        if (unit.container) |container| for (graph.nodes.items, 0..) |node, node_index| {
            if (node.is_visible and node.container == container) unit_of_node[node_index] = at;
        };
    }
    for (graph.edges.items) |edge| {
        if (!graph.edgeIsShown(edge)) continue;
        const from = unit_of_node[edge.from] orelse continue;
        const to = unit_of_node[edge.to] orelse continue;
        if (from == to) continue;
        const pair: [2]usize = .{ @min(from, to), @max(from, to) };
        const is_known = for (links.items) |link| {
            if (link[0] == pair[0] and link[1] == pair[1]) break true;
        } else false;
        if (!is_known) try links.append(graph.allocator, pair);
    }
    return links;
}

/// Layers, settled by force: each unit's column is its call depth (one past the
/// furthest unit calling it), so everything flows left to right. Down each column,
/// each unit is pulled towards the average height of the units it's linked to (so
/// arrows run short and level), and pushed down clear of the one above; each column
/// stays centred where it was. A few dozen rounds of that.
fn layeredTargets(graph: *GraphView, units: []const Unit, targets: [][2]f32, left: f32) !void {
    const count = units.len;
    var links = try unitLinks(graph, units);
    defer links.deinit(graph.allocator);
    const ranks = try graph.allocator.alloc(usize, count);
    defer graph.allocator.free(ranks);
    try unitRanks(graph, units, ranks);
    var column_count: usize = 0;
    for (ranks) |rank| column_count = @max(column_count, rank + 1);
    const widths = try graph.allocator.alloc(f32, column_count);
    defer graph.allocator.free(widths);
    @memset(widths, 0);
    for (units, ranks) |unit, rank| widths[rank] = @max(widths[rank], unit.width);

    const centers = try graph.allocator.alloc(f32, count);
    defer graph.allocator.free(centers);
    for (units, centers) |unit, *center| center.* = unit.y + unit.height / 2;
    const order = try graph.allocator.alloc(usize, count);
    defer graph.allocator.free(order);
    for (0..layered_rounds) |_| {
        // Towards the linked units' average height.
        for (0..count) |at| {
            var total: f32 = 0;
            var linked: f32 = 0;
            for (links.items) |link| {
                const other = if (link[0] == at) link[1] else if (link[1] == at) link[0] else continue;
                total += centers[other];
                linked += 1;
            }
            if (linked > 0) centers[at] += (total / linked - centers[at]) * layered_pull;
        }
        // Down each column, clear of the one above, keeping the column's middle.
        for (0..column_count) |column| {
            var in_column: usize = 0;
            var middle_before: f32 = 0;
            for (0..count) |at| {
                if (ranks[at] != column) continue;
                order[in_column] = at;
                in_column += 1;
                middle_before += centers[at];
            }
            if (in_column == 0) continue;
            middle_before /= @floatFromInt(in_column);
            const column_order = order[0..in_column];
            std.mem.sort(usize, column_order, centers, struct {
                fn before(all: []f32, a: usize, b: usize) bool {
                    return all[a] < all[b];
                }
            }.before);
            var previous_bottom: f32 = -std.math.inf(f32);
            var middle_after: f32 = 0;
            for (column_order) |at| {
                const top = @max(centers[at] - units[at].height / 2, previous_bottom + stack_gap);
                centers[at] = top + units[at].height / 2;
                previous_bottom = top + units[at].height;
                middle_after += centers[at];
            }
            middle_after /= @floatFromInt(in_column);
            for (column_order) |at| centers[at] += middle_before - middle_after;
        }
    }
    for (units, ranks, centers, targets) |unit, rank, center, *target| {
        var x = left;
        for (widths[0..rank]) |width| x += width + layer_gap;
        target.* = .{ @round(x), @round(center - unit.height / 2) };
    }
}

/// Each unit's column by call depth: one past the furthest unit calling it (at most
/// one per unit, so a cycle can't go on forever).
fn unitRanks(graph: *GraphView, units: []const Unit, ranks: []usize) !void {
    const count = units.len;
    const unit_of_node = try graph.allocator.alloc(?usize, graph.nodes.items.len);
    defer graph.allocator.free(unit_of_node);
    @memset(unit_of_node, null);
    for (units, 0..) |unit, at| {
        if (unit.node) |node| unit_of_node[node] = at;
        if (unit.container) |container| for (graph.nodes.items, 0..) |node, node_index| {
            if (node.is_visible and node.container == container) unit_of_node[node_index] = at;
        };
    }
    @memset(ranks, 0);
    for (0..count) |_| {
        var changed = false;
        for (graph.edges.items) |edge| {
            if (!graph.edgeIsShown(edge)) continue;
            const from = unit_of_node[edge.from] orelse continue;
            const to = unit_of_node[edge.to] orelse continue;
            if (from == to or ranks[to] >= ranks[from] + 1 or ranks[from] + 1 >= count) continue;
            ranks[to] = ranks[from] + 1;
            changed = true;
        }
        if (!changed) break;
    }
}

/// Sets everything in a unit gliding so its top-left ends up at `target`.
fn moveUnitTo(graph: *GraphView, unit: Unit, target: [2]f32) void {
    const dx = @round(target[0] - unit.x);
    const dy = @round(target[1] - unit.y);
    for (graph.nodes.items, 0..) |*node, index| {
        const is_in = if (unit.node) |node_index| node_index == index else (node.is_visible and node.container == unit.container);
        if (!is_in) continue;
        const from = node.layout_target orelse [2]f32{ node.x, node.y };
        node.layout_target = .{ from[0] + dx, from[1] + dy };
    }
    if (unit.container) |container| for (graph.pinned_trays.items) |*pinned| {
        if (pinned.container != container) continue;
        pinned.x += dx;
        pinned.y += dy;
    };
}

/// Boxes a layout is moving glide to where they're going.
pub fn glideToLayout(graph: *GraphView, seconds: f32) void {
    for (graph.nodes.items, 0..) |*node, index| {
        const target = node.layout_target orelse continue;
        node.x = core.glideTowardsWithin(node.x, target[0], layout_glide_speed, seconds, 0.5);
        node.y = core.glideTowardsWithin(node.y, target[1], layout_glide_speed, seconds, 0.5);
        if (node.x == target[0] and node.y == target[1]) node.layout_target = null;
        for (graph.edges.items) |*edge| {
            if (edge.from == index or edge.to == index) edge.waypoint_count = 0;
        }
    }
}

// ---- Making room for open boxes ----

/// Something pushed as one: a box on its own, or a tray (a struct's methods, which move
/// together). Rects are in canvas points.
const PushUnit = struct {
    /// The box, for one on its own; the tray's struct, for a tray.
    node: ?usize = null,
    container: ?usize = null,
    /// Where it is at home, at the size it is now.
    rect: core.Rect,
    /// Where it is at home, as it would be closed: what it took up before it grew. A box
    /// already overlapping this isn't pushed (the overlap wasn't the opening's doing).
    closed: core.Rect,
    push_x: f32 = 0,
    push_y: f32 = 0,

    fn pushedRect(self: PushUnit) core.Rect {
        return .{ .x = self.rect.x + self.push_x, .y = self.rect.y + self.push_y, .width = self.rect.width, .height = self.rect.height };
    }
};

/// Once a frame, while the graph's at rest (see `isAtRest`):
///
///   1. A box that's been moved (dragged, laid out, nudged, brought in) has a new home:
///      where it is now, with no push. Whatever moves a box, its home follows.
///   2. When anything that decides the pushes has changed (a box opened or closed,
///      resized, moved, added or taken out), every box's push is worked out again from
///      the homes, and boxes glide to their new places.
///
/// Worked out from the homes each time, so closing a box sends what it pushed home, and
/// pushes never pile up.
pub fn makeRoomForOpenBoxes(graph: *GraphView, code_font: *const core.Font, title_font: *const core.Font) void {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    // ---- 1. Homes follow moves ----
    for (graph.nodes.items) |*node| {
        if (!node.is_visible) {
            node.has_home = false;
            node.push_x = 0;
            node.push_y = 0;
            continue;
        }
        const moved = @abs(node.x - (node.home_x + node.push_x)) > 0.5 or @abs(node.y - (node.home_y + node.push_y)) > 0.5;
        if (!node.has_home or moved) {
            node.home_x = node.x;
            node.home_y = node.y;
            node.push_x = 0;
            node.push_y = 0;
            node.has_home = true;
        }
    }

    // ---- 2. Pushes, when what decides them has changed ----
    const signature = pushSignature(graph);
    if (signature == graph.room_signature) return;
    graph.room_signature = signature;
    const pushes = workOutPushes(graph, code_font, title_font) catch return;
    defer graph.allocator.free(pushes);
    for (graph.nodes.items, pushes) |*node, push| {
        if (!node.is_visible) continue;
        if (node.push_x == push[0] and node.push_y == push[1]) continue;
        node.push_x = push[0];
        node.push_y = push[1];
        node.layout_target = .{ node.home_x + push[0], node.home_y + push[1] };
    }
}

/// What the pushes depend on: each shown box's home, size and tray. When it's the same
/// as last time, so are the pushes.
fn pushSignature(graph: *const GraphView) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (graph.nodes.items, 0..) |node, index| {
        if (!node.is_visible) continue;
        hasher.update(std.mem.asBytes(&index));
        hasher.update(std.mem.asBytes(&[_]f32{ node.home_x, node.home_y, node.width, node.height }));
        const container: usize = node.container orelse std.math.maxInt(usize);
        hasher.update(std.mem.asBytes(&container));
    }
    return hasher.final();
}

/// Each box's push (zero for most): first methods inside each tray make room for each
/// other, then trays and boxes on their own make room for each other, a tray moving
/// as one. The caller frees the result (one push per box, hidden ones zero).
fn workOutPushes(graph: *const GraphView, code_font: *const core.Font, title_font: *const core.Font) ![][2]f32 {
    const allocator = graph.allocator;
    const nodes = graph.nodes.items;
    const pushes = try allocator.alloc([2]f32, nodes.len);
    @memset(pushes, .{ 0, 0 });
    var units: std.ArrayList(PushUnit) = .empty;
    defer units.deinit(allocator);

    // ---- Inside each tray ----

    var containers: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
    defer containers.deinit(allocator);
    for (nodes) |node| {
        if (node.is_visible) if (node.container) |container| try containers.put(allocator, container, {});
    }
    for (containers.keys()) |container| {
        units.clearRetainingCapacity();
        for (nodes, 0..) |node, index| {
            if (node.is_visible and node.container == container) try units.append(allocator, boxUnit(node, index, code_font, title_font));
        }
        try packTray(allocator, units.items);
        for (units.items) |unit| pushes[unit.node.?] = .{ unit.push_x, unit.push_y };
    }

    // ---- Trays and boxes on their own ----

    units.clearRetainingCapacity();
    for (nodes, 0..) |node, index| {
        if (node.is_visible and node.container == null) try units.append(allocator, boxUnit(node, index, code_font, title_font));
    }
    for (containers.keys()) |container| {
        // The tray round its methods (as pushed inside it), and as it would be with them
        // all closed and at home.
        var rect: ?core.Rect = null;
        var closed: ?core.Rect = null;
        for (nodes, 0..) |node, index| {
            if (!node.is_visible or node.container != container) continue;
            const box = boxUnit(node, index, code_font, title_font);
            const pushed: core.Rect = .{ .x = box.rect.x + pushes[index][0], .y = box.rect.y + pushes[index][1], .width = box.rect.width, .height = box.rect.height };
            rect = if (rect) |so_far| boundingRect(so_far, pushed) else pushed;
            closed = if (closed) |so_far| boundingRect(so_far, box.closed) else box.closed;
        }
        const top = tray_padding + graph.trayTopHeight(code_font, container);
        const fields_width = graph.fieldColumns(code_font, container).width;
        try units.append(allocator, .{
            .container = container,
            .rect = trayAround(rect.?, top, fields_width),
            .closed = trayAround(closed.?, top, fields_width),
        });
    }
    try makeRoom(allocator, units.items);
    for (units.items) |unit| {
        if (unit.node) |index| {
            pushes[index] = .{ unit.push_x, unit.push_y };
        } else for (nodes, 0..) |node, index| {
            if (!node.is_visible or node.container != unit.container) continue;
            pushes[index][0] += unit.push_x;
            pushes[index][1] += unit.push_y;
        }
    }
    return pushes;
}

/// A box as something pushed: at home, at its size now, and closed.
fn boxUnit(node: graph_view.Node, index: usize, code_font: *const core.Font, title_font: *const core.Font) PushUnit {
    var closed_node = node;
    closed_node.is_open = false;
    sizeNode(&closed_node, code_font, title_font, false);
    return .{
        .node = index,
        .rect = .{ .x = node.home_x, .y = node.home_y, .width = node.width, .height = node.height },
        .closed = .{ .x = node.home_x, .y = node.home_y, .width = closed_node.width, .height = closed_node.height },
    };
}

/// A tray's rect round its methods' rect: room for its name and fields across the top,
/// and padding round.
fn trayAround(methods: core.Rect, top: f32, fields_width: f32) core.Rect {
    return .{
        .x = methods.x - tray_padding,
        .y = methods.y - top,
        .width = @max(methods.width, fields_width) + 2 * tray_padding,
        .height = methods.height + top + tray_padding,
    };
}

fn boundingRect(a: core.Rect, b: core.Rect) core.Rect {
    const left = @min(a.x, b.x);
    const top = @min(a.y, b.y);
    return .{ .x = left, .y = top, .width = @max(a.x + a.width, b.x + b.width) - left, .height = @max(a.y + a.height, b.y + b.height) - top };
}

/// Pushes `units` out of each other's way, top to bottom. Each one, in turn, is moved
/// when a unit before it (grown, or pushed itself) now overlaps it: down when it's below
/// that one, right when it's beside it, just far enough to clear it and keep the gap it
/// had from it (up to the usual gap). So boxes laid out or put close together stay as
/// they were until something actually runs into them, and a box that already overlapped
/// another (closed and at home) is left as it is. Down and right only, so it can't go back
/// and forth; each push is from the unit's home, so it never piles up.
fn makeRoom(allocator: std.mem.Allocator, units: []PushUnit) !void {
    const order = try allocator.alloc(usize, units.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, units, struct {
        fn above(all: []PushUnit, a: usize, b: usize) bool {
            return if (all[a].rect.y != all[b].rect.y) all[a].rect.y < all[b].rect.y else all[a].rect.x < all[b].rect.x;
        }
    }.above);
    for (order, 0..) |unit_index, position| {
        const unit = &units[unit_index];
        // A push can bring it into another's way; there are only so many to clear.
        for (0..position + 1) |_| {
            var moved = false;
            for (order[0..position]) |earlier_index| {
                const earlier = units[earlier_index];
                if (graph_view.overlaps(unit.rect, earlier.closed)) continue;
                const in_the_way = earlier.pushedRect();
                if (!graph_view.overlaps(unit.pushedRect(), in_the_way)) continue;
                const closed_right = earlier.closed.x + earlier.closed.width;
                if (unit.rect.x >= closed_right) {
                    // Beside it: just right of it, as far from it as it was.
                    const gap = std.math.clamp(unit.rect.x - closed_right, 0, row_gap);
                    const push = in_the_way.x + in_the_way.width + gap - unit.rect.x;
                    if (push > unit.push_x + 0.5) {
                        unit.push_x = push;
                        moved = true;
                    }
                } else if (unit.rect.y >= earlier.closed.y) {
                    // Below it: just under it, as far from it as it was.
                    const closed_bottom = earlier.closed.y + earlier.closed.height;
                    const gap = std.math.clamp(unit.rect.y - closed_bottom, 0, row_gap);
                    const push = in_the_way.y + in_the_way.height + gap - unit.rect.y;
                    if (push > unit.push_y + 0.5) {
                        unit.push_y = push;
                        moved = true;
                    }
                }
            }
            if (!moved) break;
        }
    }
}

/// A tray's methods sit packed together, like the lines of a folded file: each one just
/// under the nearest one above it (overlapping it left to right), the tray's gap apart,
/// and the top ones at the top of the tray. Their homes only say the order (and how far
/// across each is, so methods side by side stay side by side). So opening one moves the
/// ones under it down, and closing or taking one out pulls them back up: there are no
/// holes.
///
///   ┌ Element ───────────┐        ┌ Element ───────────┐
///   │ > text             │        │ > text             │
///   │                    │  ──>   │ > select           │
///   │ > select           │        │ > attr             │
///   │ > attr             │        └────────────────────┘
///   └────────────────────┘
fn packTray(allocator: std.mem.Allocator, units: []PushUnit) !void {
    if (units.len == 0) return;
    const order = try allocator.alloc(usize, units.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, units, struct {
        fn above(all: []PushUnit, a: usize, b: usize) bool {
            return if (all[a].rect.y != all[b].rect.y) all[a].rect.y < all[b].rect.y else all[a].rect.x < all[b].rect.x;
        }
    }.above);
    const top = units[order[0]].rect.y;
    for (order, 0..) |unit_index, position| {
        const unit = &units[unit_index];
        var y = top;
        for (order[0..position]) |earlier_index| {
            const earlier = units[earlier_index].pushedRect();
            if (!rangesOverlap(unit.rect.x, unit.rect.width, earlier.x, earlier.width)) continue;
            y = @max(y, earlier.y + earlier.height + tray_gap);
        }
        unit.push_x = 0;
        unit.push_y = y - unit.rect.y;
    }
}

/// Whether two spans along one axis share any of it.
fn rangesOverlap(start_a: f32, length_a: f32, start_b: f32, length_b: f32) bool {
    return start_a < start_b + length_b and start_b < start_a + length_a;
}

test "making room: boxes below an open one move down, chains, close ones stay close, overlaps stay" {
    const allocator = std.testing.allocator;
    // A opens (20 tall closed, 200 open). B is below it, D below B; E opens with F just 2
    // below it; H already overlapped G before G opened.
    var units = [_]PushUnit{
        .{ .node = 0, .rect = .{ .x = 0, .y = 0, .width = 100, .height = 200 }, .closed = .{ .x = 0, .y = 0, .width = 100, .height = 20 } },
        .{ .node = 1, .rect = .{ .x = 0, .y = 40, .width = 100, .height = 20 }, .closed = .{ .x = 0, .y = 40, .width = 100, .height = 20 } },
        .{ .node = 2, .rect = .{ .x = 0, .y = 100, .width = 100, .height = 20 }, .closed = .{ .x = 0, .y = 100, .width = 100, .height = 20 } },
        .{ .node = 3, .rect = .{ .x = 300, .y = 0, .width = 100, .height = 200 }, .closed = .{ .x = 300, .y = 0, .width = 100, .height = 20 } },
        .{ .node = 4, .rect = .{ .x = 300, .y = 22, .width = 100, .height = 20 }, .closed = .{ .x = 300, .y = 22, .width = 100, .height = 20 } },
        .{ .node = 5, .rect = .{ .x = 500, .y = 0, .width = 100, .height = 200 }, .closed = .{ .x = 500, .y = 0, .width = 100, .height = 20 } },
        .{ .node = 6, .rect = .{ .x = 500, .y = 10, .width = 100, .height = 20 }, .closed = .{ .x = 500, .y = 10, .width = 100, .height = 20 } },
        // Beside A, out of its way: not pushed.
        .{ .node = 7, .rect = .{ .x = 150, .y = 30, .width = 100, .height = 20 }, .closed = .{ .x = 150, .y = 30, .width = 100, .height = 20 } },
    };
    try makeRoom(allocator, &units);
    // B: just clear of A, the usual gap below it.
    try std.testing.expectEqual(@as(f32, 200 + row_gap), units[1].pushedRect().y);
    // D: pushed on by B, keeping the gap.
    try std.testing.expectEqual(units[1].pushedRect().y + 20 + row_gap, units[2].pushedRect().y);
    // F: as close below E as it was (2), by as much as E grew.
    try std.testing.expectEqual(@as(f32, 202), units[4].pushedRect().y);
    // H: it overlapped G anyway, so it's left where it is.
    try std.testing.expectEqual(@as(f32, 0), units[6].push_y);
    try std.testing.expectEqual(@as(f32, 0), units[7].push_y);
    try std.testing.expectEqual(@as(f32, 0), units[7].push_x);
}

test "making room: a box beside one that gets wider moves right" {
    const allocator = std.testing.allocator;
    var units = [_]PushUnit{
        .{ .node = 0, .rect = .{ .x = 0, .y = 0, .width = 400, .height = 200 }, .closed = .{ .x = 0, .y = 0, .width = 100, .height = 20 } },
        .{ .node = 1, .rect = .{ .x = 150, .y = 0, .width = 100, .height = 20 }, .closed = .{ .x = 150, .y = 0, .width = 100, .height = 20 } },
    };
    try makeRoom(allocator, &units);
    try std.testing.expectEqual(@as(f32, 400 + row_gap), units[1].pushedRect().x);
    try std.testing.expectEqual(@as(f32, 0), units[1].push_y);
}

test "a tray's methods are packed: no holes, side by side kept, opening one moves the rest" {
    const allocator = std.testing.allocator;
    // `text` at the top; `select` far below it (a hole); `attr` beside `select`; `html`
    // under `select`.
    var units = [_]PushUnit{
        .{ .node = 0, .rect = .{ .x = 0, .y = 100, .width = 100, .height = 20 }, .closed = .{ .x = 0, .y = 100, .width = 100, .height = 20 } },
        .{ .node = 1, .rect = .{ .x = 0, .y = 900, .width = 100, .height = 20 }, .closed = .{ .x = 0, .y = 900, .width = 100, .height = 20 } },
        .{ .node = 2, .rect = .{ .x = 150, .y = 900, .width = 100, .height = 20 }, .closed = .{ .x = 150, .y = 900, .width = 100, .height = 20 } },
        .{ .node = 3, .rect = .{ .x = 0, .y = 950, .width = 100, .height = 20 }, .closed = .{ .x = 0, .y = 950, .width = 100, .height = 20 } },
    };
    try packTray(allocator, &units);
    try std.testing.expectEqual(@as(f32, 100), units[0].pushedRect().y);
    try std.testing.expectEqual(@as(f32, 120 + tray_gap), units[1].pushedRect().y);
    // Beside `select`, nothing above it in its own column: at the top.
    try std.testing.expectEqual(@as(f32, 100), units[2].pushedRect().y);
    try std.testing.expectEqual(units[1].pushedRect().y + 20 + tray_gap, units[3].pushedRect().y);

    // `text` opens: the ones under it move down by as much as it grew.
    units[0].rect.height = 220;
    try packTray(allocator, &units);
    try std.testing.expectEqual(@as(f32, 320 + tray_gap), units[1].pushedRect().y);
}

