//! A graph of functions and the calls between them (M-x graph-view), on a canvas you pan
//! around by dragging or scrolling. An experiment: for now it shows made-up sample data
//! (a key press making its way down to the gap buffer), not a parsed project.
//!
//! Each box is a function: its type (for a method), its name, and its file. Opened (click
//! its header, or TAB for all), it shows the function's code, with the code around it
//! greyed out; it scrolls, but only a few lines past the function. An arrow leaves from the
//! line making the call and goes to the function called.
//!
//!   ┌ > TextView.insertAtCursor   text_view.zig ┐
//!   │ 136  pub fn insertAtCursor(self, text) {  │
//!   │ 137      try self.file.buffer.replace(... ├──> Buffer.replace
//!   │ 138      self.setCursor(self.cursor() ... ├──> TextView.setCursor
//!
//! Layout: each box goes in the column after the furthest box pointing at it (so arrows
//! point right), and within a column, boxes are ordered by where the boxes pointing at them
//! are (so arrows cross less).

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const code_line = @import("code_line.zig");
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// A function in the graph, with some of the code around it (sample data, for now).
pub const Function = struct {
    /// The type it's a method of, if it's a method.
    type_name: ?[]const u8,
    name: []const u8,
    file: []const u8,
    /// The code: the function, with a few lines either side of it.
    source: []const u8,
    /// The file's line number of the source's first line.
    first_line_number: usize,
    /// Which of the source's lines (from 0) the function itself is.
    first_line: usize,
    last_line: usize,
};

pub const Node = struct {
    function: Function,
    /// The source's lines, and each byte's colour (null without the Zig grammar).
    lines: std.ArrayList([]const u8) = .empty,
    kinds: ?[]syntax.TokenKind = null,
    /// Showing the code (or just the header).
    is_open: bool = true,
    /// How far the code is scrolled, in points from the source's first line.
    code_scroll: f32 = 0,
    /// Where it is on the canvas (set by `layOut`), and its size.
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    fn lineCount(self: *const Node) usize {
        return self.lines.items.len;
    }

    /// How many lines of code an open box shows: the function and a line either side,
    /// up to a limit.
    fn visibleLineCount(self: *const Node) usize {
        const wanted = self.function.last_line - self.function.first_line + 1 + 2 * resting_context_lines;
        return @min(wanted, max_visible_lines, self.lineCount());
    }

    /// How far the code can scroll: a few lines past either end of the function, no more.
    fn scrollLimits(self: *const Node, line_height: f32) struct { f32, f32 } {
        const first_allowed = self.function.first_line -| scroll_margin_lines;
        const end_allowed = @min(self.function.last_line + 1 + scroll_margin_lines, self.lineCount());
        const lowest = @as(f32, @floatFromInt(first_allowed)) * line_height;
        const highest = @as(f32, @floatFromInt(end_allowed -| self.visibleLineCount())) * line_height;
        return .{ lowest, @max(lowest, highest) };
    }
};

/// A call: `from` calls `to`, on the first line of `from`'s function containing `call`.
pub const Edge = struct {
    from: usize,
    to: usize,
    call: []const u8,
    /// Which of `from`'s source lines makes the call (found from `call`).
    call_line: ?usize = null,
    /// Where it passes through the columns it skips: `waypoints[first_waypoint..][0..waypoint_count]`
    /// (set by `layOut`).
    first_waypoint: usize = 0,
    waypoint_count: usize = 0,
};

/// An arrow crossing a column: it runs level across it, at `y`.
const Waypoint = struct { left_x: f32 = 0, right_x: f32 = 0, y: f32 = 0 };

/// Something taking a place in a column while laying out: a box, or a waypoint.
const Slot = struct { column: usize, width: f32, height: f32, x: f32 = 0, y: f32 = 0 };

