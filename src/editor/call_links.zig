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

/// How long the mouse rests on a dot before its function's code shows.
pub const preview_delay_seconds = 0.5;

test "a call's name is found where it's called, as a whole word" {
    try std.testing.expectEqual(@as(?usize, 13), findCalledName("    try self.insert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    self.reinsert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    const insert = 1;", "insert"));
    try std.testing.expectEqual(@as(?usize, 16), findCalledName("    x.insert; y.insert (b);", "insert"));
}
