//! Calls, linked to a graph beside the file. A Zig file's lines that make calls into the
//! project get a small circle at the right edge; clicking one (or Cmd-clicking the call)
//! opens a graph to the right with a box for each function called, level with the call,
//! and a line from the call to its box:
//!
//!   ┌ buffer.zig ───────────────────────────┬ graph ─────────────────────────┐
//!   │ pub fn replace(self, start, end, …) { │                                │
//!   │     try self.updateLineStarts(…);   ● ──────╮ ┌ Buffer.updateLineStarts ┐│
//!   │     self.text.delete(start, end);   ○ │     ╰─│ fn updateLineStarts(…)  ││
//!   │     try self.text.insert(…);        ○ │       └─────────────────────────┘│
//!
//! Double-clicking a box (or RET on it) opens its function in the file's pane, and the
//! graph starts over with that function's calls. This file has the pieces that don't need
//! the editor: finding the calls on a line, and drawing the circles and lines. The editor
//! (editor.zig) keeps the links and decides what a click does.

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const code_index = @import("code_index.zig");
const TextView = @import("text_view.zig").TextView;
const Marker = @import("buffer.zig").Marker;
const panes = @import("panes.zig");
const Pane = panes.Pane;
const OpenBuffer = @import("editor.zig").OpenBuffer;
const drawCurveOfThickness = @import("graph_view.zig").drawCurveOfThickness;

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
/// How many circles one pane draws (one per line on screen with calls).
pub const max_circles = 200;
/// How far in from the text's right edge the circles sit, how big they are, and how near
/// a click has to be.
pub const circle_inset = 9;
const circle_radius = 3.5;
const circle_reach = 8;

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
        found[count] = .{ .site = site, .start = line_start + offset, .end = line_start + offset + name.len };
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

/// A circle beside a line with calls.
pub const Circle = struct {
    line: usize,
    y: f32,
    is_linked: bool,
};

/// The circles for the lines on screen, as the text view was last drawn.
pub fn circlesFor(index: *code_index.Index, text_view: *TextView, links: []const CallLink, pane: *const Pane, out: *[max_circles]Circle) []Circle {
    if (!text_view.hasBeenDrawn()) return out[0..0];
    const file = index.fileAt(text_view.path()) orelse return out[0..0];
    const sites = index.callSitesIn(file);
    if (sites.len == 0) return out[0..0];
    const buffer = &text_view.file.buffer;
    const lines = text_view.visibleLines();
    var count: usize = 0;
    var found: [max_calls_per_line]FoundCall = undefined;
    var line = lines.first;
    while (line <= lines.last and count < out.len) : (line += 1) {
        if (callsOnLine(index, sites, text_view, line, &found).len == 0) continue;
        const spot = text_view.rowMiddleY(buffer.lineStart(line));
        if (!spot.is_visible) continue;
        var is_linked = false;
        for (links) |link| {
            if (link.source == pane and buffer.lineOf(buffer.markerPosition(link.anchor)) == line) is_linked = true;
        }
        out[count] = .{ .line = line, .y = spot.y, .is_linked = is_linked };
        count += 1;
    }
    return out[0..count];
}

/// The circle under the mouse, if any.
pub fn circleAt(circles: []const Circle, text_view: *const TextView, mouse: kit.Mouse) ?usize {
    if (!mouse.is_in_window) return null;
    const x = text_view.textRightEdge() - circle_inset;
    for (circles, 0..) |circle, index| {
        if (@abs(mouse.x_in_points - x) <= circle_reach and @abs(mouse.y_in_points - circle.y) <= circle_reach) return index;
    }
    return null;
}

pub fn drawCircles(renderer: *kit.Renderer, circles: []const Circle, text_view: *const TextView, hovered: ?usize) void {
    const x = text_view.textRightEdge() - circle_inset;
    for (circles, 0..) |circle, index| {
        const is_hovered = hovered == index;
        const radius: f32 = if (is_hovered) circle_radius + 1 else circle_radius;
        const fill = if (circle.is_linked) theme.call_link else theme.background;
        const border = if (circle.is_linked or is_hovered) theme.call_link else theme.call_circle;
        renderer.drawRect(.{ .x = x - radius, .y = circle.y - radius, .width = 2 * radius, .height = 2 * radius }, .{
            .fill_color = fill,
            .corner_radii = @splat(radius),
            .border_width = 1.3,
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

/// The line from a call to its box: from beside the call, at the text's right edge, to the
/// box's left edge. Faint while either end is out of view.
pub fn drawLink(renderer: *kit.Renderer, from_x: f32, from_y: f32, to_x: f32, to_y: f32, both_in_view: bool) void {
    var color = theme.call_link;
    color[3] = if (both_in_view) 0.85 else 0.3;
    drawCurveOfThickness(renderer, from_x, from_y, to_x - 3, to_y, 1.5, color);
    renderer.drawRect(.{ .x = to_x - 3, .y = to_y - 3, .width = 6, .height = 6 }, .{ .fill_color = color, .corner_radii = @splat(3) });
}

test "a call's name is found where it's called, as a whole word" {
    try std.testing.expectEqual(@as(?usize, 13), findCalledName("    try self.insert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    self.reinsert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    const insert = 1;", "insert"));
    try std.testing.expectEqual(@as(?usize, 16), findCalledName("    x.insert; y.insert (b);", "insert"));
}
