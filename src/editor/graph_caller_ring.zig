//! The ring of callers: how the graph goes backwards, from a function to who calls it.
//!
//! Each box has a port on its left edge (hover it for how many callers there are). Drag
//! a ball out of it, and the callers sit on a ring around it, grouped by file. Cross out
//! past the ring to start catching them, sweep along to catch a range, cross back in to
//! end it (dip out again for another), and let go to bring in what you caught, as closed
//! boxes in a column on the left. Resting the ball on a caller (inside the ring) shows
//! its code beyond the ring, at the call:
//!
//!                    editor ╭──●──●──●──●──╮
//!                 text_view  ●  ●  ◉  ◉  ◉   ← caught (the bracket outside the ring)
//!                             ●   \  |  /
//!                                  (●)  ← the ball, dipped out past the ring
//!                                   :
//!                                   ○┌ Editor.showMessage ┐
//!
//! `CallerRing` is the ring's state while the ball is out (the graph's `caller_ring`); the
//! functions below start it, follow the mouse, draw it, and bring in the callers caught.
//! They take the graph rather than being its methods only because Zig keeps a struct in
//! one file: `GraphView` makes them methods again (`self.dragCallerRing(...)`).

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const code_index = @import("code_index.zig");
const draw_helpers = @import("draw_helpers.zig");
const graph_view = @import("graph_view.zig");
const GraphView = graph_view.GraphView;

// From the graph view: its types, helpers and sizes, shared with these.
const View = graph_view.View;
const codeWidthOf = graph_view.codeWidthOf;
const gutterWidth = GraphView.gutterWidth;
const headerHeight = GraphView.headerHeight;
const sizeNode = GraphView.sizeNode;
const column_gap = graph_view.column_gap;
const corner_radius = graph_view.corner_radius;
const header_padding = graph_view.header_padding;
const popover_max_width = graph_view.popover_max_width;
const popover_min_width = graph_view.popover_min_width;
const popover_open_delay = graph_view.popover_open_delay;
const port_radius = graph_view.port_radius;
const port_reach = graph_view.port_reach;
const rest_tolerance = graph_view.rest_tolerance;
const resting_context_lines = graph_view.resting_context_lines;
const row_gap = graph_view.row_gap;
const side_padding = graph_view.side_padding;

// Shapes.
const drawArc = draw_helpers.drawArc;
const drawDashedLine = draw_helpers.drawDashedLine;
const drawDot = draw_helpers.drawDot;
const mixColors = draw_helpers.mixColors;
const pointOnRing = draw_helpers.pointOnRing;

// ---- The ring's state ----

/// The ring of callers (see `CallerRing`), on screen whatever the zoom: how far apart its
/// dots are (along the ring), its radius, and the most of a circle it goes round (in
/// degrees; with more callers than fit, it gets bigger instead). Also the ball's radius,
/// how near the port letting go of the ball cancels, and how fast the bracket and the
/// dots glide as callers are caught.
const ring_dot_spacing = 16;

const ring_radius = 190;

const ring_most_degrees = 240;

const ring_ball_radius = 9;

const ring_cancel_distance = 30;

const ring_glide_speed = 22;

/// How far beyond a caller's dot the ring's preview of its code sits, and how many lines
/// it shows.
const ring_preview_gap = 40;

const ring_preview_lines = 12;

