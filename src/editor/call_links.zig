//! Calls, linked to a graph beside the file. In a Zig file, each line calling into the
//! project has a small dot per call just after its last character. Resting the mouse on a
//! dot for half a second shows the function's code (the card a graph's popover shows);
//! clicking it (or Cmd-clicking the call) opens a graph to the right with a box for the
//! function, level with the call, and a line from the dot to the box:
//!
//!   ┌ buffer.zig ───────────────────────────┬ graph ─────────────────────────┐
//!   │ pub fn replace(self, start, end, …) { │                                │
//!   │     try self.updateLineStarts(…); • ──────────╮ ┌ Buffer.updateLineStarts ┐│
//!   │     self.text.delete(start, end); ○   │       ╰─│ fn updateLineStarts(…)  ││
//!   │     try self.text.insert(…); ○        │         └─────────────────────────┘│
//!
//! It's all off unless the `call-links` setting is on (M-x toggle-call-links): then
//! Cmd-click and M-. on a call open it here instead of jumping to it. Turning it off
//! drops every link and closes the graphs they opened.
//!
//! A line is grey and behind the text, unless its box is selected or its dot is under
//! the mouse. Double-clicking a box (or RET on it) opens its function in the file's pane,
//! and the graph starts over with that function's calls. This file has the pieces that
//! don't need the editor: finding calls on a line, and drawing dots and lines. The editor
//! (editor.zig) keeps the links and decides what a click does.

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const code_index = @import("code_index.zig");
const TextView = @import("text_view.zig").TextView;
const Marker = @import("buffer.zig").Marker;
const panes = @import("panes.zig");
const Pane = panes.Pane;
const editor_module = @import("editor.zig");
const Editor = editor_module.Editor;
const OpenBuffer = editor_module.OpenBuffer;
const GraphView = @import("graph_view.zig").GraphView;
const drawCurveOfThickness = @import("graph_view.zig").drawCurveOfThickness;

pub const enabled: @import("settings.zig").Setting(bool) = .{
    .name = "call-links",
    .description = "Calls open their definition in a graph beside the file (dots beside calls, Cmd-click, M-.)",
    .default = false,
};

/// A call in a file, joined to its function's box in a graph pane.
pub const CallLink = struct {
    /// The pane showing the file, and the file's buffer: if it shows something else, or
    /// either goes, the link goes.
    source: *Pane,
    source_buffer: *OpenBuffer,
    /// The pane showing the graph, and the graph's buffer.
    graph: *Pane,
    graph_buffer: *OpenBuffer,
    /// Where the call is in the file (the start of the name called): it moves with edits.
    anchor: Marker,
    /// The function, as the graph's index numbers it.
    function: usize,
};

/// A call found on a line: its site in the index, and where its name is in the buffer.
pub const FoundCall = struct {
    site: code_index.CallSite,
    start: usize,
    end: usize,
};

/// How many calls on one line are looked at (more is rare).
pub const max_calls_per_line = 8;
/// How many dots one pane draws.
pub const max_dots = 400;
/// A dot's size, how far after the line's last character the first one sits, how far
/// apart a line's dots are, and how near the mouse has to be.
const dot_radius = 2.5;
const dot_gap = 9;
const dot_spacing = 10;
const dot_reach = 6;

/// The calls on `line` the index knows of, each found on the line as it's written now
/// (lines can have moved since the index was built: a call whose name isn't there is left
/// out). `sites` is the file's (`Index.callSitesIn`).
pub fn callsOnLine(index: *const code_index.Index, sites: []const code_index.CallSite, text_view: *TextView, line: usize, found: *[max_calls_per_line]FoundCall) []FoundCall {
    const on_line = code_index.Index.callSitesOnLine(sites, line);
    if (on_line.len == 0) return found[0..0];
    const buffer = &text_view.file.buffer;
    if (line >= buffer.lineCount()) return found[0..0];
    const line_start = buffer.lineStart(line);
    const text = buffer.read(line_start, buffer.lineEnd(line)) catch return found[0..0];
    var count: usize = 0;
    for (on_line) |site| {
        if (count == found.len) break;
        const name = code_index.Index.calledName(index.calls.items[site.call]);
        const offset = findCalledName(text, name) orelse continue;
        const call: FoundCall = .{ .site = site, .start = line_start + offset, .end = line_start + offset + name.len };
        // Two sites can be the same call (one name, a few functions it might be).
        const is_repeat = for (found[0..count]) |earlier| {
            if (earlier.start == call.start) break true;
        } else false;
        if (is_repeat) continue;
        found[count] = call;
        count += 1;
    }
    return found[0..count];
}

