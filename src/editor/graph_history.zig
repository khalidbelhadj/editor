//! The graph's history, for undo (C-/) and redo (C-?): each step is what one change did,
//! like dragging a box, a layout, opening a box, following a call, or taking boxes out.
//!
//! A step is recorded whenever the graph comes to rest (nothing dragged or gliding) and
//! differs from how it was last recorded, however it was changed: with the mouse, a key,
//! or a command. One gesture is one step. A step keeps only what changed, before and
//! after: the boxes (shown or not, home, open or not, size set by hand), the calls
//! followed, the types added on their own and the trays showing all their fields. Most
//! steps are a few boxes, so a long history is small.
//!
//! What undo leaves alone: where the view is (pan and zoom), how far a box's code is
//! scrolled, and the selection on its own. Selecting isn't a step; but each step keeps
//! the selection as it was, so undoing puts it back too.
//!
//! Boxes only ever join the graph's list (one taken out is hidden), so a step names a box
//! by its place in the list, and undoing an addition just hides the box again.

const std = @import("std");
const graph_view = @import("graph_view.zig");
const GraphView = graph_view.GraphView;
const Node = graph_view.Node;

/// The most steps kept, and roughly the most memory they take: past either, the oldest go.
const max_steps = 100;
const max_bytes = 1024 * 1024;

/// What can change about a box, as the history keeps it.
pub const BoxState = struct {
    /// Where it was put (see `Node.home_x`); nothing, while it's not in the graph.
    home_x: f32 = 0,
    home_y: f32 = 0,
    custom_width: ?f32 = null,
    custom_line_count: ?usize = null,
    is_visible: bool = false,
    is_root: bool = false,
    is_open: bool = false,

    fn of(node: *const Node) BoxState {
        const at_home = node.has_home;
        return .{
            .home_x = if (!node.is_visible) 0 else if (at_home) node.home_x else node.x,
            .home_y = if (!node.is_visible) 0 else if (at_home) node.home_y else node.y,
            .custom_width = node.custom_width,
            .custom_line_count = node.custom_line_count,
            .is_visible = node.is_visible,
            .is_root = node.is_root,
            .is_open = node.is_open,
        };
    }

    fn eql(a: BoxState, b: BoxState) bool {
        return std.meta.eql(a, b);
    }
};

/// A type added on its own (a tray of its own), as the history keeps it: which, and where.
const PinnedState = struct { container: usize, x: f32, y: f32 };

/// One box's change in a step.
const BoxChange = struct { index: usize, before: BoxState, after: BoxState };

/// One call's change in a step: followed, or not.
const CallChange = struct { index: usize, before: bool, after: bool };

/// What one change did: before and after, for only what changed. It owns its lists.
const Step = struct {
    boxes: []BoxChange,
    calls: []CallChange,
    /// Only when they changed: every type added on its own, and the trays showing all
    /// their fields.
    pinned_before: ?[]PinnedState = null,
    pinned_after: ?[]PinnedState = null,
    opened_fields_before: ?[]usize = null,
    opened_fields_after: ?[]usize = null,
    /// The boxes selected, before and after.
    selected_before: []usize,
    selected_after: []usize,

    fn deinit(self: *Step, allocator: std.mem.Allocator) void {
        allocator.free(self.boxes);
        allocator.free(self.calls);
        if (self.pinned_before) |list| allocator.free(list);
        if (self.pinned_after) |list| allocator.free(list);
        if (self.opened_fields_before) |list| allocator.free(list);
        if (self.opened_fields_after) |list| allocator.free(list);
        allocator.free(self.selected_before);
        allocator.free(self.selected_after);
    }

    /// Roughly how much memory it takes.
    fn byteCount(self: Step) usize {
        var count = self.boxes.len * @sizeOf(BoxChange) + self.calls.len * @sizeOf(CallChange);
        count += (self.selected_before.len + self.selected_after.len) * @sizeOf(usize);
        if (self.pinned_before) |list| count += list.len * @sizeOf(PinnedState);
        if (self.pinned_after) |list| count += list.len * @sizeOf(PinnedState);
        if (self.opened_fields_before) |list| count += list.len * @sizeOf(usize);
        if (self.opened_fields_after) |list| count += list.len * @sizeOf(usize);
        return count;
    }
};