/// Dragging the ball out of a box's left port, to bring in the functions calling it (see
/// the top of the file). The callers sit on a ring around the port, in project order,
/// so each file's are together.
pub const CallerRing = struct {
    /// The box whose callers they are.
    node: usize,
    /// On screen: bigger than `ring_radius` when there are too many callers to fit.
    radius: f32,
    /// The callers (functions in the index), each one's angle on the ring, and whether
    /// it's been caught.
    callers: []usize,
    angles: []f32,
    caught: []bool,
    /// The files they're in, each a run of `callers`.
    files: []File,
    /// While the ball is out past the ring: the caller it crossed out at, and the one
    /// it's at now. Everything between is being caught.
    sweep: ?struct { from: usize, to: usize } = null,
    /// Drawn, gliding after the sweep: the angle the bracket's moving end is at, and how
    /// caught each dot looks (0 to 1), so the bracket grows and the dots fill smoothly.
    shown_sweep_end: f32 = 0,
    shown_caught: []f32,
    /// The caller the ball has been resting on (inside the ring), for how long, and
    /// where the ball was last frame: resting a moment opens a preview of its code.
    resting_on: ?usize = null,
    seconds_resting: f32 = 0,
    last_ball_x: f32 = 0,
    last_ball_y: f32 = 0,
    /// A caller's code, shown beyond the ring: its box (made for it, not in the self),
    /// the line making the call, and how far down it's scrolled to show that line.
    preview: ?struct { caller: usize, node: usize, call_line: ?usize, scroll: f32 } = null,
    /// Where the ball is, on screen.
    ball_x: f32,
    ball_y: f32,

    /// One file's run of callers on the ring: `callers[first..last]`, both ends included,
    /// and the file's name without ".zig", drawn beside its arc.
    const File = struct { first: usize, last: usize, name: []const u8 };

    /// What the ball is pointing at, from the port at (`center_x`, `center_y`).
    const Aim = struct {
        distance: f32,
        /// Pointing into the ring's arc (not off past either end, or to the right).
        on_arc: bool,
        /// Out past the ring, where it catches.
        outside: bool,
        /// The caller nearest where it points.
        nearest: usize,
    };

    pub fn init(allocator: std.mem.Allocator, node: usize, index: *const code_index.Index, function_id: usize) !?CallerRing {
        const callers = try index.callersOf(allocator, function_id);
        errdefer allocator.free(callers);
        if (callers.len == 0) {
            allocator.free(callers);
            return null;
        }
        const angles = try allocator.alloc(f32, callers.len);
        errdefer allocator.free(angles);
        const caught = try allocator.alloc(bool, callers.len);
        errdefer allocator.free(caught);
        @memset(caught, false);
        const shown_caught = try allocator.alloc(f32, callers.len);
        errdefer allocator.free(shown_caught);
        @memset(shown_caught, 0);
        var files: std.ArrayList(File) = .empty;
        errdefer files.deinit(allocator);
        for (callers, 0..) |caller, position| {
            const file = index.functions.items[caller].file;
            const is_new_file = position == 0 or index.functions.items[callers[position - 1]].file != file;
            if (is_new_file) {
                const path = index.files.items[file].path;
                const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
                try files.append(allocator, .{ .first = position, .last = position, .name = name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len] });
            } else files.items[files.items.len - 1].last = position;
        }
        // A fixed distance apart, centred straight left: a few callers take a short arc,
        // more go further round, up to `ring_most_degrees`; past that the ring grows.
        const length = @as(f32, @floatFromInt(callers.len - 1)) * ring_dot_spacing;
        const radius = @max(ring_radius, length / std.math.degreesToRadians(ring_most_degrees));
        const step = std.math.radiansToDegrees(ring_dot_spacing / radius);
        const first_angle = 180 - step * @as(f32, @floatFromInt(callers.len - 1)) / 2;
        for (angles, 0..) |*angle, position| angle.* = first_angle + step * @as(f32, @floatFromInt(position));
        return .{ .node = node, .radius = radius, .callers = callers, .angles = angles, .caught = caught, .shown_caught = shown_caught, .files = try files.toOwnedSlice(allocator), .ball_x = 0, .ball_y = 0 };
    }

    pub fn deinit(self: *CallerRing, allocator: std.mem.Allocator) void {
        allocator.free(self.callers);
        allocator.free(self.angles);
        allocator.free(self.caught);
        allocator.free(self.shown_caught);
        allocator.free(self.files);
    }

    pub fn aim(self: *const CallerRing, center_x: f32, center_y: f32) Aim {
        const right = self.ball_x - center_x;
        const up = center_y - self.ball_y;
        const distance = @sqrt(right * right + up * up);
        var angle = std.math.radiansToDegrees(std.math.atan2(up, right));
        if (angle < 0) angle += 360;
        var nearest: usize = 0;
        for (self.angles, 0..) |caller_angle, position| {
            if (@abs(caller_angle - angle) < @abs(self.angles[nearest] - angle)) nearest = position;
        }
        const margin = 6;
        const on_arc = angle >= self.angles[0] - margin and angle <= self.angles[self.angles.len - 1] + margin;
        return .{ .distance = distance, .on_arc = on_arc, .outside = on_arc and distance > self.radius, .nearest = nearest };
    }

    /// In the sweep going on now.
    pub fn isSweeping(self: *const CallerRing, position: usize) bool {
        const sweep = self.sweep orelse return false;
        return position >= @min(sweep.from, sweep.to) and position <= @max(sweep.from, sweep.to);
    }

    pub fn isCaught(self: *const CallerRing, position: usize) bool {
        return self.caught[position] or self.isSweeping(position);
    }

    /// Crossing back in: what the sweep went over stays caught.
    pub fn endSweep(self: *CallerRing) void {
        const sweep = self.sweep orelse return;
        for (@min(sweep.from, sweep.to)..@max(sweep.from, sweep.to) + 1) |position| self.caught[position] = true;
        self.sweep = null;
    }

    /// Each frame: the bracket's moving end glides to the caller the ball is at, and each
    /// dot fills (or empties) towards whether it's caught.
    pub fn glide(self: *CallerRing, seconds: f32) void {
        if (self.sweep) |sweep| self.shown_sweep_end = core.glideTowards(self.shown_sweep_end, self.angles[sweep.to], ring_glide_speed, seconds);
        for (self.shown_caught, 0..) |*shown, position| {
            shown.* = core.glideTowards(shown.*, if (self.isCaught(position)) 1 else 0, ring_glide_speed, seconds);
        }
    }

    pub fn anyCaught(self: *const CallerRing) bool {
        return std.mem.indexOfScalar(bool, self.caught, true) != null;
    }
};


