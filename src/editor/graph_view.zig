//! A graph of functions and the calls between them (M-x graph-view), on a canvas you pan
//! around by dragging or scrolling. In a Zig project it's the project's own code, read by
//! code_index.zig: it starts from the function the cursor was in (or `main`), and grows
//! as calls are followed. Elsewhere it shows a small made-up sample.
//!
//! Each box is a function: its type (for a method), its name, and its file. Opened (click
//! its chevron, or TAB for all), it shows the function's code, with the code around it
//! greyed out. Once it's clicked, the wheel scrolls its code (only a few lines past the
//! function); otherwise the wheel zooms, wherever the mouse is. An arrow leaves from the
//! line making the call and goes to the function called.
//!
//! It starts from one function, and grows as you follow calls: each line making a call
//! has a port on the box's edge (hollow until followed), and clicking it brings in the
//! function called, beside the line (or folds it away again). Cmd-clicking the call in
//! the code does the same, and glides over to it. Boxes already there never move.
//!
//! Going the other way, to who calls a function: each box has a port on its left edge
//! (hover it for how many callers there are). Drag a ball out of it, and the callers sit
//! on a ring around it, grouped by file. Cross out past the ring to start catching them,
//! sweep along to catch a range, cross back in to end it (dip out again for another), and
//! let go to bring in what you caught, as closed boxes in a column on the left. Resting
//! the ball on a caller (inside the ring) shows its code beyond the ring, at the call:
//!
//!                    editor ╭──●──●──●──●──╮
//!                 text_view  ●  ●  ◉  ◉  ◉   ← caught (the bracket outside the ring)
//!                             ●   \  |  /
//!                                  (●)  ← the ball, dipped out past the ring
//!                                   :
//!                                   ○┌ Editor.showMessage ┐
//!
//! Hovering a port opens a popover on the box's side with the code of the function it
//! leads to; hovering a closed box opens one under it with its own code. You can move into
//! it and scroll it, and click a port popover's header to follow the call for good.
//!
//!   ┌ > TextView.insertAtCursor   text_view.zig ┐
//!   │ 136  pub fn insertAtCursor(self, text) {  │
//!   │ 137      try self.file.buffer.replace(... ├──> Buffer.replace
//!   │ 138      self.setCursor(self.cursor() ... ├──> TextView.setCursor
//!
//! Layout: each box goes in the column after the furthest box pointing at it (so arrows
//! point right), and within a column, boxes are ordered by where the boxes pointing at them
//! are (so arrows cross less).
//!
//! Layouts: g puts the selected boxes in a grid, h in a hierarchy (columns by call depth,
//! callers left of what they call, stacked in order), f in layers that settle by force
//! (the same columns, each box pulled level with what it's linked to); with nothing
//! selected, all of them. A tray moves as
//! one, with its methods; everything glides to where it's going.
//!
//! + adds any function or type in the project, picked by name: a function as an open box
//! in the middle of the view (in its struct's tray, if it's a method), a type as a tray of
//! its own (its name and fields), which its methods join as they come in.
//!
//! Structs: a struct's methods sit together in a tray, with its name and its fields (each
//! with its type and default) across the top; they move with it (drag a method, or the
//! tray's top). Inside a tray a box is just "name" (the tray says whose). Only calls are
//! lines (calls between methods in one tray fainter, unless one of them is selected), and
//! hovering a tray's top dims every box that doesn't mention the struct.
//!
//!   ┌ Editor ────────────────────────────────┐
//!   │ ┌────────────────────────────────────┐ │
//!   │ │ allocator   std.mem.Allocator      │ │
//!   │ │ zoom        f32               = 1  │ │
//!   │ │ +38 more                           │ │
//!   │ └────────────────────────────────────┘ │
//!   │ ┌ > frame ─────┐                       │
//!   │ ┌ > openPath ──┐                       │
//!   └────────────────────────────────────────┘

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const code_line = @import("code_line.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const directory = @import("directory.zig");
const session = @import("session.zig");
const code_index = @import("code_index.zig");
const grammars = @import("grammars.zig");
const text_view_colors = @import("text_view.zig");
const command = @import("command.zig");
const symbol_list = @import("symbol_list.zig");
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
    /// In the graph: the starting box, or reached from it through followed calls.
    is_visible: bool = false,
    /// Where the graph starts from.
    is_root: bool = false,
    /// The function in the project's index it shows (null in the sample), and whether its
    /// calls have been added as edges yet (they are once it's in the graph).
    function_id: ?usize = null,
    has_calls: bool = false,
    /// The struct (or union, enum) it's a method of, in the index, if it's a method: it
    /// sits in that struct's tray.
    container: ?usize = null,
    /// Selected (click it, shift-click, or shift-drag a region over it): dragging any
    /// selected box moves them all.
    is_selected: bool = false,
    /// Where it was when a drag moving it started.
    drag_start_x: f32 = 0,
    drag_start_y: f32 = 0,
    /// Where a layout (g, h) is moving it: it glides there.
    layout_target: ?[2]f32 = null,
    /// How far the code is scrolled, in points from the source's first line.
    code_scroll: f32 = 0,
    /// And sideways (lines wider than the box are cut off), with a bar showing where.
    code_scroll_x: f32 = 0,
    code_scrollbar: Scrollbar = .{ .axis = .horizontal },
    /// The widest line of code (set by `sizeNode`).
    code_width: f32 = 0,
    /// A size set by dragging the box's corner: its width, and how many lines of code it
    /// shows. Null: the usual size. Double-clicking the corner goes back to the usual
    /// size, and from there to the whole function (see `toggleFullSize`).
    custom_width: ?f32 = null,
    custom_line_count: ?usize = null,
    /// Sized to show its whole function (graph-fit-boxes, and not sized by hand). Set
    /// by `sizeNode`.
    fits: bool = false,
    /// How many functions call it (worked out the first time it's drawn): its left port
    /// shows when there are any.
    caller_count: ?usize = null,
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
        if (self.custom_line_count) |count| return std.math.clamp(count, 1, self.lineCount());
        const wanted = self.function.last_line - self.function.first_line + 1 + 2 * resting_context_lines;
        if (self.fits) return @min(wanted, self.lineCount());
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
    /// Followed: the function called is in the graph (if its caller is).
    is_followed: bool = false,
    /// The index knows it's this function (from types, or the only one with the name);
    /// otherwise it's one of a few with the name, drawn fainter.
    is_certain: bool = true,
    /// Where it passes through the columns it skips: `waypoints[first_waypoint..][0..waypoint_count]`
    /// (set by `layOut`).
    first_waypoint: usize = 0,
    waypoint_count: usize = 0,
};