/// Where `name` is called on a line: the name followed by "(", as a whole word. Null if
/// it isn't there.
pub fn findCalledName(text: []const u8, name: []const u8) ?usize {
    if (name.len == 0) return null;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| {
        from = at + 1;
        const before_ok = at == 0 or !isNameCharacter(text[at - 1]);
        var after = at + name.len;
        while (after < text.len and text[after] == ' ') after += 1;
        if (before_ok and after < text.len and text[after] == '(') return at;
    }
    return null;
}

fn isNameCharacter(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_';
}

/// Where the dot of a line's `slot`th call is on screen, as the text view was last drawn:
/// just after the line's last character, in the middle of its (last) row. A long line's
/// dots stay inside the right edge. Not visible when the line's scrolled away.
pub fn dotPoint(text_view: *TextView, line: usize, slot: usize) struct { x: f32, y: f32, is_visible: bool } {
    const line_end = text_view.file.buffer.lineEnd(line);
    const row = text_view.rowMiddleY(line_end);
    const end_x = text_view.screenXOf(line_end);
    const x = end_x + dot_gap + @as(f32, @floatFromInt(slot)) * dot_spacing;
    const right = text_view.textRightEdge() - dot_reach;
    return .{ .x = @min(x, right), .y = row.y, .is_visible = row.is_visible and end_x >= text_view.textVisibleLeft() };
}

/// A dot on screen.
pub const Dot = struct {
    call: FoundCall,
    x: f32,
    y: f32,
    is_linked: bool,
};

/// The dots for the calls on screen.
pub fn dotsFor(index: *code_index.Index, text_view: *TextView, links: []const CallLink, pane: *const Pane, out: *[max_dots]Dot) []Dot {
    if (!text_view.hasBeenDrawn()) return out[0..0];
    const file = index.fileAt(text_view.path()) orelse return out[0..0];
    const sites = index.callSitesIn(file);
    if (sites.len == 0) return out[0..0];
    const buffer = &text_view.file.buffer;
    const lines = text_view.visibleLines();
    var count: usize = 0;
    var found: [max_calls_per_line]FoundCall = undefined;
    var line = lines.first;
    while (line <= lines.last) : (line += 1) {
        for (callsOnLine(index, sites, text_view, line, &found), 0..) |call, slot| {
            if (count == out.len) return out[0..count];
            const point = dotPoint(text_view, line, slot);
            if (!point.is_visible) continue;
            const is_linked = for (links) |link| {
                if (link.source == pane and buffer.markerPosition(link.anchor) == call.start) break true;
            } else false;
            out[count] = .{ .call = call, .x = point.x, .y = point.y, .is_linked = is_linked };
            count += 1;
        }
    }
    return out[0..count];
}

/// The dot under the mouse, if any (the nearest, if a few are close).
pub fn dotAt(dots: []const Dot, mouse: kit.Mouse) ?usize {
    if (!mouse.is_in_window) return null;
    var nearest: ?usize = null;
    var nearest_distance: f32 = dot_reach;
    for (dots, 0..) |dot, index| {
        const distance = @max(@abs(mouse.x_in_points - dot.x), @abs(mouse.y_in_points - dot.y));
        if (distance <= nearest_distance) {
            nearest = index;
            nearest_distance = distance;
        }
    }
    return nearest;
}

pub fn drawDots(renderer: *kit.Renderer, dots: []const Dot, hovered: ?usize) void {
    for (dots, 0..) |dot, index| {
        const is_hovered = hovered == index;
        const radius: f32 = if (is_hovered) dot_radius + 1 else dot_radius;
        const fill = if (dot.is_linked or is_hovered) theme.call_link else theme.background;
        const border = if (dot.is_linked or is_hovered) theme.call_link else theme.call_circle;
        renderer.drawRect(.{ .x = dot.x - radius, .y = dot.y - radius, .width = 2 * radius, .height = 2 * radius }, .{
            .fill_color = fill,
            .corner_radii = @splat(radius),
            .border_width = 1.2,
            .border_color = border,
        });
    }
}