// ---- The left port, where the ball comes out ----

/// Where a box's left port is, in canvas points: on the middle of its header's left
/// edge (where arrows into it arrive).
pub fn leftPort(graph: *const GraphView, node_index: usize, code_font: *const core.Font) struct { f32, f32 } {
    const node = &graph.nodes.items[node_index];
    return .{ node.x, node.y + headerHeight(code_font) / 2 };
}

/// The box whose left port is under the mouse, if any (only boxes with callers have one).
pub fn leftPortAt(graph: *const GraphView, view: View, code_font: *const core.Font, mouse: core.Mouse) ?usize {
    for (graph.nodes.items, 0..) |node, index| {
        if (!node.is_visible or (node.caller_count orelse 0) == 0) continue;
        const x, const y = leftPort(graph, index, code_font);
        const distance_x = mouse.x_in_points - view.x(x);
        const distance_y = mouse.y_in_points - view.y(y);
        if (distance_x * distance_x + distance_y * distance_y <= port_reach * port_reach) return index;
    }
    return null;
}

/// Hovering a left port: how many callers it has, just left of it.
pub fn drawCallerCount(graph: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, node_index: usize) void {
    var buffer: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{graph.nodes.items[node_index].caller_count orelse 0}) catch return;
    const x, const y = leftPort(graph, node_index, code_font);
    const radius = @max(2, port_radius * @min(1, view.zoom));
    const right = view.x(x) - radius - 5;
    renderer.drawText(code_font, text, @round(right - code_font.measureLineWidth(text)), @round(view.y(y) - code_font.line_height_in_points / 2), theme.graph_edge_lit);
}


// ---- Dragging the ball ----

/// A press on a left port: the ball comes out, and the box's callers go round it.
pub fn startCallerRing(graph: *GraphView, node_index: usize, mouse: core.Mouse) void {
    const index = graph.index orelse return;
    const function_id = graph.nodes.items[node_index].function_id orelse return;
    var ring = (CallerRing.init(graph.allocator, node_index, index, function_id) catch return) orelse return;
    ring.ball_x = mouse.x_in_points;
    ring.ball_y = mouse.y_in_points;
    graph.caller_ring = ring;
}