/// An arrow crossing a column: it runs level across it, at `y`.
const Waypoint = struct { left_x: f32 = 0, right_x: f32 = 0, y: f32 = 0 };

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
const CallerRing = struct {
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
    /// A caller's code, shown beyond the ring: its box (made for it, not in the graph),
    /// the line making the call, and how far down it's scrolled to show that line.
    preview: ?struct { caller: usize, node: usize, call_line: ?usize, scroll: f32 } = null,
    /// Where the ball is, on screen.
    ball_x: f32,
    ball_y: f32,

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

    fn init(allocator: std.mem.Allocator, node: usize, index: *const code_index.Index, function_id: usize) !?CallerRing {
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
                try files.append(allocator, .{ .first = position, .last = position, .name = if (std.mem.endsWith(u8, name, ".zig")) name[0 .. name.len - 4] else name });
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

    fn deinit(self: *CallerRing, allocator: std.mem.Allocator) void {
        allocator.free(self.callers);
        allocator.free(self.angles);
        allocator.free(self.caught);
        allocator.free(self.shown_caught);
        allocator.free(self.files);
    }

    fn aim(self: *const CallerRing, center_x: f32, center_y: f32) Aim {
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
    fn isSweeping(self: *const CallerRing, position: usize) bool {
        const sweep = self.sweep orelse return false;
        return position >= @min(sweep.from, sweep.to) and position <= @max(sweep.from, sweep.to);
    }

    fn isCaught(self: *const CallerRing, position: usize) bool {
        return self.caught[position] or self.isSweeping(position);
    }

    /// Crossing back in: what the sweep went over stays caught.
    fn endSweep(self: *CallerRing) void {
        const sweep = self.sweep orelse return;
        for (@min(sweep.from, sweep.to)..@max(sweep.from, sweep.to) + 1) |position| self.caught[position] = true;
        self.sweep = null;
    }

    /// Each frame: the bracket's moving end glides to the caller the ball is at, and each
    /// dot fills (or empties) towards whether it's caught.
    fn glide(self: *CallerRing, seconds: f32) void {
        if (self.sweep) |sweep| self.shown_sweep_end = kit.glideTowards(self.shown_sweep_end, self.angles[sweep.to], ring_glide_speed, seconds);
        for (self.shown_caught, 0..) |*shown, position| {
            shown.* = kit.glideTowards(shown.*, if (self.isCaught(position)) 1 else 0, ring_glide_speed, seconds);
        }
    }

    fn anyCaught(self: *const CallerRing) bool {
        return std.mem.indexOfScalar(bool, self.caught, true) != null;
    }
};

/// A zoom gliding to `zoom`, keeping the canvas point at (`canvas_x`, `canvas_y`) on the
/// screen at (`screen_x`, `screen_y`): the point that was under the mouse.
const ZoomGoal = struct { zoom: f32, screen_x: f32, screen_y: f32, canvas_x: f32, canvas_y: f32 };

/// What a popover is for: a box's port (the calls leaving from one of its lines, or its
/// header), or a closed box itself.
const PopoverAnchor = struct {
    node: usize,
    kind: union(enum) { port: ?usize, closed_box },

    /// A port's popover has a header (the function it leads to: click it to follow the
    /// call); a closed box's doesn't (the box beside it already says which it is).
    fn hasHeader(self: PopoverAnchor) bool {
        return self.kind == .port;
    }

    fn eql(a: PopoverAnchor, b: PopoverAnchor) bool {
        if (a.node != b.node or std.meta.activeTag(a.kind) != std.meta.activeTag(b.kind)) return false;
        return switch (a.kind) {
            .port => |line| line == b.kind.port,
            .closed_box => true,
        };
    }
};

/// A popover showing a function's code beside a box (see the top of the file).
const Popover = struct {
    anchor: PopoverAnchor,
    /// The box whose code it shows.
    shows: usize,
    /// How far its code is scrolled, in points, down and sideways; and the sideways bar.
    scroll: f32,
    scroll_x: f32 = 0,
    scrollbar: Scrollbar = .{ .axis = .horizontal },
    /// How long the mouse has been away from it (it closes after a moment).
    seconds_away: f32 = 0,
};

/// How long the mouse rests on something before its popover opens, and how long it can
/// be away before the popover closes (time to cross the gap into it).
const popover_open_delay = 0.5;
const popover_close_delay = 0.2;
/// How far (in points) the mouse can drift in a frame and still count as resting.
const rest_tolerance = 1;
/// The gap between a box and its popover, the widest it gets, and the most lines it shows.
const popover_gap = 10;
const popover_max_width = 520;
const popover_min_width = 260;
const popover_max_lines = 18;

/// A mouse press: where it started, and what it grabbed.
const Press = struct {
    mouse_x: f32,
    mouse_y: f32,
    grabbed: union(enum) {
        /// The canvas, to pan it: where the pan was.
        canvas: struct { pan_x: f32, pan_y: f32 },
        /// A box, to move it (and every other selected box with it). A click on its
        /// chevron (without dragging, or Shift) opens or closes it; anywhere else, it
        /// selects just that box.
        node: struct { index: usize, on_chevron: bool },
        /// A box's bottom-right corner, to resize it: its size when the drag started.
        corner: struct { index: usize, width: f32, height: f32 },
        /// Empty canvas with Shift held: a region, selecting the boxes it touches.
        region,
        /// A tray's top (its name and fields): to move the tray, with its methods.
        tray: usize,
    },
    /// It's moved far enough to be a drag, not a click.
    is_drag: bool = false,
};

/// A port's radius on screen, and how near a click has to be to hit it.
const port_radius = 4.5;
const port_reach = 8;
/// How near a box's bottom-right corner a press has to be to resize it, and the size of
/// the grip drawn there.
const corner_reach = 6;
const grip_size = 7;
/// How fast the view glides to a box Cmd-click went to.
const glide_speed = 12;

/// How far (in points) a press has to move to be a drag rather than a click.
const drag_threshold = 3;
/// How far the zoom goes either way, and how fast the wheel changes it.
const min_zoom = 0.25;
const max_zoom = 2;
const zoom_per_point = 0.006;
/// How fast the zoom glides to where the wheel has taken it (see `glideZoom`).
const zoom_glide_speed = 16;
/// The furthest a graph starts zoomed out (it's hard to read beyond this).
const readable_zoom = 0.6;

/// Where the canvas is on screen: canvas points to screen points.
const View = struct {
    area: kit.Rect,
    /// Where the canvas's origin is on screen (on a whole point, so at zoom 1 the boxes'
    /// edges are crisp).
    origin_x: f32,
    origin_y: f32,
    zoom: f32,

    fn of(graph: *const GraphView, area: kit.Rect) View {
        return .{ .area = area, .origin_x = @round(area.x - graph.pan_x * graph.zoom), .origin_y = @round(area.y - graph.pan_y * graph.zoom), .zoom = graph.zoom };
    }
    fn x(self: View, canvas_x: f32) f32 {
        return self.origin_x + canvas_x * self.zoom;
    }
    fn y(self: View, canvas_y: f32) f32 {
        return self.origin_y + canvas_y * self.zoom;
    }
    fn size(self: View, length: f32) f32 {
        return length * self.zoom;
    }
    fn rect(self: View, canvas_x: f32, canvas_y: f32, width: f32, height: f32) kit.Rect {
        return .{ .x = self.x(canvas_x), .y = self.y(canvas_y), .width = self.size(width), .height = self.size(height) };
    }
};

/// Something taking a place in a column while laying out: a box, or a waypoint. Its
/// anchor is how far down it where arrows arrive.
const Slot = struct { column: usize, width: f32, height: f32, anchor: f32, x: f32 = 0, y: f32 = 0 };

/// A struct's tray, behind its methods: in canvas points, round them, with room for the
/// struct's name and fields across the top.
const Tray = struct {
    container: usize,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

/// A struct's fields' syntax colours: each field's type and default, as slices of one
/// highlighted snippet (null for a field without one, or without a grammar).
const FieldColours = struct {
    all: ?[]syntax.TokenKind,
    fields: []Field,

    const Field = struct { type_kinds: ?[]const syntax.TokenKind = null, default_kinds: ?[]const syntax.TokenKind = null };

    /// Highlights a struct's fields all at once, written out as Zig:
    ///   const _ = struct {
    ///       allocator: std.mem.Allocator,
    ///       zoom: f32 = 1,
    ///   };
    fn of(allocator: std.mem.Allocator, fields: []const code_index.Field) !FieldColours {
        var snippet: std.ArrayList(u8) = .empty;
        defer snippet.deinit(allocator);
        const Spans = struct { type_start: usize = 0, default_start: usize = 0 };
        const spans = try allocator.alloc(Spans, fields.len);
        defer allocator.free(spans);
        try snippet.appendSlice(allocator, "const _ = struct {\n");
        for (fields, spans) |field, *span| {
            try snippet.appendSlice(allocator, "    f");
            if (field.type_text) |type_text| {
                try snippet.appendSlice(allocator, ": ");
                span.type_start = snippet.items.len;
                try snippet.appendSlice(allocator, type_text);
            }
            if (field.default_value) |value| {
                try snippet.appendSlice(allocator, " = ");
                span.default_start = snippet.items.len;
                try snippet.appendSlice(allocator, value);
            }
            try snippet.appendSlice(allocator, ",\n");
        }
        try snippet.appendSlice(allocator, "};\n");
        const result_fields = try allocator.alloc(Field, fields.len);
        @memset(result_fields, .{});
        const all = highlightText(allocator, .zig, snippet.items) orelse return .{ .all = null, .fields = result_fields };
        for (fields, spans, result_fields) |field, span, *colours| {
            if (field.type_text) |type_text| colours.type_kinds = all[span.type_start..][0..type_text.len];
            if (field.default_value) |value| colours.default_kinds = all[span.default_start..][0..value.len];
        }
        return .{ .all = all, .fields = result_fields };
    }

    fn deinit(self: *FieldColours, allocator: std.mem.Allocator) void {
        if (self.all) |all| allocator.free(all);
        allocator.free(self.fields);
    }
};

/// A type added on its own: its tray's top-left corner (canvas points).
const PinnedTray = struct {
    container: usize,
    x: f32,
    y: f32,
    drag_start_x: f32 = 0,
    drag_start_y: f32 = 0,
    is_selected: bool = false,
    layout_target: ?[2]f32 = null,
};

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

/// Round a tray's methods, and between them.
const tray_padding = 10;
/// A tray with no methods in it is at least this wide.
const min_pinned_tray_width = 180;
const tray_gap = 8;
/// A tray's fields block: the gap above it, and inside it.
const fields_block_gap = 4;
const fields_block_padding = 4;
/// The most rows a fields block shows until it's opened up: the first fields, then
/// "+N more" (a click shows them all).
const max_field_rows = 8;
/// The widest a fields block gets (long types and defaults are cut short), and its types'
/// column (in characters).
const max_fields_block_width = 520;
const max_type_columns = 22;

/// Part of an arrow, from one column's slot to the next's: `offset` is how far down the
/// first slot it leaves from.
const Link = struct { from: usize, to: usize, offset: f32 };

const header_padding = 4;
/// The chevron button: its size, how far in from the box's edge, its corners, and where
/// the header's text starts after it.
const chevron_button_size = 18;
const chevron_button_inset = 4;
const chevron_button_radius = 3;
const header_text_left = chevron_button_inset + chevron_button_size + 4;
/// The least gap between a header's name and its file, in spaces.
const title_gap_columns = 3;
const side_padding = 8;
const node_min_width = 120;
/// How much code a box shows across before it's cut off (it scrolls sideways): about
/// what formatters wrap at, so most lines show whole.
const max_code_columns = 100;
const column_gap = 56;
const row_gap = 12;
const corner_radius = 2;
/// How much room an arrow's lane takes in a column it passes through.
const waypoint_height = 2;
const edge_thickness = 1.5;
/// The arrowhead's length and half its width.
const arrow_length = 7;
const arrow_half_width = 4;
/// A curved arrow is drawn as straight pieces about this long (in screen points), and
/// at least and at most this many of them.
const curve_piece_length = 3;
const min_curve_segments = 12;
const max_curve_segments = 400;
/// Space left around the graph when it starts out wider than the view.
const view_margin = 40;
/// An open box shows this many lines around its function when it's not scrolled...
const resting_context_lines = 1;
/// ...can scroll this many past either end of it...
const scroll_margin_lines = 4;
/// ...and shows at most this many lines at once.
const max_visible_lines = 20;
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
    /// How big the canvas is drawn: 1 is actual size. The wheel zooms.
    zoom: f32 = 1,
    /// A mouse press, while the button's down: dragging a box or the canvas.
    press: ?Press = null,
    /// Set by `a`: lay the boxes out in columns again on the next draw. Otherwise boxes
    /// stay where they are (opening or closing one resizes it in place).
    needs_arranging: bool = false,
    /// Where the view is gliding to (after Cmd-click went to a box), if anywhere.
    pan_goal: ?[2]f32 = null,
    /// Where the wheel is zooming to, while the zoom glides there.
    zoom_goal: ?ZoomGoal = null,
    /// While the ball is dragged out of a box's left port: its ring of callers.
    caller_ring: ?CallerRing = null,
    /// The project's code, indexed (the boxes' sources point into its files), and which
    /// box shows each of its functions.
    index: ?*code_index.Index = null,
    node_of_function: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// The first time it's drawn, zoom out to fit the whole graph in view.
    fits_on_first_draw: bool = false,
    /// The popover that's open, if one is; and what the mouse is resting on that will
    /// open one, and for how long it has been.
    popover: ?Popover = null,
    popover_pending: ?PopoverAnchor = null,
    seconds_pending: f32 = 0,
    /// Where the mouse was last frame: the wait starts over whenever it moves, so a
    /// popover only opens once the mouse rests (not while it passes over).
    last_mouse_x: f32 = 0,
    last_mouse_y: f32 = 0,
    /// The structs with methods in the graph, worked out each frame from where their
    /// methods are (see `updateTrays`).
    trays: std.ArrayList(Tray) = .empty,
    /// Structs whose fields are all shown (their "+N more" clicked).
    opened_fields: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Each struct's fields' syntax colours (their types and defaults), worked out the
    /// first time its tray is drawn.
    field_colours: std.AutoHashMapUnmanaged(usize, FieldColours) = .empty,
    /// Types added with + on their own: a tray each, where it was put, even with none of
    /// their methods in the graph.
    pinned_trays: std.ArrayList(PinnedTray) = .empty,
    /// A box just added with +, placed once it's been sized (the next frame); and a type
    /// added on its own, once its tray's been worked out.
    pending_placement: ?usize = null,
    pending_tray_placement: ?usize = null,
    /// A whole file just added (`addFile`): its boxes are laid out together once sized.
    pending_file_layout: bool = false,
    /// Boxes show their whole function (the graph-fit-boxes setting), and come in open
    /// rather than closed (graph-open-boxes). Set by the editor before each draw.
    fits_boxes: bool = false,
    opens_boxes: bool = false,
    /// What was drawn into last frame: + puts things in the middle of it.
    last_area: kit.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 },
    /// Beside a file, showing the functions its calls lead to (see `initLinked`): boxes
    /// come in level with the call they're for, and double-clicking one (or RET) asks
    /// the editor to open it in the file's pane.
    is_linked: bool = false,
    /// Boxes for calls, waiting to be moved clear of the others once they're sized.
    pending_link_placements: std.ArrayList(usize) = .empty,
    /// A box double-clicked (or RET) in a linked graph: its function, for the editor to
    /// open. Taken by `takeOpenRequest`.
    open_request: ?usize = null,

    /// Where to start a project's graph: the function at a line of a file, if there's one.
    pub const StartAt = struct { path: []const u8, line: usize };

    /// The graph for M-x graph-view: in a Zig project (with the Zig grammar installed),
    /// its own code, from the function at `start` (or `main`), with that function's calls
    /// followed; otherwise a small sample.
    pub fn init(allocator: std.mem.Allocator, directory_path: []const u8, start: ?StartAt) !GraphView {
        var self: GraphView = .{ .allocator = allocator, .directory_path = try allocator.dupe(u8, directory_path) };
        errdefer self.deinit();
        if (try self.loadProject(directory_path, start)) return self;
        for (sample_functions) |function| try self.addFunction(function);
        for (sample_calls) |call| try self.addCall(call);
        self.nodes.items[0].is_root = true;
        self.nodes.items[0].is_visible = true;
        return self;
    }

    /// A graph beside a file, for following its calls: it starts empty, sharing `index`
    /// (it holds it until it's closed), and boxes come in as `showLinked` asks.
    pub fn initLinked(allocator: std.mem.Allocator, index: *code_index.Index) !GraphView {
        return .{
            .allocator = allocator,
            .directory_path = try allocator.dupe(u8, index.root),
            .index = index.hold(),
            .is_linked = true,
            .has_placed_view = true,
            .pan_x = -view_margin,
            .is_laid_out = true,
        };
    }

    /// Brings `function_id` (one of the graph's index's functions) in as an open box,
    /// with its top level with `canvas_y` (it's moved down clear of the others once
    /// it's sized), or just selects its box if it's already there. Returns its box.
    pub fn showLinked(self: *GraphView, function_id: usize, canvas_y: f32, is_open: bool) !usize {
        const node_index = try self.nodeForFunction(function_id);
        const node = &self.nodes.items[node_index];
        if (node.is_visible) return node_index;
        node.is_visible = true;
        node.is_root = true;
        node.is_open = is_open or self.opens_boxes;
        node.x = 0;
        node.y = @round(canvas_y);
        try self.addCallsOf(node_index);
        try self.pending_link_placements.append(self.allocator, node_index);
        self.is_laid_out = false;
        return node_index;
    }

    /// Takes every box out (the graph starts over, for another function's calls).
    pub fn clearLinked(self: *GraphView) void {
        for (self.nodes.items) |*node| {
            node.is_visible = false;
            node.is_root = false;
            node.is_selected = false;
        }
        for (self.edges.items) |*edge| edge.is_followed = false;
        self.pending_link_placements.clearRetainingCapacity();
        self.popover = null;
        self.popover_pending = null;
        if (self.caller_ring) |*ring| ring.deinit(self.allocator);
        self.caller_ring = null;
        self.press = null;
        self.pan_x = -view_margin;
        self.pan_y = 0;
        self.pan_goal = null;
        self.is_laid_out = false;
    }

    /// Where the canvas point at height `screen_y` is, for a graph drawn with its top at
    /// `area_top`.
    pub fn canvasYAt(self: *const GraphView, screen_y: f32, area_top: f32) f32 {
        return self.pan_y + (screen_y - area_top) / self.zoom;
    }

    /// Whether `function_id`'s box is in the graph.
    pub fn showsFunction(self: *const GraphView, function_id: usize) bool {
        const node = self.node_of_function.get(function_id) orelse return false;
        return self.nodes.items[node].is_visible;
    }

    /// Where a line from outside the graph meets `function_id`'s box, on screen as it was
    /// last drawn: the middle of its header's left edge, kept inside the graph (with
    /// whether it had to be). Null if the box isn't in the graph.
    pub fn linkPoint(self: *const GraphView, function_id: usize, code_font: *const kit.Font) ?struct { x: f32, y: f32, is_inside: bool } {
        const node_index = self.node_of_function.get(function_id) orelse return null;
        const node = &self.nodes.items[node_index];
        if (!node.is_visible) return null;
        const view = View.of(self, self.last_area);
        const x = view.x(node.x);
        const y = view.y(node.y + headerHeight(code_font) / 2);
        const area = self.last_area;
        const clamped_x = std.math.clamp(x, area.x, area.x + area.width);
        const clamped_y = std.math.clamp(y, area.y, area.y + area.height);
        return .{ .x = clamped_x, .y = clamped_y, .is_inside = clamped_x == x and clamped_y == y };
    }

    /// Whether `function_id`'s box is selected.
    pub fn isFunctionSelected(self: *const GraphView, function_id: usize) bool {
        const node = self.node_of_function.get(function_id) orelse return false;
        return self.nodes.items[node].is_visible and self.nodes.items[node].is_selected;
    }

    /// How big `function_id`'s card is: the one a popover shows (its title, numbered
    /// code, its calls' lines marked), for showing it outside the graph. Makes its box if
    /// there isn't one yet (it isn't shown in the graph).
    pub fn cardSize(self: *GraphView, function_id: usize, code_font: *const kit.Font, title_font: *const kit.Font) ![2]f32 {
        const node_index = try self.nodeForFunction(function_id);
        try self.addCallsOf(node_index);
        const target = &self.nodes.items[node_index];
        const width = std.math.clamp(@max(gutterWidth(target, code_font) + codeWidthOf(target, code_font), titleWidth(target.function, code_font, title_font)) + 2 * side_padding, popover_min_width, popover_max_width);
        const line_count: f32 = @floatFromInt(@min(target.lineCount(), popover_max_lines));
        return .{ width, headerHeight(code_font) + 2 * header_padding + line_count * code_font.line_height_in_points };
    }

    /// Draws `function_id`'s card (see `cardSize`) in `rect`, inside `clip`, scrolled like
    /// a popover opens: a line or two above the function.
    pub fn drawCard(self: *const GraphView, renderer: *kit.Renderer, function_id: usize, rect: kit.Rect, clip: kit.Rect, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const node_index = self.node_of_function.get(function_id) orelse return;
        const target = &self.nodes.items[node_index];
        const scroll = @as(f32, @floatFromInt(target.function.first_line -| resting_context_lines)) * code_font.line_height_in_points;
        const screen: View = .{ .area = clip, .origin_x = 0, .origin_y = 0, .zoom = 1 };
        _ = self.drawCodePanel(renderer, screen, code_font, title_font, rect, node_index, true, scroll, 0, null);
        renderer.setClip(null);
    }

    /// The function a box was double-clicked for (or RET), once.
    pub fn takeOpenRequest(self: *GraphView) ?usize {
        defer self.open_request = null;
        return self.open_request;
    }

    /// RET in a linked graph: open the selected box's function beside it.
    pub fn requestOpenSelected(self: *GraphView) bool {
        if (!self.is_linked) return false;
        for (self.nodes.items) |node| {
            if (node.is_visible and node.is_selected) {
                self.open_request = node.function_id;
                return node.function_id != null;
            }
        }
        return false;
    }

    /// How much of the project's code the graph knows (null for the sample).
    pub fn stats(self: *const GraphView) ?code_index.Stats {
        const index = self.index orelse return null;
        return index.stats;
    }

    /// Indexes the project `directory_path` is in, and starts the graph from a function.
    /// False if there's no project, no grammar, or no function to start from.
    fn loadProject(self: *GraphView, directory_path: []const u8, start: ?StartAt) !bool {
        if (!try self.indexProject(directory_path)) return false;
        const index = self.index.?;
        const start_function = (if (start) |at| index.functionAt(at.path, at.line) else null) orelse
            index.findTopLevel("main.zig", "main") orelse return false;
        const root_node = try self.nodeForFunction(start_function);
        self.nodes.items[root_node].is_root = true;
        self.nodes.items[root_node].is_visible = true;
        // Its calls followed, to start with: the box and what it calls, laid out.
        try self.addCallsOf(root_node);
        for (self.edges.items) |*edge| {
            if (edge.from == root_node and edge.to != root_node) edge.is_followed = true;
        }
        var edge_number: usize = 0;
        while (edge_number < self.edges.items.len) : (edge_number += 1) {
            const edge = self.edges.items[edge_number];
            if (edge.from != root_node or self.nodes.items[edge.to].is_visible) continue;
            self.nodes.items[edge.to].is_visible = true;
            self.nodes.items[edge.to].is_open = self.opens_boxes;
            try self.addCallsOf(edge.to);
        }
        self.needs_arranging = true;
        self.fits_on_first_draw = true;
        return true;
    }

    /// Indexes the project `directory_path` is in. False if there's no project, or no
    /// Zig grammar to read it with.
    fn indexProject(self: *GraphView, directory_path: []const u8) !bool {
        const root = findProjectRoot(directory_path) orelse return false;
        const registry = grammars.active orelse return false;
        const grammar = registry.forLanguage(.zig) orelse return false;
        self.index = try code_index.Index.build(self.allocator, root, grammar);
        return true;
    }

    // ---- Sessions (see session.zig) ----

    /// The boxes in the graph, where they are, and the calls followed between them, to
    /// save in a session. Null for the sample graph (there's nothing to come back to).
    /// The strings point into the index: save the session before the graph goes.
    pub fn snapshot(self: *const GraphView, memory: std.mem.Allocator) !?session.GraphSession {
        const index = self.index orelse return null;
        // Each box's place in the session's list.
        const box_numbers = try memory.alloc(?usize, self.nodes.items.len);
        var boxes: std.ArrayList(session.BoxSession) = .empty;
        for (self.nodes.items, box_numbers) |node, *box_number| {
            box_number.* = null;
            const function_id = node.function_id orelse continue;
            if (!node.is_visible) continue;
            const function = index.functions.items[function_id];
            box_number.* = boxes.items.len;
            try boxes.append(memory, .{
                .file = index.files.items[function.file].path,
                .type_name = index.typeNameOf(function_id),
                .name = function.name,
                .x = node.x,
                .y = node.y,
                .is_open = node.is_open,
                .is_root = node.is_root,
                .custom_width = node.custom_width,
                .custom_line_count = node.custom_line_count,
                .code_scroll = node.code_scroll,
                .code_scroll_x = node.code_scroll_x,
            });
        }
        var followed: std.ArrayList(session.FollowedSession) = .empty;
        for (self.edges.items) |edge| {
            if (!edge.is_followed) continue;
            const from = box_numbers[edge.from] orelse continue;
            const to = box_numbers[edge.to] orelse continue;
            try followed.append(memory, .{ .from = from, .to = to, .call = edge.call });
        }
        return .{
            .directory = self.directory_path,
            .pan_x = self.pan_x,
            .pan_y = self.pan_y,
            .zoom = self.zoom,
            .boxes = boxes.items,
            .followed = followed.items,
        };
    }

    /// The graph a session saved: the project indexed again, and the boxes put back where
    /// they were (a function that's gone, or been renamed, is left out).
    pub fn initFromSession(allocator: std.mem.Allocator, saved: session.GraphSession) !GraphView {
        var self: GraphView = .{ .allocator = allocator, .directory_path = try allocator.dupe(u8, saved.directory) };
        errdefer self.deinit();
        if (!try self.indexProject(saved.directory)) return error.NoProjectToGraph;
        const index = self.index.?;
        const node_of_box = try allocator.alloc(?usize, saved.boxes.len);
        defer allocator.free(node_of_box);
        var any_root = false;
        for (saved.boxes, node_of_box) |box, *node_index| {
            node_index.* = null;
            const function_id = index.findFunction(box.file, box.type_name, box.name) orelse continue;
            node_index.* = try self.nodeForFunction(function_id);
            const node = &self.nodes.items[node_index.*.?];
            node.is_visible = true;
            node.is_root = box.is_root;
            node.is_open = box.is_open;
            node.x = box.x;
            node.y = box.y;
            node.custom_width = box.custom_width;
            node.custom_line_count = box.custom_line_count;
            node.code_scroll = box.code_scroll;
            node.code_scroll_x = box.code_scroll_x;
            any_root = any_root or box.is_root;
        }
        // The boxes' calls (their ports), then which of them were followed.
        for (node_of_box) |node_index| if (node_index) |node| try self.addCallsOf(node);
        for (saved.followed) |call| {
            if (call.from >= node_of_box.len or call.to >= node_of_box.len) continue;
            const from = node_of_box[call.from] orelse continue;
            const to = node_of_box[call.to] orelse continue;
            for (self.edges.items) |*edge| {
                if (edge.from == from and edge.to == to and std.mem.eql(u8, edge.call, call.call)) edge.is_followed = true;
            }
        }
        // Without its starting box (its function's gone), the first box left starts it.
        if (!any_root) for (node_of_box) |node_index| if (node_index) |node| {
            self.nodes.items[node].is_root = true;
            break;
        };
        if (self.nodes.items.len == 0) return error.NoFunctionsLeftToGraph;
        self.pan_x = saved.pan_x;
        self.pan_y = saved.pan_y;
        self.zoom = saved.zoom;
        self.has_placed_view = true;
        return self;
    }

    /// The box for one of the index's functions, made the first time it's asked for: the
    /// function with a few lines either side, from its file.
    fn nodeForFunction(self: *GraphView, function_id: usize) !usize {
        if (self.node_of_function.get(function_id)) |node| return node;
        const index = self.index.?;
        const function = index.functions.items[function_id];
        const file = index.files.items[function.file];
        const first = function.first_line -| context_lines;
        const last = @min(function.last_line + context_lines, file.line_starts.len - 1);
        const end = if (last + 1 < file.line_starts.len) file.line_starts[last + 1] - 1 else file.text.len;
        try self.addFunction(.{
            .type_name = index.typeNameOf(function_id),
            .name = function.name,
            .file = file.path[if (std.mem.lastIndexOfScalar(u8, file.path, '/')) |slash| slash + 1 else 0..],
            .source = file.text[file.line_starts[first]..end],
            .first_line_number = first + 1,
            .first_line = function.first_line - first,
            .last_line = function.last_line - first,
        });
        const node = self.nodes.items.len - 1;
        self.nodes.items[node].function_id = function_id;
        // Beside a file, boxes stay level with their calls, so methods don't gather
        // in their struct's tray.
        if (!self.is_linked and index.containers.items[function.container].parent != null) self.nodes.items[node].container = function.container;
        try self.node_of_function.put(self.allocator, function_id, node);
        return node;
    }

    /// Adds a box's calls as edges (not followed yet), making boxes for what they call:
    /// done once a box is in the graph, so its ports show.
    fn addCallsOf(self: *GraphView, node: usize) !void {
        if (self.nodes.items[node].has_calls) return;
        self.nodes.items[node].has_calls = true;
        const function_id = self.nodes.items[node].function_id orelse return;
        const index = self.index.?;
        const first_line_number = self.nodes.items[node].function.first_line_number;
        for (index.callsOf(function_id)) |call| {
            for (call.targets) |target| {
                if (target == function_id) continue; // calling itself: no arrow back into its own box
                const to = try self.nodeForFunction(target);
                const call_line = call.line + 1 - first_line_number;
                const is_duplicate = for (self.edges.items) |edge| {
                    if (edge.from == node and edge.to == to and edge.call_line == call_line) break true;
                } else false;
                if (is_duplicate) continue;
                try self.edges.append(self.allocator, .{
                    .from = node,
                    .to = to,
                    .call = call.text,
                    .call_line = call_line,
                    .is_certain = call.resolution != .ambiguous,
                });
            }
        }
    }

    fn addFunction(self: *GraphView, function: Function) !void {
        var node: Node = .{ .function = function };
        errdefer node.lines.deinit(self.allocator);
        var lines = std.mem.splitScalar(u8, function.source, '\n');
        while (lines.next()) |line| try node.lines.append(self.allocator, line);
        // A method's body is indented inside its type: take off the function's own
        // indentation (from every line that has that much), so the code sits at the
        // left. The lines stay slices of the source, so their colours still line up.
        const indent = indentationOf(node.lines.items[function.first_line]);
        for (node.lines.items) |*line| line.* = line.*[@min(indent, indentationOf(line.*))..];
        node.kinds = highlightText(self.allocator, .zig, function.source);
        try self.nodes.append(self.allocator, node);
    }

    fn addCall(self: *GraphView, call: Edge) !void {
        var edge = call;
        edge.call_line = self.lineCalling(edge);
        try self.edges.append(self.allocator, edge);
    }

    pub fn deinit(self: *GraphView) void {
        self.trays.deinit(self.allocator);
        self.opened_fields.deinit(self.allocator);
        var colours = self.field_colours.valueIterator();
        while (colours.next()) |entry| entry.deinit(self.allocator);
        self.field_colours.deinit(self.allocator);
        self.pinned_trays.deinit(self.allocator);
        if (self.caller_ring) |*ring| ring.deinit(self.allocator);
        for (self.nodes.items) |*node| {
            node.lines.deinit(self.allocator);
            if (node.kinds) |kinds| self.allocator.free(kinds);
        }
        self.nodes.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.waypoints.deinit(self.allocator);
        self.node_of_function.deinit(self.allocator);
        // After the boxes: their code points into the index's files.
        if (self.index) |index| index.release(self.allocator);
        self.pending_link_placements.deinit(self.allocator);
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

    /// TAB: opens the selected boxes (every box, with none selected), or closes them if
    /// they're all open.
    pub fn toggleAll(self: *GraphView) void {
        var any_selected = false;
        for (self.nodes.items) |node| any_selected = any_selected or node.is_selected;
        var all_open = true;
        for (self.nodes.items) |node| {
            if (node.is_visible and (node.is_selected or !any_selected)) all_open = all_open and node.is_open;
        }
        for (self.nodes.items) |*node| {
            if (node.is_visible and (node.is_selected or !any_selected)) node.is_open = !all_open;
        }
        self.is_laid_out = false;
    }

    fn clearSelection(self: *GraphView) void {
        for (self.nodes.items) |*node| node.is_selected = false;
        for (self.pinned_trays.items) |*pinned| pinned.is_selected = false;
    }

    /// +: adds a function (an open box, in the middle of the view) or a type (a tray of
    /// its own) to the graph, and selects it. Something already there is just selected.
    pub fn addSymbol(self: *GraphView, target: symbol_list.Target) !void {
        if (target == .file) {
            _ = try self.addFile(target.file);
            return;
        }
        const center_x = self.pan_x + self.last_area.width / 2 / self.zoom;
        const center_y = self.pan_y + self.last_area.height / 2 / self.zoom;
        self.clearSelection();
        switch (target) {
            .function => |function_id| {
                const node_index = try self.nodeForFunction(function_id);
                const node = &self.nodes.items[node_index];
                if (!node.is_visible) {
                    node.is_visible = true;
                    node.is_root = true;
                    node.is_open = true;
                    node.x = @round(center_x - 200);
                    node.y = @round(center_y - 80);
                    try self.addCallsOf(node_index);
                }
                self.nodes.items[node_index].is_selected = true;
                self.pending_placement = node_index;
                self.is_laid_out = false;
            },
            .file => unreachable, // above
            .container => |container| {
                for (self.pinned_trays.items) |*pinned| {
                    if (pinned.container != container) continue;
                    pinned.is_selected = true;
                    self.pan_goal = .{ pinned.x - 40, pinned.y - 40 };
                    return;
                }
                try self.pinned_trays.append(self.allocator, .{ .container = container, .x = @round(center_x - 150), .y = @round(center_y - 60), .is_selected = true });
                self.pending_tray_placement = container;
            },
        }
    }

    /// o (or C-c g from a file): every function in a file (an index into the index's
    /// files), as closed boxes laid out as a hierarchy, selected, with the view gliding
    /// over to them. Boxes already there join in. Returns how many there are.
    pub fn addFile(self: *GraphView, file_index: usize) !usize {
        const index = self.index orelse return 0;
        const center_x = self.pan_x + self.last_area.width / 2 / self.zoom;
        const center_y = self.pan_y + self.last_area.height / 2 / self.zoom;
        self.clearSelection();
        var count: usize = 0;
        for (index.functions.items, 0..) |function, function_id| {
            if (function.file != file_index) continue;
            const node_index = try self.nodeForFunction(function_id);
            const node = &self.nodes.items[node_index];
            if (!node.is_visible) {
                node.is_visible = true;
                node.is_root = true;
                node.is_open = self.opens_boxes;
                node.x = @round(center_x);
                node.y = @round(center_y);
                try self.addCallsOf(node_index);
            }
            self.nodes.items[node_index].is_selected = true;
            count += 1;
        }
        if (count == 0) return 0;
        self.is_laid_out = false;
        self.pending_file_layout = true;
        return count;
    }

    // ---- Layouts of a selection (g, h) ----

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
    pub fn layOutSelection(self: *GraphView, kind: LayoutKind) !usize {
        var units: std.ArrayList(Unit) = .empty;
        defer units.deinit(self.allocator);
        var any_selected = false;
        for (self.nodes.items) |node| any_selected = any_selected or (node.is_visible and node.is_selected);
        for (self.pinned_trays.items) |pinned| any_selected = any_selected or pinned.is_selected;
        // Every selected box in one tray, and nothing else selected: those methods are laid
        // out themselves, inside their tray (which grows round them), not the tray as one.
        const inside_tray: ?usize = inside: {
            if (!any_selected) break :inside null;
            for (self.pinned_trays.items) |pinned| if (pinned.is_selected) break :inside null;
            var found: ?usize = null;
            for (self.nodes.items) |node| {
                if (!node.is_visible or !node.is_selected) continue;
                const container = node.container orelse break :inside null;
                if (found) |earlier| if (earlier != container) break :inside null;
                found = container;
            }
            break :inside found;
        };
        for (self.nodes.items, 0..) |node, index| {
            if (!node.is_visible or (any_selected and !node.is_selected)) continue;
            if (node.container != null and inside_tray == null) {
                try self.addTrayUnit(&units, node.container.?);
            } else {
                try units.append(self.allocator, .{ .node = index, .x = node.x, .y = node.y, .width = node.width, .height = node.height });
            }
        }
        for (self.pinned_trays.items) |pinned| {
            if (any_selected and !pinned.is_selected) continue;
            try self.addTrayUnit(&units, pinned.container);
        }
        if (units.items.len < 2) return units.items.len;

        var left: f32 = std.math.inf(f32);
        var top: f32 = std.math.inf(f32);
        for (units.items) |unit| {
            left = @min(left, unit.x);
            top = @min(top, unit.y);
        }
        const targets = try self.allocator.alloc([2]f32, units.items.len);
        defer self.allocator.free(targets);
        switch (kind) {
            .grid => self.gridTargets(units.items, targets, left, top),
            .hierarchy => try self.hierarchyTargets(units.items, targets, left, top),
            .force => try self.layeredTargets(units.items, targets, left),
        }
        for (units.items, targets) |unit, target| self.moveUnitTo(unit, target);
        return units.items.len;
    }

    /// A tray as a unit, once (its rect from the last frame).
    fn addTrayUnit(self: *GraphView, units: *std.ArrayList(Unit), container: usize) !void {
        for (units.items) |unit| {
            if (unit.container == container) return;
        }
        const tray = for (self.trays.items) |tray| {
            if (tray.container == container) break tray;
        } else return;
        try units.append(self.allocator, .{ .container = container, .x = tray.x, .y = tray.y, .width = tray.width, .height = tray.height });
    }

    /// In reading order (as they are now: top to bottom, then left to right), in about
    /// as many columns as rows; each column as wide as its widest, each row as tall as
    /// its tallest.
    fn gridTargets(self: *GraphView, units: []Unit, targets: [][2]f32, left: f32, top: f32) void {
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
        _ = self;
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
    fn hierarchyTargets(self: *GraphView, units: []Unit, targets: [][2]f32, left: f32, top: f32) !void {
        const count = units.len;
        const unit_of_node = try self.allocator.alloc(?usize, self.nodes.items.len);
        defer self.allocator.free(unit_of_node);
        @memset(unit_of_node, null);
        for (units, 0..) |unit, at| {
            if (unit.node) |node| unit_of_node[node] = at;
            if (unit.container) |container| for (self.nodes.items, 0..) |node, node_index| {
                if (node.is_visible and node.container == container) unit_of_node[node_index] = at;
            };
        }
        const ranks = try self.allocator.alloc(usize, count);
        defer self.allocator.free(ranks);
        @memset(ranks, 0);
        // Longest path from the units nothing calls (at most `count` rounds, for cycles).
        for (0..count) |_| {
            var changed = false;
            for (self.edges.items) |edge| {
                if (!self.edgeIsShown(edge)) continue;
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
        const order = try self.allocator.alloc(usize, count);
        defer self.allocator.free(order);
        for (order, 0..) |*slot, at| slot.* = at;
        std.mem.sort(usize, order, units, struct {
            fn before(all: []Unit, a: usize, b: usize) bool {
                return all[a].y < all[b].y;
            }
        }.before);
        const widths = try self.allocator.alloc(f32, column_count);
        defer self.allocator.free(widths);
        const heights = try self.allocator.alloc(f32, column_count);
        defer self.allocator.free(heights);
        @memset(widths, 0);
        @memset(heights, 0);
        for (units, ranks) |unit, rank| {
            widths[rank] = @max(widths[rank], unit.width);
            heights[rank] += unit.height + stack_gap;
        }
        var tallest: f32 = 0;
        for (heights) |height| tallest = @max(tallest, height);
        const next_y = try self.allocator.alloc(f32, column_count);
        defer self.allocator.free(next_y);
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
    fn unitLinks(self: *GraphView, units: []const Unit) !std.ArrayList([2]usize) {
        var links: std.ArrayList([2]usize) = .empty;
        errdefer links.deinit(self.allocator);
        const unit_of_node = try self.allocator.alloc(?usize, self.nodes.items.len);
        defer self.allocator.free(unit_of_node);
        @memset(unit_of_node, null);
        for (units, 0..) |unit, at| {
            if (unit.node) |node| unit_of_node[node] = at;
            if (unit.container) |container| for (self.nodes.items, 0..) |node, node_index| {
                if (node.is_visible and node.container == container) unit_of_node[node_index] = at;
            };
        }
        for (self.edges.items) |edge| {
            if (!self.edgeIsShown(edge)) continue;
            const from = unit_of_node[edge.from] orelse continue;
            const to = unit_of_node[edge.to] orelse continue;
            if (from == to) continue;
            const pair: [2]usize = .{ @min(from, to), @max(from, to) };
            const is_known = for (links.items) |link| {
                if (link[0] == pair[0] and link[1] == pair[1]) break true;
            } else false;
            if (!is_known) try links.append(self.allocator, pair);
        }
        return links;
    }

    /// Layers, settled by force: each unit's column is its call depth (one past the
    /// furthest unit calling it), so everything flows left to right. Down each column,
    /// each unit is pulled towards the average height of the units it's linked to (so
    /// arrows run short and level), and pushed down clear of the one above; each column
    /// stays centred where it was. A few dozen rounds of that.
    fn layeredTargets(self: *GraphView, units: []const Unit, targets: [][2]f32, left: f32) !void {
        const count = units.len;
        var links = try self.unitLinks(units);
        defer links.deinit(self.allocator);
        const ranks = try self.allocator.alloc(usize, count);
        defer self.allocator.free(ranks);
        try self.unitRanks(units, ranks);
        var column_count: usize = 0;
        for (ranks) |rank| column_count = @max(column_count, rank + 1);
        const widths = try self.allocator.alloc(f32, column_count);
        defer self.allocator.free(widths);
        @memset(widths, 0);
        for (units, ranks) |unit, rank| widths[rank] = @max(widths[rank], unit.width);

        const centers = try self.allocator.alloc(f32, count);
        defer self.allocator.free(centers);
        for (units, centers) |unit, *center| center.* = unit.y + unit.height / 2;
        const order = try self.allocator.alloc(usize, count);
        defer self.allocator.free(order);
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
    fn unitRanks(self: *GraphView, units: []const Unit, ranks: []usize) !void {
        const count = units.len;
        const unit_of_node = try self.allocator.alloc(?usize, self.nodes.items.len);
        defer self.allocator.free(unit_of_node);
        @memset(unit_of_node, null);
        for (units, 0..) |unit, at| {
            if (unit.node) |node| unit_of_node[node] = at;
            if (unit.container) |container| for (self.nodes.items, 0..) |node, node_index| {
                if (node.is_visible and node.container == container) unit_of_node[node_index] = at;
            };
        }
        @memset(ranks, 0);
        for (0..count) |_| {
            var changed = false;
            for (self.edges.items) |edge| {
                if (!self.edgeIsShown(edge)) continue;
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
    fn moveUnitTo(self: *GraphView, unit: Unit, target: [2]f32) void {
        const dx = @round(target[0] - unit.x);
        const dy = @round(target[1] - unit.y);
        for (self.nodes.items, 0..) |*node, index| {
            const is_in = if (unit.node) |node_index| node_index == index else (node.is_visible and node.container == unit.container);
            if (!is_in) continue;
            const from = node.layout_target orelse [2]f32{ node.x, node.y };
            node.layout_target = .{ from[0] + dx, from[1] + dy };
        }
        if (unit.container) |container| for (self.pinned_trays.items) |*pinned| {
            if (pinned.container != container) continue;
            pinned.x += dx;
            pinned.y += dy;
        };
    }

    /// Boxes a layout is moving glide to where they're going.
    fn glideToLayout(self: *GraphView, seconds: f32) void {
        for (self.nodes.items, 0..) |*node, index| {
            const target = node.layout_target orelse continue;
            node.x = kit.glideTowardsWithin(node.x, target[0], layout_glide_speed, seconds, 0.5);
            node.y = kit.glideTowardsWithin(node.y, target[1], layout_glide_speed, seconds, 0.5);
            if (node.x == target[0] and node.y == target[1]) node.layout_target = null;
            for (self.edges.items) |*edge| {
                if (edge.from == index or edge.to == index) edge.waypoint_count = 0;
            }
        }
    }

    /// `a`: lays the boxes out in columns again.
    pub fn arrange(self: *GraphView) void {
        self.needs_arranging = true;
        self.is_laid_out = false;
    }

    /// Whether an arrow is drawn: the call's followed, and both ends are in the graph.
    fn edgeIsShown(self: *const GraphView, edge: Edge) bool {
        return edge.is_followed and self.nodes.items[edge.from].is_visible and self.nodes.items[edge.to].is_visible;
    }

    // ---- Following calls ----

    /// Which port a call's arrow leaves from: its line, or (for a closed box, or a call
    /// whose line wasn't found) the header.
    fn portOf(self: *const GraphView, edge: Edge) ?usize {
        return if (self.nodes.items[edge.from].is_open) edge.call_line else null;
    }

    /// A port: follows every call leaving from it, or, if they're all followed already,
    /// folds them away.
    fn togglePort(self: *GraphView, node_index: usize, port: ?usize, code_font: *const kit.Font, title_font: *const kit.Font) void {
        var all_followed = true;
        for (self.edges.items) |edge| {
            if (edge.from == node_index and self.portOf(edge) == port) all_followed = all_followed and edge.is_followed;
        }
        for (self.edges.items) |*edge| {
            if (edge.from == node_index and self.portOf(edge.*) == port) edge.is_followed = !all_followed;
        }
        self.updateVisibility(code_font, title_font);
    }

    /// Cmd-click on a call: follows it, and glides over to the function called.
    fn followAndGoTo(self: *GraphView, edge_index: usize, area: kit.Rect, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const edge = &self.edges.items[edge_index];
        edge.is_followed = true;
        self.updateVisibility(code_font, title_font);
        self.clearSelection();
        const target = &self.nodes.items[edge.to];
        target.is_selected = true;
        // Centre it (or, if it's taller than the view, its top).
        const shown_height = @min(target.height, area.height / self.zoom - 2 * view_margin);
        self.zoom_goal = null;
        self.pan_goal = .{
            target.x + target.width / 2 - area.width / (2 * self.zoom),
            target.y + shown_height / 2 - area.height / (2 * self.zoom),
        };
    }

    /// Backspace: takes the selected boxes out of the graph. The calls leading to them are
    /// no longer followed (their ports go hollow, and following one brings its box
    /// back). Boxes that were only reached through them stay, as starting points of
    /// their own.
    pub fn removeSelected(self: *GraphView) void {
        // Selected types added on their own go (their methods, if selected, go below).
        var pinned_index: usize = self.pinned_trays.items.len;
        while (pinned_index > 0) {
            pinned_index -= 1;
            if (self.pinned_trays.items[pinned_index].is_selected) _ = self.pinned_trays.orderedRemove(pinned_index);
        }
        var any_removed = false;
        for (self.nodes.items, 0..) |*node, index| {
            if (!node.is_visible or !node.is_selected) continue;
            any_removed = true;
            node.is_root = false;
            for (self.edges.items) |*edge| {
                if (edge.to == index) edge.is_followed = false;
            }
        }
        if (!any_removed) return;
        self.popover = null;
        // Which of the boxes staying are still reached from a starting point.
        const reached = self.allocator.alloc(bool, self.nodes.items.len) catch return;
        defer self.allocator.free(reached);
        for (self.nodes.items, reached) |node, *is_reached| is_reached.* = node.is_root;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.edges.items) |edge| {
                if (edge.is_followed and reached[edge.from] and !reached[edge.to]) {
                    reached[edge.to] = true;
                    changed = true;
                }
            }
        }
        for (self.nodes.items, reached) |*node, is_reached| {
            if (!node.is_visible) continue;
            if (node.is_selected) {
                node.is_visible = false;
                node.is_selected = false;
            } else if (!is_reached) {
                node.is_root = true;
            }
        }
    }

    /// Works out which boxes are in the graph: the starting one, and every box reached
    /// from it through followed calls. A box that's just come in is placed beside the
    /// call leading to it; one that's no longer reached leaves (its followed calls are
    /// remembered, so following it again brings back what was beyond it).
    fn updateVisibility(self: *GraphView, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        // Boxes already in place: they're what a new box has to fit around. (More boxes
        // can be made along the way, as boxes coming in get their calls.)
        var settled: std.ArrayList(bool) = .empty;
        defer settled.deinit(self.allocator);
        for (self.nodes.items) |*node| {
            settled.append(self.allocator, node.is_visible) catch return;
            node.is_visible = node.is_root;
        }
        // Breadth first, so each box is placed after the box calling it.
        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(self.allocator);
        for (self.nodes.items, 0..) |node, index| {
            if (node.is_root) queue.append(self.allocator, index) catch return;
        }
        var next: usize = 0;
        while (next < queue.items.len) : (next += 1) {
            const caller = queue.items[next];
            self.addCallsOf(caller) catch return;
            while (settled.items.len < self.nodes.items.len) settled.append(self.allocator, false) catch return;
            for (self.edges.items) |edge| {
                if (edge.from != caller or !edge.is_followed or self.nodes.items[edge.to].is_visible) continue;
                const node = &self.nodes.items[edge.to];
                node.is_visible = true;
                queue.append(self.allocator, edge.to) catch return;
                if (settled.items[edge.to]) continue;
                self.placeBeside(edge, settled.items, code_font, title_font);
                settled.items[edge.to] = true;
            }
        }
        for (self.nodes.items) |*node| {
            if (!node.is_visible) node.is_selected = false;
        }
    }

    /// Puts a box that's just come in beside the line calling it, level with it; if a
    /// box is in the way, it slides down below it (the boxes there never move).
    fn placeBeside(self: *GraphView, edge: Edge, settled: []const bool, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const node = &self.nodes.items[edge.to];
        const caller = &self.nodes.items[edge.from];
        sizeNode(node, code_font, title_font, self.fits_boxes);
        const line_height = code_font.line_height_in_points;
        node.code_scroll = clampScroll(node, @as(f32, @floatFromInt(self.restingFirstLine(edge.to))) * line_height, line_height);
        _, const start_y = self.arrowStart(edge, code_font);
        node.x = caller.x + caller.width + column_gap;
        node.y = @round(start_y - headerHeight(code_font) / 2);
        var tries: usize = 0;
        while (tries < self.nodes.items.len) : (tries += 1) {
            var in_the_way: ?*const Node = null;
            for (self.nodes.items, settled) |*other, is_settled| {
                if (!is_settled or other == node) continue;
                const other_with_gap: kit.Rect = .{ .x = other.x - column_gap / 2, .y = other.y - row_gap, .width = other.width + column_gap, .height = other.height + 2 * row_gap };
                if (overlaps(other_with_gap, .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height })) in_the_way = other;
            }
            const other = in_the_way orelse break;
            node.y = other.y + other.height + row_gap;
        }
        _ = self.joinTray(edge.to, code_font);
    }

    /// The call whose name is under the mouse in an open box's code, if any.
    fn callUnderMouse(self: *const GraphView, view: View, code_font: *const kit.Font, node_index: usize, mouse: kit.Mouse) ?usize {
        const node = &self.nodes.items[node_index];
        if (!node.is_open) return null;
        const code = codeArea(node, code_font);
        if (!mouse.isOver(view.rect(code.x, code.y, code.width, code.height))) return null;
        const line_height = code_font.line_height_in_points;
        const canvas_y = (mouse.y_in_points - view.origin_y) / view.zoom;
        const line: usize = @intFromFloat(@max(0, (canvas_y - code.y + node.code_scroll) / line_height));
        for (self.edges.items, 0..) |edge, index| {
            if (edge.from != node_index or edge.call_line != line) continue;
            const start, const end = self.callNameSpan(edge) orelse continue;
            const text = node.lines.items[line];
            const text_x = view.x(node.x + side_padding + gutterWidth(node, code_font) - node.code_scroll_x);
            const left = text_x + code_font.measureLineWidth(text[0..start]) * view.zoom;
            const right = text_x + code_font.measureLineWidth(text[0..end]) * view.zoom;
            if (mouse.x_in_points >= left and mouse.x_in_points < right) return index;
        }
        return null;
    }

    /// Where the called function's name is in the calling line (as byte offsets).
    fn callNameSpan(self: *const GraphView, edge: Edge) ?[2]usize {
        const line = edge.call_line orelse return null;
        const text = self.nodes.items[edge.from].lines.items[line];
        const call_start = std.mem.indexOf(u8, text, edge.call) orelse return null;
        const name = self.nodes.items[edge.to].function.name;
        const name_start = call_start + (std.mem.indexOf(u8, text[call_start..], name) orelse return null);
        return .{ name_start, name_start + name.len };
    }

    /// The region being dragged out with Shift, on screen, if one is.
    fn selectionRegion(self: *const GraphView, mouse: kit.Mouse) ?kit.Rect {
        const press = self.press orelse return null;
        if (press.grabbed != .region or !press.is_drag) return null;
        return .{
            .x = @min(press.mouse_x, mouse.x_in_points),
            .y = @min(press.mouse_y, mouse.y_in_points),
            .width = @abs(mouse.x_in_points - press.mouse_x),
            .height = @abs(mouse.y_in_points - press.mouse_y),
        };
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
    /// A box's size: its header, and when it's open, its code. With `fits` (the
    /// graph-fit-boxes setting), a box not sized by hand shows its whole function, every
    /// line at full width.
    fn sizeNode(node: *Node, code_font: *const kit.Font, title_font: *const kit.Font, fits: bool) void {
        node.fits = fits and node.custom_width == null and node.custom_line_count == null;
        const header_width = header_text_left + titleWidth(shownFunction(node), code_font, title_font) + side_padding;
        node.width = @max(node_min_width, @ceil(header_width));
        node.height = headerHeight(code_font);
        // Sized by hand: as wide as it was dragged (the height follows its line count).
        defer if (node.custom_width) |width| {
            node.width = @max(node_min_width, width);
        };
        if (!node.is_open) return;
        var code_width: f32 = 0;
        for (node.lines.items) |line| code_width = @max(code_width, code_font.measureLineWidth(line));
        node.code_width = code_width;
        if (node.fits) {
            // As wide as the function and a line either side need, however wide that is.
            const first = node.function.first_line -| resting_context_lines;
            const end = @min(node.function.last_line + 1 + resting_context_lines, node.lineCount());
            var function_width: f32 = 0;
            for (node.lines.items[first..end]) |line| function_width = @max(function_width, code_font.measureLineWidth(line));
            node.width = @max(node.width, @ceil(gutterWidth(node, code_font) + function_width + 2 * side_padding));
        } else {
            const max_width = gutterWidth(node, code_font) + max_code_columns * code_font.measureLineWidth("m") + 2 * side_padding;
            node.width = @min(max_width, @max(node.width, @ceil(gutterWidth(node, code_font) + code_width + 2 * side_padding)));
        }
        node.height += @as(f32, @floatFromInt(node.visibleLineCount())) * code_font.line_height_in_points + 2 * header_padding;
    }

    /// Sizes every box, and when asked (`a`), lays them out: in columns left to right,
    /// each function in the column after the furthest one calling it. Down each column,
    /// a box sits level with the line calling it, so most arrows run straight across;
    /// where two would overlap, the later one moves down. An arrow that skips columns
    /// gets a waypoint in each one it crosses, which takes a place there like a thin,
    /// invisible box: so the arrow gets a lane of its own, rather than running under a box.
    fn layOut(self: *GraphView, code_font: *const kit.Font, title_font: *const kit.Font) !void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        for (self.nodes.items) |*node| sizeNode(node, code_font, title_font, self.fits_boxes);
        if (!self.needs_arranging) return;
        self.needs_arranging = false;
        const allocator = self.allocator;
        const columns = try self.assignColumns();
        defer allocator.free(columns);
        // A struct's methods share its tray: one column (the leftmost of theirs).
        for (self.nodes.items, 0..) |node, index| {
            if (!node.is_visible) continue;
            const container = node.container orelse continue;
            for (self.nodes.items, 0..) |other, other_index| {
                if (other.is_visible and other.container == container) columns[index] = @min(columns[index], columns[other_index]);
            }
        }
        var column_count: usize = 0;
        for (self.nodes.items, columns) |node, column| {
            if (node.is_visible) column_count = @max(column_count, column + 1);
        }

        // A slot per box in the graph (`node_slots` says which), anchored by the middle
        // of its header (where arrows arrive).
        var slots: std.ArrayList(Slot) = .empty;
        defer slots.deinit(allocator);
        const node_slots = try allocator.alloc(usize, self.nodes.items.len);
        defer allocator.free(node_slots);
        const header_middle = headerHeight(code_font) / 2;
        // A tray is one slot, its methods stacked in it: each one's distance down it.
        const member_offsets = try allocator.alloc(f32, self.nodes.items.len);
        defer allocator.free(member_offsets);
        @memset(member_offsets, 0);
        for (self.nodes.items, columns, node_slots, 0..) |node, column, *node_slot, index| {
            if (!node.is_visible) continue;
            const container = node.container orelse {
                node_slot.* = slots.items.len;
                try slots.append(allocator, .{ .column = column, .width = node.width, .height = node.height, .anchor = header_middle });
                continue;
            };
            const earlier_member = for (self.nodes.items[0..index], 0..) |earlier, earlier_index| {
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
            const tray_top = tray_padding + self.trayTopHeight(code_font, container);
            member_offsets[index] = tray_top;
            const tray_width = @max(node.width, self.fieldColumns(code_font, container).width) + 2 * tray_padding;
            try slots.append(allocator, .{ .column = column, .width = tray_width, .height = tray_top + node.height + tray_padding, .anchor = tray_top + header_middle });
        }
        // Waypoints, and the links between neighbouring columns' slots (each arrow, cut
        // into one link per column it crosses): each knows how far down its first slot
        // it leaves from (the calling line, for a box).
        var links: std.ArrayList(Link) = .empty;
        defer links.deinit(allocator);
        var waypoint_slots: std.ArrayList(usize) = .empty;
        defer waypoint_slots.deinit(allocator);
        self.waypoints.clearRetainingCapacity();
        for (self.edges.items) |*edge| {
            edge.first_waypoint = self.waypoints.items.len;
            edge.waypoint_count = 0;
            if (!self.edgeIsShown(edge.*)) continue;
            const caller = &self.nodes.items[edge.from];
            _, const leaves_at = self.arrowStart(edge.*, code_font);
            var previous = node_slots[edge.from];
            var offset = leaves_at - caller.y + member_offsets[edge.from];
            // Between two methods in one tray: nothing to lay out.
            if (node_slots[edge.from] == node_slots[edge.to]) continue;
            var column = columns[edge.from] + 1;
            while (column < columns[edge.to]) : (column += 1) {
                const slot = slots.items.len;
                try slots.append(allocator, .{ .column = column, .width = 0, .height = waypoint_height, .anchor = waypoint_height / 2 });
                try links.append(allocator, .{ .from = previous, .to = slot, .offset = offset });
                try self.waypoints.append(allocator, .{});
                try waypoint_slots.append(allocator, slot);
                edge.waypoint_count += 1;
                previous = slot;
                offset = waypoint_height / 2;
            }
            try links.append(allocator, .{ .from = previous, .to = node_slots[edge.to], .offset = offset });
        }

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
        // Everything where its slot went (from the top of the canvas).
        var top: f32 = std.math.inf(f32);
        for (slots.items) |slot| top = @min(top, slot.y);
        for (self.nodes.items, node_slots, member_offsets) |*node, node_slot, member_offset| {
            if (!node.is_visible) continue;
            node.x = slots.items[node_slot].x + if (node.container != null) @as(f32, tray_padding) else 0;
            node.y = slots.items[node_slot].y + member_offset - top;
        }
        for (self.waypoints.items, waypoint_slots.items) |*waypoint, slot_index| {
            const slot = slots.items[slot_index];
            waypoint.* = .{ .left_x = column_xs[slot.column], .right_x = column_xs[slot.column] + column_widths[slot.column], .y = slot.y - top + slot.anchor };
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
                if (!self.edgeIsShown(edge)) continue;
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
                    if (!self.edgeIsShown(edge) or edge.from != index or columns[edge.to] <= column.*) continue;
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
            if (!node.is_visible) continue;
            width = @max(width, node.x + node.width);
            height = @max(height, node.y + node.height);
        }
        return .{ width, height };
    }

    // ---- Drawing ----
    // Everything is laid out in canvas points; `View` turns those into screen points, with
    // the pan and the zoom.

    /// Draws the graph, and handles the mouse over it. Returns the pointer to show.
    pub fn draw(self: *GraphView, renderer: *kit.Renderer, code_font: *const kit.Font, title_font: *const kit.Font, area: kit.Rect, scroll_delta_x: f32, scroll_delta_y: f32, seconds: f32, mouse: kit.Mouse) kit.Pointer {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        const section = kit.profiler.section("graph");
        defer section.end();
        const line_height = code_font.line_height_in_points;
        if (!self.has_placed_view) {
            // Each box's code starts scrolled to its function (with a line above), before
            // laying out, which lines boxes up with the lines calling them.
            for (self.nodes.items, 0..) |*node, index| {
                node.code_scroll = clampScroll(node, @as(f32, @floatFromInt(self.restingFirstLine(index))) * line_height, line_height);
            }
        }
        if (!self.is_laid_out) {
            self.layOut(code_font, title_font) catch return .arrow;
            self.is_laid_out = true;
            for (self.nodes.items) |*node| node.code_scroll = clampScroll(node, node.code_scroll, line_height);
        }
        if (!self.has_placed_view) {
            self.has_placed_view = true;
            // Start with the first box near the left, halfway down: the graph grows right.
            // A whole graph shown at once is zoomed out to fit.
            const width, const height = self.canvasSize();
            if (self.fits_on_first_draw) {
                // Zoomed out to fit, but no further than it can still be read: then it
                // starts from the left, and you pan along.
                self.zoom = std.math.clamp(@min(area.width / (width + 2 * view_margin), area.height / (height + 2 * view_margin)), readable_zoom, 1);
            }
            self.pan_x = -view_margin / self.zoom;
            self.pan_y = @round(height / 2 - area.height / (2 * self.zoom));
        }
        self.last_area = area;
        // A box + just added, now it's sized: clear of the others (or in its struct's
        // tray), with the view gliding over to it.
        if (self.pending_placement) |node_index| if (self.is_laid_out) {
            self.pending_placement = null;
            const node = &self.nodes.items[node_index];
            node.code_scroll = clampScroll(node, @as(f32, @floatFromInt(self.restingFirstLine(node_index))) * line_height, line_height);
            if (!self.joinTray(node_index, code_font)) {
                // Clear of everything there: the box, and the tray it starts, if it's a
                // method (its top sits above the box).
                const above: f32 = if (node.container) |container| tray_padding + self.trayTopHeight(code_font, container) else 0;
                const around: f32 = if (node.container != null) tray_padding else 0;
                const footprint: kit.Rect = .{ .x = node.x - around, .y = node.y - above, .width = node.width + 2 * around, .height = node.height + above + around };
                self.updateTrays(code_font);
                node.y = @round(self.firstClearY(footprint, node.container) + above);
            }
            // With its tray's top in view, if it's in one.
            const top = if (node.container) |container| node.y - tray_padding - self.trayTopHeight(code_font, container) else node.y;
            self.pan_goal = .{ node.x + node.width / 2 - area.width / 2 / self.zoom, top - 40 / self.zoom };
        };
        // A whole file just added, now its boxes are sized: laid out together.
        if (self.pending_file_layout and self.is_laid_out) {
            self.pending_file_layout = false;
            _ = self.layOutSelection(.hierarchy) catch 0;
            var left: f32 = std.math.inf(f32);
            var top: f32 = std.math.inf(f32);
            for (self.nodes.items) |node| if (node.is_visible and node.is_selected) {
                left = @min(left, node.x);
                top = @min(top, node.y);
            };
            if (left != std.math.inf(f32)) self.pan_goal = .{ left - 40 / self.zoom, top - 40 / self.zoom };
        }
        // Boxes for calls, now they're sized: moved down clear of the others, staying
        // as near their call as they can.
        if (self.is_laid_out and self.pending_link_placements.items.len > 0) {
            // In the order they came (their calls' order): each fits round the boxes
            // already placed, not the ones still waiting, so they stay in that order.
            for (self.pending_link_placements.items) |node_index| self.nodes.items[node_index].is_visible = false;
            for (self.pending_link_placements.items) |node_index| {
                const node = &self.nodes.items[node_index];
                node.code_scroll = clampScroll(node, @as(f32, @floatFromInt(self.restingFirstLine(node_index))) * line_height, line_height);
                node.y = @round(self.firstClearY(.{ .x = node.x, .y = node.y, .width = node.width, .height = node.height }, null));
                node.is_visible = true;
            }
            self.pending_link_placements.clearRetainingCapacity();
        }
        self.handleMouse(View.of(self, area), code_font, title_font, scroll_delta_x, scroll_delta_y, mouse);
        if (!self.is_laid_out) return .arrow; // a box opened or closed: drawn next frame
        if (self.pan_goal) |goal| {
            self.pan_x = kit.glideTowards(self.pan_x, goal[0], glide_speed, seconds);
            self.pan_y = kit.glideTowards(self.pan_y, goal[1], glide_speed, seconds);
            if (self.pan_x == goal[0] and self.pan_y == goal[1]) self.pan_goal = null;
        }
        self.glideZoom(area, seconds);
        self.glideToLayout(seconds);
        const view = View.of(self, area);
        const dragging = if (self.press) |press| press.is_drag else self.caller_ring != null;
        self.updatePopover(view, code_font, title_font, mouse, seconds);
        const over_popover = self.isOverPopover(view, code_font, title_font, mouse);
        const hovered = if (dragging or over_popover) null else self.nodeAt(view, mouse);
        self.updateTrays(code_font);
        if (self.pending_tray_placement) |container| {
            self.pending_tray_placement = null;
            self.placePinnedTray(container);
            self.updateTrays(code_font);
        }
        // A tray's name under the mouse: everything that doesn't use its struct fades.
        const focus = if (dragging or over_popover or hovered != null) null else self.trayTopAt(view, code_font, mouse);

        renderer.setClip(area);
        defer renderer.setClip(null);
        self.drawTrays(renderer, view, code_font, focus);
        // Arrows first, under the boxes; the hovered box's last, on top of the others.
        for (0..2) |pass| {
            for (self.edges.items) |edge| {
                if (!self.edgeIsShown(edge)) continue;
                const is_lit = hovered != null and (edge.from == hovered.? or edge.to == hovered.?);
                if (is_lit != (pass == 1)) continue;
                // Calls between methods in one tray are quieter (a big struct has many),
                // unless one of the two is selected; hovered, they light up like any other.
                const from = &self.nodes.items[edge.from];
                const to = &self.nodes.items[edge.to];
                const is_in_one_tray = from.container != null and from.container == to.container;
                const is_quiet = is_in_one_tray and !from.is_selected and !to.is_selected;
                const waypoints = self.waypoints.items[edge.first_waypoint..][0..edge.waypoint_count];
                const start_x, const start_y = self.arrowStart(edge, code_font);
                const color = if (is_lit) theme.graph_edge_lit else if (is_quiet) theme.graph_edge_in_tray else if (edge.is_certain) theme.graph_edge else theme.graph_edge_uncertain;
                drawArrow(renderer, view, start_x, start_y, self.nodes.items[edge.to], waypoints, code_font, color);
            }
        }
        const region = self.selectionRegion(mouse);
        for (self.nodes.items, 0..) |*node, index| {
            if (!node.is_visible) continue;
            if (node.caller_count == null) node.caller_count = if (self.index) |code| if (node.function_id) |id| code.callerCount(id) else 0 else 0;
            if (self.is_laid_out) node.code_scroll_x = @min(node.code_scroll_x, maxScrollX(node, code_font));
            // Boxes inside a region being dragged out show as selected already.
            const in_region = if (region) |band| overlaps(band, view.rect(node.x, node.y, node.width, node.height)) else false;
            self.drawNode(renderer, view, code_font, title_font, node, index, hovered, node.is_selected or in_region, mouse);
            self.drawPorts(renderer, view, code_font, index, hovered);
            if (focus) |container| if (!self.usesStruct(node, container)) {
                // Wide enough to cover its ports, on its edges.
                renderer.drawRect(view.rect(node.x - port_reach, node.y - 1, node.width + 2 * port_reach, node.height + 2), .{ .fill_color = theme.graph_unfocused_veil, .corner_radii = @splat(view.size(corner_radius)) });
            };
            const is_resizing = if (self.press) |press| press.grabbed == .corner and press.grabbed.corner.index == index else false;
            if (hovered == index or is_resizing) drawGrip(renderer, view.x(node.x + node.width), view.y(node.y + node.height));
        }
        if (region) |band| {
            renderer.drawRect(band, .{ .fill_color = theme.graph_region_fill, .border_width = 1, .border_color = theme.graph_selected_border });
        }
        if (self.caller_ring) |*ring| {
            ring.glide(seconds);
            self.updateRingPreview(ring, view, code_font, seconds);
            self.drawCallerRing(renderer, view, code_font, title_font, ring);
        } else if (self.press == null and !over_popover) {
            if (self.leftPortAt(view, code_font, mouse)) |index| self.drawCallerCount(renderer, view, code_font, index);
        }
        self.drawPopover(renderer, view, code_font, title_font);
        return if (over_popover) .arrow else self.pointerFor(view, mouse);
    }

    // ---- Popovers ----

    /// Opens a popover once the mouse has rested on a port or a closed box for a moment;
    /// keeps it open while the mouse is on it (or on what opened it, or crossing the gap
    /// between); closes it a moment after the mouse leaves. None while dragging.
    fn updatePopover(self: *GraphView, view: View, code_font: *const kit.Font, title_font: *const kit.Font, mouse: kit.Mouse, seconds: f32) void {
        if (self.press != null or self.caller_ring != null) {
            self.popover_pending = null;
            return;
        }
        if (self.popover) |*popover| {
            const still_there = self.isOverPopover(view, code_font, title_font, mouse) or
                (if (self.popoverAnchorAt(view, code_font, mouse)) |anchor| anchor.eql(popover.anchor) else false);
            popover.seconds_away = if (still_there) 0 else popover.seconds_away + seconds;
            if (still_there) {
                self.popover_pending = null;
                return;
            }
            if (popover.seconds_away >= popover_close_delay) self.popover = null;
        }
        const anchor = self.popoverAnchorAt(view, code_font, mouse) orelse {
            self.popover_pending = null;
            return;
        };
        const mouse_moved = @abs(mouse.x_in_points - self.last_mouse_x) + @abs(mouse.y_in_points - self.last_mouse_y) > rest_tolerance;
        self.last_mouse_x = mouse.x_in_points;
        self.last_mouse_y = mouse.y_in_points;
        if (self.popover_pending == null or !self.popover_pending.?.eql(anchor) or mouse_moved) {
            self.popover_pending = anchor;
            self.seconds_pending = 0;
        }
        self.seconds_pending += seconds;
        if (self.seconds_pending < popover_open_delay) return;
        self.popover_pending = null;
        const shows = self.popoverTarget(anchor) orelse return;
        const target = &self.nodes.items[shows];
        const line_height = code_font.line_height_in_points;
        self.popover = .{ .anchor = anchor, .shows = shows, .scroll = @as(f32, @floatFromInt(target.function.first_line -| resting_context_lines)) * line_height };
        self.popover.?.scroll = self.clampPopoverScroll(self.popover.?.scroll, code_font);
    }

    /// What the mouse is on that has a popover: a port, or a closed box.
    fn popoverAnchorAt(self: *const GraphView, view: View, code_font: *const kit.Font, mouse: kit.Mouse) ?PopoverAnchor {
        if (self.portAt(view, code_font, mouse)) |port| return .{ .node = port.node, .kind = .{ .port = port.line } };
        const index = self.nodeAt(view, mouse) orelse return null;
        if (self.nodes.items[index].is_open or self.cornerAt(view, mouse) != null) return null;
        return .{ .node = index, .kind = .closed_box };
    }

    /// The box a popover shows: the function called from the port (the first, if its line
    /// makes several calls), or the closed box itself.
    fn popoverTarget(self: *const GraphView, anchor: PopoverAnchor) ?usize {
        switch (anchor.kind) {
            .closed_box => return anchor.node,
            .port => |line| for (self.edges.items) |edge| {
                if (edge.from == anchor.node and self.portOf(edge) == line) return edge.to;
            },
        }
        return null;
    }

    /// Where the popover goes on screen: for a port, just right of the box, level with the
    /// port (or left of it when there's no room); for a closed box, under it. It's drawn
    /// at full size, whatever the zoom, so it can be read when zoomed out.
    fn popoverRect(self: *const GraphView, view: View, code_font: *const kit.Font, title_font: *const kit.Font, popover: Popover) kit.Rect {
        const node = &self.nodes.items[popover.anchor.node];
        const target = &self.nodes.items[popover.shows];
        const code_width = codeWidthOf(target, code_font);
        const header_width = titleWidth(target.function, code_font, title_font);
        const width = std.math.clamp(@max(gutterWidth(target, code_font) + code_width, header_width) + 2 * side_padding, popover_min_width, popover_max_width);
        const line_count: f32 = @floatFromInt(@min(target.lineCount(), popover_max_lines));
        const header_height = if (popover.anchor.hasHeader()) headerHeight(code_font) else 0;
        const height = header_height + 2 * header_padding + line_count * code_font.line_height_in_points;
        const area = view.area;
        switch (popover.anchor.kind) {
            // A port's popover goes beside the box, level with the port: where the call leads.
            .port => |port| {
                const anchor_y = port_y: {
                    const edge_index = self.firstEdgeOfPort(popover.anchor.node, port) orelse break :port_y view.y(node.y);
                    _, const y = self.arrowStart(self.edges.items[edge_index], code_font);
                    break :port_y view.y(y) - headerHeight(code_font) / 2;
                };
                const right_of_box = view.x(node.x + node.width) + popover_gap;
                const fits_right = right_of_box + width <= area.x + area.width;
                const x = if (fits_right) right_of_box else view.x(node.x) - popover_gap - width;
                const y = std.math.clamp(anchor_y, area.y, @max(area.y, area.y + area.height - height));
                return .{ .x = @round(x), .y = @round(y), .width = width, .height = height };
            },
            // A closed box's popover goes under it (or over it, when there's no room below),
            // like the box opened: it's the box's own code.
            .closed_box => {
                const below_box = view.y(node.y + node.height) + popover_gap;
                const fits_below = below_box + height <= area.y + area.height;
                const y = if (fits_below) below_box else view.y(node.y) - popover_gap - height;
                const x = std.math.clamp(view.x(node.x), area.x, @max(area.x, area.x + area.width - width));
                return .{ .x = @round(x), .y = @round(y), .width = width, .height = height };
            },
        }
    }

    /// How far a popover's code can scroll sideways: the widest line, less the room for it.
    fn popoverMaxScrollX(self: *const GraphView, view: View, code_font: *const kit.Font, title_font: *const kit.Font) f32 {
        const popover = self.popover orelse return 0;
        const target = &self.nodes.items[popover.shows];
        const rect = self.popoverRect(view, code_font, title_font, popover);
        const text_width = rect.width - 2 * side_padding - gutterWidth(target, code_font);
        return @max(0, codeWidthOf(target, code_font) - text_width);
    }

    fn firstEdgeOfPort(self: *const GraphView, node_index: usize, port: ?usize) ?usize {
        for (self.edges.items, 0..) |edge, index| {
            if (edge.from == node_index and self.portOf(edge) == port) return index;
        }
        return null;
    }

    /// Whether the mouse is on the open popover, or in the gap between it and its box.
    fn isOverPopover(self: *const GraphView, view: View, code_font: *const kit.Font, title_font: *const kit.Font, mouse: kit.Mouse) bool {
        const popover = self.popover orelse return false;
        const rect = self.popoverRect(view, code_font, title_font, popover);
        // The gap is beside it for a port's popover, above and below it for a closed box's.
        const reach = popover_gap + port_reach;
        const with_gap: kit.Rect = switch (popover.anchor.kind) {
            .port => .{ .x = rect.x - reach, .y = rect.y, .width = rect.width + 2 * reach, .height = rect.height },
            .closed_box => .{ .x = rect.x, .y = rect.y - reach, .width = rect.width, .height = rect.height + 2 * reach },
        };
        return mouse.isOver(with_gap);
    }

    fn clampPopoverScroll(self: *const GraphView, scroll: f32, code_font: *const kit.Font) f32 {
        const popover = self.popover orelse return 0;
        const target = &self.nodes.items[popover.shows];
        const line_height = code_font.line_height_in_points;
        const hidden_lines = target.lineCount() -| popover_max_lines;
        return std.math.clamp(scroll, 0, @as(f32, @floatFromInt(hidden_lines)) * line_height);
    }

    /// A click on a port popover's header makes it real: follows the port's calls. (The
    /// closed box's popover has no header: its box's own opens it.) The popover closes.
    fn clickPopoverHeader(self: *GraphView, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const popover = self.popover orelse return;
        self.popover = null;
        switch (popover.anchor.kind) {
            .port => |line| {
                for (self.edges.items) |*edge| {
                    if (edge.from == popover.anchor.node and self.portOf(edge.*) == line) edge.is_followed = true;
                }
                self.updateVisibility(code_font, title_font);
            },
            .closed_box => {
                self.nodes.items[popover.anchor.node].is_open = true;
                self.is_laid_out = false;
            },
        }
    }

    /// The popover: the header ("Type.name" and the file), then the code, the function in
    /// colour and the lines around it greyed out, scrolled by the wheel.
    fn drawPopover(self: *GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const popover = self.popover orelse return;
        const rect = self.popoverRect(view, code_font, title_font, popover);
        const text_area = self.drawCodePanel(renderer, view, code_font, title_font, rect, popover.shows, popover.anchor.hasHeader(), popover.scroll, popover.scroll_x, null);
        const max_x = self.popoverMaxScrollX(view, code_font, title_font);
        if (max_x > 0) self.popover.?.scrollbar.draw(renderer, text_area, text_area.width + max_x, popover.scroll_x);
    }

    /// A box's code at full size, whatever the zoom, in `rect` on screen (a popover, or the
    /// ring's preview of a caller): with its title on top if `has_header`, scrolled
    /// `scroll` down and `scroll_x` across, its calls' lines marked, and `marked_line`
    /// brighter. Returns where the code's text is (for a scrollbar).
    fn drawCodePanel(self: *const GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, title_font: *const kit.Font, rect: kit.Rect, node_index: usize, has_header: bool, scroll: f32, scroll_x: f32, marked_line: ?usize) kit.Rect {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        const target = &self.nodes.items[node_index];
        renderer.setClip(view.area);
        renderer.drawRect(rect, .{ .fill_color = theme.graph_node_background, .corner_radii = @splat(corner_radius) });
        defer renderer.drawRect(rect, .{ .fill_color = .{ 0, 0, 0, 0 }, .corner_radii = @splat(corner_radius), .border_width = 1, .border_color = theme.graph_edge_lit });

        const header_height: f32 = if (has_header) headerHeight(code_font) else 0;
        if (has_header) {
            // At full size, so in screen points: a view that changes nothing.
            const screen: View = .{ .area = view.area, .origin_x = 0, .origin_y = 0, .zoom = 1 };
            drawFunctionTitle(renderer, screen, code_font, title_font, target.function, rect.x + side_padding, rect.x + rect.width - side_padding, rect.y);
            renderer.drawRect(.{ .x = rect.x, .y = rect.y + header_height, .width = rect.width, .height = 1 }, .{ .fill_color = theme.graph_node_border });
        }

        const line_height = code_font.line_height_in_points;
        const code: kit.Rect = .{ .x = rect.x + 1, .y = rect.y + header_height + header_padding, .width = rect.width - 2, .height = rect.height - header_height - 2 * header_padding };
        renderer.setClip(intersect(code, view.area));
        defer renderer.setClip(view.area);
        const gutter = gutterWidth(target, code_font);
        const digit_width = code_font.measureLineWidth("0");
        const first_line: usize = @intFromFloat(@max(0, scroll / line_height));
        const last_line = @min(target.lineCount(), first_line + popover_max_lines + 1);
        // The call marks and line numbers stay put; the code scrolls sideways under its
        // own clip, right of the numbers.
        for (first_line..last_line) |line| {
            const y = code.y + @as(f32, @floatFromInt(line)) * line_height - scroll;
            if (line == marked_line) {
                renderer.drawRect(.{ .x = code.x, .y = y, .width = code.width, .height = line_height }, .{ .fill_color = theme.graph_call_line_lit });
            } else if (self.callFrom(node_index, line) != null) {
                renderer.drawRect(.{ .x = code.x, .y = y, .width = code.width, .height = line_height }, .{ .fill_color = theme.graph_call_line });
            }
            var number_buffer: [24]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buffer, "{d}", .{target.function.first_line_number + line}) catch "";
            const number_right = rect.x + side_padding + gutter - line_number_gap_columns * digit_width;
            renderer.drawText(code_font, number, number_right - code_font.measureLineWidth(number), y, theme.line_number);
        }
        const text_left = rect.x + side_padding + gutter;
        const text_area: kit.Rect = .{ .x = text_left, .y = code.y, .width = code.x + code.width - text_left, .height = code.height };
        renderer.setClip(intersect(text_area, view.area));
        for (first_line..last_line) |line| {
            const y = code.y + @as(f32, @floatFromInt(line)) * line_height - scroll;
            const text = target.lines.items[line];
            const text_x = text_left - scroll_x;
            const is_in_function = line >= target.function.first_line and line <= target.function.last_line;
            if (is_in_function) {
                drawCodeLine(renderer, code_font, code_line.kindsForLine(target.kinds, target.function.source, text), text, text_x, y, 1);
            } else {
                renderer.drawText(code_font, text, text_x, y, theme.graph_context_text);
            }
        }
        return text_area;
    }

    /// The first line a box's code shows when it's not scrolled: a line above the
    /// function, unless that would leave its last call out of view; then low enough to
    /// show that call (so its arrows leave from their lines).
    fn restingFirstLine(self: *const GraphView, node_index: usize) usize {
        const node = &self.nodes.items[node_index];
        var first = node.function.first_line -| resting_context_lines;
        var last_call: ?usize = null;
        for (self.edges.items) |edge| {
            if (edge.from != node_index) continue;
            const line = edge.call_line orelse continue;
            last_call = @max(last_call orelse line, line);
        }
        if (last_call) |line| {
            const visible = node.visibleLineCount();
            if (line + 2 > first + visible) first = line + 2 - visible;
        }
        return first;
    }

    /// The box under the mouse, if any (the topmost: the last drawn).
    fn nodeAt(self: *const GraphView, view: View, mouse: kit.Mouse) ?usize {
        if (!mouse.isOver(view.area)) return null;
        var found: ?usize = null;
        for (self.nodes.items, 0..) |node, index| {
            if (node.is_visible and mouse.isOver(view.rect(node.x, node.y, node.width, node.height))) found = index;
        }
        return found;
    }

    /// Where an open box's code is, in canvas points.
    fn codeArea(node: *const Node, code_font: *const kit.Font) kit.Rect {
        return .{
            .x = node.x,
            .y = node.y + headerHeight(code_font) + header_padding,
            .width = node.width,
            .height = @as(f32, @floatFromInt(node.visibleLineCount())) * code_font.line_height_in_points,
        };
    }

    /// Where an open box's code text is (right of its line numbers), in canvas points: it
    /// scrolls sideways under this.
    fn codeTextArea(node: *const Node, code_font: *const kit.Font) kit.Rect {
        const code = codeArea(node, code_font);
        const left = node.x + side_padding + gutterWidth(node, code_font);
        return .{ .x = left, .y = code.y, .width = node.x + node.width - 1 - left, .height = code.height };
    }

    /// How far a box's code can scroll sideways.
    fn maxScrollX(node: *const Node, code_font: *const kit.Font) f32 {
        return @max(0, node.code_width + side_padding - codeTextArea(node, code_font).width);
    }

    /// The wheel zooms (around the mouse), or, over an open box's code, scrolls the code.
    /// A press on a box grabs it, to move it (a click selects it, or on its chevron, opens
    /// or closes it); a press anywhere else grabs the canvas, to pan it.
    fn handleMouse(self: *GraphView, view: View, code_font: *const kit.Font, title_font: *const kit.Font, scroll_delta_x: f32, scroll_delta_y: f32, mouse: kit.Mouse) void {
        // While the ball's out, it has the mouse to itself.
        if (self.caller_ring != null) return self.dragCallerRing(view, code_font, title_font, mouse);
        const line_height = code_font.line_height_in_points;
        // The popover gets the mouse first: the wheel scrolls it, and a click on its
        // header makes it real (anywhere else on it, a click does nothing).
        if (self.popover != null and self.press == null and self.isOverPopover(view, code_font, title_font, mouse)) {
            const rect = self.popoverRect(view, code_font, title_font, self.popover.?);
            if (scroll_delta_y != 0) self.popover.?.scroll = self.clampPopoverScroll(self.popover.?.scroll - scroll_delta_y, code_font);
            if (scroll_delta_x != 0) {
                const max_x = self.popoverMaxScrollX(view, code_font, title_font);
                self.popover.?.scroll_x = std.math.clamp(self.popover.?.scroll_x - scroll_delta_x, 0, max_x);
            }
            if (mouse.left_button_was_pressed and mouse.isOver(rect)) {
                const on_header = self.popover.?.anchor.hasHeader() and mouse.y_in_points < rect.y + headerHeight(code_font);
                if (on_header) self.clickPopoverHeader(code_font, title_font);
                return;
            }
            if (mouse.isOver(rect)) return;
        }
        const hovered = self.nodeAt(view, mouse);
        if ((scroll_delta_y != 0 or scroll_delta_x != 0) and mouse.isOver(view.area) and self.press == null) {
            self.pan_goal = null;
            // The wheel scrolls a box's code once the box is clicked (selected); anywhere
            // else, even over another box, it zooms.
            const scrolls_code = if (hovered) |index| over_code: {
                const node = &self.nodes.items[index];
                const code = codeArea(node, code_font);
                break :over_code node.is_selected and node.is_open and mouse.isOver(view.rect(code.x, code.y, code.width, code.height));
            } else false;
            if (scrolls_code) {
                const node = &self.nodes.items[hovered.?];
                node.code_scroll = clampScroll(node, node.code_scroll - scroll_delta_y / self.zoom, line_height);
                node.code_scroll_x = std.math.clamp(node.code_scroll_x - scroll_delta_x / self.zoom, 0, maxScrollX(node, code_font));
            } else if (scroll_delta_y != 0) {
                self.zoomAround(view, mouse.x_in_points, mouse.y_in_points, scroll_delta_y);
            }
        }

        if (mouse.left_button_was_pressed and mouse.isOver(view.area)) {
            self.pan_goal = null;
            self.zoom_goal = null;
            self.popover = null;
            // A box's corner: a drag resizes it; a double-click goes between the usual
            // size and the whole function.
            if (self.cornerAt(view, mouse)) |index| {
                const node = &self.nodes.items[index];
                if (mouse.click_count == 2) return self.toggleFullSize(index, code_font, title_font);
                self.press = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .grabbed = .{ .corner = .{ .index = index, .width = node.width, .height = node.height } } };
                return;
            }
            // A left port: the ball comes out, with the callers around it.
            if (self.leftPortAt(view, code_font, mouse)) |index| return self.startCallerRing(index, mouse);
            // A port, or Cmd on a call, acts straight away (it's not the start of a drag).
            if (self.portAt(view, code_font, mouse)) |port| {
                return self.togglePort(port.node, port.line, code_font, title_font);
            }
            if (mouse.command_held) if (hovered) |index| if (self.callUnderMouse(view, code_font, index, mouse)) |edge_index| {
                return self.followAndGoTo(edge_index, view.area, code_font, title_font);
            };
            if (hovered == null) if (self.fieldsToggleAt(view, code_font, mouse)) |container| {
                return self.toggleFields(code_font, container);
            };
            if (hovered == null) if (self.trayTopAt(view, code_font, mouse)) |container| {
                self.press = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .grabbed = .{ .tray = container } };
                for (self.nodes.items) |*each| {
                    each.drag_start_x = each.x;
                    each.drag_start_y = each.y;
                }
                for (self.pinned_trays.items) |*pinned| {
                    pinned.drag_start_x = pinned.x;
                    pinned.drag_start_y = pinned.y;
                }
                return;
            };
            self.startPress(view, code_font, hovered, mouse);
        }
        const press = &(self.press orelse return);
        const moved_x = mouse.x_in_points - press.mouse_x;
        const moved_y = mouse.y_in_points - press.mouse_y;
        if (@abs(moved_x) + @abs(moved_y) > drag_threshold) press.is_drag = true;
        if (!mouse.left_button_is_down) return self.endPress(view, mouse);
        if (!press.is_drag) return;
        switch (press.grabbed) {
            .canvas => |start| {
                self.pan_x = start.pan_x - moved_x / self.zoom;
                self.pan_y = start.pan_y - moved_y / self.zoom;
            },
            .node, .tray => {
                // The whole selection moves with whatever part of it was grabbed: its
                // boxes, with the rest of their trays, and its trays. A tray's top that
                // isn't selected moves just its tray.
                const grabbed_tray: ?usize = if (press.grabbed == .tray) press.grabbed.tray else null;
                const moves_selection = if (grabbed_tray) |container| self.isTraySelected(container) else true;
                for (self.pinned_trays.items) |*pinned| {
                    const is_grabbed = if (grabbed_tray) |container| pinned.container == container else false;
                    if (!is_grabbed and !(moves_selection and pinned.is_selected)) continue;
                    pinned.x = @round(pinned.drag_start_x + moved_x / self.zoom);
                    pinned.y = @round(pinned.drag_start_y + moved_y / self.zoom);
                }
                for (self.nodes.items, 0..) |*node, index| {
                    const in_grabbed_tray = if (grabbed_tray) |container| node.container == container else false;
                    const moves = in_grabbed_tray or (moves_selection and self.movesWithSelection(index));
                    if (!moves) continue;
                    node.x = @round(node.drag_start_x + moved_x / self.zoom);
                    node.y = @round(node.drag_start_y + moved_y / self.zoom);
                    // Its arrows' lanes were for where it was: they go straight to it now.
                    for (self.edges.items) |*edge| {
                        if (edge.from == index or edge.to == index) edge.waypoint_count = 0;
                    }
                }
            },
            .region => {},
            .corner => |start| {
                const node = &self.nodes.items[start.index];
                node.custom_width = @round(start.width + moved_x / self.zoom);
                // The height goes in whole lines of code (a closed box keeps its height).
                if (node.is_open) {
                    const code_height = start.height + moved_y / self.zoom - headerHeight(code_font) - 2 * header_padding;
                    node.custom_line_count = @intFromFloat(@max(1, @round(code_height / line_height)));
                }
                sizeNode(node, code_font, title_font, self.fits_boxes);
                node.code_scroll = clampScroll(node, node.code_scroll, line_height);
                // Its arrows' lanes were for its old size: they go straight to it now.
                for (self.edges.items) |*edge| {
                    if (edge.from == start.index or edge.to == start.index) edge.waypoint_count = 0;
                }
            },
        }
    }

    /// A press: on a box, it selects the box (Shift adds it to the selection, or takes it
    /// out), ready to move the selection; on empty canvas, it grabs the canvas, or with
    /// Shift, starts a region.
    fn startPress(self: *GraphView, view: View, code_font: *const kit.Font, hovered: ?usize, mouse: kit.Mouse) void {
        self.press = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .grabbed = .{ .canvas = .{ .pan_x = self.pan_x, .pan_y = self.pan_y } } };
        const index = hovered orelse {
            if (mouse.shift_held) self.press.?.grabbed = .region;
            return;
        };
        const node = &self.nodes.items[index];
        // Beside a file, a double-click on a box opens its function there.
        if (self.is_linked and mouse.click_count == 2 and !mouse.shift_held) {
            self.open_request = node.function_id;
            self.press = null;
            return;
        }
        if (mouse.shift_held) {
            node.is_selected = !node.is_selected;
        } else if (!node.is_selected) {
            self.clearSelection();
            node.is_selected = true;
        }
        self.press.?.grabbed = .{ .node = .{ .index = index, .on_chevron = isOnChevron(view, code_font, node, mouse) and !mouse.shift_held } };
        for (self.nodes.items) |*each| {
            each.drag_start_x = each.x;
            each.drag_start_y = each.y;
        }
        for (self.pinned_trays.items) |*pinned| {
            pinned.drag_start_x = pinned.x;
            pinned.drag_start_y = pinned.y;
        }
    }

    /// The button's up: a click on a chevron opens or closes that box, and a click
    /// elsewhere on a box selects just it; a region selects the boxes it touches; a
    /// click on empty canvas clears the selection.
    fn endPress(self: *GraphView, view: View, mouse: kit.Mouse) void {
        const press = self.press orelse return;
        switch (press.grabbed) {
            .node => |grabbed| if (!press.is_drag and !mouse.shift_held and !grabbed.on_chevron) {
                self.clearSelection();
                self.nodes.items[grabbed.index].is_selected = true;
            } else if (!press.is_drag and grabbed.on_chevron) {
                const node = &self.nodes.items[grabbed.index];
                node.is_open = !node.is_open;
                self.is_laid_out = false;
            },
            .region => if (self.selectionRegion(mouse)) |region| {
                for (self.nodes.items) |*node| {
                    if (node.is_visible and overlaps(region, view.rect(node.x, node.y, node.width, node.height))) node.is_selected = true;
                }
            },
            .canvas => if (!press.is_drag) self.clearSelection(),
            .corner => {},
            // A click on a tray's top selects it (its methods, and itself if it was added
            // on its own), for DEL to take it out.
            .tray => |container| if (!press.is_drag) {
                self.clearSelection();
                for (self.nodes.items) |*node| {
                    if (node.is_visible and node.container == container) node.is_selected = true;
                }
                for (self.pinned_trays.items) |*pinned| {
                    if (pinned.container == container) pinned.is_selected = true;
                }
            },
        }
        self.press = null;
    }

    /// Double-clicking a box's corner: a box sized by hand goes back to the usual size; a
    /// box at the usual size grows to show its whole function, every line at full width
    /// (opening it, if it's closed).
    ///
    ///   usual:  ┌ Buffer.replace ──┐      whole:  ┌ Buffer.replace ─────────────────┐
    ///           │ pub fn replace(… │              │ pub fn replace(self, start, …) {│
    ///           │     const remo…  │              │     const removed = try self.r… │
    ///           └──────────────────┘              │     ...                         │
    ///                                             │ }                               │
    ///                                             └─────────────────────────────────┘
    fn toggleFullSize(self: *GraphView, index: usize, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const node = &self.nodes.items[index];
        self.setFullSize(index, node.custom_width == null and node.custom_line_count == null or !node.is_open, code_font, title_font);
    }

    /// e: the selected boxes grow to show their whole functions, or (when they all do
    /// already) go back to the usual size. Returns false with nothing selected.
    pub fn fitSelection(self: *GraphView, code_font: *const kit.Font, title_font: *const kit.Font) bool {
        var any_selected = false;
        var all_full = true;
        for (self.nodes.items) |node| {
            if (!node.is_visible or !node.is_selected) continue;
            any_selected = true;
            const is_full = node.is_open and node.custom_width != null and node.custom_line_count != null;
            all_full = all_full and is_full;
        }
        if (!any_selected) return false;
        for (self.nodes.items, 0..) |node, index| {
            if (node.is_visible and node.is_selected) self.setFullSize(index, !all_full, code_font, title_font);
        }
        return true;
    }

    /// A box at its whole function's size (opening it), or back to the usual size.
    fn setFullSize(self: *GraphView, index: usize, full: bool, code_font: *const kit.Font, title_font: *const kit.Font) void {
        const node = &self.nodes.items[index];
        const line_height = code_font.line_height_in_points;
        if (full) {
            // The function and a line either side, all of it.
            const first = node.function.first_line -| resting_context_lines;
            const end = @min(node.function.last_line + 1 + resting_context_lines, node.lineCount());
            var code_width: f32 = 0;
            for (node.lines.items[first..end]) |line| code_width = @max(code_width, code_font.measureLineWidth(line));
            const header_width = header_text_left + titleWidth(shownFunction(node), code_font, title_font) + side_padding;
            node.is_open = true;
            node.custom_width = @ceil(@max(header_width, gutterWidth(node, code_font) + code_width + 2 * side_padding));
            node.custom_line_count = end - first;
            node.code_scroll = @as(f32, @floatFromInt(first)) * line_height;
            node.code_scroll_x = 0;
        } else {
            node.custom_width = null;
            node.custom_line_count = null;
            node.code_scroll = @as(f32, @floatFromInt(self.restingFirstLine(index))) * line_height;
        }
        self.is_laid_out = false;
    }

    /// The box whose bottom-right corner is under the mouse, if any (the topmost).
    fn cornerAt(self: *const GraphView, view: View, mouse: kit.Mouse) ?usize {
        if (!mouse.isOver(view.area)) return null;
        var found: ?usize = null;
        for (self.nodes.items, 0..) |node, index| {
            if (!node.is_visible) continue;
            const corner_x = view.x(node.x + node.width);
            const corner_y = view.y(node.y + node.height);
            if (@abs(mouse.x_in_points - corner_x) <= corner_reach and @abs(mouse.y_in_points - corner_y) <= corner_reach) found = index;
        }
        return found;
    }

    /// The pointer for where the mouse is: a resize arrow over a box's corner (or while
    /// resizing one).
    fn pointerFor(self: *const GraphView, view: View, mouse: kit.Mouse) kit.Pointer {
        if (self.press) |press| if (press.grabbed == .corner) return .resize_diagonal;
        if (self.press == null and self.cornerAt(view, mouse) != null) return .resize_diagonal;
        return .arrow;
    }

    /// Zooms in (scrolling up) or out, around the mouse: the wheel moves where the zoom is
    /// going, and it glides there (`glideZoom`), so it eases in rather than stepping.
    fn zoomAround(self: *GraphView, view: View, mouse_x: f32, mouse_y: f32, scroll_delta_y: f32) void {
        const going_to = if (self.zoom_goal) |goal| goal.zoom else self.zoom;
        self.zoom_goal = .{
            .zoom = std.math.clamp(going_to * @exp(scroll_delta_y * zoom_per_point), min_zoom, max_zoom),
            .screen_x = mouse_x,
            .screen_y = mouse_y,
            // What's under the mouse now (part way through a glide, as it's drawn).
            .canvas_x = (mouse_x - view.origin_x) / self.zoom,
            .canvas_y = (mouse_y - view.origin_y) / self.zoom,
        };
    }

    /// Each frame: moves the zoom part of the way to where the wheel took it, fast at
    /// first then slowing, with the point that was under the mouse staying put. It glides
    /// in proportion (0.5 to 1 feels like 1 to 2), so it glides the zoom's logarithm.
    fn glideZoom(self: *GraphView, area: kit.Rect, seconds: f32) void {
        if (self.zoom_goal == null) return;
        const goal = &self.zoom_goal.?;
        // Landing within 0.05% of it: closer than anyone could see the last step.
        const log_zoom = kit.glideTowardsWithin(@log(self.zoom), @log(goal.zoom), zoom_glide_speed, seconds, 0.0005);
        const arrived = log_zoom == @log(goal.zoom);
        self.zoom = if (arrived) goal.zoom else @exp(log_zoom);
        self.pan_x = goal.canvas_x - (goal.screen_x - area.x) / self.zoom;
        self.pan_y = goal.canvas_y - (goal.screen_y - area.y) / self.zoom;
        if (!arrived) return;
        // Coming to rest near 1: carry on to 1 exactly, where text is at its sharpest.
        if (goal.zoom != 1 and @abs(goal.zoom - 1) < 0.02) {
            goal.zoom = 1;
        } else {
            self.zoom_goal = null;
        }
    }

    fn clampScroll(node: *const Node, scroll: f32, line_height: f32) f32 {
        const lowest, const highest = node.scrollLimits(line_height);
        return std.math.clamp(scroll, lowest, highest);
    }

    /// Where an arrow leaves its box, in canvas points: the calling line's right end, when
    /// the box is open (kept within the code that's in view), or the header's.
    fn arrowStart(self: *const GraphView, edge: Edge, code_font: *const kit.Font) struct { f32, f32 } {
        const node = &self.nodes.items[edge.from];
        const line_height = code_font.line_height_in_points;
        const x = node.x + node.width;
        const header_middle = node.y + headerHeight(code_font) / 2;
        const call_line = edge.call_line orelse return .{ x, header_middle };
        if (!node.is_open) return .{ x, header_middle };
        const code = codeArea(node, code_font);
        const line_middle = code.y + @as(f32, @floatFromInt(call_line)) * line_height - node.code_scroll + line_height / 2;
        return .{ x, std.math.clamp(line_middle, code.y + line_height / 2, code.y + code.height - line_height / 2) };
    }

    fn drawNode(self: *const GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, title_font: *const kit.Font, node: *Node, index: usize, hovered: ?usize, looks_selected: bool, mouse: kit.Mouse) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        const area = view.area;
        const box = view.rect(node.x, node.y, node.width, node.height);
        if (box.x > area.x + area.width or box.y > area.y + area.height or box.x + box.width < area.x or box.y + box.height < area.y) return;
        const zoom = view.zoom;
        const corner_radii: [4]f32 = @splat(view.size(corner_radius));
        renderer.drawRect(box, .{ .fill_color = theme.graph_node_background, .corner_radii = corner_radii });
        // The border goes on last, over everything inside (like the header's separator).
        defer renderer.drawRect(box, .{
            .fill_color = .{ 0, 0, 0, 0 },
            .corner_radii = corner_radii,
            .border_width = 1,
            .border_color = if (looks_selected) theme.graph_selected_border else if (hovered == index) theme.graph_edge_lit else theme.graph_node_border,
        });

        // The header: the chevron button, "Type.name", and the file on the right. The
        // button shows it's under the mouse, and darker while pressed.
        const header_height = headerHeight(code_font);
        const button = chevronButton(node, code_font);
        const on_button = hovered == index and isOnChevron(view, code_font, node, mouse);
        const is_pressed = on_button and mouse.left_button_is_down and if (self.press) |press| press.grabbed == .node and press.grabbed.node.on_chevron else false;
        if (on_button) renderer.drawRect(view.rect(button.x, button.y, button.width, button.height), .{
            .fill_color = if (is_pressed) theme.selection_background else theme.hover_background,
            .corner_radii = @splat(view.size(chevron_button_radius)),
        });
        const icon_size = kit.IconSize.small.points();
        const icon_inset = (chevron_button_size - icon_size) / 2;
        kit.drawIconInPoints(renderer, if (node.is_open) .chevron_down else .chevron_right, view.x(button.x + icon_inset), view.y(button.y + icon_inset), view.size(icon_size), if (on_button) theme.text else theme.title_text);
        drawFunctionTitle(renderer, view, code_font, title_font, shownFunction(node), node.x + header_text_left, node.x + node.width - side_padding, node.y);
        if (!node.is_open) return;

        // The code: the function in colour, the lines around it greyed out, and the lines
        // making calls marked.
        renderer.drawRect(view.rect(node.x, node.y + header_height, node.width, 1 / zoom), .{ .fill_color = theme.graph_node_border });
        const line_height = code_font.line_height_in_points;
        const code = codeArea(node, code_font);
        renderer.setClip(intersect(view.rect(code.x + 1, code.y, code.width - 2, code.height), area));
        defer renderer.setClip(area);
        const gutter = gutterWidth(node, code_font);
        const digit_width = code_font.measureLineWidth("0");
        // With Cmd held, the call under the mouse is underlined: Cmd-click follows it.
        const call_under_mouse = if (mouse.command_held and hovered == index) self.callUnderMouse(view, code_font, index, mouse) else null;
        const first_line: usize = @intFromFloat(@max(0, node.code_scroll / line_height));
        const last_line = @min(node.lineCount(), first_line + node.visibleLineCount() + 1);
        // First the call lines' marks and the line numbers, which stay put...
        for (first_line..last_line) |line| {
            const line_y = code.y + @as(f32, @floatFromInt(line)) * line_height - node.code_scroll;
            if (self.callFrom(index, line)) |call| {
                const is_lit = hovered != null and (hovered.? == index or hovered.? == call.to);
                renderer.drawRect(view.rect(code.x + 1, line_y, code.width - 2, line_height), .{ .fill_color = if (is_lit) theme.graph_call_line_lit else theme.graph_call_line });
            }
            var number_buffer: [24]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buffer, "{d}", .{node.function.first_line_number + line}) catch "";
            const number_right = node.x + side_padding + gutter - line_number_gap_columns * digit_width;
            renderer.drawTextScaled(code_font, number, view.x(number_right - code_font.measureLineWidth(number)), view.y(line_y), zoom, theme.line_number);
        }
        // ...then the code, which scrolls sideways under its own clip.
        const text_area = codeTextArea(node, code_font);
        const text_rect = view.rect(text_area.x, text_area.y, text_area.width, text_area.height);
        renderer.setClip(intersect(text_rect, area));
        for (first_line..last_line) |line| {
            const line_y = code.y + @as(f32, @floatFromInt(line)) * line_height - node.code_scroll;
            const is_in_function = line >= node.function.first_line and line <= node.function.last_line;
            const text = node.lines.items[line];
            const text_x = view.x(text_area.x - node.code_scroll_x);
            if (call_under_mouse) |edge_index| if (self.edges.items[edge_index].call_line == line) {
                if (self.callNameSpan(self.edges.items[edge_index])) |span| {
                    const left = text_x + code_font.measureLineWidth(text[0..span[0]]) * zoom;
                    const right = text_x + code_font.measureLineWidth(text[0..span[1]]) * zoom;
                    renderer.drawRect(.{ .x = left, .y = view.y(line_y + line_height) - 2, .width = right - left, .height = 1 }, .{ .fill_color = theme.syntax_function_name });
                }
            };
            if (is_in_function) {
                drawCodeLine(renderer, code_font, code_line.kindsForLine(node.kinds, node.function.source, text), text, text_x, view.y(line_y), zoom);
            } else {
                renderer.drawTextScaled(code_font, text, text_x, view.y(line_y), zoom, theme.graph_context_text);
            }
        }
        renderer.setClip(area);
        const max_scroll_x = maxScrollX(node, code_font);
        if (max_scroll_x > 0) node.code_scrollbar.draw(renderer, text_rect, view.size(text_area.width + max_scroll_x), view.size(node.code_scroll_x));
    }

    /// The ports on a box's right edge: one per line making calls (or one on the header,
    /// when it's closed). Filled once its calls are followed, hollow until then.
    fn drawPorts(self: *const GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, node_index: usize, hovered: ?usize) void {
        // The left port, when something calls it: filled while its ball is out.
        if ((self.nodes.items[node_index].caller_count orelse 0) > 0) {
            const x, const y = self.leftPort(node_index, code_font);
            const color = if (hovered == node_index) theme.graph_edge_lit else theme.graph_port;
            const is_out = if (self.caller_ring) |ring| ring.node == node_index else false;
            drawDot(renderer, view.x(x), view.y(y), @max(2, port_radius * @min(1, view.zoom)), if (is_out) theme.graph_selected_border else theme.graph_node_background, if (is_out) theme.graph_selected_border else color);
        }
        for (self.edges.items, 0..) |edge, index| {
            if (edge.from != node_index or !self.isFirstOfPort(index)) continue;
            const port = self.portOf(edge);
            var all_followed = true;
            for (self.edges.items) |other| {
                if (other.from == node_index and self.portOf(other) == port) all_followed = all_followed and other.is_followed;
            }
            const x, const y = self.arrowStart(edge, code_font);
            const center_x = view.x(x);
            const center_y = view.y(y);
            const color = if (hovered == node_index) theme.graph_edge_lit else theme.graph_port;
            // Smaller as the graph zooms out, but never too small to see.
            const radius = @max(2, port_radius * @min(1, view.zoom));
            renderer.drawRect(.{ .x = center_x - radius, .y = center_y - radius, .width = 2 * radius, .height = 2 * radius }, .{
                .fill_color = if (all_followed) color else theme.graph_node_background,
                .corner_radii = @splat(radius),
                .border_width = 1.5,
                .border_color = color,
            });
        }
    }

    // ---- Callers (the ring) ----

    /// Where a box's left port is, in canvas points: on the middle of its header's left
    /// edge (where arrows into it arrive).
    fn leftPort(self: *const GraphView, node_index: usize, code_font: *const kit.Font) struct { f32, f32 } {
        const node = &self.nodes.items[node_index];
        return .{ node.x, node.y + headerHeight(code_font) / 2 };
    }

    /// The box whose left port is under the mouse, if any (only boxes with callers have one).
    fn leftPortAt(self: *const GraphView, view: View, code_font: *const kit.Font, mouse: kit.Mouse) ?usize {
        for (self.nodes.items, 0..) |node, index| {
            if (!node.is_visible or (node.caller_count orelse 0) == 0) continue;
            const x, const y = self.leftPort(index, code_font);
            const distance_x = mouse.x_in_points - view.x(x);
            const distance_y = mouse.y_in_points - view.y(y);
            if (distance_x * distance_x + distance_y * distance_y <= port_reach * port_reach) return index;
        }
        return null;
    }

    /// A press on a left port: the ball comes out, and the box's callers go round it.
    fn startCallerRing(self: *GraphView, node_index: usize, mouse: kit.Mouse) void {
        const index = self.index orelse return;
        const function_id = self.nodes.items[node_index].function_id orelse return;
        var ring = (CallerRing.init(self.allocator, node_index, index, function_id) catch return) orelse return;
        ring.ball_x = mouse.x_in_points;
        ring.ball_y = mouse.y_in_points;
        self.caller_ring = ring;
    }

    /// Each frame while the ball's out: it follows the mouse. Out past the ring, it
    /// catches from where it crossed to where it is; back in, that range stays caught.
    /// Letting go brings in what's caught (or, dropped back on the port, nothing).
    fn dragCallerRing(self: *GraphView, view: View, code_font: *const kit.Font, title_font: *const kit.Font, mouse: kit.Mouse) void {
        const ring = &self.caller_ring.?;
        ring.ball_x = mouse.x_in_points;
        ring.ball_y = mouse.y_in_points;
        const x, const y = self.leftPort(ring.node, code_font);
        const aim = ring.aim(view.x(x), view.y(y));
        if (aim.outside) {
            if (ring.sweep) |*sweep| sweep.to = aim.nearest else {
                ring.sweep = .{ .from = aim.nearest, .to = aim.nearest };
                ring.shown_sweep_end = ring.angles[aim.nearest];
            }
        } else ring.endSweep();
        if (mouse.left_button_is_down) return;
        ring.endSweep();
        if (aim.distance > ring_cancel_distance and ring.anyCaught()) self.bringInCallers(ring, code_font, title_font) catch {};
        ring.deinit(self.allocator);
        self.caller_ring = null;
    }

    /// Brings the caught callers into the graph, following their calls to the box: ones
    /// already in it stay where they are; the rest come in closed, in a column on its left,
    /// in the ring's order (sliding down past any box in the way). Each is a starting
    /// point of its own, since nothing in the graph leads to it.
    fn bringInCallers(self: *GraphView, ring: *const CallerRing, code_font: *const kit.Font, title_font: *const kit.Font) !void {
        const target = ring.node;
        const header_height = headerHeight(code_font);
        var coming: usize = 0;
        for (ring.callers, ring.caught) |function_id, is_caught| {
            if (!is_caught) continue;
            const existing = self.node_of_function.get(function_id);
            if (existing == null or !self.nodes.items[existing.?].is_visible) coming += 1;
        }
        const column_height = @as(f32, @floatFromInt(coming)) * (header_height + row_gap) - row_gap;
        var next_y = @round(self.nodes.items[target].y + header_height / 2 - column_height / 2);
        for (ring.callers, ring.caught) |function_id, is_caught| {
            if (!is_caught) continue;
            const caller = try self.nodeForFunction(function_id);
            try self.addCallsOf(caller);
            for (self.edges.items) |*edge| {
                if (edge.from == caller and edge.to == target) edge.is_followed = true;
            }
            const node = &self.nodes.items[caller];
            if (node.is_visible) continue;
            node.is_visible = true;
            node.is_root = true;
            node.is_open = self.opens_boxes;
            sizeNode(node, code_font, title_font, self.fits_boxes);
            node.x = @round(self.nodes.items[target].x - column_gap - node.width);
            node.y = next_y;
            self.slideBelowBoxesInTheWay(caller);
            next_y = node.y + node.height + row_gap;
            _ = self.joinTray(caller, code_font);
        }
        self.is_laid_out = false;
        self.updateVisibility(code_font, title_font);
    }

    // ---- Trays (structs, with their methods in them) ----

    /// A box moves with the selection if it's selected, or another box in its tray is.
    /// Whether a box moves when the selection's dragged: it's selected, or its tray was
    /// added on its own and is selected. A method moves on its own (its tray grows round
    /// wherever it goes), so methods can be put in any order in their tray.
    fn movesWithSelection(self: *const GraphView, index: usize) bool {
        const node = &self.nodes.items[index];
        if (node.is_selected) return true;
        const container = node.container orelse return false;
        for (self.pinned_trays.items) |pinned| {
            if (pinned.container == container and pinned.is_selected) return true;
        }
        return false;
    }

    /// Whether a tray is part of the selection: it's selected itself (added on its own),
    /// or one of its boxes is.
    fn isTraySelected(self: *const GraphView, container: usize) bool {
        for (self.pinned_trays.items) |pinned| {
            if (pinned.container == container and pinned.is_selected) return true;
        }
        for (self.nodes.items) |other| {
            if (other.is_visible and other.is_selected and other.container == container) return true;
        }
        return false;
    }

    /// How tall a tray's top is: its name, then its fields block.
    fn trayTopHeight(self: *const GraphView, code_font: *const kit.Font, container: usize) f32 {
        const line_height = code_font.line_height_in_points;
        var height = tray_padding / 2 + line_height;
        const rows = self.fieldRowCount(container);
        if (rows > 0) height += fields_block_gap + @as(f32, @floatFromInt(rows)) * line_height + 2 * fields_block_padding;
        return height;
    }

    /// How many rows a struct's fields block has: every field when there are few (or it's
    /// opened up, then one more to close it again), otherwise the first few and "+N more".
    fn fieldRowCount(self: *const GraphView, container: usize) usize {
        const index = self.index orelse return 0;
        const count = index.containers.items[container].fields.items.len;
        if (count <= max_field_rows) return count;
        if (self.opened_fields.contains(container)) return count + 1;
        return max_field_rows;
    }

    /// The columns of a struct's fields block: how wide the names and types are, and the
    /// whole block (up to `max_fields_block_width`).
    fn fieldColumns(self: *const GraphView, code_font: *const kit.Font, container: usize) struct { name: f32, type: f32, width: f32 } {
        const index = self.index orelse return .{ .name = 0, .type = 0, .width = 0 };
        const fields = index.containers.items[container].fields.items;
        const space = code_font.measureLineWidth(" ");
        var name_width: f32 = 0;
        var type_width: f32 = 0;
        var default_width: f32 = 0;
        for (fields) |field| {
            name_width = @max(name_width, code_font.measureLineWidth(field.name));
            if (field.type_text) |type_text| type_width = @max(type_width, code_font.measureLineWidth(type_text));
            if (field.default_value) |value| default_width = @max(default_width, code_font.measureLineWidth("= ") + code_font.measureLineWidth(value));
        }
        // A long type is cut short, so it doesn't push every default off the edge.
        type_width = @min(type_width, max_type_columns * space);
        const width = @ceil(2 * side_padding + name_width + 2 * space + type_width + (if (default_width > 0) 2 * space + default_width else 0) + 1);
        return .{ .name = name_width, .type = type_width, .width = @min(width, max_fields_block_width) };
    }

    /// Works out each tray from where its methods are: round them all.
    fn updateTrays(self: *GraphView, code_font: *const kit.Font) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        self.trays.clearRetainingCapacity();
        const index = self.index orelse return;
        for (self.nodes.items) |node| {
            if (!node.is_visible) continue;
            const container = node.container orelse continue;
            const tray = for (self.trays.items) |*tray| {
                if (tray.container == container) break tray;
            } else new: {
                self.trays.append(self.allocator, .{ .container = container, .x = node.x, .y = node.y, .width = 0, .height = 0 }) catch return;
                const tray = &self.trays.items[self.trays.items.len - 1];
                // Its right and bottom edges, until they're turned into a size below.
                tray.width = node.x + node.width;
                tray.height = node.y + node.height;
                break :new tray;
            };
            const right = @max(tray.width, node.x + node.width);
            const bottom = @max(tray.height, node.y + node.height);
            tray.x = @min(tray.x, node.x);
            tray.y = @min(tray.y, node.y);
            tray.width = right;
            tray.height = bottom;
        }
        // Each struct's fields' colours, the first time.
        for (self.trays.items) |tray| {
            if (self.field_colours.contains(tray.container)) continue;
            const colours = FieldColours.of(self.allocator, index.containers.items[tray.container].fields.items) catch continue;
            self.field_colours.put(self.allocator, tray.container, colours) catch {
                var unused = colours;
                unused.deinit(self.allocator);
            };
        }
        for (self.trays.items) |*tray| {
            const right = tray.width + tray_padding;
            const bottom = tray.height + tray_padding;
            tray.x -= tray_padding;
            tray.y -= tray_padding + self.trayTopHeight(code_font, tray.container);
            // Wide enough for its fields block too.
            tray.width = @max(right - tray.x, self.fieldColumns(code_font, tray.container).width + 2 * tray_padding);
            tray.height = bottom - tray.y;
        }
        // Types added on their own, with none of their methods in: just the top.
        for (self.pinned_trays.items) |pinned| {
            const has_methods = for (self.trays.items) |tray| {
                if (tray.container == pinned.container) break true;
            } else false;
            if (has_methods) continue;
            self.trays.append(self.allocator, .{
                .container = pinned.container,
                .x = pinned.x,
                .y = pinned.y,
                .width = @max(min_pinned_tray_width, self.fieldColumns(code_font, pinned.container).width + 2 * tray_padding),
                .height = tray_padding + self.trayTopHeight(code_font, pinned.container),
            }) catch return;
        }
        // Their colours, the first time (for those just added).
        for (self.trays.items) |tray| {
            if (self.field_colours.contains(tray.container)) continue;
            const colours = FieldColours.of(self.allocator, index.containers.items[tray.container].fields.items) catch continue;
            self.field_colours.put(self.allocator, tray.container, colours) catch {
                var unused = colours;
                unused.deinit(self.allocator);
            };
        }
    }

    /// The tray whose top (name and fields) the mouse is on, by its struct.
    fn trayTopAt(self: *const GraphView, view: View, code_font: *const kit.Font, mouse: kit.Mouse) ?usize {
        if (!mouse.isOver(view.area)) return null;
        var found: ?usize = null;
        for (self.trays.items) |tray| {
            if (mouse.isOver(view.rect(tray.x, tray.y, tray.width, tray_padding + self.trayTopHeight(code_font, tray.container)))) found = tray.container;
        }
        return found;
    }

    /// Whether a box has anything to do with a struct: it's one of its methods, or its
    /// function names it (a parameter, a local, what it returns).
    fn usesStruct(self: *const GraphView, node: *const Node, container: usize) bool {
        if (node.container == container) return true;
        const index = self.index orelse return false;
        const name = index.containers.items[container].name;
        const lines = node.lines.items;
        if (lines.len == 0) return false;
        for (lines[@min(node.function.first_line, lines.len - 1)..@min(node.function.last_line + 1, lines.len)]) |line| {
            if (mentionsWord(line, name)) return true;
        }
        return false;
    }

    /// Each tray: a card like the boxes, with the struct's name, and its fields block
    /// (name, type, default). Veiled when another struct's tray is hovered and nothing in
    /// it uses that one.
    fn drawTrays(self: *const GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, focus: ?usize) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        const index = self.index orelse return;
        const zoom = view.zoom;
        const line_height = code_font.line_height_in_points;
        const corner_radii: [4]f32 = @splat(view.size(corner_radius));
        const space = code_font.measureLineWidth(" ");
        for (self.trays.items) |tray| {
            const rect = view.rect(tray.x, tray.y, tray.width, tray.height);
            if (!overlaps(rect, view.area)) continue;
            renderer.drawRect(rect, .{
                .fill_color = theme.graph_tray_background,
                .corner_radii = corner_radii,
                .border_width = 1,
                .border_color = if (self.trayIsSelected(tray.container)) theme.graph_selected_border else if (focus == tray.container) theme.graph_edge_lit else theme.graph_node_border,
            });
            const container = index.containers.items[tray.container];
            const left = tray.x + tray_padding;
            const name_y = tray.y + tray_padding / 2;
            renderer.drawTextScaled(code_font, container.name, view.x(left), view.y(name_y), zoom, theme.syntax_type);

            // The fields: a row each, in columns.
            const rows = self.fieldRowCount(tray.container);
            if (rows > 0) {
                const columns = self.fieldColumns(code_font, tray.container);
                const block_y = name_y + line_height + fields_block_gap;
                const block_width = tray.width - 2 * tray_padding;
                const block_height = @as(f32, @floatFromInt(rows)) * line_height + 2 * fields_block_padding;
                const block = view.rect(left, block_y, block_width, block_height);
                renderer.drawRect(block, .{ .fill_color = theme.graph_node_background, .corner_radii = corner_radii, .border_width = 1, .border_color = theme.graph_node_border });
                renderer.setClip(intersect(block, view.area));
                defer renderer.setClip(view.area);
                const name_x = left + side_padding;
                const type_x = name_x + columns.name + 2 * space;
                const default_x = type_x + columns.type + 2 * space;
                const right = left + block_width - side_padding;
                const fields = container.fields.items;
                const is_cut_short = fields.len > rows;
                for (0..rows) |row| {
                    const y = view.y(block_y + fields_block_padding + @as(f32, @floatFromInt(row)) * line_height);
                    // The last row: "+N more" (or "fewer", when they're all shown).
                    if (is_cut_short and row == rows - 1) {
                        var more_buffer: [24]u8 = undefined;
                        const more = std.fmt.bufPrint(&more_buffer, "+{d} more", .{fields.len - row}) catch "";
                        renderer.drawTextScaled(code_font, more, view.x(name_x), y, zoom, theme.title_text);
                        break;
                    }
                    if (row == fields.len) {
                        renderer.drawTextScaled(code_font, "fewer", view.x(name_x), y, zoom, theme.title_text);
                        break;
                    }
                    const field = fields[row];
                    const colours: FieldColours.Field = if (self.field_colours.get(tray.container)) |found| (if (row < found.fields.len) found.fields[row] else .{}) else .{};
                    renderer.drawTextScaled(code_font, field.name, view.x(name_x), y, zoom, theme.text);
                    if (field.type_text) |type_text| {
                        drawFittedCode(renderer, code_font, type_text, colours.type_kinds, view.x(type_x), y, zoom, columns.type + 0.5);
                    }
                    if (field.default_value) |value| if (default_x < right) {
                        const equals_width = code_font.measureLineWidth("= ");
                        renderer.drawTextScaled(code_font, "=", view.x(default_x), y, zoom, theme.title_text);
                        drawFittedCode(renderer, code_font, value, colours.default_kinds, view.x(default_x + equals_width), y, zoom, right - default_x - equals_width + 0.5);
                    };
                }
            }
            const is_faded = if (focus) |focused| focused != tray.container and !self.trayUses(tray.container, focused) else false;
            if (is_faded) renderer.drawRect(view.rect(tray.x, tray.y, tray.width, tray_padding + self.trayTopHeight(code_font, tray.container)), .{ .fill_color = theme.graph_unfocused_veil, .corner_radii = corner_radii });
        }
    }

    /// A type just added on its own: its tray moves down until it's clear of every box
    /// and tray, and the view glides to it.
    fn placePinnedTray(self: *GraphView, container: usize) void {
        const pinned = for (self.pinned_trays.items) |*pinned| {
            if (pinned.container == container) break pinned;
        } else return;
        const own = for (self.trays.items) |tray| {
            if (tray.container == container) break tray;
        } else return;
        pinned.y = @round(self.firstClearY(.{ .x = own.x, .y = own.y, .width = own.width, .height = own.height }, container));
        self.pan_goal = .{ own.x + own.width / 2 - self.last_area.width / 2 / self.zoom, pinned.y - 40 / self.zoom };
    }

    /// How far down `rect` has to go (its new top) to be clear of every tray and every
    /// box outside a tray, other than `own_container`'s tray.
    fn firstClearY(self: *const GraphView, start: kit.Rect, own_container: ?usize) f32 {
        var rect = start;
        var tries: usize = 0;
        while (tries < self.nodes.items.len + self.trays.items.len + 1) : (tries += 1) {
            const with_gap: kit.Rect = .{ .x = rect.x - column_gap / 2, .y = rect.y - row_gap, .width = rect.width + column_gap, .height = rect.height + 2 * row_gap };
            var lowest_bottom: ?f32 = null;
            for (self.trays.items) |tray| {
                if (own_container != null and tray.container == own_container.?) continue;
                if (overlaps(with_gap, .{ .x = tray.x, .y = tray.y, .width = tray.width, .height = tray.height })) lowest_bottom = @max(lowest_bottom orelse tray.y + tray.height, tray.y + tray.height);
            }
            for (self.nodes.items) |node| {
                if (!node.is_visible or node.container != null) continue; // methods are inside their trays
                if (overlaps(with_gap, .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height })) lowest_bottom = @max(lowest_bottom orelse node.y + node.height, node.y + node.height);
            }
            const bottom = lowest_bottom orelse break;
            rect.y = bottom + row_gap;
        }
        return rect.y;
    }

    /// Whether a tray is selected: added on its own and selected, or all its methods are.
    fn trayIsSelected(self: *const GraphView, container: usize) bool {
        for (self.pinned_trays.items) |pinned| {
            if (pinned.container == container and pinned.is_selected) return true;
        }
        var any = false;
        for (self.nodes.items) |node| {
            if (!node.is_visible or node.container != container) continue;
            if (!node.is_selected) return false;
            any = true;
        }
        return any;
    }

    /// The "+N more" (or "fewer") row of a tray's fields block under the mouse, by struct.
    fn fieldsToggleAt(self: *const GraphView, view: View, code_font: *const kit.Font, mouse: kit.Mouse) ?usize {
        const index = self.index orelse return null;
        const line_height = code_font.line_height_in_points;
        for (self.trays.items) |tray| {
            // Only a block with more fields than it shows at first has the row.
            if (index.containers.items[tray.container].fields.items.len <= max_field_rows) continue;
            const rows = self.fieldRowCount(tray.container);
            const row_y = tray.y + tray_padding / 2 + line_height + fields_block_gap + fields_block_padding + @as(f32, @floatFromInt(rows - 1)) * line_height;
            if (mouse.isOver(view.rect(tray.x + tray_padding, row_y, tray.width - 2 * tray_padding, line_height))) return tray.container;
        }
        return null;
    }

    /// Shows all of a struct's fields, or just the first few again. Its methods move down
    /// (or up) with the block, and boxes the tray now covers move down out of its way.
    fn toggleFields(self: *GraphView, code_font: *const kit.Font, container: usize) void {
        const before = self.trayTopHeight(code_font, container);
        if (self.opened_fields.contains(container)) {
            _ = self.opened_fields.remove(container);
        } else {
            self.opened_fields.put(self.allocator, container, {}) catch return;
        }
        const moved_by = self.trayTopHeight(code_font, container) - before;
        for (self.nodes.items, 0..) |*node, node_index| {
            if (!node.is_visible or node.container != container) continue;
            node.y += moved_by;
            for (self.edges.items) |*edge| {
                if (edge.from == node_index or edge.to == node_index) edge.waypoint_count = 0;
            }
        }
        self.updateTrays(code_font);
        const tray = for (self.trays.items) |tray| {
            if (tray.container == container) break tray;
        } else return;
        const covered: kit.Rect = .{ .x = tray.x - column_gap / 2, .y = tray.y, .width = tray.width + column_gap, .height = tray.height + row_gap };
        for (self.nodes.items, 0..) |*other, other_index| {
            if (!other.is_visible or other.container == container) continue;
            if (!overlaps(covered, .{ .x = other.x, .y = other.y, .width = other.width, .height = other.height })) continue;
            other.y = covered.y + covered.height;
            self.slideBelowBoxesInTheWay(other_index);
        }
    }

    /// Whether any of a tray's methods (or its fields) use another struct.
    fn trayUses(self: *const GraphView, tray_container: usize, container: usize) bool {
        const index = self.index orelse return false;
        const name = index.containers.items[container].name;
        for (index.containers.items[tray_container].fields.items) |field| {
            if (field.type_name) |type_name| if (std.mem.eql(u8, type_name, name)) return true;
        }
        for (self.nodes.items) |*node| {
            if (node.is_visible and node.container == tray_container and self.usesStruct(node, container)) return true;
        }
        return false;
    }

    /// A box that's just come in, whose struct already has a tray: it goes in at the
    /// bottom, and anything below the tray moves down to make room.
    fn joinTray(self: *GraphView, node_index: usize, code_font: *const kit.Font) bool {
        const node = &self.nodes.items[node_index];
        const container = node.container orelse return false;
        var left: ?f32 = null;
        var bottom: f32 = 0;
        for (self.nodes.items, 0..) |other, other_index| {
            if (other_index == node_index or !other.is_visible or other.container != container) continue;
            left = if (left) |x| @min(x, other.x) else other.x;
            bottom = @max(bottom, other.y + other.height);
        }
        if (left) |x| {
            node.x = x;
            node.y = bottom + tray_gap;
        } else {
            // The first of its methods in a tray added on its own: it goes in that.
            const pinned = for (self.pinned_trays.items) |pinned| {
                if (pinned.container == container) break pinned;
            } else return false;
            node.x = pinned.x + tray_padding;
            node.y = pinned.y + tray_padding + self.trayTopHeight(code_font, container);
        }
        const room: kit.Rect = .{ .x = node.x - tray_padding - column_gap / 2, .y = node.y, .width = node.width + 2 * tray_padding + column_gap, .height = node.height + tray_padding + row_gap };
        for (self.nodes.items, 0..) |*other, other_index| {
            if (other_index == node_index or !other.is_visible or other.container == container) continue;
            if (!overlaps(room, .{ .x = other.x, .y = other.y, .width = other.width, .height = other.height })) continue;
            other.y = room.y + room.height + tray_padding;
            self.slideBelowBoxesInTheWay(other_index);
        }
        return true;
    }

    /// Moves a box down until it's clear of every other box in the graph.
    fn slideBelowBoxesInTheWay(self: *GraphView, node_index: usize) void {
        const node = &self.nodes.items[node_index];
        var tries: usize = 0;
        while (tries < self.nodes.items.len) : (tries += 1) {
            var in_the_way: ?*const Node = null;
            for (self.nodes.items, 0..) |*other, other_index| {
                if (!other.is_visible or other_index == node_index) continue;
                const other_with_gap: kit.Rect = .{ .x = other.x - column_gap / 2, .y = other.y - row_gap, .width = other.width + column_gap, .height = other.height + 2 * row_gap };
                if (overlaps(other_with_gap, .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height })) in_the_way = other;
            }
            const other = in_the_way orelse break;
            node.y = other.y + other.height + row_gap;
        }
    }

    /// C-g (or ESC) while the ball's out: puts it back, bringing nothing in. Returns
    /// whether there was one out.
    pub fn cancelCallerRing(self: *GraphView) bool {
        if (self.caller_ring == null) return false;
        self.caller_ring.?.deinit(self.allocator);
        self.caller_ring = null;
        return true;
    }

    /// Each frame while the ball's out: resting it on a caller inside the ring for a
    /// moment opens a preview of that caller's code beyond the ring, scrolled to the line
    /// making the call; moving to another caller (or out past the ring) closes it.
    fn updateRingPreview(self: *GraphView, ring: *CallerRing, view: View, code_font: *const kit.Font, seconds: f32) void {
        const port_x, const port_y = self.leftPort(ring.node, code_font);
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
        const index = self.index orelse return;
        const target_function = self.nodes.items[ring.node].function_id orelse return;
        const caller_function = ring.callers[caller];
        const node_index = self.nodeForFunction(caller_function) catch return;
        const node = &self.nodes.items[node_index];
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

    /// Hovering a left port: how many callers it has, just left of it.
    fn drawCallerCount(self: *const GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, node_index: usize) void {
        var buffer: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}", .{self.nodes.items[node_index].caller_count orelse 0}) catch return;
        const x, const y = self.leftPort(node_index, code_font);
        const radius = @max(2, port_radius * @min(1, view.zoom));
        const right = view.x(x) - radius - 5;
        renderer.drawText(code_font, text, @round(right - code_font.measureLineWidth(text)), @round(view.y(y) - code_font.line_height_in_points / 2), theme.graph_edge_lit);
    }

    /// The ring of callers around the port, over the graph (dimmed behind it): a dot per
    /// caller (filling as it's caught), a line along the inside for each file's run of
    /// them with the file's name outside, the ranges caught as brackets just outside the
    /// ring (the one being swept growing smoothly after the ball), the name of the caller
    /// pointed at inside, and the ball on its tether.
    fn drawCallerRing(self: *const GraphView, renderer: *kit.Renderer, view: View, code_font: *const kit.Font, title_font: *const kit.Font, ring: *const CallerRing) void {
        const index = self.index orelse return;
        const port_x, const port_y = self.leftPort(ring.node, code_font);
        const center_x = view.x(port_x);
        const center_y = view.y(port_y);
        const aim = ring.aim(center_x, center_y);
        const is_aiming = aim.on_arc and aim.distance > 2 * ring_ball_radius;
        const accent = theme.graph_selected_border;
        renderer.drawRect(view.area, .{ .fill_color = theme.graph_ring_backdrop });

        // A caller the ball rested on: its code, beyond the ring (under it, if there's no room).
        if (ring.preview) |preview| {
            const node = &self.nodes.items[preview.node];
            const dot_x, const dot_y = pointOnRing(center_x, center_y, ring.radius, ring.angles[preview.caller]);
            const area = view.area;
            // As wide as its code, up to the room left of the ring (though never narrower
            // than a popover; then it goes under the ring).
            const room = dot_x - ring_preview_gap - (area.x + 8);
            const width = @min(std.math.clamp(gutterWidth(node, code_font) + codeWidthOf(node, code_font) + 2 * side_padding, popover_min_width, popover_max_width), @max(popover_min_width, room));
            const line_count: f32 = @floatFromInt(@min(node.lineCount(), ring_preview_lines));
            const height = headerHeight(code_font) + 2 * header_padding + line_count * code_font.line_height_in_points;
            const rect: kit.Rect = .{
                .x = @round(@max(area.x + 8, dot_x - ring_preview_gap - width)),
                .y = @round(std.math.clamp(dot_y - height / 2, area.y + 8, @max(area.y + 8, area.y + area.height - height - 8))),
                .width = width,
                .height = height,
            };
            _ = self.drawCodePanel(renderer, view, code_font, title_font, rect, preview.node, true, preview.scroll, 0, preview.call_line);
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

    /// Whether this is the first of its caller's calls leaving from its port (so each port
    /// is drawn, and hit, once).
    fn isFirstOfPort(self: *const GraphView, edge_index: usize) bool {
        const edge = self.edges.items[edge_index];
        for (self.edges.items[0..edge_index]) |earlier| {
            if (earlier.from == edge.from and self.portOf(earlier) == self.portOf(edge)) return false;
        }
        return true;
    }

    /// The port under the mouse, if any: which box, and which line (null: the header).
    fn portAt(self: *const GraphView, view: View, code_font: *const kit.Font, mouse: kit.Mouse) ?struct { node: usize, line: ?usize } {
        for (self.edges.items, 0..) |edge, index| {
            if (!self.nodes.items[edge.from].is_visible or !self.isFirstOfPort(index)) continue;
            const x, const y = self.arrowStart(edge, code_font);
            const distance_x = mouse.x_in_points - view.x(x);
            const distance_y = mouse.y_in_points - view.y(y);
            if (distance_x * distance_x + distance_y * distance_y <= port_reach * port_reach) return .{ .node = edge.from, .line = self.portOf(edge) };
        }
        return null;
    }

    /// The call made on one of a box's lines, if there is one.
    fn callFrom(self: *const GraphView, node_index: usize, line: usize) ?Edge {
        for (self.edges.items) |edge| {
            if (edge.from == node_index and edge.call_line == line) return edge;
        }
        return null;
    }
};

/// The resize grip in a box's bottom-right corner (on hover): two short diagonal strokes.
/// How wide a function's title is with nothing cut: "Type.name", the gap, the file.
/// A box's function as its header shows it: a method in a tray drops its type (the tray
/// says whose it is).
fn shownFunction(node: *const Node) Function {
    var function = node.function;
    if (node.container != null) function.type_name = null;
    return function;
}

fn titleWidth(function: Function, code_font: *const kit.Font, title_font: *const kit.Font) f32 {
    const type_width = if (function.type_name) |type_name| code_font.measureLineWidth(type_name) + code_font.measureLineWidth(".") else 0;
    return type_width + code_font.measureLineWidth(function.name) + title_gap_columns * code_font.measureLineWidth(" ") + title_font.measureLineWidth(function.file);
}

/// A function's title in a header: "Type.name", and its file on the right, laid out
/// between `left` and `right` (canvas points; `top` is the header's top). When there
/// isn't room, the file gives way first (cut short, then gone), then the type, then the
/// name is cut short: they never overlap.
fn drawFunctionTitle(renderer: *kit.Renderer, view: View, code_font: *const kit.Font, title_font: *const kit.Font, function: Function, left: f32, right: f32, top: f32) void {
    const space = code_font.measureLineWidth(" ");
    const name_width = code_font.measureLineWidth(function.name);
    const type_width = if (function.type_name) |type_name| code_font.measureLineWidth(type_name) + code_font.measureLineWidth(".") else 0;
    var items = [_]kit.layout.Item{
        // "Type.name": shrinks last, to about four characters.
        .{ .size = type_width + name_width, .minimum = @min(name_width, 4 * space), .shrink_order = 1 },
        // The gap between: never less, and it takes any spare room.
        .{ .size = title_gap_columns * space, .grow = 1 },
        // The file: shrinks first, all the way.
        .{ .size = title_font.measureLineWidth(function.file), .shrink_order = 2 },
    };
    kit.layout.line(&items, right - left, 0);

    const zoom = view.zoom;
    const text_y = view.y(top + header_padding);
    var x = left + items[0].start;
    var buffer: [256]u8 = undefined;
    // (Half a point of slack: measured widths aren't whole.)
    if (items[0].length + 0.5 >= type_width + name_width) {
        if (function.type_name) |type_name| {
            renderer.drawTextScaled(code_font, type_name, view.x(x), text_y, zoom, theme.syntax_type);
            x += code_font.measureLineWidth(type_name);
            renderer.drawTextScaled(code_font, ".", view.x(x), text_y, zoom, theme.text);
            x += code_font.measureLineWidth(".");
        }
        renderer.drawTextScaled(code_font, function.name, view.x(x), text_y, zoom, theme.syntax_function_name);
    } else {
        // No room for the type: the name alone, cut short if it must be.
        const name = kit.fitText(&buffer, function.name, code_font, items[0].length, .end);
        renderer.drawTextScaled(code_font, name, view.x(x), text_y, zoom, theme.syntax_function_name);
    }
    // The file, right-aligned in its room; left out when there's hardly any.
    const file_item = items[2];
    if (file_item.length < 3 * space) return;
    var file_buffer: [256]u8 = undefined;
    const file = kit.fitText(&file_buffer, function.file, title_font, file_item.length + 0.5, .end);
    const file_x = left + file_item.start + file_item.length - title_font.measureLineWidth(file);
    const file_y = top + header_padding + (code_font.line_height_in_points - title_font.line_height_in_points) / 2;
    renderer.drawTextScaled(title_font, file, view.x(file_x), view.y(file_y), zoom, theme.title_text);
}

/// The chevron button at the start of a box's header (in canvas points): a square
/// round the icon, which opens and closes the box.
fn chevronButton(node: *const Node, code_font: *const kit.Font) kit.Rect {
    return .{
        .x = node.x + chevron_button_inset,
        .y = node.y + (GraphView.headerHeight(code_font) - chevron_button_size) / 2,
        .width = chevron_button_size,
        .height = chevron_button_size,
    };
}

fn isOnChevron(view: View, code_font: *const kit.Font, node: *const Node, mouse: kit.Mouse) bool {
    const button = chevronButton(node, code_font);
    return mouse.isOver(view.rect(button.x, button.y, button.width, button.height));
}

/// The widest line of a box's code, in points (at zoom 1).
fn codeWidthOf(node: *const Node, code_font: *const kit.Font) f32 {
    var width: f32 = 0;
    for (node.lines.items) |line| width = @max(width, code_font.measureLineWidth(line));
    return width;
}

fn drawGrip(renderer: *kit.Renderer, corner_x: f32, corner_y: f32) void {
    const inset = 3;
    const x = corner_x - inset;
    const y = corner_y - inset;
    renderer.drawLine(x - grip_size, y, x, y - grip_size, 1, theme.graph_edge_lit);
    renderer.drawLine(x - grip_size / 2, y, x, y - grip_size / 2, 1, theme.graph_edge_lit);
}

/// One line of code, syntax-coloured, at a zoom.
fn drawCodeLine(renderer: *kit.Renderer, font: *const kit.Font, kinds: ?[]const syntax.TokenKind, text: []const u8, x: f32, y: f32, zoom: f32) void {
    const colours = kinds orelse return renderer.drawTextScaled(font, text, x, y, zoom, theme.text);
    // One piece of text per run of bytes with the same colour.
    var run_start: usize = 0;
    while (run_start < text.len) {
        var run_end = run_start + 1;
        while (run_end < text.len and colours[run_end] == colours[run_start]) run_end += 1;
        const run_x = x + font.measureLineWidth(text[0..run_start]) * zoom;
        renderer.drawTextScaled(font, text[run_start..run_end], run_x, y, zoom, text_view_colors.colorFor(colours[run_start]));
        run_start = run_end;
    }
}

/// Code in its syntax colours, cut short with "..." if it's wider than `room` (canvas
/// points; `x` is on screen).
fn drawFittedCode(renderer: *kit.Renderer, font: *const kit.Font, text: []const u8, kinds: ?[]const syntax.TokenKind, x: f32, y: f32, zoom: f32, room: f32) void {
    if (room <= 0) return;
    var buffer: [256]u8 = undefined;
    const fitted = kit.fitText(&buffer, text, font, room, .end);
    if (fitted.len == text.len) return drawCodeLine(renderer, font, kinds, text, x, y, zoom);
    // Cut short: what's kept in its colours, then the dots.
    const ellipsis = "...";
    const kept = if (std.mem.endsWith(u8, fitted, ellipsis)) fitted.len - ellipsis.len else fitted.len;
    drawCodeLine(renderer, font, if (kinds) |all| all[0..kept] else null, text[0..kept], x, y, zoom);
    renderer.drawTextScaled(font, ellipsis, x + font.measureLineWidth(text[0..kept]) * zoom, y, zoom, theme.title_text);
}

/// Whether `name` appears as a whole word in `text`.
fn mentionsWord(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| : (from = at + 1) {
        const before_ok = at == 0 or !isWordCharacter(text[at - 1]);
        const after = at + name.len;
        const after_ok = after >= text.len or !isWordCharacter(text[after]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn isWordCharacter(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_';
}

/// How many spaces a line starts with.
fn indentationOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " ").len;
}

/// A point `radius` from a centre, at `degrees` (0 is right, 90 up, 180 left), on screen.
fn pointOnRing(center_x: f32, center_y: f32, radius: f32, degrees: f32) struct { f32, f32 } {
    const radians = std.math.degreesToRadians(degrees);
    return .{ center_x + radius * @cos(radians), center_y - radius * @sin(radians) };
}

/// Part of a circle, from one angle to another, drawn as short straight pieces.
fn drawArc(renderer: *kit.Renderer, center_x: f32, center_y: f32, radius: f32, from_degrees: f32, to_degrees: f32, thickness: f32, color: kit.Color) void {
    const pieces: usize = @intFromFloat(@max(2, @ceil(@abs(to_degrees - from_degrees) / 2)));
    var previous = pointOnRing(center_x, center_y, radius, from_degrees);
    for (1..pieces + 1) |piece| {
        const angle = from_degrees + (to_degrees - from_degrees) * @as(f32, @floatFromInt(piece)) / @as(f32, @floatFromInt(pieces));
        const point = pointOnRing(center_x, center_y, radius, angle);
        renderer.drawLine(previous[0], previous[1], point[0], point[1], thickness, color);
        previous = point;
    }
}

/// A line of short dashes, on screen.
fn drawDashedLine(renderer: *kit.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, color: kit.Color) void {
    const dash = 3;
    const length = @sqrt((end_x - start_x) * (end_x - start_x) + (end_y - start_y) * (end_y - start_y));
    if (length < 1) return;
    var along: f32 = 0;
    while (along < length) : (along += 2 * dash) {
        const from = along / length;
        const to = @min(along + dash, length) / length;
        renderer.drawLine(start_x + (end_x - start_x) * from, start_y + (end_y - start_y) * from, start_x + (end_x - start_x) * to, start_y + (end_y - start_y) * to, 1, color);
    }
}

/// Part way from one colour to another (0: all `from`, 1: all `to`).
fn mixColors(from: kit.Color, to: kit.Color, amount: f32) kit.Color {
    var mixed: kit.Color = undefined;
    for (&mixed, from, to) |*channel, start, end| channel.* = start + (end - start) * amount;
    return mixed;
}

/// A round dot with a border, centred at (x, y) on screen.
fn drawDot(renderer: *kit.Renderer, x: f32, y: f32, radius: f32, fill_color: kit.Color, border_color: kit.Color) void {
    renderer.drawRect(.{ .x = x - radius, .y = y - radius, .width = 2 * radius, .height = 2 * radius }, .{
        .fill_color = fill_color,
        .corner_radii = @splat(radius),
        .border_width = 1.5,
        .border_color = border_color,
    });
}

fn overlaps(a: kit.Rect, b: kit.Rect) bool {
    return a.x < b.x + b.width and b.x < a.x + a.width and a.y < b.y + b.height and b.y < a.y + a.height;
}

fn intersect(a: kit.Rect, b: kit.Rect) kit.Rect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @min(a.x + a.width, b.x + b.width);
    const bottom = @min(a.y + a.height, b.y + b.height);
    return .{ .x = left, .y = top, .width = @max(0, right - left), .height = @max(0, bottom - top) };
}

/// An arrow from (start_x, start_y) to the left end of a box's header, through its
/// waypoints (all in canvas points): smooth S-curves between columns (each leaving and
/// arriving level), level lines across the columns it skips, and an arrowhead at the end.
fn drawArrow(renderer: *kit.Renderer, view: View, start_x: f32, start_y: f32, to: Node, waypoints: []const Waypoint, code_font: *const kit.Font, color: kit.Color) void {
    var x = view.x(start_x);
    var y = view.y(start_y);
    for (waypoints) |waypoint| {
        const lane_y = view.y(waypoint.y);
        drawCurve(renderer, x, y, view.x(waypoint.left_x), lane_y, color);
        renderer.drawLine(view.x(waypoint.left_x), lane_y, view.x(waypoint.right_x), lane_y, edge_thickness, color);
        x = view.x(waypoint.right_x);
        y = lane_y;
    }
    const tip_x = view.x(to.x) - 1; // the arrowhead's tip just touches the box
    const tip_y = view.y(to.y + GraphView.headerHeight(code_font) / 2);
    drawCurve(renderer, x, y, tip_x - arrow_length, tip_y, color);
    // The arrowhead: two strokes meeting at the tip, and the shaft between them.
    renderer.drawLine(tip_x - arrow_length, tip_y - arrow_half_width, tip_x, tip_y, edge_thickness, color);
    renderer.drawLine(tip_x - arrow_length, tip_y + arrow_half_width, tip_x, tip_y, edge_thickness, color);
    renderer.drawLine(tip_x - arrow_length, tip_y, tip_x, tip_y, edge_thickness, color);
}

/// An S-curve from one point to another (in screen points), leaving and arriving level: a
/// cubic Bézier, drawn as short straight pieces. Going backwards (right to left), it loops
/// out further, so it still leaves and arrives the right way.
fn drawCurve(renderer: *kit.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, color: kit.Color) void {
    drawCurveOfThickness(renderer, start_x, start_y, end_x, end_y, edge_thickness, color);
}

/// `drawCurve`, as thick as asked (the lines from a file to a graph beside it).
pub fn drawCurveOfThickness(renderer: *kit.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, thickness: f32, color: kit.Color) void {
    const zone = kit.profiler.zone(@src());
    defer zone.end();
    if (start_y == end_y and end_x >= start_x) return renderer.drawLine(start_x, start_y, end_x, end_y, thickness, color);
    const pull = @max(@abs(end_x - start_x) / 2, 20);
    const start = [2]f32{ start_x, start_y };
    const end = [2]f32{ end_x, end_y };
    const control_1 = [2]f32{ start_x + pull, start_y };
    const control_2 = [2]f32{ end_x - pull, end_y };
    // Enough pieces that none is longer than a few points, however long or sharply bent
    // the curve is (its control polygon's length is at least the curve's).
    const polygon_length = pointDistance(start, control_1) + pointDistance(control_1, control_2) + pointDistance(control_2, end);
    const segments: usize = @intFromFloat(std.math.clamp(@ceil(polygon_length / curve_piece_length), min_curve_segments, max_curve_segments));
    var previous = start;
    for (1..segments + 1) |segment| {
        const t = @as(f32, @floatFromInt(segment)) / @as(f32, @floatFromInt(segments));
        const point = cubicBezier(start, control_1, control_2, end, t);
        renderer.drawLine(previous[0], previous[1], point[0], point[1], thickness, color);
        previous = point;
    }
}

fn pointDistance(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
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
    pub const fit_selected = Command{ .name = "graph-fit-selected", .description = "Grow the selected boxes to show their whole functions, or put them back", .run = fitSelected };

    fn fitSelected(context: *Context) !void {
        const editor = context.editor;
        const graph = editor.focusedGraph() orelse return;
        if (!graph.fitSelection(editor.code_font, editor.title_font)) editor.showMessage("Select some boxes first", .{});
    }

    pub const toggle_all = Command{ .name = "graph-toggle-all", .description = "Show or hide the code in every box", .run = toggleAll };
    pub const remove_selected = Command{ .name = "graph-remove-selected", .description = "Take the selected boxes out of the graph", .run = removeSelected_ };
    pub const arrange = Command{ .name = "graph-arrange", .description = "Lay the boxes out in columns again", .run = arrange_ };
    pub const back = Command{ .name = "graph-back", .description = "Go back to the buffer you came from", .run = goBack };
    pub const open_function = Command{ .name = "graph-open-function", .description = "Beside a file: open the selected box's function in the file's pane", .run = openFunction };

    fn openFunction(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        if (!graph.requestOpenSelected()) context.editor.showMessage("Select a box first (this works in a graph opened from a call)", .{});
    }
    pub const layout_grid = Command{ .name = "graph-layout-grid", .description = "Put the selected boxes (or all of them) in a grid", .run = layoutGrid };
    pub const layout_force = Command{ .name = "graph-layout-force", .description = "Lay the selected boxes (or all of them) out in layers left to right, each level with what it's linked to", .run = layoutForce };
    pub const layout_hierarchy = Command{ .name = "graph-layout-hierarchy", .description = "Put the selected boxes (or all of them) in columns by call depth", .run = layoutHierarchy };

    fn layoutGrid(context: *Context) !void {
        try layOut(context, .grid);
    }

    fn layoutForce(context: *Context) !void {
        try layOut(context, .force);
    }

    fn layoutHierarchy(context: *Context) !void {
        try layOut(context, .hierarchy);
    }

    fn layOut(context: *Context, kind: GraphView.LayoutKind) !void {
        const graph = context.editor.focusedGraph() orelse return;
        if (try graph.layOutSelection(kind) < 2) context.editor.showMessage("Select a few boxes first (Shift-click, or Shift-drag round them)", .{});
    }

    pub const add = Command{ .name = "graph-add", .description = "Add a function or type to the graph, picked by name", .run = add_ };
    pub const add_file = Command{ .name = "graph-add-file", .description = "Add every function in a file to the graph, picked by name", .run = addFile_ };

    fn addFile_(context: *Context) !void {
        const editor = context.editor;
        const graph = editor.focusedGraph() orelse return;
        const index = graph.index orelse return editor.showMessage("This graph isn't of a Zig project", .{});
        try editor.openMinibuffer(.{ .symbol_list = try symbol_list.SymbolList.initFiles(editor.allocator, index) });
    }

    fn add_(context: *Context) !void {
        const editor = context.editor;
        const graph = editor.focusedGraph() orelse return;
        const index = graph.index orelse return editor.showMessage("This graph isn't of a Zig project", .{});
        try editor.openMinibuffer(.{ .symbol_list = try symbol_list.SymbolList.init(editor.allocator, index, .add_to_graph) });
    }

    fn toggleAll(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        graph.toggleAll();
    }

    fn removeSelected_(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        graph.removeSelected();
    }

    fn arrange_(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        graph.arrange();
    }

    fn goBack(context: *Context) !void {
        context.editor.goBack();
    }
};

pub const keymap = [_]command.Binding{
    bind("TAB", &commands.toggle_all),
    bind("a", &commands.arrange),
    bind("+", &commands.add),
    bind("o", &commands.add_file),
    bind("e", &commands.fit_selected),
    bind("g", &commands.layout_grid),
    bind("h", &commands.layout_hierarchy),
    bind("f", &commands.layout_force),
    bind("DEL", &commands.remove_selected),
    bind("<delete>", &commands.remove_selected),
    bind("q", &commands.back),
    bind("RET", &commands.open_function),
};

pub const fit_boxes: @import("settings.zig").Setting(bool) = .{
    .name = "graph-fit-boxes",
    .description = "Boxes in the graph grow to show their whole function (unless sized by hand)",
    .default = false,
};

pub const open_boxes: @import("settings.zig").Setting(bool) = .{
    .name = "graph-open-boxes",
    .description = "Boxes come into the graph open, showing their code (TAB opens or closes them after)",
    .default = false,
};

/// The Zig project `start` is in: the nearest directory at or above it with a build.zig.
pub fn findProjectRoot(start: []const u8) ?[]const u8 {
    var candidate = start;
    while (true) {
        var path_buffer: [1024]u8 = undefined;
        const marker = std.fmt.bufPrint(&path_buffer, "{s}/build.zig", .{candidate}) catch return null;
        if (directory.exists(marker)) return candidate;
        const slash = std.mem.lastIndexOfScalar(u8, candidate, '/') orelse return null;
        if (slash == 0) return null;
        candidate = candidate[0..slash];
    }
}

/// How many lines either side of a function its box shows (greyed out) from its file.
const context_lines = 3;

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

test "every GraphView and Node field is saved in a session, or deliberately left out" {
    session.expectEveryFieldDecided(GraphView, &.{ "nodes", "edges", "directory_path", "pan_x", "pan_y", "zoom", "index" }, &.{
        // Worked out again: the index's lookup, the arrows' routes, the layout.
        "allocator",
        "node_of_function",
        "waypoints",
        "is_laid_out",
        "has_placed_view",
        "needs_arranging",
        "fits_on_first_draw",
        // Only for the moment: a drag, a glide, a popover, the mouse.
        "press",
        "pan_goal",
        "zoom_goal",
        "caller_ring",
        "popover",
        "popover_pending",
        "seconds_pending",
        "last_mouse_x",
        "last_mouse_y",
        "trays",
        "opened_fields",
        "field_colours",
        // Not kept yet.
        "pinned_trays",
        "pending_placement",
        "pending_tray_placement",
        "pending_file_layout",
        "fits_boxes",
        "opens_boxes",
        "last_area",
        // A graph beside a file comes back as an ordinary graph (the file's calls it
        // was for aren't kept).
        "is_linked",
        "pending_link_placements",
        "open_request",
    });
    session.expectEveryFieldDecided(Node, &.{ "function_id", "is_open", "is_visible", "is_root", "custom_width", "custom_line_count", "x", "y", "code_scroll", "code_scroll_x" }, &.{
        // From the function, in the index.
        "function",
        "lines",
        "kinds",
        "has_calls",
        "container",
        // Worked out again as it's drawn.
        "code_scrollbar",
        "caller_count",
        "code_width",
        "fits",
        "width",
        "height",
        // Only for the moment: selected, or being dragged.
        "is_selected",
        "drag_start_x",
        "drag_start_y",
        "layout_target",
    });
}