/// Underlines a call's name (Cmd over it: it can be clicked).
pub fn drawUnderline(renderer: *kit.Renderer, text_view: *TextView, call: FoundCall) void {
    const spot = text_view.rowMiddleY(call.start);
    if (!spot.is_visible) return;
    const left = text_view.screenXOf(call.start);
    const right = text_view.screenXOf(call.end);
    const y = @round(spot.y + text_view.font.line_height_in_points / 2 - 3);
    renderer.drawRect(.{ .x = left, .y = y, .width = right - left, .height = 1 }, .{ .fill_color = theme.call_link });
}

/// The line from a call's dot to its box's left edge: in the link colour while it's
/// active (its box selected, or its dot under the mouse), grey otherwise; fainter while
/// either end is out of view.
pub fn drawLink(renderer: *kit.Renderer, from_x: f32, from_y: f32, to_x: f32, to_y: f32, is_active: bool, both_in_view: bool) void {
    // Solid, mixed with the background rather than see-through: the curve is many short
    // pieces, and see-through pieces show darker dots where their ends overlap.
    const full = if (is_active) theme.call_link else theme.graph_edge_lit;
    const color = mix(theme.background, full, if (!both_in_view) 0.35 else if (is_active) 0.9 else 0.6);
    drawCurveOfThickness(renderer, from_x + 4, from_y, to_x - 3, to_y, 1.5, color);
    renderer.drawRect(.{ .x = to_x - 3, .y = to_y - 3, .width = 6, .height = 6 }, .{ .fill_color = color, .corner_radii = @splat(3) });
}

/// `from` `amount` of the way to `to`, solid.
fn mix(from: kit.Color, to: kit.Color, amount: f32) kit.Color {
    return .{ from[0] + (to[0] - from[0]) * amount, from[1] + (to[1] - from[1]) * amount, from[2] + (to[2] - from[2]) * amount, 1 };
}

// ---- The editor's links (moved from editor.zig) ----

/// A circle clicked (every call on its line) or a call Cmd-clicked (just the one at
/// `position`), to open at the end of the frame.
pub const CallOpen = struct { pane: *Pane, line: usize, position: ?usize };
/// A box double-clicked (or RET) in a graph beside a file: its function, to open there.
pub const GraphOpen = struct { graph_pane: *Pane, function: usize };
/// After that: the function's calls, to link once its file's view has been drawn.
pub const FunctionCalls = struct {
    source: *Pane,
    source_buffer: *OpenBuffer,
    graph_pane: *Pane,
    graph_buffer: *OpenBuffer,
    first_line: usize,
    last_line: usize,
    frames_waited: u8 = 0,
};
/// A call dot under the mouse: which call, and where the dot is.
pub const CallHover = struct { pane: *Pane, index: *code_index.Index, call: FoundCall, x: f32, y: f32 };
/// Resting on a call dot: how long, and once it's long enough, the function's card. It's
/// drawn by a graph of its own (never shown), so it's the very card a graph's popover
/// shows; the graph holds the index while the card shows code from it.
pub const CallPreview = struct {
    pane: *Pane,
    call_start: usize,
    graph: GraphView,
    function: usize,
    dot_x: f32,
    dot_y: f32,
    seconds: f32 = 0,
    size: ?[2]f32 = null,
    rect: kit.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
};
/// The graph pane a file's calls open in.
pub const LinkedGraph = struct { pane: *Pane, buffer: *OpenBuffer, is_new: bool };
/// How many of a function's calls get boxes when it's opened from a graph.
const max_linked_calls = 24;