/// Each frame while the ball's out: it follows the mouse. Out past the ring, it
/// catches from where it crossed to where it is; back in, that range stays caught.
/// Letting go brings in what's caught (or, dropped back on the port, nothing).
pub fn dragCallerRing(graph: *GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, mouse: core.Mouse) void {
    const ring = &graph.caller_ring.?;
    ring.ball_x = mouse.x_in_points;
    ring.ball_y = mouse.y_in_points;
    const x, const y = leftPort(graph, ring.node, code_font);
    const aim = ring.aim(view.x(x), view.y(y));
    if (aim.outside) {
        if (ring.sweep) |*sweep| sweep.to = aim.nearest else {
            ring.sweep = .{ .from = aim.nearest, .to = aim.nearest };
            ring.shown_sweep_end = ring.angles[aim.nearest];
        }
    } else ring.endSweep();
    if (mouse.left_button_is_down) return;
    ring.endSweep();
    if (aim.distance > ring_cancel_distance and ring.anyCaught()) bringInCallers(graph, ring, code_font, title_font) catch {};
    ring.deinit(graph.allocator);
    graph.caller_ring = null;
}

/// C-g (or ESC) while the ball's out: puts it back, bringing nothing in. Returns
/// whether there was one out.
pub fn cancelCallerRing(graph: *GraphView) bool {
    if (graph.caller_ring == null) return false;
    graph.caller_ring.?.deinit(graph.allocator);
    graph.caller_ring = null;
    return true;
}

/// Brings the caught callers into the graph, following their calls to the box: ones
/// already in it stay where they are; the rest come in closed, in a column on its left,
/// in the ring's order (sliding down past any box in the way). Each is a starting
/// point of its own, since nothing in the graph leads to it.
fn bringInCallers(graph: *GraphView, ring: *const CallerRing, code_font: *const core.Font, title_font: *const core.Font) !void {
    const target = ring.node;
    const header_height = headerHeight(code_font);
    var coming: usize = 0;
    for (ring.callers, ring.caught) |function_id, is_caught| {
        if (!is_caught) continue;
        const existing = graph.node_of_function.get(function_id);
        if (existing == null or !graph.nodes.items[existing.?].is_visible) coming += 1;
    }
    const column_height = @as(f32, @floatFromInt(coming)) * (header_height + row_gap) - row_gap;
    var next_y = @round(graph.nodes.items[target].y + header_height / 2 - column_height / 2);
    for (ring.callers, ring.caught) |function_id, is_caught| {
        if (!is_caught) continue;
        const caller = try graph.nodeForFunction(function_id);
        try graph.addCallsOf(caller);
        for (graph.edges.items) |*edge| {
            if (edge.from == caller and edge.to == target) edge.is_followed = true;
        }
        const node = &graph.nodes.items[caller];
        if (node.is_visible) continue;
        node.is_visible = true;
        node.is_root = true;
        node.is_open = graph.opens_boxes;
        sizeNode(node, code_font, title_font, graph.fits_boxes);
        node.x = @round(graph.nodes.items[target].x - column_gap - node.width);
        node.y = next_y;
        graph.slideBelowBoxesInTheWay(caller);
        next_y = node.y + node.height + row_gap;
        _ = graph.joinTray(caller, code_font);
    }
    graph.is_laid_out = false;
    graph.updateVisibility(code_font, title_font);
}


// ---- Drawing the ring ----