const header_padding = 4;
const side_padding = 8;
const node_min_width = 120;
/// The widest an open box gets (longer lines are cut off).
const node_max_width = 460;
const column_gap = 56;
const row_gap = 12;
const corner_radius = 2;
/// How much room an arrow's lane takes in a column it passes through.
const waypoint_height = 2;
const edge_thickness = 1.5;
/// The arrowhead's length and half its width.
const arrow_length = 7;
const arrow_half_width = 4;
/// How many straight pieces each curved arrow is drawn with.
const curve_segments = 32;
/// Space left around the graph when it starts out wider than the view.
const view_margin = 40;
/// An open box shows this many lines around its function when it's not scrolled...
const resting_context_lines = 1;
/// ...can scroll this many past either end of it...
const scroll_margin_lines = 4;
/// ...and shows at most this many lines at once.
const max_visible_lines = 14;
/// The gap between the line numbers and the code, in digits.
const line_number_gap_columns = 2;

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
    /// Laid out for the boxes' current sizes (opening or closing one lays it out again).
    is_laid_out: bool = false,
    /// The first layout centres the view; later ones leave it where it is.
    has_placed_view: bool = false,
    /// A drag on the canvas, panning it: where the mouse and the pan were when it started.
    drag: ?struct { mouse_x: f32, mouse_y: f32, pan_x: f32, pan_y: f32 } = null,

    pub fn initSample(allocator: std.mem.Allocator, directory_path: []const u8) !GraphView {
        var self: GraphView = .{ .allocator = allocator, .directory_path = try allocator.dupe(u8, directory_path) };
        errdefer self.deinit();
        for (sample_functions) |function| {
            var node: Node = .{ .function = function };
            var lines = std.mem.splitScalar(u8, function.source, '\n');
            while (lines.next()) |line| try node.lines.append(allocator, line);
            // A method's body is indented inside its type: take off the function's own
            // indentation (from every line that has that much), so the code sits at the
            // left. The lines stay slices of the source, so their colours still line up.
            const indent = indentationOf(node.lines.items[function.first_line]);
            for (node.lines.items) |*line| line.* = line.*[@min(indent, indentationOf(line.*))..];
            node.kinds = highlightText(allocator, .zig, function.source);
            try self.nodes.append(allocator, node);
        }
        for (sample_calls) |call| {
            var edge = call;
            edge.call_line = self.lineCalling(edge);
            try self.edges.append(allocator, edge);
        }
        return self;
    }

    pub fn deinit(self: *GraphView) void {
        for (self.nodes.items) |*node| {
            node.lines.deinit(self.allocator);
            if (node.kinds) |kinds| self.allocator.free(kinds);
        }
        self.nodes.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.waypoints.deinit(self.allocator);
        self.allocator.free(self.directory_path);
    }

    /// The first line of the caller's function that contains the call.
    fn lineCalling(self: *const GraphView, edge: Edge) ?usize {
        const node = &self.nodes.items[edge.from];
        for (node.function.first_line..node.function.last_line + 1) |line| {
            if (line < node.lineCount() and std.mem.indexOf(u8, node.lines.items[line], edge.call) != null) return line;
        }
        return null;
    }

    /// TAB: opens every box, or closes them all if they're all open.
    pub fn toggleAll(self: *GraphView) void {
        var all_open = true;
        for (self.nodes.items) |node| all_open = all_open and node.is_open;
        for (self.nodes.items) |*node| node.is_open = !all_open;
        self.is_laid_out = false;
    }

    // ---- Layout ----

    fn headerHeight(code_font: *const kit.Font) f32 {
        return code_font.line_height_in_points + 2 * header_padding;
    }

    /// How wide the line numbers are in a box's code.
    fn gutterWidth(node: *const Node, code_font: *const kit.Font) f32 {
        const last_number = node.function.first_line_number + node.lineCount();
        const digits = std.math.log10_int(last_number) + 1;
        return @as(f32, @floatFromInt(digits + line_number_gap_columns)) * code_font.measureLineWidth("0");
    }

    /// A box's size: the header (and the code, when it's open).
    fn sizeNode(node: *Node, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const chevron = kit.IconSize.small.points() + 4;
        var header_width = chevron + code_font.measureLineWidth(node.function.name) + 2 * side_padding;
        if (node.function.type_name) |type_name| header_width += code_font.measureLineWidth(type_name) + code_font.measureLineWidth(".");
        header_width += 3 * code_font.measureLineWidth(" ") + title_font.measureLineWidth(node.function.file);
        node.width = @max(node_min_width, @ceil(header_width));
        node.height = headerHeight(code_font);
        if (!node.is_open) return;
        var code_width: f32 = 0;
        for (node.lines.items) |line| code_width = @max(code_width, code_font.measureLineWidth(line));
        node.width = @min(node_max_width, @max(node.width, @ceil(gutterWidth(node, code_font) + code_width + 2 * side_padding)));
        node.height += @as(f32, @floatFromInt(node.visibleLineCount())) * code_font.line_height_in_points + 2 * header_padding;
    }

    /// Places every box: columns left to right, rows top to bottom, each column centred
    /// on the tallest. An arrow that skips columns gets a waypoint in each one it crosses,
    /// which takes a place there like a thin, invisible box: so the arrow gets a lane of
    /// its own, rather than running under a box.
    fn layOut(self: *GraphView, code_font: *const kit.Font, title_font: *const kit.Font) !void {
        const allocator = self.allocator;
        const columns = try self.assignColumns();
        defer allocator.free(columns);
        var column_count: usize = 0;
        for (columns) |column| column_count = @max(column_count, column + 1);

        var slots: std.ArrayList(Slot) = .empty;
        defer slots.deinit(allocator);
        for (self.nodes.items, columns) |*node, column| {
            sizeNode(node, code_font, title_font);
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

    /// Each box's column: one past the furthest column pointing at it (so arrows point
    /// right); then boxes that point at others move right, to just before the nearest of
    /// them, so arrows skip as few columns as they can. The caller frees the result.
    fn assignColumns(self: *const GraphView) ![]usize {
        const node_count = self.nodes.items.len;
        const columns = try self.allocator.alloc(usize, node_count);
        @memset(columns, 0);
        // Each pass is repeated until nothing moves (at most once per box, so a cycle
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

    /// The canvas's size: from its origin to the furthest box edge.
    fn canvasSize(self: *const GraphView) struct { f32, f32 } {
        var width: f32 = 0;
        var height: f32 = 0;
        for (self.nodes.items) |node| {
            width = @max(width, node.x + node.width);
            height = @max(height, node.y + node.height);
        }
        return .{ width, height };
    }

    // ---- Drawing ----

    pub fn draw(self: *GraphView, renderer: *kit.Renderer, code_font: *const kit.Font, title_font: *const kit.Font, area: kit.Rect, scroll_delta_x: f32, scroll_delta_y: f32, mouse: kit.Mouse) void {
        const line_height = code_font.line_height_in_points;
        if (!self.is_laid_out) {
            self.layOut(code_font, title_font) catch return;
            self.is_laid_out = true;
            for (self.nodes.items) |*node| node.code_scroll = clampScroll(node, node.code_scroll, line_height);
        }
        if (!self.has_placed_view) {
            self.has_placed_view = true;
            // Start with the graph in the middle of the view, or, when it's wider than the
            // view, with its left end in view.
            const width, const height = self.canvasSize();
            self.pan_x = if (width + 2 * view_margin > area.width) -view_margin else @round((width - area.width) / 2);
            self.pan_y = @round((height - area.height) / 2);
            for (self.nodes.items) |*node| {
                const resting_first = node.function.first_line -| resting_context_lines;
                node.code_scroll = clampScroll(node, @as(f32, @floatFromInt(resting_first)) * line_height, line_height);
            }
        }
        // Canvas to screen: shift by the area's corner and the pan (on whole points, so
        // the boxes' edges are crisp).
        var origin_x = @round(area.x - self.pan_x);
        var origin_y = @round(area.y - self.pan_y);
        const hovered = if (self.drag == null) self.nodeAt(mouse, area, origin_x, origin_y) else null;
        if (self.handleMouse(area, code_font, hovered, origin_x, origin_y, scroll_delta_x, scroll_delta_y, mouse)) return; // laid out again next frame
        origin_x = @round(area.x - self.pan_x);
        origin_y = @round(area.y - self.pan_y);

        renderer.setClip(area);
        defer renderer.setClip(null);
        // Arrows first, under the boxes; the hovered box's last, on top of the others.
        for (0..2) |pass| {
            for (self.edges.items) |edge| {
                const is_lit = hovered != null and (edge.from == hovered.? or edge.to == hovered.?);
                if (is_lit != (pass == 1)) continue;
                const waypoints = self.waypoints.items[edge.first_waypoint..][0..edge.waypoint_count];
                const start_x, const start_y = self.arrowStart(edge, code_font, origin_x, origin_y);
                drawArrow(renderer, start_x, start_y, self.nodes.items[edge.to], waypoints, code_font, origin_x, origin_y, if (is_lit) theme.graph_edge_lit else theme.graph_edge);
            }
        }
        for (self.nodes.items, 0..) |*node, index| {
            self.drawNode(renderer, code_font, title_font, area, node, index, hovered, origin_x, origin_y);
        }
    }

    /// The box under the mouse, if any.
    fn nodeAt(self: *const GraphView, mouse: kit.Mouse, area: kit.Rect, origin_x: f32, origin_y: f32) ?usize {
        if (!mouse.isOver(area)) return null;
        var found: ?usize = null;
        for (self.nodes.items, 0..) |node, index| {
            if (mouse.isOver(kit.Rect{ .x = origin_x + node.x, .y = origin_y + node.y, .width = node.width, .height = node.height })) found = index;
        }
        return found;
    }

    /// A click on a box's header opens or closes it; dragging anywhere else pans. Scrolling
    /// over an open box's code scrolls the code; anywhere else, it pans. Returns whether
    /// the graph needs laying out again (before it's drawn).
    fn handleMouse(self: *GraphView, area: kit.Rect, code_font: *const kit.Font, hovered: ?usize, origin_x: f32, origin_y: f32, scroll_delta_x: f32, scroll_delta_y: f32, mouse: kit.Mouse) bool {
        _ = origin_x;
        const line_height = code_font.line_height_in_points;
        if (hovered) |index| {
            const node = &self.nodes.items[index];
            const header_bottom = origin_y + node.y + headerHeight(code_font);
            if (mouse.left_button_was_pressed and mouse.y_in_points < header_bottom) {
                node.is_open = !node.is_open;
                self.is_laid_out = false;
                return true;
            }
            if (node.is_open and mouse.y_in_points >= header_bottom and scroll_delta_y != 0) {
                node.code_scroll = clampScroll(node, node.code_scroll - scroll_delta_y, line_height);
                self.pan_x -= scroll_delta_x;
                return false;
            }
        }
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
        return false;
    }

    fn clampScroll(node: *const Node, scroll: f32, line_height: f32) f32 {
        const lowest, const highest = node.scrollLimits(line_height);
        return std.math.clamp(scroll, lowest, highest);
    }

    /// Where an arrow leaves its box: the calling line's right end, when the box is open
    /// (kept within the code that's in view), or the header's.
    fn arrowStart(self: *const GraphView, edge: Edge, code_font: *const kit.Font, origin_x: f32, origin_y: f32) struct { f32, f32 } {
        const node = &self.nodes.items[edge.from];
        const line_height = code_font.line_height_in_points;
        const x = origin_x + node.x + node.width;
        const header_height = headerHeight(code_font);
        const call_line = edge.call_line orelse return .{ x, origin_y + node.y + header_height / 2 };
        if (!node.is_open) return .{ x, origin_y + node.y + header_height / 2 };
        const code_top = origin_y + node.y + header_height + header_padding;
        const code_bottom = code_top + @as(f32, @floatFromInt(node.visibleLineCount())) * line_height;
        const line_middle = code_top + @as(f32, @floatFromInt(call_line)) * line_height - node.code_scroll + line_height / 2;
        return .{ x, std.math.clamp(line_middle, code_top + line_height / 2, code_bottom - line_height / 2) };
    }

    fn drawNode(self: *const GraphView, renderer: *kit.Renderer, code_font: *const kit.Font, title_font: *const kit.Font, area: kit.Rect, node: *const Node, index: usize, hovered: ?usize, origin_x: f32, origin_y: f32) void {
        const box: kit.Rect = .{ .x = origin_x + node.x, .y = origin_y + node.y, .width = node.width, .height = node.height };
        if (box.x > area.x + area.width or box.y > area.y + area.height or box.x + box.width < area.x or box.y + box.height < area.y) return;
        renderer.drawRect(box, .{
            .fill_color = theme.graph_node_background,
            .corner_radii = @splat(corner_radius),
            .border_width = 1,
            .border_color = if (hovered == index) theme.graph_edge_lit else theme.graph_node_border,
        });

        // The header: a chevron, "Type.name", and the file on the right.
        const header_height = headerHeight(code_font);
        const icon_size = kit.IconSize.small;
        kit.drawIcon(renderer, if (node.is_open) .chevron_down else .chevron_right, box.x + side_padding - 2, box.y + @round((header_height - icon_size.points()) / 2), icon_size, theme.title_text);
        var x = box.x + side_padding + icon_size.points() + 2;
        const text_y = box.y + header_padding;
        if (node.function.type_name) |type_name| {
            renderer.drawText(code_font, type_name, x, text_y, theme.syntax_type);
            x += code_font.measureLineWidth(type_name);
            renderer.drawText(code_font, ".", x, text_y, theme.text);
            x += code_font.measureLineWidth(".");
        }
        renderer.drawText(code_font, node.function.name, x, text_y, theme.syntax_function_name);
        const file_width = title_font.measureLineWidth(node.function.file);
        const file_y = text_y + @round((code_font.line_height_in_points - title_font.line_height_in_points) / 2);
        renderer.drawText(title_font, node.function.file, box.x + box.width - side_padding - file_width, file_y, theme.title_text);
        if (!node.is_open) return;

        // The code: the function in colour, the lines around it greyed out, and the lines
        // making calls marked.
        renderer.drawRect(.{ .x = box.x, .y = box.y + header_height, .width = box.width, .height = 1 }, .{ .fill_color = theme.graph_node_border });
        const line_height = code_font.line_height_in_points;
        const code_area: kit.Rect = .{
            .x = box.x + 1,
            .y = box.y + header_height + header_padding,
            .width = box.width - 2,
            .height = @as(f32, @floatFromInt(node.visibleLineCount())) * line_height,
        };
        renderer.setClip(intersect(code_area, area));
        defer renderer.setClip(area);
        const gutter = gutterWidth(node, code_font);
        const digit_width = code_font.measureLineWidth("0");
        const first_line: usize = @intFromFloat(@max(0, node.code_scroll / line_height));
        const last_line = @min(node.lineCount(), first_line + node.visibleLineCount() + 1);
        for (first_line..last_line) |line| {
            const y = code_area.y + @as(f32, @floatFromInt(line)) * line_height - node.code_scroll;
            const is_in_function = line >= node.function.first_line and line <= node.function.last_line;
            if (self.callFrom(index, line)) |call| {
                const is_lit = hovered != null and (hovered.? == index or hovered.? == call.to);
                renderer.drawRect(.{ .x = code_area.x, .y = y, .width = code_area.width, .height = line_height }, .{ .fill_color = if (is_lit) theme.graph_call_line_lit else theme.graph_call_line });
            }
            var number_buffer: [24]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buffer, "{d}", .{node.function.first_line_number + line}) catch "";
            const number_right = box.x + side_padding + gutter - line_number_gap_columns * digit_width;
            renderer.drawText(code_font, number, number_right - code_font.measureLineWidth(number), y, theme.line_number);
            const text = node.lines.items[line];
            const text_x = box.x + side_padding + gutter;
            if (is_in_function) {
                code_line.draw(renderer, code_font, code_line.kindsForLine(node.kinds, node.function.source, text), text, text_x, y, &.{}, theme.graph_call_line);
            } else {
                renderer.drawText(code_font, text, text_x, y, theme.graph_context_text);
            }
        }
    }

    /// The call made on one of a box's lines, if there is one.
    fn callFrom(self: *const GraphView, node_index: usize, line: usize) ?Edge {
        for (self.edges.items) |edge| {
            if (edge.from == node_index and edge.call_line == line) return edge;
        }
        return null;
    }
};

/// How many spaces a line starts with.
fn indentationOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " ").len;
}