/// Calls linked to their boxes in a graph beside the file, and what's happening with them
/// this frame: the dot under the mouse, the preview of its function, and clicks waiting
/// to be acted on at the end of the frame. The editor holds one and calls it as it draws.
pub const CallLinks = struct {
    links: std.ArrayList(CallLink) = .empty,
    /// Clicks on calls and on linked boxes, acted on at the end of the frame.
    pending_open: ?CallOpen = null,
    /// One that opened a new graph pane: its boxes go in next frame.
    deferred_open: ?CallOpen = null,
    pending_graph_open: ?GraphOpen = null,
    pending_function_calls: ?FunctionCalls = null,
    /// The call dot under the mouse this frame (set while drawing the panes), and the
    /// preview of its function's code, shown once the mouse has rested there.
    hover: ?CallHover = null,
    preview: ?CallPreview = null,
    /// Where the minimaps were drawn this frame, for drawing the lines over them.
    minimap_areas: [16]kit.Rect = undefined,
    minimap_area_count: usize = 0,

    /// Whether call links were on last frame, to notice them being turned off (by M-x,
    /// set-setting or the config file alike).
    was_enabled: bool = false,

    /// Once a frame: if call links have just been turned off, everything to do with them goes.
    pub fn followSetting(self: *CallLinks, editor: *Editor) void {
        const is_enabled = editor.settings.get(enabled);
        if (self.was_enabled and !is_enabled) self.shutDown(editor);
        self.was_enabled = is_enabled;
    }

    /// Drops every link, the preview and anything waiting, and closes the graphs links
    /// opened (their panes, then their buffers).
    pub fn shutDown(self: *CallLinks, editor: *Editor) void {
        self.links.clearRetainingCapacity();
        self.closeCallPreview();
        self.hover = null;
        self.pending_open = null;
        self.deferred_open = null;
        self.pending_graph_open = null;
        self.pending_function_calls = null;
        editor.closeLinkedGraphs();
    }

    pub fn deinit(self: *CallLinks, editor: *Editor) void {
        self.links.deinit(editor.allocator);
        self.closeCallPreview();
    }

    /// Drops the links whose file or graph has gone (a pane closed, or shows something
    /// else) or whose box was taken out of the graph. Checked before anything's looked at
    /// through them: their panes and buffers are pointers.
    pub fn pruneCallLinks(self: *CallLinks, editor: *Editor) void {
        if (self.links.items.len == 0) return;
        var list = editor.allPanes();
        defer list.deinit(editor.allocator);
        var index = self.links.items.len;
        while (index > 0) {
            index -= 1;
            if (!isLive(editor, self.links.items[index], list.items)) self.dropCallLink(editor, index);
        }
    }

    pub fn isLive(editor: *const Editor, link: CallLink, pane_list: []const *Pane) bool {
        if (std.mem.indexOfScalar(*Pane, pane_list, link.source) == null) return false;
        if (std.mem.indexOfScalar(*Pane, pane_list, link.graph) == null) return false;
        if (!editor.isOpenBuffer(link.source_buffer) or !editor.isOpenBuffer(link.graph_buffer)) return false;
        if (link.source.shows != link.source_buffer or link.source.text_view == null) return false;
        if (link.graph.shows != link.graph_buffer or link.graph_buffer.view != .graph) return false;
        return link.graph_buffer.view.graph.showsFunction(link.function);
    }

    pub fn dropCallLink(self: *CallLinks, editor: *Editor, index: usize) void {
        const link = self.links.orderedRemove(index);
        if (editor.isOpenBuffer(link.source_buffer) and link.source_buffer.view == .text) link.source_buffer.view.text.buffer.removeMarker(link.anchor);
    }

    pub fn dropCallLinksTo(self: *CallLinks, editor: *Editor, graph_pane: *const Pane) void {
        var index = self.links.items.len;
        while (index > 0) {
            index -= 1;
            if (self.links.items[index].graph == graph_pane) self.dropCallLink(editor, index);
        }
    }

    /// The lines from calls to their boxes: the quiet ones (grey) before the panes, so
    /// they're behind the text and the boxes; the active ones (a box selected, or a dot
    /// under the mouse) after, over everything.
    pub fn drawCallLinks(self: *CallLinks, editor: *Editor, renderer: *kit.Renderer, clip: kit.Rect, which: enum { quiet, active }) void {
        if (self.links.items.len == 0) return;
        renderer.setClip(clip);
        defer renderer.setClip(null);
        for (self.links.items) |link| {
            const text_view = if (link.source.text_view) |*view| view else continue;
            if (!text_view.hasBeenDrawn()) continue;
            const graph_view = &link.graph_buffer.view.graph;
            const position = text_view.file.buffer.markerPosition(link.anchor);
            const is_hovered = if (self.hover) |hover| hover.pane == link.source and hover.call.start == position else false;
            const is_active = is_hovered or graph_view.isFunctionSelected(link.function);
            if (is_active != (which == .active)) continue;
            const line = text_view.file.buffer.lineOf(position);
            const from = dotPoint(text_view, line, slotOfCall(editor, text_view, line, position));
            const to = graph_view.linkPoint(link.function, editor.code_font) orelse continue;
            drawLink(renderer, from.x, from.y, to.x, to.y, is_active, from.is_visible and to.is_inside);
        }
    }

    /// Which of its line's dots a call has (its place among the line's calls).
    pub fn slotOfCall(editor: *Editor, text_view: *TextView, line: usize, position: usize) usize {
        const index = editor.projectIndexFor(text_view) orelse return 0;
        const file = index.fileAt(text_view.path()) orelse return 0;
        var found: [max_calls_per_line]FoundCall = undefined;
        for (callsOnLine(index, index.callSitesIn(file), text_view, line, &found), 0..) |call, slot| {
            if (call.start == position) return slot;
        }
        return 0;
    }

    /// Resting the mouse on a call's dot for a moment shows the code of the function it
    /// calls, under the dot. It stays while the mouse is on the dot or the preview.
    pub fn updateCallPreview(self: *CallLinks, editor: *Editor, renderer: *kit.Renderer, panes_area: kit.Rect, mouse: kit.Mouse, seconds: f32) void {
        if (self.preview) |*shown| {
            const is_same = if (self.hover) |hover| hover.pane == shown.pane and hover.call.start == shown.call_start else false;
            const over_preview = shown.size != null and mouse.isOver(shown.rect);
            if (!is_same and !over_preview) self.closeCallPreview();
        }
        if (self.preview == null) if (self.hover) |hover| {
            const targets = hover.index.calls.items[hover.call.site.call].targets;
            if (targets.len > 0) if (GraphView.initLinked(editor.allocator, hover.index)) |graph| {
                self.preview = .{
                    .pane = hover.pane,
                    .call_start = hover.call.start,
                    .graph = graph,
                    .function = targets[0],
                    .dot_x = hover.x,
                    .dot_y = hover.y,
                };
            } else |_| {};
        };
        const shown = &(self.preview orelse return);
        if (self.hover) |hover| {
            shown.dot_x = hover.x;
            shown.dot_y = hover.y;
        }
        shown.seconds += seconds;
        if (shown.seconds < preview_delay_seconds) return;
        if (shown.size == null) shown.size = shown.graph.cardSize(shown.function, editor.code_font, editor.title_font) catch return;
        // Under the dot's row (or above it, if there's no room below), starting a little
        // left of the dot; inside the panes.
        const width, const height = shown.size.?;
        const line_height = editor.code_font.line_height_in_points;
        const gap = 4;
        const below = shown.dot_y + line_height / 2 + gap;
        const above = shown.dot_y - line_height / 2 - gap - height;
        const top = if (below + height <= panes_area.y + panes_area.height or above < panes_area.y) below else above;
        const left = std.math.clamp(shown.dot_x - 24, panes_area.x + 4, @max(panes_area.x + 4, panes_area.x + panes_area.width - width - 4));
        shown.rect = .{ .x = @round(left), .y = @round(top), .width = width, .height = height };
        shown.graph.drawCard(renderer, shown.function, shown.rect, panes_area, editor.code_font, editor.title_font);
    }

    pub fn closeCallPreview(self: *CallLinks) void {
        const shown = &(self.preview orelse return);
        shown.graph.deinit();
        self.preview = null;
    }

    /// The call into the project at `position` (on its name), if there is one.
    pub fn callAt(index: *code_index.Index, text_view: *TextView, position: usize) ?FoundCall {
        const file = index.fileAt(text_view.path()) orelse return null;
        var found: [max_calls_per_line]FoundCall = undefined;
        for (callsOnLine(index, index.callSitesIn(file), text_view, text_view.file.buffer.lineOf(position), &found)) |call| {
            if (position >= call.start and position <= call.end) return call;
        }
        return null;
    }

    /// Opens the calls a click was for in the graph beside the file (making one, to the
    /// right, if there isn't one): a box for each function called, joined to its call.
    pub fn openCalls(self: *CallLinks, editor: *Editor, request: CallOpen) !void {
        if (!editor.isInLayout(request.pane)) return;
        const text_view = if (request.pane.text_view) |*view| view else return;
        const index = editor.projectIndexFor(text_view) orelse return editor.showMessage("Still reading the project's code", .{});
        const file = index.fileAt(text_view.path()) orelse return;
        var found_buffer: [max_calls_per_line]FoundCall = undefined;
        var chosen: [max_calls_per_line]FoundCall = undefined;
        var chosen_count: usize = 0;
        for (callsOnLine(index, index.callSitesIn(file), text_view, request.line, &found_buffer)) |call| {
            if (request.position) |position| if (position < call.start or position > call.end) continue;
            chosen[chosen_count] = call;
            chosen_count += 1;
        }
        if (chosen_count == 0) return editor.showMessage("Nothing here the project's index can follow", .{});
        const graph = try self.linkedGraphBeside(editor, request.pane, index);
        // A new pane narrows the file's, whose lines can wrap differently: the boxes go
        // in next frame, once it's been drawn at its new width.
        if (graph.is_new) {
            self.deferred_open = request;
            return;
        }
        for (chosen[0..chosen_count]) |call| _ = try self.linkCall(editor, request.pane, text_view, index, call, graph, true);
    }

    /// The graph a file's calls open in: the one they already go to, a linked graph in
    /// the pane to the right, or a new one in a new pane to the right.
    pub fn linkedGraphBeside(self: *CallLinks, editor: *Editor, source: *Pane, index: *code_index.Index) !LinkedGraph {
        for (self.links.items) |link| {
            if (link.source == source) return .{ .pane = link.graph, .buffer = link.graph_buffer, .is_new = false };
        }
        if (panes.paneBeside(editor.allocator, editor.layout, source, .right)) |right| {
            if (right.shows.view == .graph and right.shows.view.graph.is_linked) return .{ .pane = right, .buffer = right.shows, .is_new = false };
        }
        const graph_buffer = try editor.createBuffer(.{ .graph = try GraphView.initLinked(editor.allocator, index) });
        editor.useGraphSettings(&graph_buffer.view.graph, true);
        editor.selectPane(source);
        try editor.splitSelectedPane(.side_by_side);
        const right = panes.paneBeside(editor.allocator, editor.layout, source, .right) orelse return error.NoRoomForTheGraph;
        try right.show(graph_buffer, editor.code_font);
        // The file stays the selected pane, and its buffer the most recent.
        editor.selectPane(right);
        editor.selectPane(source);
        return .{ .pane = right, .buffer = graph_buffer, .is_new = true };
    }

    /// Brings the functions `call` leads to into `graph`, each with its top level with
    /// the call, and joins each to it. Returns how many.
    pub fn linkCall(self: *CallLinks, editor: *Editor, source: *Pane, text_view: *TextView, index: *code_index.Index, call: FoundCall, graph: LinkedGraph, is_open: bool) !usize {
        const graph_view = &graph.buffer.view.graph;
        const graph_index = graph_view.index orelse return 0;
        // A new pane hasn't been drawn yet, but it's beside the file: its top is the
        // file's.
        const area_top = if (graph.is_new) text_view.last_area.y else graph_view.last_area.y;
        const header_middle = editor.code_font.line_height_in_points / 2 + 4;
        // Level with the call's dot, so the line from it leaves flat.
        const call_line = text_view.file.buffer.lineOf(call.start);
        const canvas_y = graph_view.canvasYAt(dotPoint(text_view, call_line, 0).y, area_top) - header_middle;
        var count: usize = 0;
        for (index.calls.items[call.site.call].targets) |target| {
            // The graph may be reading an older index than the editor's latest.
            const function = if (graph_index == index) target else sameFunctionIn(index, target, graph_index) orelse continue;
            _ = try graph_view.showLinked(function, canvas_y, is_open);
            count += 1;
            if (self.hasCallLink(source, call.start, function)) continue;
            const anchor = try text_view.file.buffer.addMarker(call.start);
            errdefer text_view.file.buffer.removeMarker(anchor);
            try self.links.append(editor.allocator, .{
                .source = source,
                .source_buffer = source.shows,
                .graph = graph.pane,
                .graph_buffer = graph.buffer,
                .anchor = anchor,
                .function = function,
            });
        }
        return count;
    }

    pub fn hasCallLink(self: *const CallLinks, source: *const Pane, position: usize, function: usize) bool {
        for (self.links.items) |link| {
            if (link.source != source or link.function != function) continue;
            if (link.source_buffer.view.text.buffer.markerPosition(link.anchor) == position) return true;
        }
        return false;
    }

    pub fn sameFunctionIn(from: *const code_index.Index, function: usize, to: *const code_index.Index) ?usize {
        const found = from.functions.items[function];
        return to.findFunction(from.files.items[found.file].path, from.typeNameOf(function), found.name);
    }

    /// A box double-clicked in a graph beside a file: its function opens in the file's
    /// pane (M-, comes back), and the graph starts over with that function's calls.
    pub fn openFromGraph(self: *CallLinks, editor: *Editor, request: GraphOpen) !void {
        if (!editor.isInLayout(request.graph_pane) or request.graph_pane.shows.view != .graph) return;
        const graph_buffer = request.graph_pane.shows;
        const graph_view = &graph_buffer.view.graph;
        const index = graph_view.index orelse return;
        const source = for (self.links.items) |link| {
            if (link.graph == request.graph_pane) break link.source;
        } else panes.paneBeside(editor.allocator, editor.layout, request.graph_pane, .left) orelse return editor.showMessage("No pane on the left to open it in", .{});
        const function = index.functions.items[request.function];
        const path = try index.pathOf(editor.allocator, request.function);
        defer editor.allocator.free(path);
        const from_buffer = source.shows;
        const from_position = if (source.text_view) |*view| view.cursor() else 0;
        const visible_height = if (source.text_view) |*view| view.visible_height_in_points else editor.main_area_height;
        editor.selectPane(source);
        try editor.openPath(path, null);
        const view = editor.mainTextView() orelse return;
        if (view.visible_height_in_points == 0) view.visible_height_in_points = visible_height;
        const buffer = &view.file.buffer;
        const line = @min(function.first_line, buffer.lineCount() - 1);
        view.goToPosition(buffer.lineStart(line));
        view.flashLine(line);
        view.showLineNearTop(line);
        if (editor.definition_jumps.items.len == editor_module.max_definition_jumps) _ = editor.definition_jumps.orderedRemove(0);
        try editor.definition_jumps.append(editor.allocator, .{ .from_pane = source, .from_buffer = from_buffer, .from_position = from_position, .to_pane = source, .to_buffer = source.shows });
        self.dropCallLinksTo(editor, request.graph_pane);
        graph_view.clearLinked();
        self.pending_function_calls = .{
            .source = source,
            .source_buffer = source.shows,
            .graph_pane = request.graph_pane,
            .graph_buffer = graph_buffer,
            .first_line = function.first_line,
            .last_line = function.last_line,
        };
    }

    /// Links every call in a function (closed boxes, so more fit), once its file's view
    /// has been drawn where it now is. False until then.
    pub fn linkFunctionCalls(self: *CallLinks, editor: *Editor, request: FunctionCalls) !bool {
        if (!editor.isInLayout(request.source) or !editor.isInLayout(request.graph_pane)) return true;
        if (request.source.shows != request.source_buffer or request.graph_pane.shows != request.graph_buffer) return true;
        const text_view = if (request.source.text_view) |*view| view else return true;
        if (!text_view.hasBeenDrawn()) return false;
        // Again, now its rows are known (wrapping lines changes them on the first draw).
        text_view.showLineNearTop(request.first_line);
        const index = editor.projectIndexFor(text_view) orelse return true;
        const file = index.fileAt(text_view.path()) orelse return true;
        const sites = index.callSitesIn(file);
        const graph: LinkedGraph = .{ .pane = request.graph_pane, .buffer = request.graph_buffer, .is_new = false };
        var found: [max_calls_per_line]FoundCall = undefined;
        var count: usize = 0;
        var line = request.first_line;
        while (line <= request.last_line and count < max_linked_calls) : (line += 1) {
            for (callsOnLine(index, sites, text_view, line, &found)) |call| count += try self.linkCall(editor, request.source, text_view, index, call, graph, false);
        }
        return true;
    }

    // ---- Go to definition (see definitions.zig) ----

};

/// How long the mouse rests on a dot before its function's code shows.
pub const preview_delay_seconds = 0.5;

test "a call's name is found where it's called, as a whole word" {
    try std.testing.expectEqual(@as(?usize, 13), findCalledName("    try self.insert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    self.reinsert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    const insert = 1;", "insert"));
    try std.testing.expectEqual(@as(?usize, 16), findCalledName("    x.insert; y.insert (b);", "insert"));
}