/// Each frame while the ball's out: resting it on a caller inside the ring for a
/// moment opens a preview of that caller's code beyond the ring, scrolled to the line
/// making the call; moving to another caller (or out past the ring) closes it.
pub fn updateRingPreview(graph: *GraphView, ring: *CallerRing, view: View, code_font: *const core.Font, seconds: f32) void {
    const port_x, const port_y = leftPort(graph, ring.node, code_font);
    const aim = ring.aim(view.x(port_x), view.y(port_y));
    const moved = @abs(ring.ball_x - ring.last_ball_x) + @abs(ring.ball_y - ring.last_ball_y) > rest_tolerance;
    ring.last_ball_x = ring.ball_x;
    ring.last_ball_y = ring.ball_y;
    const resting_on: ?usize = if (aim.on_arc and !aim.outside and aim.distance > 2 * ring_ball_radius) aim.nearest else null;
    if (ring.preview) |preview| if (resting_on != preview.caller) {
        ring.preview = null;
    };
    if (moved or resting_on != ring.resting_on) {
        ring.resting_on = resting_on;
        ring.seconds_resting = 0;
        return;
    }
    ring.seconds_resting += seconds;
    if (ring.preview != null or ring.seconds_resting < popover_open_delay) return;
    const caller = resting_on orelse return;
    const index = graph.index orelse return;
    const target_function = graph.nodes.items[ring.node].function_id orelse return;
    const caller_function = ring.callers[caller];
    const node_index = graph.nodeForFunction(caller_function) catch return;
    const node = &graph.nodes.items[node_index];
    // The line making the call (in the box's lines, which start a few lines early).
    var call_line: ?usize = null;
    for (index.callsOf(caller_function)) |call| {
        if (std.mem.indexOfScalar(usize, call.targets, target_function) == null) continue;
        call_line = call.line + 1 - node.function.first_line_number;
        break;
    }
    // From just above the function, unless the call's further down than that shows.
    var first = node.function.first_line -| resting_context_lines;
    if (call_line) |line| if (line + 2 >= first + ring_preview_lines) {
        first = line -| ring_preview_lines / 2;
    };
    first = @min(first, node.lineCount() -| ring_preview_lines);
    ring.preview = .{ .caller = caller, .node = node_index, .call_line = call_line, .scroll = @as(f32, @floatFromInt(first)) * code_font.line_height_in_points };
}

