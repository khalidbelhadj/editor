//! Calls, linked to a graph beside the file. In a Zig file, each call into the project
//! has a small dot where its name ends, just before the "(". Resting the mouse on a dot
//! for half a second shows the function's code; clicking it (or Cmd-clicking the call)
//! opens a graph to the right with a box for the function, level with the call, and a
//! line from the dot to the box:
//!
//!   ┌ buffer.zig ───────────────────────────┬ graph ─────────────────────────┐
//!   │ pub fn replace(self, start, end, …) { │                                │
//!   │     try self.updateLineStarts•(…); ───────────╮ ┌ Buffer.updateLineStarts ┐│
//!   │     self.text.delete°(start, end);    │       ╰─│ fn updateLineStarts(…)  ││
//!   │     try self.text.insert°(…);         │         └─────────────────────────┘│
//!
//! Double-clicking a box (or RET on it) opens its function in the file's pane, and the
//! graph starts over with that function's calls. This file has the pieces that don't need
//! the editor: finding calls on a line, and drawing the dots, lines and previews. The
//! editor (editor.zig) keeps the links and decides what a click does.

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const code_index = @import("code_index.zig");
const syntax = @import("syntax.zig");
const text_view_module = @import("text_view.zig");
const TextView = text_view_module.TextView;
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
    /// How long the name is: its dot is where it ends.
    name_length: usize,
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
/// A dot's size, how far above the row's middle it sits (up by the top of the "(", out
/// of the letters' way), and how near the mouse has to be.
const dot_radius = 2.5;
pub const dot_rise = 5;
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

