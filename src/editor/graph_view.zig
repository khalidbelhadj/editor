//! A graph of things connected by arrows (M-x graph-view), on a canvas you pan around by
//! dragging or scrolling. An experiment: for now it shows a fixed sample graph (how the
//! editor's own pieces use each other), laid out in columns, left to right.
//!
//!   [Editor] --> [Pane] --> [TextView] --> [FileBuffer] --> [Buffer]
//!       \                                       \
//!        `--> [Layout]                           `--> [SyntaxTree]
//!
//! Layout: each node goes in the column after the furthest node pointing at it (so arrows
//! point right), and within a column, nodes are ordered by where the nodes pointing at
//! them are (so arrows cross less).

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

pub const Node = struct {
    title: []const u8,
    /// A faint second line, like the file it's in.
    detail: []const u8,
    /// Where it is on the canvas (set by `layOut`), and its size.
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    fn rect(self: Node) kit.Rect {
        return .{ .x = self.x, .y = self.y, .width = self.width, .height = self.height };
    }
};

/// An arrow from one node to another (indexes into `nodes`).
pub const Edge = struct {
    from: usize,
    to: usize,
    /// Where it passes through the columns it skips: `waypoints[first_waypoint..][0..waypoint_count]`
    /// (set by `layOut`).
    first_waypoint: usize = 0,
    waypoint_count: usize = 0,
};

/// An arrow crossing a column: it runs level across it, at `y`.
const Waypoint = struct { left_x: f32 = 0, right_x: f32 = 0, y: f32 = 0 };

/// Something taking a place in a column while laying out: a node, or a waypoint.
const Slot = struct { column: usize, width: f32, height: f32, x: f32 = 0, y: f32 = 0 };

const node_padding = 5;
const node_side_padding = 8;
const node_min_width = 90;
const column_gap = 48;
const row_gap = 10;
const corner_radius = 2;
/// How much room an arrow's lane takes in a column it passes through.
const waypoint_height = 2;
/// Space left around the graph when it starts out wider than the view.
const view_margin = 40;
const edge_thickness = 1.5;
/// The arrowhead's length and half its width.
const arrow_length = 7;
const arrow_half_width = 4;
/// How many straight pieces each curved arrow is drawn with.
const curve_segments = 32;