fn intersect(a: kit.Rect, b: kit.Rect) kit.Rect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @min(a.x + a.width, b.x + b.width);
    const bottom = @min(a.y + a.height, b.y + b.height);
    return .{ .x = left, .y = top, .width = @max(0, right - left), .height = @max(0, bottom - top) };
}

/// An arrow from (start_x, start_y) to the left end of a box's header, through its
/// waypoints: smooth S-curves between columns (each leaving and arriving level), level
/// lines across the columns it skips, and an arrowhead at the end.
fn drawArrow(renderer: *kit.Renderer, start_x: f32, start_y: f32, to: Node, waypoints: []const Waypoint, code_font: *const kit.Font, origin_x: f32, origin_y: f32, color: kit.Color) void {
    var x = start_x;
    var y = start_y;
    for (waypoints) |waypoint| {
        const lane_y = origin_y + waypoint.y;
        drawCurve(renderer, x, y, origin_x + waypoint.left_x, lane_y, color);
        renderer.drawLine(origin_x + waypoint.left_x, lane_y, origin_x + waypoint.right_x, lane_y, edge_thickness, color);
        x = origin_x + waypoint.right_x;
        y = lane_y;
    }
    const tip_x = origin_x + to.x - 1; // the arrowhead's tip just touches the box
    const tip_y = origin_y + to.y + GraphView.headerHeight(code_font) / 2;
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
    pub const toggle_all = Command{ .name = "graph-toggle-all", .description = "Show or hide the code in every box", .run = toggleAll };
    pub const back = Command{ .name = "graph-back", .description = "Go back to the buffer you came from", .run = goBack };

    fn toggleAll(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        graph.toggleAll();
    }

    fn goBack(context: *Context) !void {
        context.editor.goBack();
    }
};