/// Where a call's dot is on screen, as the text view was last drawn: where its name ends,
/// raised a little. Not visible when it's scrolled away (up, down or sideways).
pub fn dotPoint(text_view: *TextView, name_end: usize) struct { x: f32, y: f32, is_visible: bool } {
    const row = text_view.rowMiddleY(name_end);
    const x = text_view.screenXOf(name_end);
    const left = text_view.textVisibleLeft();
    const right = text_view.textRightEdge();
    const clamped_x = std.math.clamp(x, left, right);
    return .{ .x = clamped_x, .y = row.y - dot_rise, .is_visible = row.is_visible and clamped_x == x };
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
        for (callsOnLine(index, sites, text_view, line, &found)) |call| {
            if (count == out.len) return out[0..count];
            const point = dotPoint(text_view, call.end);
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

/// The line from a call's dot to its box's left edge. Faint while either end is out of
/// view.
pub fn drawLink(renderer: *kit.Renderer, from_x: f32, from_y: f32, to_x: f32, to_y: f32, both_in_view: bool) void {
    // Solid, mixed with the background rather than see-through: the curve is many short
    // pieces, and see-through pieces show darker dots where their ends overlap.
    const color = mix(theme.background, theme.call_link, if (both_in_view) 0.85 else 0.35);
    drawCurveOfThickness(renderer, from_x, from_y, to_x - 3, to_y, 1.5, color);
    renderer.drawRect(.{ .x = to_x - 3, .y = to_y - 3, .width = 6, .height = 6 }, .{ .fill_color = color, .corner_radii = @splat(3) });
}

/// `from` `amount` of the way to `to`, solid.
fn mix(from: kit.Color, to: kit.Color, amount: f32) kit.Color {
    return .{ from[0] + (to[0] - from[0]) * amount, from[1] + (to[1] - from[1]) * amount, from[2] + (to[2] - from[2]) * amount, 1 };
}

// ---- Preview ----

/// How long the mouse rests on a dot before its function's code shows.
pub const preview_delay_seconds = 0.5;
/// How many lines of the function show, and how wide the preview gets at most.
const preview_max_lines = 18;
const preview_max_width = 640;
const preview_padding = 8;

/// A function's code, for the preview: its lines (taken out of the index's copy of the
/// file, so they last as long as the index is held), and the colour of every byte.
pub const Preview = struct {
    title: []const u8,
    file_name: []const u8,
    /// The function's text, from its first line to the last line shown, and the
    /// colours of its bytes (null without the grammar).
    source: []const u8,
    kinds: ?[]syntax.TokenKind,
    /// Lines past those shown.
    more_lines: usize,
    /// Indentation taken off every line, so a method sits at the left.
    indent: usize,

    pub fn init(allocator: std.mem.Allocator, index: *const code_index.Index, function_id: usize, title_buffer: []u8) Preview {
        const function = index.functions.items[function_id];
        const file = index.files.items[function.file];
        const last_shown = @min(function.last_line, function.first_line + preview_max_lines - 1);
        const start = file.line_starts[function.first_line];
        const end = if (last_shown + 1 < file.line_starts.len) file.line_starts[last_shown + 1] - 1 else file.text.len;
        const source = file.text[start..end];
        const title = if (index.typeNameOf(function_id)) |type_name|
            std.fmt.bufPrint(title_buffer, "{s}.{s}", .{ type_name, function.name }) catch function.name
        else
            function.name;
        return .{
            .title = title,
            .file_name = file.path[if (std.mem.lastIndexOfScalar(u8, file.path, '/')) |slash| slash + 1 else 0..],
            .source = source,
            .kinds = @import("syntax_tree.zig").highlightText(allocator, .zig, source),
            .more_lines = function.last_line - last_shown,
            .indent = indentation(source),
        };
    }

    pub fn deinit(self: *Preview, allocator: std.mem.Allocator) void {
        if (self.kinds) |kinds| allocator.free(kinds);
    }

    /// How big it is drawn with `font`.
    pub fn size(self: *const Preview, font: *const kit.Font) [2]f32 {
        const line_height = font.line_height_in_points;
        var widest = font.measureLineWidth(self.title) + 2 * font.measureLineWidth("m") + font.measureLineWidth(self.file_name);
        var lines = std.mem.splitScalar(u8, self.source, '\n');
        var count: f32 = 0;
        while (lines.next()) |line| {
            widest = @max(widest, font.measureLineWidth(line[@min(self.indent, line.len)..]));
            count += 1;
        }
        if (self.more_lines > 0) count += 1;
        return .{ @min(widest + 2 * preview_padding, preview_max_width), (count + 1) * line_height + 3 * preview_padding };
    }

    pub fn draw(self: *const Preview, renderer: *kit.Renderer, font: *const kit.Font, rect: kit.Rect) void {
        const line_height = font.line_height_in_points;
        renderer.drawShadow(rect, @splat(6), 12, 4, .{ 0, 0, 0, 0.45 });
        renderer.drawRect(rect, .{ .fill_color = theme.graph_node_background, .corner_radii = @splat(6), .border_width = 1, .border_color = theme.graph_edge_lit });
        renderer.setClip(.{ .x = rect.x + 1, .y = rect.y + 1, .width = rect.width - 2, .height = rect.height - 2 });
        const left = rect.x + preview_padding;
        var y = rect.y + preview_padding;
        renderer.drawText(font, self.title, left, y, theme.call_link);
        const file_width = font.measureLineWidth(self.file_name);
        renderer.drawText(font, self.file_name, rect.x + rect.width - preview_padding - file_width, y, theme.line_number_current);
        y += line_height + preview_padding / 2;
        renderer.drawRect(.{ .x = rect.x, .y = y, .width = rect.width, .height = 1 }, .{ .fill_color = theme.graph_node_border });
        y += preview_padding / 2;
        var line_start: usize = 0;
        while (line_start <= self.source.len) {
            const line_end = std.mem.indexOfScalarPos(u8, self.source, line_start, '\n') orelse self.source.len;
            const from = line_start + @min(self.indent, line_end - line_start);
            self.drawLine(renderer, font, from, line_end, left, y);
            y += line_height;
            line_start = line_end + 1;
        }
        if (self.more_lines > 0) {
            var buffer: [48]u8 = undefined;
            const note = std.fmt.bufPrint(&buffer, "… {d} more line{s}", .{ self.more_lines, if (self.more_lines == 1) "" else "s" }) catch "…";
            renderer.drawText(font, note, left, y, theme.line_number_current);
        }
        renderer.setClip(null);
    }

    /// One line, in runs of one colour each.
    fn drawLine(self: *const Preview, renderer: *kit.Renderer, font: *const kit.Font, from: usize, to: usize, left: f32, y: f32) void {
        const kinds = self.kinds orelse return renderer.drawText(font, self.source[from..to], left, y, text_view_module.colorFor(.plain));
        var x = left;
        var run_start = from;
        while (run_start < to) {
            var run_end = run_start + 1;
            while (run_end < to and kinds[run_end] == kinds[run_start]) run_end += 1;
            const run = self.source[run_start..run_end];
            renderer.drawText(font, run, x, y, text_view_module.colorFor(kinds[run_start]));
            x += font.measureLineWidth(run);
            run_start = run_end;
        }
    }
};

/// The least indentation of the lines after the first (the first is the `fn` line,
/// which keeps its own).
fn indentation(source: []const u8) usize {
    var least: ?usize = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (trimmed.len == 0) continue;
        const spaces = line.len - trimmed.len;
        least = @min(least orelse spaces, spaces);
    }
    return least orelse 0;
}

test "a call's name is found where it's called, as a whole word" {
    try std.testing.expectEqual(@as(?usize, 13), findCalledName("    try self.insert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    self.reinsert(a);", "insert"));
    try std.testing.expectEqual(@as(?usize, null), findCalledName("    const insert = 1;", "insert"));
    try std.testing.expectEqual(@as(?usize, 16), findCalledName("    x.insert; y.insert (b);", "insert"));
}

test "a preview takes off the indentation its lines share" {
    try std.testing.expectEqual(@as(usize, 4), indentation("    pub fn a() void {\n        b();\n    }"));
    try std.testing.expectEqual(@as(usize, 0), indentation("fn a() void {\n}"));
}