/// One graph's history: how the graph was when last recorded (what the next step is
/// worked out against), and the steps to undo and to redo. Each `GraphView` has one
/// (`GraphView.history`); it isn't saved with the session.
pub const History = struct {
    // ---- The graph as last recorded ----

    boxes: std.ArrayList(BoxState) = .empty,
    calls: std.ArrayList(bool) = .empty,
    pinned: std.ArrayList(PinnedState) = .empty,
    opened_fields: std.ArrayList(usize) = .empty,
    selected: std.ArrayList(usize) = .empty,
    has_recorded: bool = false,

    // ---- The steps ----

    /// The latest last.
    undo_steps: std.ArrayList(Step) = .empty,
    /// What was undone, the latest undone last. A new change clears it.
    redo_steps: std.ArrayList(Step) = .empty,

    pub fn deinit(self: *History, allocator: std.mem.Allocator) void {
        self.boxes.deinit(allocator);
        self.calls.deinit(allocator);
        self.pinned.deinit(allocator);
        self.opened_fields.deinit(allocator);
        self.selected.deinit(allocator);
        clearSteps(&self.undo_steps, allocator);
        self.undo_steps.deinit(allocator);
        clearSteps(&self.redo_steps, allocator);
        self.redo_steps.deinit(allocator);
    }

    // ---- Recording ----

    /// Called while the graph's at rest: if it's changed since it was last recorded
    /// (other than what's selected), that's a step. Without the memory for it, the history
    /// starts over from here rather than being wrong.
    pub fn record(self: *History, graph: *GraphView) void {
        const allocator = graph.allocator;
        if (!self.has_recorded) {
            self.capture(graph) catch return;
            self.has_recorded = true;
            return;
        }
        self.recordStep(graph) catch {
            self.forget(allocator);
            self.capture(graph) catch {};
        };
    }

    fn recordStep(self: *History, graph: *GraphView) !void {
        const allocator = graph.allocator;
        var box_changes: std.ArrayList(BoxChange) = .empty;
        defer box_changes.deinit(allocator);
        for (graph.nodes.items, 0..) |*node, index| {
            const now = BoxState.of(node);
            const before = if (index < self.boxes.items.len) self.boxes.items[index] else BoxState{};
            if (!before.eql(now)) try box_changes.append(allocator, .{ .index = index, .before = before, .after = now });
        }
        var call_changes: std.ArrayList(CallChange) = .empty;
        defer call_changes.deinit(allocator);
        for (graph.edges.items, 0..) |edge, index| {
            const before = index < self.calls.items.len and self.calls.items[index];
            if (before != edge.is_followed) try call_changes.append(allocator, .{ .index = index, .before = before, .after = edge.is_followed });
        }
        const pinned_changed = !self.pinnedMatch(graph);
        const opened_fields_changed = !self.openedFieldsMatch(graph);
        if (box_changes.items.len == 0 and call_changes.items.len == 0 and !pinned_changed and !opened_fields_changed) {
            // Nothing but (maybe) the selection: not a step, but what the next one starts from.
            try captureSelection(&self.selected, graph, allocator);
            return;
        }

        var step: Step = .{
            .boxes = try box_changes.toOwnedSlice(allocator),
            .calls = &.{},
            .selected_before = &.{},
            .selected_after = &.{},
        };
        errdefer step.deinit(allocator);
        step.calls = try call_changes.toOwnedSlice(allocator);
        step.selected_before = try allocator.dupe(usize, self.selected.items);
        var selected_now: std.ArrayList(usize) = .empty;
        try captureSelection(&selected_now, graph, allocator);
        step.selected_after = try selected_now.toOwnedSlice(allocator);
        if (pinned_changed) {
            step.pinned_before = try allocator.dupe(PinnedState, self.pinned.items);
            var pinned_now: std.ArrayList(PinnedState) = .empty;
            try capturePinned(&pinned_now, graph, allocator);
            step.pinned_after = try pinned_now.toOwnedSlice(allocator);
        }
        if (opened_fields_changed) {
            step.opened_fields_before = try allocator.dupe(usize, self.opened_fields.items);
            var opened_now: std.ArrayList(usize) = .empty;
            try captureOpenedFields(&opened_now, graph, allocator);
            step.opened_fields_after = try opened_now.toOwnedSlice(allocator);
        }
        try self.undo_steps.append(allocator, step);
        clearSteps(&self.redo_steps, allocator);
        self.dropOldSteps(allocator);
        try self.capture(graph);
    }

    /// Past the most steps, or the most memory: the oldest go.
    fn dropOldSteps(self: *History, allocator: std.mem.Allocator) void {
        var total: usize = 0;
        for (self.undo_steps.items) |step| total += step.byteCount();
        while (self.undo_steps.items.len > 1 and (self.undo_steps.items.len > max_steps or total > max_bytes)) {
            var oldest = self.undo_steps.orderedRemove(0);
            total -= oldest.byteCount();
            oldest.deinit(allocator);
        }
    }

    /// Takes the graph as it is now as how it was last recorded.
    fn capture(self: *History, graph: *GraphView) !void {
        const allocator = graph.allocator;
        self.boxes.clearRetainingCapacity();
        for (graph.nodes.items) |*node| try self.boxes.append(allocator, BoxState.of(node));
        self.calls.clearRetainingCapacity();
        for (graph.edges.items) |edge| try self.calls.append(allocator, edge.is_followed);
        try capturePinned(&self.pinned, graph, allocator);
        try captureOpenedFields(&self.opened_fields, graph, allocator);
        try captureSelection(&self.selected, graph, allocator);
    }

    fn pinnedMatch(self: *const History, graph: *const GraphView) bool {
        if (self.pinned.items.len != graph.pinned_trays.items.len) return false;
        for (self.pinned.items, graph.pinned_trays.items) |kept, pinned| {
            if (kept.container != pinned.container or kept.x != pinned.x or kept.y != pinned.y) return false;
        }
        return true;
    }

    fn openedFieldsMatch(self: *const History, graph: *const GraphView) bool {
        if (self.opened_fields.items.len != graph.opened_fields.count()) return false;
        for (self.opened_fields.items) |container| {
            if (!graph.opened_fields.contains(container)) return false;
        }
        return true;
    }

    /// Forgets every step (and how the graph was): the next record starts afresh.
    fn forget(self: *History, allocator: std.mem.Allocator) void {
        clearSteps(&self.undo_steps, allocator);
        clearSteps(&self.redo_steps, allocator);
        self.has_recorded = false;
    }

    // ---- Undo and redo ----

    /// C-/: puts the graph back as it was before the latest step. False if there's
    /// nothing to undo.
    pub fn undo(self: *History, graph: *GraphView) bool {
        var step = self.undo_steps.pop() orelse return false;
        self.apply(graph, &step, .before);
        self.redo_steps.append(graph.allocator, step) catch step.deinit(graph.allocator);
        return true;
    }

    /// C-?: does again the latest step undone. False if there's nothing to redo.
    pub fn redo(self: *History, graph: *GraphView) bool {
        var step = self.redo_steps.pop() orelse return false;
        self.apply(graph, &step, .after);
        self.undo_steps.append(graph.allocator, step) catch step.deinit(graph.allocator);
        return true;
    }

    /// Puts the graph as it was before or after a step: boxes shown or hidden, gliding
    /// home, opened or closed, resized; calls followed or not; the selection. What was
    /// pushed aside is worked out again from the homes.
    fn apply(self: *History, graph: *GraphView, step: *const Step, side: enum { before, after }) void {
        const allocator = graph.allocator;
        for (step.boxes) |change| {
            const state = if (side == .before) change.before else change.after;
            const node = &graph.nodes.items[change.index];
            const was_visible = node.is_visible;
            if (node.is_open != state.is_open or !std.meta.eql(node.custom_width, state.custom_width) or
                !std.meta.eql(node.custom_line_count, state.custom_line_count) or was_visible != state.is_visible)
            {
                graph.is_laid_out = false;
            }
            node.is_visible = state.is_visible;
            node.is_root = state.is_root;
            node.is_open = state.is_open;
            node.custom_width = state.custom_width;
            node.custom_line_count = state.custom_line_count;
            node.push_x = 0;
            node.push_y = 0;
            if (state.is_visible) {
                node.home_x = state.home_x;
                node.home_y = state.home_y;
                node.has_home = true;
                // Coming back: straight to its place. Already there: gliding home.
                if (was_visible) {
                    node.layout_target = .{ state.home_x, state.home_y };
                } else {
                    node.x = state.home_x;
                    node.y = state.home_y;
                    node.layout_target = null;
                }
            } else {
                node.has_home = false;
                node.layout_target = null;
            }
        }
        for (step.calls) |change| {
            const edge = &graph.edges.items[change.index];
            edge.is_followed = if (side == .before) change.before else change.after;
            edge.waypoint_count = 0;
        }
        if (if (side == .before) step.pinned_before else step.pinned_after) |pinned_states| {
            graph.pinned_trays.clearRetainingCapacity();
            for (pinned_states) |pinned| graph.pinned_trays.append(allocator, .{ .container = pinned.container, .x = pinned.x, .y = pinned.y }) catch break;
        }
        if (if (side == .before) step.opened_fields_before else step.opened_fields_after) |opened| {
            graph.opened_fields.clearRetainingCapacity();
            for (opened) |container| graph.opened_fields.put(allocator, container, {}) catch break;
        }
        for (graph.nodes.items) |*node| node.is_selected = false;
        for (if (side == .before) step.selected_before else step.selected_after) |index| {
            if (index < graph.nodes.items.len and graph.nodes.items[index].is_visible) graph.nodes.items[index].is_selected = true;
        }
        // What's pushed aside is worked out again; nothing's mid-gesture any more.
        graph.room_signature = 0;
        graph.popover = null;
        graph.popover_pending = null;
        graph.press = null;
        // This is how the graph is now: not a new step.
        self.capture(graph) catch self.forget(allocator);
    }
};