pub const GraphView = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    waypoints: std.ArrayList(Waypoint) = .empty,
    /// The directory it was opened from (where C-x C-f starts from here).
    directory_path: []const u8,
    /// Which part of the canvas is in view: the canvas point at the view's top-left.
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    /// Laid out (it needs the font to size the nodes, so it happens on the first draw).
    is_laid_out: bool = false,
    /// A drag on the canvas, panning it: where the mouse and the pan were when it started.
    drag: ?struct { mouse_x: f32, mouse_y: f32, pan_x: f32, pan_y: f32 } = null,

    pub fn initSample(allocator: std.mem.Allocator, directory_path: []const u8) !GraphView {
        var self: GraphView = .{ .allocator = allocator, .directory_path = try allocator.dupe(u8, directory_path) };
        errdefer self.deinit();
        const samples = [_]Node{
            .{ .title = "Editor", .detail = "editor.zig" },
            .{ .title = "Pane", .detail = "panes.zig" },
            .{ .title = "Layout", .detail = "panes.zig" },
            .{ .title = "TextView", .detail = "text_view.zig" },
            .{ .title = "Minibuffer", .detail = "minibuffer.zig" },
            .{ .title = "FileBuffer", .detail = "file_buffer.zig" },
            .{ .title = "Buffer", .detail = "buffer.zig" },
            .{ .title = "SyntaxTree", .detail = "syntax_tree.zig" },
            .{ .title = "GapBuffer", .detail = "gap_buffer.zig" },
            .{ .title = "Grammar", .detail = "grammars.zig" },
        };
        try self.nodes.appendSlice(allocator, &samples);
        const arrows = [_]Edge{
            .{ .from = 0, .to = 1 }, // Editor -> Pane
            .{ .from = 0, .to = 2 }, // Editor -> Layout
            .{ .from = 0, .to = 4 }, // Editor -> Minibuffer
            .{ .from = 2, .to = 1 }, // Layout -> Pane
            .{ .from = 1, .to = 3 }, // Pane -> TextView
            .{ .from = 4, .to = 3 }, // Minibuffer -> TextView
            .{ .from = 3, .to = 5 }, // TextView -> FileBuffer
            .{ .from = 5, .to = 6 }, // FileBuffer -> Buffer
            .{ .from = 5, .to = 7 }, // FileBuffer -> SyntaxTree
            .{ .from = 6, .to = 8 }, // Buffer -> GapBuffer
            .{ .from = 7, .to = 9 }, // SyntaxTree -> Grammar
        };
        try self.edges.appendSlice(allocator, &arrows);
        return self;
    }

    pub fn deinit(self: *GraphView) void {
        self.nodes.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.waypoints.deinit(self.allocator);
        self.allocator.free(self.directory_path);
    }

    /// Places every node: columns left to right, rows top to bottom, each column centred
    /// on the tallest. An arrow that skips columns gets a waypoint in each one it crosses,
    /// which takes a place there like a thin, invisible node: so the arrow gets a lane of
    /// its own, rather than running under a box.
    fn layOut(self: *GraphView, title_font: *const kit.Font) !void {
        const allocator = self.allocator;
        const columns = try self.assignColumns();
        defer allocator.free(columns);
        var column_count: usize = 0;
        for (columns) |column| column_count = @max(column_count, column + 1);

        // Sizes: wide enough for the title (and the detail), two lines tall.
        const line_height = title_font.line_height_in_points;
        var slots: std.ArrayList(Slot) = .empty;
        defer slots.deinit(allocator);
        for (self.nodes.items, columns) |*node, column| {
            const text_width = @max(title_font.measureLineWidth(node.title), title_font.measureLineWidth(node.detail));
            node.width = @max(node_min_width, @ceil(text_width) + 2 * node_side_padding);
            node.height = 2 * line_height + 2 * node_padding;
            try slots.append(allocator, .{ .column = column, .width = node.width, .height = node.height });
        }
        // Waypoints, and the links between neighbouring columns' slots (each arrow, cut
        // into one link per column it crosses), for ordering the columns.
        var links: std.ArrayList([2]usize) = .empty;
        defer links.deinit(allocator);
        var waypoint_slots: std.ArrayList(usize) = .empty;
        defer waypoint_slots.deinit(allocator);
        self.waypoints.clearRetainingCapacity();
        for (self.edges.items) |*edge| {
            edge.first_waypoint = self.waypoints.items.len;
            edge.waypoint_count = 0;
            var previous = edge.from;
            var column = columns[edge.from] + 1;
            while (column < columns[edge.to]) : (column += 1) {
                const slot = slots.items.len;
                try slots.append(allocator, .{ .column = column, .width = 0, .height = waypoint_height });
                try links.append(allocator, .{ previous, slot });
                try self.waypoints.append(allocator, .{});
                try waypoint_slots.append(allocator, slot);
                edge.waypoint_count += 1;
                previous = slot;
            }
            try links.append(allocator, .{ previous, edge.to });
        }

        // Each column's slots, in order: the first column as given; later ones by the
        // average row of what links to them from the column before.
        const rows = try allocator.alloc(f32, slots.items.len);
        defer allocator.free(rows);
        const column_xs = try allocator.alloc(f32, column_count);
        defer allocator.free(column_xs);
        const column_widths = try allocator.alloc(f32, column_count);
        defer allocator.free(column_widths);
        const column_heights = try allocator.alloc(f32, column_count);
        defer allocator.free(column_heights);
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(allocator);
        var column_x: f32 = 0;
        var tallest: f32 = 0;
        for (0..column_count) |column| {
            order.clearRetainingCapacity();
            for (slots.items, 0..) |slot, index| {
                if (slot.column == column) try order.append(allocator, index);
            }
            for (order.items) |index| rows[index] = averageLinkedRow(links.items, slots.items, rows, index) orelse @floatFromInt(index);
            std.mem.sort(usize, order.items, rows, struct {
                fn lessThan(row_of: []f32, a: usize, b: usize) bool {
                    return row_of[a] < row_of[b];
                }
            }.lessThan);
            var y: f32 = 0;
            var width: f32 = 0;
            for (order.items, 0..) |index, row| {
                const slot = &slots.items[index];
                slot.x = column_x;
                slot.y = y;
                rows[index] = @floatFromInt(row);
                y += slot.height + row_gap;
                width = @max(width, slot.width);
            }
            column_xs[column] = column_x;
            column_widths[column] = width;
            column_heights[column] = @max(0, y - row_gap);
            tallest = @max(tallest, column_heights[column]);
            column_x += width + column_gap;
        }
        // Centre each column vertically, then put everything where its slot went.
        for (slots.items) |*slot| slot.y += @round((tallest - column_heights[slot.column]) / 2);
        for (self.nodes.items, slots.items[0..self.nodes.items.len]) |*node, slot| {
            node.x = slot.x;
            node.y = slot.y;
        }
        for (self.waypoints.items, waypoint_slots.items) |*waypoint, slot_index| {
            const slot = slots.items[slot_index];
            waypoint.* = .{ .left_x = column_xs[slot.column], .right_x = column_xs[slot.column] + column_widths[slot.column], .y = slot.y + waypoint_height / 2 };
        }
    }

    /// Each node's column: one past the furthest column pointing at it (so arrows point
    /// right); then nodes that point at others move right, to just before the nearest of
    /// them, so arrows skip as few columns as they can. The caller frees the result.
    fn assignColumns(self: *const GraphView) ![]usize {
        const node_count = self.nodes.items.len;
        const columns = try self.allocator.alloc(usize, node_count);
        @memset(columns, 0);
        // Each pass is repeated until nothing moves (at most once per node, so a cycle
        // can't loop forever).
        for (0..node_count) |_| {
            var moved = false;
            for (self.edges.items) |edge| {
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
                for (self.edges.items) |edge| {
                    if (edge.from != index or columns[edge.to] <= column.*) continue;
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

    /// The canvas's size: from its origin to the furthest node edge.
    fn canvasSize(self: *const GraphView) struct { f32, f32 } {
        var width: f32 = 0;
        var height: f32 = 0;
        for (self.nodes.items) |node| {
            width = @max(width, node.x + node.width);
            height = @max(height, node.y + node.height);
        }
        return .{ width, height };
    }

    pub fn draw(self: *GraphView, renderer: *kit.Renderer, title_font: *const kit.Font, area: kit.Rect, scroll_delta_x: f32, scroll_delta_y: f32, mouse: kit.Mouse) void {
        if (!self.is_laid_out) {
            self.layOut(title_font) catch return;
            self.is_laid_out = true;
            // Start with the graph in the middle of the view, or, when it's wider than the
            // view, with its left end in view.
            const width, const height = self.canvasSize();
            self.pan_x = if (width + 2 * view_margin > area.width) -view_margin else @round((width - area.width) / 2);
            self.pan_y = @round((height - area.height) / 2);
        }
        self.handleMouse(area, scroll_delta_x, scroll_delta_y, mouse);

        renderer.setClip(area);
        defer renderer.setClip(null);
        // Canvas to screen: shift by the area's corner and the pan (on whole points, so
        // the boxes' edges are crisp).
        const origin_x = @round(area.x - self.pan_x);
        const origin_y = @round(area.y - self.pan_y);

        // The node under the mouse, and so the arrows to light up.
        var hovered: ?usize = null;
        if (self.drag == null) {
            for (self.nodes.items, 0..) |node, index| {
                var on_screen = node.rect();
                on_screen.x += origin_x;
                on_screen.y += origin_y;
                if (mouse.isOver(on_screen) and mouse.isOver(area)) hovered = index;
            }
        }

        // Arrows first, under the boxes; the hovered node's last, on top of the others.
        for (0..2) |pass| {
            for (self.edges.items) |edge| {
                const is_lit = hovered != null and (edge.from == hovered.? or edge.to == hovered.?);
                if (is_lit != (pass == 1)) continue;
                const waypoints = self.waypoints.items[edge.first_waypoint..][0..edge.waypoint_count];
                drawArrow(renderer, self.nodes.items[edge.from], self.nodes.items[edge.to], waypoints, origin_x, origin_y, if (is_lit) theme.graph_edge_lit else theme.graph_edge);
            }
        }
        for (self.nodes.items, 0..) |node, index| {
            const box: kit.Rect = .{ .x = origin_x + node.x, .y = origin_y + node.y, .width = node.width, .height = node.height };
            renderer.drawRect(box, .{
                .fill_color = theme.graph_node_background,
                .corner_radii = @splat(corner_radius),
                .border_width = 1,
                .border_color = if (hovered == index) theme.graph_edge_lit else theme.graph_node_border,
            });
            const text_x = box.x + node_side_padding;
            renderer.drawText(title_font, node.title, text_x, box.y + node_padding, theme.text);
            renderer.drawText(title_font, node.detail, text_x, box.y + node_padding + title_font.line_height_in_points, theme.title_text);
        }
    }

    /// Dragging the canvas pans it; so does scrolling (both ways, on a trackpad).
    fn handleMouse(self: *GraphView, area: kit.Rect, scroll_delta_x: f32, scroll_delta_y: f32, mouse: kit.Mouse) void {
        if (mouse.left_button_was_pressed and mouse.isOver(area)) {
            self.drag = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .pan_x = self.pan_x, .pan_y = self.pan_y };
        }
        if (!mouse.left_button_is_down) self.drag = null;
        if (self.drag) |drag| {
            self.pan_x = drag.pan_x - (mouse.x_in_points - drag.mouse_x);
            self.pan_y = drag.pan_y - (mouse.y_in_points - drag.mouse_y);
        }
        self.pan_x -= scroll_delta_x;
        self.pan_y -= scroll_delta_y;
    }
};

/// An arrow from the right side of one box to the left side of another, through its
/// waypoints: smooth S-curves between columns (each leaving and arriving level), level
/// lines across the columns it skips, and an arrowhead at the end.
fn drawArrow(renderer: *kit.Renderer, from: Node, to: Node, waypoints: []const Waypoint, origin_x: f32, origin_y: f32, color: kit.Color) void {
    var x = origin_x + from.x + from.width;
    var y = origin_y + from.y + from.height / 2;
    for (waypoints) |waypoint| {
        const lane_y = origin_y + waypoint.y;
        drawCurve(renderer, x, y, origin_x + waypoint.left_x, lane_y, color);
        renderer.drawLine(origin_x + waypoint.left_x, lane_y, origin_x + waypoint.right_x, lane_y, edge_thickness, color);
        x = origin_x + waypoint.right_x;
        y = lane_y;
    }
    const tip_x = origin_x + to.x - 1; // the arrowhead's tip just touches the box
    const tip_y = origin_y + to.y + to.height / 2;
    drawCurve(renderer, x, y, tip_x - arrow_length, tip_y, color);
    // The arrowhead: two strokes meeting at the tip, and the shaft between them.
    renderer.drawLine(tip_x - arrow_length, tip_y - arrow_half_width, tip_x, tip_y, edge_thickness, color);
    renderer.drawLine(tip_x - arrow_length, tip_y + arrow_half_width, tip_x, tip_y, edge_thickness, color);
    renderer.drawLine(tip_x - arrow_length, tip_y, tip_x, tip_y, edge_thickness, color);
}

/// An S-curve from one point to another, leaving and arriving level: a cubic Bézier,
/// drawn as short straight pieces. Going backwards (right to left), it loops out
/// further, so it still leaves and arrives the right way.
fn drawCurve(renderer: *kit.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, color: kit.Color) void {
    if (start_y == end_y and end_x >= start_x) return renderer.drawLine(start_x, start_y, end_x, end_y, edge_thickness, color);
    const pull = @max(@abs(end_x - start_x) / 2, 20);
    const start = [2]f32{ start_x, start_y };
    const end = [2]f32{ end_x, end_y };
    var previous = start;
    for (1..curve_segments + 1) |segment| {
        const t = @as(f32, @floatFromInt(segment)) / curve_segments;
        const point = cubicBezier(start, .{ start_x + pull, start_y }, .{ end_x - pull, end_y }, end, t);
        renderer.drawLine(previous[0], previous[1], point[0], point[1], edge_thickness, color);
        previous = point;
    }
}

/// The average row of the slots linking to `index` from earlier columns.
fn averageLinkedRow(links: []const [2]usize, slots: []const Slot, rows: []const f32, index: usize) ?f32 {
    var total: f32 = 0;
    var count: f32 = 0;
    for (links) |link| {
        if (link[1] != index or slots[link[0]].column >= slots[index].column) continue;
        total += rows[link[0]];
        count += 1;
    }
    return if (count > 0) total / count else null;
}

fn cubicBezier(p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, t: f32) [2]f32 {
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

pub const commands = struct {
    pub const back = Command{ .name = "graph-back", .description = "Go back to the buffer you came from", .run = goBack };

    fn goBack(context: *Context) !void {
        context.editor.goBack();
    }
};

pub const keymap = [_]command.Binding{
    bind("q", &commands.back),
};