/// The ring of callers around the port, over the graph (dimmed behind it): a dot per
/// caller (filling as it's caught), a line along the inside for each file's run of
/// them with the file's name outside, the ranges caught as brackets just outside the
/// ring (the one being swept growing smoothly after the ball), the name of the caller
/// pointed at inside, and the ball on its tether.
pub fn drawCallerRing(graph: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, title_font: *const core.Font, ring: *const CallerRing) void {
    const index = graph.index orelse return;
    const port_x, const port_y = leftPort(graph, ring.node, code_font);
    const center_x = view.x(port_x);
    const center_y = view.y(port_y);
    const aim = ring.aim(center_x, center_y);
    const is_aiming = aim.on_arc and aim.distance > 2 * ring_ball_radius;
    const accent = theme.graph_selected_border;
    renderer.drawRect(view.area, .{ .fill_color = theme.graph_ring_backdrop });

    // A caller the ball rested on: its code, beyond the ring (under it, if there's no room).
    if (ring.preview) |preview| {
        const node = &graph.nodes.items[preview.node];
        const dot_x, const dot_y = pointOnRing(center_x, center_y, ring.radius, ring.angles[preview.caller]);
        const area = view.area;
        // As wide as its code, up to the room left of the ring (though never narrower
        // than a popover; then it goes under the ring).
        const room = dot_x - ring_preview_gap - (area.x + 8);
        const width = @min(std.math.clamp(gutterWidth(node, code_font) + codeWidthOf(node, code_font) + 2 * side_padding, popover_min_width, popover_max_width), @max(popover_min_width, room));
        const line_count: f32 = @floatFromInt(@min(node.lineCount(), ring_preview_lines));
        const height = headerHeight(code_font) + 2 * header_padding + line_count * code_font.line_height_in_points;
        const rect: core.Rect = .{
            .x = @round(@max(area.x + 8, dot_x - ring_preview_gap - width)),
            .y = @round(std.math.clamp(dot_y - height / 2, area.y + 8, @max(area.y + 8, area.y + area.height - height - 8))),
            .width = width,
            .height = height,
        };
        _ = graph.drawCodePanel(renderer, view, code_font, title_font, rect, preview.node, true, preview.scroll, 0, preview.call_line);
    }
    // Each file: a line along the inside of its callers, and its name outside.
    const step = if (ring.angles.len > 1) ring.angles[1] - ring.angles[0] else 6;
    const reach = @max(1, step * 0.3); // how far a line goes past its end dots
    for (ring.files) |file| {
        const is_aimed = is_aiming and aim.nearest >= file.first and aim.nearest <= file.last;
        drawArc(renderer, center_x, center_y, ring.radius - 9, ring.angles[file.first] - reach, ring.angles[file.last] + reach, 2, if (is_aimed) theme.graph_edge_lit else theme.graph_port);
        const label_x, const label_y = pointOnRing(center_x, center_y, ring.radius + 24, (ring.angles[file.first] + ring.angles[file.last]) / 2);
        renderer.drawText(code_font, file.name, @round(label_x - code_font.measureLineWidth(file.name)), @round(label_y - code_font.line_height_in_points / 2), if (is_aimed) accent else theme.graph_edge_lit);
    }
    // What's caught: a bracket just outside the ring along each run, fainter once done.
    var faint = accent;
    faint[3] *= 0.55;
    var position: usize = 0;
    while (position < ring.callers.len) {
        if (!ring.caught[position]) {
            position += 1;
            continue;
        }
        const first = position;
        while (position < ring.callers.len and ring.caught[position]) position += 1;
        drawArc(renderer, center_x, center_y, ring.radius + 10, ring.angles[first] - reach, ring.angles[position - 1] + reach, 3, faint);
    }
    // The sweep going on: from where the ball crossed out, to just behind it.
    if (ring.sweep) |sweep| {
        const from = ring.angles[sweep.from];
        const to = ring.shown_sweep_end;
        drawArc(renderer, center_x, center_y, ring.radius + 10, @min(from, to) - reach, @max(from, to) + reach, 3, accent);
    }
    // The callers: a dot each, growing and filling as it's caught, with a line to the
    // ball from those being swept.
    for (ring.angles, ring.shown_caught, 0..) |angle, shown, caller| {
        const x, const y = pointOnRing(center_x, center_y, ring.radius, angle);
        if (ring.isSweeping(caller)) {
            var line_color = accent;
            line_color[3] *= 0.5 * shown;
            renderer.drawLine(ring.ball_x, ring.ball_y, x, y, 0.75, line_color);
        }
        drawDot(renderer, x, y, 3.5 + 1.5 * shown, mixColors(theme.graph_node_background, accent, shown), accent);
    }
    // The caller pointed at, by name, just inside the ring.
    if (is_aiming) {
        const function_id = ring.callers[aim.nearest];
        var buffer: [256]u8 = undefined;
        const name = index.functions.items[function_id].name;
        const label = if (index.typeNameOf(function_id)) |type_name| std.fmt.bufPrint(&buffer, "{s}.{s}", .{ type_name, name }) catch name else name;
        const x, const y = pointOnRing(center_x, center_y, ring.radius - 24, ring.angles[aim.nearest]);
        const top = @round(y - code_font.line_height_in_points / 2);
        // On a background, since it can run over the box.
        renderer.drawRect(.{ .x = @round(x) - 4, .y = top - 1, .width = code_font.measureLineWidth(label) + 8, .height = code_font.line_height_in_points + 2 }, .{ .fill_color = theme.graph_node_background, .corner_radii = @splat(corner_radius) });
        renderer.drawText(code_font, label, @round(x), top, accent);
    }
    // The tether, and the ball (filled while it's out past the ring, catching).
    drawDashedLine(renderer, center_x, center_y, ring.ball_x, ring.ball_y, accent);
    drawDot(renderer, ring.ball_x, ring.ball_y, ring_ball_radius, if (aim.outside) accent else theme.graph_node_background, accent);
}