pub const keymap = [_]command.Binding{
    bind("TAB", &commands.toggle_all),
    bind("q", &commands.back),
};

// ---- Sample data ----
// Made up, but shaped like the editor's own code: a typed character on its way from the
// key press down to the gap buffer.

const sample_functions = [_]Function{
    .{ .type_name = "Editor", .name = "handleInput", .file = "editor.zig", .first_line_number = 598, .first_line = 2, .last_line = 12, .source =
    \\    }
    \\
    \\    pub fn handleInput(self: *Editor, events: []const kit.InputEvent) void {
    \\        for (events) |event| switch (event) {
    \\            .typed_character => |character| {
    \\                self.runCommand(&text_view.commands.self_insert, character);
    \\            },
    \\            .key_press => |key| {
    \\                const binding = self.lookUpKey(key) orelse continue;
    \\                self.runCommand(binding.command, null);
    \\            },
    \\        };
    \\    }
    \\
    \\    /// Runs one command, then tidies up after it.
    },
    .{ .type_name = "Editor", .name = "lookUpKey", .file = "editor.zig", .first_line_number = 640, .first_line = 1, .last_line = 7, .source =
    \\
    \\    fn lookUpKey(self: *Editor, key: kit.Key) ?command.Binding {
    \\        const focus = self.focus();
    \\        for (focus.keymap) |binding| {
    \\            if (binding.matches(key)) return binding;
    \\        }
    \\        return null;
    \\    }
    \\
    },
    .{ .type_name = "Editor", .name = "runCommand", .file = "editor.zig", .first_line_number = 613, .first_line = 2, .last_line = 10, .source =
    \\    /// Runs one command, then tidies up after it.
    \\    /// Every key press and click that does something ends up here.
    \\    pub fn runCommand(self: *Editor, to_run: *const Command, character: ?u8) void {
    \\        var context: Context = .{ .editor = self, .character = character };
    \\        to_run.run(&context) catch |err| self.showError(err);
    \\        if (self.focusedTextView()) |view| {
    \\            const kind = undoKindOf(to_run);
    \\            view.file.buffer.undo_log.finishCommand(kind);
    \\        }
    \\        self.last_command = to_run;
    \\    }
    \\
    \\    fn undoKindOf(to_run: *const Command) UndoKind {
    \\        return if (to_run == &self_insert) .typing else .other;
    },
    .{ .type_name = "TextView", .name = "insertAtCursor", .file = "text_view.zig", .first_line_number = 134, .first_line = 3, .last_line = 6, .source =
    \\    }
    \\
    \\    /// Types `text` at the cursor, leaving the cursor after it.
    \\    pub fn insertAtCursor(self: *TextView, text: []const u8) !void {
    \\        try self.file.buffer.replace(self.cursor(), self.cursor(), text);
    \\        self.setCursor(self.cursor() + text.len);
    \\    }
    \\
    \\    /// Replaces all the text, leaving the cursor at the end.
    },
    .{ .type_name = "UndoLog", .name = "finishCommand", .file = "undo.zig", .first_line_number = 88, .first_line = 2, .last_line = 8, .source =
    \\
    \\    /// Groups a command's edits, so one undo takes them all back.
    \\    pub fn finishCommand(self: *UndoLog, kind: UndoKind) void {
    \\        if (kind == .typing and self.last_kind == .typing and self.run_length < 20) {
    \\            self.mergeWithPrevious();
    \\            self.run_length += 1;
    \\        } else self.run_length = 0;
    \\        self.last_kind = kind;
    \\    }
    \\
    },
    .{ .type_name = "TextView", .name = "setCursor", .file = "text_view.zig", .first_line_number = 128, .first_line = 1, .last_line = 4, .source =
    \\
    \\    pub fn setCursor(self: *TextView, position: usize) void {
    \\        self.file.buffer.setMarker(self.cursor_marker, position);
    \\        self.cursor_moved = true;
    \\    }
    \\
    },
    .{ .type_name = "Buffer", .name = "replace", .file = "buffer.zig", .first_line_number = 160, .first_line = 2, .last_line = 12, .source =
    \\    // ---- Editing ----
    \\
    \\    pub fn replace(self: *Buffer, start: usize, end: usize, new_text: []const u8) !void {
    \\        const old_text = try self.read(start, end);
    \\        try self.undo_log.record(start, old_text, new_text);
    \\        try self.text.replace(self.allocator, start, end, new_text);
    \\        for (self.marker_positions.items) |*position| {
    \\            position.* = adjustForEdit(position.*, start, end, new_text.len);
    \\        }
    \\        try self.updateLineStarts(start, end, new_text);
    \\        self.is_modified = true;
    \\        self.edit_count += 1;
    \\    }
    \\
    \\    pub fn setMarker(self: *Buffer, marker: Marker, position: usize) void {
    },
    .{ .type_name = "Buffer", .name = "setMarker", .file = "buffer.zig", .first_line_number = 174, .first_line = 0, .last_line = 2, .source =
    \\    pub fn setMarker(self: *Buffer, marker: Marker, position: usize) void {
    \\        self.marker_positions.items[@intFromEnum(marker)] = @min(position, self.length());
    \\    }
    \\
    },
    .{ .type_name = null, .name = "adjustForEdit", .file = "buffer.zig", .first_line_number = 301, .first_line = 1, .last_line = 7, .source =
    \\/// Where a position ends up after [start, end) is replaced by `new_length` bytes.
    \\fn adjustForEdit(position: usize, start: usize, end: usize, new_length: usize) usize {
    \\    if (position <= start) return position;
    \\    // Inside the replaced text: to the end of the new text.
    \\    if (position < end) return start + new_length;
    \\    // After it: moved by the change in length.
    \\    return position - (end - start) + new_length;
    \\}
    \\
    },
    .{ .type_name = "GapBuffer", .name = "replace", .file = "gap_buffer.zig", .first_line_number = 52, .first_line = 1, .last_line = 7, .source =
    \\
    \\    pub fn replace(self: *GapBuffer, allocator: Allocator, start: usize, end: usize, text: []const u8) !void {
    \\        self.moveGapTo(end);
    \\        self.gap_start = start; // the replaced text joins the gap
    \\        try self.ensureGap(allocator, text.len);
    \\        @memcpy(self.bytes[self.gap_start..][0..text.len], text);
    \\        self.gap_start += text.len;
    \\    }
    \\
    },
    .{ .type_name = "GapBuffer", .name = "moveGapTo", .file = "gap_buffer.zig", .first_line_number = 70, .first_line = 2, .last_line = 13, .source =
    \\
    \\    /// Moves the gap so it starts at `position`, sliding the text between across it.
    \\    fn moveGapTo(self: *GapBuffer, position: usize) void {
    \\        const gap_length = self.gap_end - self.gap_start;
    \\        if (position < self.gap_start) {
    \\            const moving = self.gap_start - position;
    \\            std.mem.copyBackwards(u8, self.bytes[self.gap_end - moving ..][0..moving], self.bytes[position..][0..moving]);
    \\        } else {
    \\            const moving = position - self.gap_start;
    \\            std.mem.copyForwards(u8, self.bytes[self.gap_start..][0..moving], self.bytes[self.gap_end..][0..moving]);
    \\        }
    \\        self.gap_start = position;
    \\        self.gap_end = position + gap_length;
    \\    }
    },
    .{ .type_name = "GapBuffer", .name = "ensureGap", .file = "gap_buffer.zig", .first_line_number = 85, .first_line = 2, .last_line = 8, .source =
    \\
    \\    /// Grows the buffer if the gap is shorter than `length`.
    \\    fn ensureGap(self: *GapBuffer, allocator: Allocator, length: usize) !void {
    \\        if (self.gap_end - self.gap_start >= length) return;
    \\        const new_capacity = @max(self.bytes.len * 2, self.bytes.len + length);
    \\        const after_gap = self.bytes.len - self.gap_end;
    \\        self.bytes = try allocator.realloc(self.bytes, new_capacity);
    \\        self.gap_end = new_capacity - after_gap;
    \\    }
    \\
    },
};

/// Which sample function calls which, and the text of the call (to find its line).
const sample_calls = [_]Edge{
    .{ .from = 0, .to = 2, .call = "self.runCommand(&text_view" },
    .{ .from = 0, .to = 1, .call = "self.lookUpKey(key)" },
    .{ .from = 0, .to = 2, .call = "self.runCommand(binding" },
    .{ .from = 2, .to = 3, .call = "to_run.run(" },
    .{ .from = 2, .to = 4, .call = "finishCommand(kind)" },
    .{ .from = 3, .to = 6, .call = "buffer.replace(" },
    .{ .from = 3, .to = 5, .call = "self.setCursor(" },
    .{ .from = 5, .to = 7, .call = "setMarker(" },
    .{ .from = 6, .to = 9, .call = "self.text.replace(" },
    .{ .from = 6, .to = 8, .call = "adjustForEdit(" },
    .{ .from = 9, .to = 10, .call = "self.moveGapTo(" },
    .{ .from = 9, .to = 11, .call = "self.ensureGap(" },
};