fn clearSteps(steps: *std.ArrayList(Step), allocator: std.mem.Allocator) void {
    for (steps.items) |*step| step.deinit(allocator);
    steps.clearRetainingCapacity();
}

fn captureSelection(list: *std.ArrayList(usize), graph: *const GraphView, allocator: std.mem.Allocator) !void {
    list.clearRetainingCapacity();
    for (graph.nodes.items, 0..) |node, index| {
        if (node.is_visible and node.is_selected) try list.append(allocator, index);
    }
}

fn capturePinned(list: *std.ArrayList(PinnedState), graph: *const GraphView, allocator: std.mem.Allocator) !void {
    list.clearRetainingCapacity();
    for (graph.pinned_trays.items) |pinned| try list.append(allocator, .{ .container = pinned.container, .x = pinned.x, .y = pinned.y });
}

fn captureOpenedFields(list: *std.ArrayList(usize), graph: *const GraphView, allocator: std.mem.Allocator) !void {
    list.clearRetainingCapacity();
    var containers = graph.opened_fields.keyIterator();
    while (containers.next()) |container| try list.append(allocator, container.*);
}

// ---- Tests ----

/// The made-up sample graph (no project is read from this folder), with a few boxes in it.
fn testGraph() !GraphView {
    var graph = try GraphView.init(std.testing.allocator, "/nonexistent-editor-test", null);
    for (graph.nodes.items[0..3], 0..) |*node, index| {
        node.is_visible = true;
        node.x = @floatFromInt(index * 200);
        node.y = 0;
    }
    for (graph.nodes.items[3..]) |*node| node.is_visible = false;
    graph.is_laid_out = true;
    return graph;
}

test "undo and redo a move; selecting isn't a step" {
    var graph = try testGraph();
    defer graph.deinit();
    graph.history.record(&graph); // how it starts

    graph.nodes.items[1].x = 500;
    graph.history.record(&graph);
    try std.testing.expectEqual(1, graph.history.undo_steps.items.len);

    // Selecting is kept with the steps, but isn't a step of its own.
    graph.nodes.items[2].is_selected = true;
    graph.history.record(&graph);
    try std.testing.expectEqual(1, graph.history.undo_steps.items.len);

    try std.testing.expect(graph.history.undo(&graph));
    try std.testing.expectEqual(@as(f32, 200), graph.nodes.items[1].home_x);
    try std.testing.expectEqual(@as(f32, 200), graph.nodes.items[1].layout_target.?[0]); // gliding back
    try std.testing.expect(!graph.nodes.items[2].is_selected); // as it was then
    try std.testing.expect(!graph.history.undo(&graph)); // nothing more

    try std.testing.expect(graph.history.redo(&graph));
    try std.testing.expectEqual(@as(f32, 500), graph.nodes.items[1].home_x);
    try std.testing.expect(!graph.history.redo(&graph));
}

test "undoing an added box hides it; a new change clears redo" {
    var graph = try testGraph();
    defer graph.deinit();
    graph.history.record(&graph);

    const added = &graph.nodes.items[4];
    added.is_visible = true;
    added.x = 900;
    graph.history.record(&graph);
    try std.testing.expect(graph.history.undo(&graph));
    try std.testing.expect(!graph.nodes.items[4].is_visible);

    // Redo brings it back, straight to its place.
    try std.testing.expect(graph.history.redo(&graph));
    try std.testing.expect(graph.nodes.items[4].is_visible);
    try std.testing.expectEqual(@as(f32, 900), graph.nodes.items[4].x);

    // Undo again, then a different change: there's nothing to redo any more.
    try std.testing.expect(graph.history.undo(&graph));
    graph.nodes.items[0].is_open = !graph.nodes.items[0].is_open;
    graph.history.record(&graph);
    try std.testing.expect(!graph.history.redo(&graph));
    try std.testing.expectEqual(1, graph.history.undo_steps.items.len);
}

test "select all selects every box in the graph, and only those" {
    var graph = try testGraph();
    defer graph.deinit();
    graph.selectAll();
    for (graph.nodes.items) |node| try std.testing.expectEqual(node.is_visible, node.is_selected);
}
