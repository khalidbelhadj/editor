//! A graph of functions and the calls between them (M-x graph-view), on a canvas you pan
//! around by dragging or scrolling. In a project in a language the code index reads (Zig,
//! Java: see code_index.zig) it's the project's own code: it starts from the function the
//! cursor was in (or `main`), and grows as calls are followed. Elsewhere it shows a small
//! made-up sample.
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
//!
//! This file has the graph itself: its boxes and arrows, adding and removing them,
//! drawing, the mouse and the popovers. Its bigger parts have files of their own:
//!
//!   graph_layout.zig       where boxes go: in columns (a), and the g, h and f layouts
//!   graph_trays.zig        trays: a struct's methods together, with its name and fields
//!   graph_caller_ring.zig  the ring of callers, dragged out of a box's left port
//!   graph_sample.zig       the made-up graph shown where there's no project to read

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const code_line = @import("code_line.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const directory = @import("directory.zig");
const files_under = @import("files_under.zig");
const session = @import("session.zig");
const code_index = @import("code_index.zig");
const grammars = @import("grammars.zig");
const text_view_colors = @import("text_view.zig");
const command = @import("command.zig");
const keys = @import("keys.zig");
const symbol_list = @import("symbol_list.zig");
const sample = @import("graph_sample.zig");
const graph_trays = @import("graph_trays.zig");
const Tray = graph_trays.Tray;
const PinnedTray = graph_trays.PinnedTray;
const FieldColours = graph_trays.FieldColours;
const graph_caller_ring = @import("graph_caller_ring.zig");
const CallerRing = graph_caller_ring.CallerRing;
const graph_layout = @import("graph_layout.zig");
const graph_history = @import("graph_history.zig");
const draw_helpers = @import("draw_helpers.zig");
const pointOnRing = draw_helpers.pointOnRing;
const drawArc = draw_helpers.drawArc;
const drawDashedLine = draw_helpers.drawDashedLine;
const mixColors = draw_helpers.mixColors;
const drawDot = draw_helpers.drawDot;
const drawCurveOfThickness = draw_helpers.drawCurveOfThickness;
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

/// One box in the graph: a function, with its code split into lines and coloured, and
/// everything about how its box is shown (open or closed, selected, scrolled, sized, and
/// where it is on the canvas). Each graph has one per function it has come across, in
/// `GraphView.nodes`; only the ones marked visible are drawn.
pub const Node = struct {
    function: Function,
    /// The source's lines, and each byte's colour (null without its language's grammar).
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
    /// Its home: where it was put (dragged, laid out, brought in), which only moving it
    /// changes. Where it's drawn is its home, pushed out of the way of open boxes by
    /// `push` (see `makeRoomForOpenBoxes`). False until it's first been in the graph at
    /// rest, and again once it's taken out.
    home_x: f32 = 0,
    home_y: f32 = 0,
    has_home: bool = false,
    push_x: f32 = 0,
    push_y: f32 = 0,

    pub fn lineCount(self: *const Node) usize {
        return self.lines.items.len;
    }

    /// How many lines of code an open box shows: the function and a line either side,
    /// up to a limit.
    pub fn visibleLineCount(self: *const Node) usize {
        if (self.custom_line_count) |count| return std.math.clamp(count, 1, self.lineCount());
        const wanted = self.function.last_line - self.function.first_line + 1 + 2 * resting_context_lines;
        if (self.fits) return @min(wanted, self.lineCount());
        return @min(wanted, max_visible_lines, self.lineCount());
    }

    /// How far the code can scroll: a few lines past either end of the function, no more.
    pub fn scrollLimits(self: *const Node, line_height: f32) struct { f32, f32 } {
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
pub const popover_open_delay = 0.5;
const popover_close_delay = 0.2;
/// How far (in points) the mouse can drift in a frame and still count as resting.
pub const rest_tolerance = 1;
/// The gap between a box and its popover, the widest it gets, and the most lines it shows.
const popover_gap = 10;
pub const popover_max_width = 520;
pub const popover_min_width = 260;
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
pub const port_radius = 4.5;
pub const port_reach = 8;
/// How near a box's bottom-right corner a press has to be to resize it, and the size of
/// the grip drawn there.
const corner_reach = 6;
const grip_size = 7;
/// How fast the view glides to a box Cmd-click went to.
const glide_speed = 12;

/// How far (in points) a press has to move to be a drag rather than a click.
const drag_threshold = 3;
/// How far the zoom goes either way, and how fast the wheel changes it.
const min_zoom = 0.05;
const max_zoom = 2;
const zoom_per_point = 0.006;
/// How fast the zoom glides to where the wheel has taken it (see `glideZoom`).
const zoom_glide_speed = 16;
/// The furthest a graph starts zoomed out (it's hard to read beyond this).
const readable_zoom = 0.6;

/// Where the canvas is on screen: canvas points to screen points.
pub const View = struct {
    area: core.Rect,
    /// Where the canvas's origin is on screen (on a whole point, so at zoom 1 the boxes'
    /// edges are crisp).
    origin_x: f32,
    origin_y: f32,
    zoom: f32,

    pub fn of(graph: *const GraphView, area: core.Rect) View {
        return .{ .area = area, .origin_x = @round(area.x - graph.pan_x * graph.zoom), .origin_y = @round(area.y - graph.pan_y * graph.zoom), .zoom = graph.zoom };
    }
    pub fn x(self: View, canvas_x: f32) f32 {
        return self.origin_x + canvas_x * self.zoom;
    }
    pub fn y(self: View, canvas_y: f32) f32 {
        return self.origin_y + canvas_y * self.zoom;
    }
    pub fn size(self: View, length: f32) f32 {
        return length * self.zoom;
    }
    pub fn rect(self: View, canvas_x: f32, canvas_y: f32, width: f32, height: f32) core.Rect {
        return .{ .x = self.x(canvas_x), .y = self.y(canvas_y), .width = self.size(width), .height = self.size(height) };
    }
};

/// Round a tray's methods, and between them.
pub const tray_padding = 10;
pub const tray_gap = 8;

pub const header_padding = 4;
/// The chevron button: its size, how far in from the box's edge, its corners, and where
/// the header's text starts after it.
const chevron_button_size = 18;
const chevron_button_inset = 4;
const chevron_button_radius = 3;
const header_text_left = chevron_button_inset + chevron_button_size + 4;
/// The least gap between a header's name and its file, in spaces.
const title_gap_columns = 3;
pub const side_padding = 8;
const node_min_width = 120;
/// How much code a box shows across before it's cut off (it scrolls sideways): about
/// what formatters wrap at, so most lines show whole.
const max_code_columns = 100;
pub const column_gap = 56;
pub const row_gap = 12;
pub const corner_radius = 2;
const edge_thickness = 1.5;
/// The arrowhead's length and half its width.
const arrow_length = 7;
const arrow_half_width = 4;
/// Space left around the graph when it starts out wider than the view.
const view_margin = 40;
/// An open box shows this many lines around its function when it's not scrolled...
pub const resting_context_lines = 1;
/// ...can scroll this many past either end of it...
const scroll_margin_lines = 4;
/// ...and shows at most this many lines at once.
const max_visible_lines = 20;
/// The gap between the line numbers and the code, in digits.
const line_number_gap_columns = 2;

/// One graph open as a buffer: a buffer in the buffer list (C-x b) showing functions as
/// boxes on a canvas, with arrows for the calls between them (see the top of the file).
/// M-x graph-view opens another each time; C-c g brings the file's functions into an open
/// graph of its project, or into a new one. A linked graph (`is_linked`) is one too: it
/// sits in a pane beside a file, opened by following that file's calls (call_links.zig).
///
/// It holds the boxes (`nodes`), the calls between them (`edges`) and where the arrows
/// run, the structs' trays, where the canvas is panned and how far it's zoomed, what the
/// mouse is doing (a drag, a popover, the ring of callers), and the project's code index
/// it reads functions from, shared with whoever else holds it. Without a project to read it
/// shows a small sample instead, and has no index. The keys shared by every graph are
/// `commands` and `keymap` at the bottom of the file.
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
    /// Boxes show their whole function (the graph-fit-boxes variable), and come in open
    /// rather than closed (graph-open-boxes). Set by the editor before each draw.
    fits_boxes: bool = false,
    opens_boxes: bool = false,
    /// What was drawn into last frame: + puts things in the middle of it.
    last_area: core.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 },
    /// Beside a file, showing the functions its calls lead to (see `initLinked`): boxes
    /// come in level with the call they're for, and double-clicking one (or RET) asks
    /// the editor to open it in the file's pane.
    is_linked: bool = false,
    /// Boxes for calls, waiting to be moved clear of the others once they're sized.
    pending_link_placements: std.ArrayList(usize) = .empty,
    /// A box double-clicked (or RET) in a linked graph: its function, for the editor to
    /// open. Taken by `takeOpenRequest`.
    open_request: ?usize = null,
    /// What the boxes' pushes were last worked out from (see `makeRoomForOpenBoxes`):
    /// they're worked out again when it changes.
    room_signature: u64 = 0,
    /// Every change, to undo and redo (graph_history.zig).
    history: graph_history.History = .{},

    // ---- Parts in other files ----

    // Zig keeps a struct in one file, so the bigger parts of the graph live in files of
    // their own, as functions taking the graph. These make them methods again, so
    // `self.layOut(...)` works as if they were written here.

    // Laying the boxes out: in columns (a), and the g, h and f layouts. (graph_layout.zig)
    pub const layOut = graph_layout.layOut;
    pub const LayoutKind = graph_layout.LayoutKind;
    pub const layOutSelection = graph_layout.layOutSelection;
    pub const glideToLayout = graph_layout.glideToLayout;
    pub const makeRoomForOpenBoxes = graph_layout.makeRoomForOpenBoxes;

    // The ring of callers, dragged out of a box's left port. (graph_caller_ring.zig)
    pub const leftPort = graph_caller_ring.leftPort;
    pub const leftPortAt = graph_caller_ring.leftPortAt;
    pub const startCallerRing = graph_caller_ring.startCallerRing;
    pub const dragCallerRing = graph_caller_ring.dragCallerRing;
    pub const updateRingPreview = graph_caller_ring.updateRingPreview;
    pub const drawCallerCount = graph_caller_ring.drawCallerCount;
    pub const drawCallerRing = graph_caller_ring.drawCallerRing;
    pub const cancelCallerRing = graph_caller_ring.cancelCallerRing;

    // Trays: a struct's methods together, with its name and fields. (graph_trays.zig)
    pub const movesWithSelection = graph_trays.movesWithSelection;
    pub const isTraySelected = graph_trays.isTraySelected;
    pub const trayTopHeight = graph_trays.trayTopHeight;
    pub const fieldColumns = graph_trays.fieldColumns;
    pub const updateTrays = graph_trays.updateTrays;
    pub const trayTopAt = graph_trays.trayTopAt;
    pub const usesStruct = graph_trays.usesStruct;
    pub const drawTrays = graph_trays.drawTrays;
    pub const placePinnedTray = graph_trays.placePinnedTray;
    pub const fieldsToggleAt = graph_trays.fieldsToggleAt;
    pub const toggleFields = graph_trays.toggleFields;
    pub const joinTray = graph_trays.joinTray;

    /// Where to start a project's graph: the function at a line of a file, if there's one.
    pub const StartAt = struct { path: []const u8, line: usize };

    /// The graph for M-x graph-view: in a project the code index reads (with its grammar
    /// installed), its own code, from the function at `start` (or `main`), with that
    /// function's calls followed; otherwise a small sample.
    pub fn init(allocator: std.mem.Allocator, directory_path: []const u8, start: ?StartAt) !GraphView {
        var self: GraphView = .{ .allocator = allocator, .directory_path = try allocator.dupe(u8, directory_path) };
        errdefer self.deinit();
        if (try self.loadProject(directory_path, start)) return self;
        for (sample.functions) |function| try self.addFunction(function);
        for (sample.calls) |call| try self.addCall(call);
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
    pub fn linkPoint(self: *const GraphView, function_id: usize, code_font: *const core.Font) ?struct { x: f32, y: f32, is_inside: bool } {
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
    pub fn cardSize(self: *GraphView, function_id: usize, code_font: *const core.Font, title_font: *const core.Font) ![2]f32 {
        const node_index = try self.nodeForFunction(function_id);
        try self.addCallsOf(node_index);
        const target = &self.nodes.items[node_index];
        const width = std.math.clamp(@max(gutterWidth(target, code_font) + codeWidthOf(target, code_font), titleWidth(target.function, code_font, title_font)) + 2 * side_padding, popover_min_width, popover_max_width);
        const line_count: f32 = @floatFromInt(@min(target.lineCount(), popover_max_lines));
        return .{ width, headerHeight(code_font) + 2 * header_padding + line_count * code_font.line_height_in_points };
    }

    /// Draws `function_id`'s card (see `cardSize`) in `rect`, inside `clip`, scrolled like
    /// a popover opens: a line or two above the function.
    pub fn drawCard(self: *const GraphView, renderer: *core.Renderer, function_id: usize, rect: core.Rect, clip: core.Rect, code_font: *const core.Font, title_font: *const core.Font) void {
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
            index.findMain() orelse return false;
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
    /// grammar for any language the index reads.
    fn indexProject(self: *GraphView, directory_path: []const u8) !bool {
        const root = files_under.projectRootFor(directory_path) orelse return false;
        const registry = grammars.active orelse return false;
        var buffer: [code_index.readers.len]code_index.LanguageToRead = undefined;
        const languages = code_index.languagesToRead(registry, &buffer);
        if (languages.len == 0) return false;
        self.index = try code_index.Index.build(self.allocator, root, languages);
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
                // Its home: where it was put, not where it's pushed to while another's open.
                .x = if (node.has_home) node.home_x else node.x,
                .y = if (node.has_home) node.home_y else node.y,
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
    pub fn nodeForFunction(self: *GraphView, function_id: usize) !usize {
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
    pub fn addCallsOf(self: *GraphView, node: usize) !void {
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
        node.kinds = highlightText(self.allocator, syntax.Language.forPath(function.file), function.source);
        try self.nodes.append(self.allocator, node);
    }

    fn addCall(self: *GraphView, call: Edge) !void {
        var edge = call;
        edge.call_line = self.lineCalling(edge);
        try self.edges.append(self.allocator, edge);
    }

    pub fn deinit(self: *GraphView) void {
        self.history.deinit(self.allocator);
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

    /// C-x h: selects every box in the graph, and every type added on its own.
    pub fn selectAll(self: *GraphView) void {
        for (self.nodes.items) |*node| node.is_selected = node.is_visible;
        for (self.pinned_trays.items) |*pinned| pinned.is_selected = true;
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

    /// Shift+1 / Shift+2: zooms (gliding) to fit every box, or the selected ones, in view.
    pub fn zoomToFit(self: *GraphView, selection_only: bool) bool {
        var left: f32 = std.math.inf(f32);
        var top: f32 = std.math.inf(f32);
        var right: f32 = -std.math.inf(f32);
        var bottom: f32 = -std.math.inf(f32);
        for (self.nodes.items) |node| {
            if (!node.is_visible or (selection_only and !node.is_selected)) continue;
            left = @min(left, node.x);
            top = @min(top, node.y);
            right = @max(right, node.x + node.width);
            bottom = @max(bottom, node.y + node.height);
        }
        if (left == std.math.inf(f32)) return false;
        const area = self.last_area;
        const zoom = std.math.clamp(@min(area.width / (right - left + 2 * view_margin), area.height / (bottom - top + 2 * view_margin)), min_zoom, 1);
        self.pan_goal = null;
        self.zoom_goal = .{
            .zoom = zoom,
            .screen_x = area.x + area.width / 2,
            .screen_y = area.y + area.height / 2,
            .canvas_x = (left + right) / 2,
            .canvas_y = (top + bottom) / 2,
        };
        return true;
    }

    /// The arrow keys: moves the selection a step (Shift: a bigger one), as in Figma.
    pub fn nudgeSelection(self: *GraphView, dx: f32, dy: f32) void {
        for (self.pinned_trays.items) |*pinned| if (pinned.is_selected) {
            pinned.x += dx;
            pinned.y += dy;
        };
        for (self.nodes.items, 0..) |*node, index| {
            if (!node.is_visible or !self.movesWithSelection(index)) continue;
            node.x += dx;
            node.y += dy;
            for (self.edges.items) |*edge| {
                if (edge.from == index or edge.to == index) edge.waypoint_count = 0;
            }
        }
    }

    // ---- Laying out again (a) ----

    /// `a`: lays the boxes out in columns again.
    pub fn arrange(self: *GraphView) void {
        self.needs_arranging = true;
        self.is_laid_out = false;
    }

    // ---- Following calls ----

    /// Whether the graph is still: nothing being dragged or gliding, and nothing waiting
    /// to be placed. Only then do boxes make room for open ones, and is what changed a
    /// step in the history.
    pub fn isAtRest(self: *const GraphView) bool {
        if (self.press != null or self.caller_ring != null or !self.is_laid_out) return false;
        if (self.pending_placement != null or self.pending_tray_placement != null or self.pending_file_layout) return false;
        if (self.pending_link_placements.items.len > 0) return false;
        for (self.nodes.items) |node| {
            if (node.is_visible and node.layout_target != null) return false;
        }
        for (self.pinned_trays.items) |pinned| {
            if (pinned.layout_target != null) return false;
        }
        return true;
    }

    /// Whether an arrow is drawn: the call's followed, and both ends are in the graph.
    pub fn edgeIsShown(self: *const GraphView, edge: Edge) bool {
        return edge.is_followed and self.nodes.items[edge.from].is_visible and self.nodes.items[edge.to].is_visible;
    }

    /// Which port a call's arrow leaves from: its line, or (for a closed box, or a call
    /// whose line wasn't found) the header.
    fn portOf(self: *const GraphView, edge: Edge) ?usize {
        return if (self.nodes.items[edge.from].is_open) edge.call_line else null;
    }

    /// A port: follows every call leaving from it, or, if they're all followed already,
    /// folds them away.
    fn togglePort(self: *GraphView, node_index: usize, port: ?usize, code_font: *const core.Font, title_font: *const core.Font) void {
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
    fn followAndGoTo(self: *GraphView, edge_index: usize, area: core.Rect, code_font: *const core.Font, title_font: *const core.Font) void {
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
    pub fn updateVisibility(self: *GraphView, code_font: *const core.Font, title_font: *const core.Font) void {
        const zone = core.profiler.zone(@src());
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
    fn placeBeside(self: *GraphView, edge: Edge, settled: []const bool, code_font: *const core.Font, title_font: *const core.Font) void {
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
                const other_with_gap: core.Rect = .{ .x = other.x - column_gap / 2, .y = other.y - row_gap, .width = other.width + column_gap, .height = other.height + 2 * row_gap };
                if (overlaps(other_with_gap, .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height })) in_the_way = other;
            }
            const other = in_the_way orelse break;
            node.y = other.y + other.height + row_gap;
        }
        _ = self.joinTray(edge.to, code_font);
    }

    /// The call whose name is under the mouse in an open box's code, if any.
    fn callUnderMouse(self: *const GraphView, view: View, code_font: *const core.Font, node_index: usize, mouse: core.Mouse) ?usize {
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
    fn selectionRegion(self: *const GraphView, mouse: core.Mouse) ?core.Rect {
        const press = self.press orelse return null;
        if (press.grabbed != .region or !press.is_drag) return null;
        return .{
            .x = @min(press.mouse_x, mouse.x_in_points),
            .y = @min(press.mouse_y, mouse.y_in_points),
            .width = @abs(mouse.x_in_points - press.mouse_x),
            .height = @abs(mouse.y_in_points - press.mouse_y),
        };
    }

    // ---- Box sizes ----

    pub fn headerHeight(code_font: *const core.Font) f32 {
        return code_font.line_height_in_points + 2 * header_padding;
    }

    /// How wide the line numbers are in a box's code.
    pub fn gutterWidth(node: *const Node, code_font: *const core.Font) f32 {
        const last_number = node.function.first_line_number + node.lineCount();
        const digits = std.math.log10_int(last_number) + 1;
        return @as(f32, @floatFromInt(digits + line_number_gap_columns)) * code_font.measureLineWidth("0");
    }

    /// A box's size: the header (and the code, when it's open).
    /// A box's size: its header, and when it's open, its code. With `fits` (the
    /// graph-fit-boxes variable), a box not sized by hand shows its whole function, every
    /// line at full width.
    pub fn sizeNode(node: *Node, code_font: *const core.Font, title_font: *const core.Font, fits: bool) void {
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

    /// Draws the graph, once a frame, and handles the mouse over it. Returns the pointer
    /// to show. In order:
    ///
    ///   1. lays the graph out, if it needs it (the first frame, or a box opened or
    ///      closed), and places the view the first time;
    ///   2. places what was waiting for its size (`placeWhatWasWaiting`);
    ///   3. the mouse, then the pan and zoom gliding to where they're going;
    ///   4. what's under the mouse: the popover, the box, or a tray's name;
    ///   5. paints: trays, arrows, boxes, the region being dragged out, the callers'
    ///      ring, then the popover over everything.
    pub fn draw(self: *GraphView, renderer: *core.Renderer, code_font: *const core.Font, title_font: *const core.Font, area: core.Rect, scroll_delta_x: f32, scroll_delta_y: f32, seconds: f32, mouse: core.Mouse) core.Pointer {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        const section = core.profiler.section("graph");
        defer section.end();
        const line_height = code_font.line_height_in_points;

        // ---- 1. Layout, and the first view ----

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

        // ---- 2. What was waiting for its size ----

        if (self.is_laid_out) self.placeWhatWasWaiting(area, code_font);

        // ---- 3. The mouse, the pan and the zoom ----

        self.handleMouse(View.of(self, area), code_font, title_font, scroll_delta_x, scroll_delta_y, mouse);
        if (!self.is_laid_out) return .arrow; // a box opened or closed: drawn next frame
        if (self.pan_goal) |goal| {
            self.pan_x = core.glideTowards(self.pan_x, goal[0], glide_speed, seconds);
            self.pan_y = core.glideTowards(self.pan_y, goal[1], glide_speed, seconds);
            if (self.pan_x == goal[0] and self.pan_y == goal[1]) self.pan_goal = null;
        }
        self.glideZoom(area, seconds);
        self.glideToLayout(seconds);
        // Once everything's still: boxes in the way of open ones move aside (and back),
        // then what changed is a step in the history (undo, redo).
        if (self.isAtRest()) {
            self.makeRoomForOpenBoxes(code_font, title_font);
            if (self.isAtRest()) self.history.record(self);
        }

        // ---- 4. What's under the mouse ----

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

        // ---- 5. Painting ----

        renderer.setClip(area);
        defer renderer.setClip(null);
        if (self.isEmpty()) drawEmptyState(renderer, title_font, area);
        // Trays' cards under the arrows; their names and fields over them.
        self.drawTrays(renderer, view, code_font, focus, .cards);
        self.drawArrows(renderer, view, code_font, hovered);
        self.drawTrays(renderer, view, code_font, focus, .tops);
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

    /// Boxes added since the last frame can only be placed once they're sized, which
    /// happens in layout. Now they are:
    ///
    ///   - a box added with +: clear of the others (or in its struct's tray), with the
    ///     view gliding over to it;
    ///   - a whole file: its boxes laid out together, the view gliding to them;
    ///   - boxes for calls (call links): moved down clear of the others, staying as near
    ///     their call as they can.
    fn placeWhatWasWaiting(self: *GraphView, area: core.Rect, code_font: *const core.Font) void {
        const line_height = code_font.line_height_in_points;
        if (self.pending_placement) |node_index| {
            self.pending_placement = null;
            const node = &self.nodes.items[node_index];
            node.code_scroll = clampScroll(node, @as(f32, @floatFromInt(self.restingFirstLine(node_index))) * line_height, line_height);
            if (!self.joinTray(node_index, code_font)) {
                // Clear of everything there: the box, and the tray it starts, if it's a
                // method (its top sits above the box).
                const above: f32 = if (node.container) |container| tray_padding + self.trayTopHeight(code_font, container) else 0;
                const around: f32 = if (node.container != null) tray_padding else 0;
                const footprint: core.Rect = .{ .x = node.x - around, .y = node.y - above, .width = node.width + 2 * around, .height = node.height + above + around };
                self.updateTrays(code_font);
                node.y = @round(self.firstClearY(footprint, node.container) + above);
            }
            // With its tray's top in view, if it's in one.
            const top = if (node.container) |container| node.y - tray_padding - self.trayTopHeight(code_font, container) else node.y;
            self.pan_goal = .{ node.x + node.width / 2 - area.width / 2 / self.zoom, top - 40 / self.zoom };
        }
        if (self.pending_file_layout) {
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
        if (self.pending_link_placements.items.len > 0) {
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
    }

    /// The arrows from calls to the boxes they call, under the boxes. Those of the
    /// hovered box go last, lit, on top of the others. Calls between methods in one tray
    /// are quieter (a big struct has many), unless one of the two is selected.
    fn drawArrows(self: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, hovered: ?usize) void {
        for (0..2) |pass| {
            for (self.edges.items) |edge| {
                if (!self.edgeIsShown(edge)) continue;
                const is_lit = hovered != null and (edge.from == hovered.? or edge.to == hovered.?);
                if (is_lit != (pass == 1)) continue;
                const from = &self.nodes.items[edge.from];
                const to = &self.nodes.items[edge.to];
                const is_in_one_tray = from.container != null and from.container == to.container;
                const is_quiet = is_in_one_tray and !from.is_selected and !to.is_selected;
                const waypoints = self.waypoints.items[edge.first_waypoint..][0..edge.waypoint_count];
                const start_x, const start_y = self.arrowStart(edge, code_font);
                const color = if (is_lit) theme.graph_edge_lit else if (is_quiet) theme.graph_edge_in_tray else if (edge.is_certain) theme.graph_edge else theme.graph_edge_uncertain;
                drawArrow(renderer, view, start_x, start_y, to.*, waypoints, code_font, color);
            }
        }
    }

    /// Nothing to show: no box in view, and no type's tray put down on its own.
    fn isEmpty(self: *const GraphView) bool {
        for (self.nodes.items) |node| if (node.is_visible) return false;
        return self.pinned_trays.items.len == 0;
    }

        // ---- Popovers ----

    /// Opens a popover once the mouse has rested on a port or a closed box for a moment;
    /// keeps it open while the mouse is on it (or on what opened it, or crossing the gap
    /// between); closes it a moment after the mouse leaves. None while dragging.
    fn updatePopover(self: *GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, mouse: core.Mouse, seconds: f32) void {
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
    fn popoverAnchorAt(self: *const GraphView, view: View, code_font: *const core.Font, mouse: core.Mouse) ?PopoverAnchor {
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
    fn popoverRect(self: *const GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, popover: Popover) core.Rect {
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
    fn popoverMaxScrollX(self: *const GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font) f32 {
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
    fn isOverPopover(self: *const GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, mouse: core.Mouse) bool {
        const popover = self.popover orelse return false;
        const rect = self.popoverRect(view, code_font, title_font, popover);
        // The gap is beside it for a port's popover, above and below it for a closed box's.
        const reach = popover_gap + port_reach;
        const with_gap: core.Rect = switch (popover.anchor.kind) {
            .port => .{ .x = rect.x - reach, .y = rect.y, .width = rect.width + 2 * reach, .height = rect.height },
            .closed_box => .{ .x = rect.x, .y = rect.y - reach, .width = rect.width, .height = rect.height + 2 * reach },
        };
        return mouse.isOver(with_gap);
    }

    fn clampPopoverScroll(self: *const GraphView, scroll: f32, code_font: *const core.Font) f32 {
        const popover = self.popover orelse return 0;
        const target = &self.nodes.items[popover.shows];
        const line_height = code_font.line_height_in_points;
        const hidden_lines = target.lineCount() -| popover_max_lines;
        return std.math.clamp(scroll, 0, @as(f32, @floatFromInt(hidden_lines)) * line_height);
    }

    /// A click on a port popover's header makes it real: follows the port's calls. (The
    /// closed box's popover has no header: its box's own opens it.) The popover closes.
    fn clickPopoverHeader(self: *GraphView, code_font: *const core.Font, title_font: *const core.Font) void {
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
    fn drawPopover(self: *GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, title_font: *const core.Font) void {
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
    pub fn drawCodePanel(self: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, title_font: *const core.Font, rect: core.Rect, node_index: usize, has_header: bool, scroll: f32, scroll_x: f32, marked_line: ?usize) core.Rect {
        const zone = core.profiler.zone(@src());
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
        const code: core.Rect = .{ .x = rect.x + 1, .y = rect.y + header_height + header_padding, .width = rect.width - 2, .height = rect.height - header_height - 2 * header_padding };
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
        const text_area: core.Rect = .{ .x = text_left, .y = code.y, .width = code.x + code.width - text_left, .height = code.height };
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
    fn nodeAt(self: *const GraphView, view: View, mouse: core.Mouse) ?usize {
        if (!mouse.isOver(view.area)) return null;
        var found: ?usize = null;
        for (self.nodes.items, 0..) |node, index| {
            if (node.is_visible and mouse.isOver(view.rect(node.x, node.y, node.width, node.height))) found = index;
        }
        return found;
    }

    /// Where an open box's code is, in canvas points.
    fn codeArea(node: *const Node, code_font: *const core.Font) core.Rect {
        return .{
            .x = node.x,
            .y = node.y + headerHeight(code_font) + header_padding,
            .width = node.width,
            .height = @as(f32, @floatFromInt(node.visibleLineCount())) * code_font.line_height_in_points,
        };
    }

    /// Where an open box's code text is (right of its line numbers), in canvas points: it
    /// scrolls sideways under this.
    fn codeTextArea(node: *const Node, code_font: *const core.Font) core.Rect {
        const code = codeArea(node, code_font);
        const left = node.x + side_padding + gutterWidth(node, code_font);
        return .{ .x = left, .y = code.y, .width = node.x + node.width - 1 - left, .height = code.height };
    }

    /// How far a box's code can scroll sideways.
    fn maxScrollX(node: *const Node, code_font: *const core.Font) f32 {
        return @max(0, node.code_width + side_padding - codeTextArea(node, code_font).width);
    }

    // ---- The mouse ----

    /// Like Figma: scrolling pans (over a selected open box's code, it scrolls the code);
    /// Cmd+scroll or a pinch zooms around the mouse. A press on a box grabs it, to move the
    /// selection (a click selects it, or on its chevron, opens or closes it); on empty
    /// canvas a drag draws a selection region, and Space+drag pans.
    ///
    /// Who gets the mouse, first come first served: the callers' ring while it's out, then
    /// the popover, then the wheel and pinch, a press, and a press being dragged.
    fn handleMouse(self: *GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, scroll_delta_x: f32, scroll_delta_y: f32, mouse: core.Mouse) void {
        // While the ring's out, it has the mouse to itself.
        if (self.caller_ring != null) return self.dragCallerRing(view, code_font, title_font, mouse);
        if (self.handlePopoverMouse(view, code_font, title_font, scroll_delta_x, scroll_delta_y, mouse)) return;
        const hovered = self.nodeAt(view, mouse);
        if (self.press == null and mouse.isOver(view.area)) self.scrollOrZoom(view, code_font, hovered, scroll_delta_x, scroll_delta_y, mouse);
        if (mouse.left_button_was_pressed and mouse.isOver(view.area)) {
            if (self.pressOnSomething(view, code_font, title_font, hovered, mouse)) return;
            self.startPress(view, code_font, hovered, mouse);
        }
        const press = &(self.press orelse return);
        const moved_x = mouse.x_in_points - press.mouse_x;
        const moved_y = mouse.y_in_points - press.mouse_y;
        if (@abs(moved_x) + @abs(moved_y) > drag_threshold) press.is_drag = true;
        if (!mouse.left_button_is_down) return self.endPress(view, mouse);
        if (press.is_drag) self.dragPress(press.*, moved_x, moved_y, code_font, title_font);
    }

    /// The popover gets the mouse first: the wheel scrolls it, and a click on its header
    /// makes it real (anywhere else on it, a click does nothing). Returns whether the
    /// mouse was the popover's (nothing under it gets the mouse then).
    fn handlePopoverMouse(self: *GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, scroll_delta_x: f32, scroll_delta_y: f32, mouse: core.Mouse) bool {
        const popover = if (self.popover) |*open| open else return false;
        if (self.press != null or !self.isOverPopover(view, code_font, title_font, mouse)) return false;
        const rect = self.popoverRect(view, code_font, title_font, popover.*);
        if (scroll_delta_y != 0) popover.scroll = self.clampPopoverScroll(popover.scroll - scroll_delta_y, code_font);
        if (scroll_delta_x != 0) {
            const max_x = self.popoverMaxScrollX(view, code_font, title_font);
            popover.scroll_x = std.math.clamp(popover.scroll_x - scroll_delta_x, 0, max_x);
        }
        if (mouse.left_button_was_pressed and mouse.isOver(rect)) {
            const on_header = popover.anchor.hasHeader() and mouse.y_in_points < rect.y + headerHeight(code_font);
            if (on_header) self.clickPopoverHeader(code_font, title_font);
            return true;
        }
        // Crossing the gap between the popover and what opened it: not the popover's.
        return mouse.isOver(rect);
    }

    /// The wheel scrolls a box's code once the box is clicked (selected); anywhere else,
    /// even over another box, it pans, or with Cmd, zooms. A pinch zooms around the
    /// mouse, by as much as the fingers moved.
    fn scrollOrZoom(self: *GraphView, view: View, code_font: *const core.Font, hovered: ?usize, scroll_delta_x: f32, scroll_delta_y: f32, mouse: core.Mouse) void {
        const line_height = code_font.line_height_in_points;
        if (scroll_delta_y != 0 or scroll_delta_x != 0) {
            self.pan_goal = null;
            const scrolls_code = if (hovered) |index| over_code: {
                const node = &self.nodes.items[index];
                const code = codeArea(node, code_font);
                break :over_code node.is_selected and node.is_open and mouse.isOver(view.rect(code.x, code.y, code.width, code.height));
            } else false;
            if (scrolls_code) {
                const node = &self.nodes.items[hovered.?];
                node.code_scroll = clampScroll(node, node.code_scroll - scroll_delta_y / self.zoom, line_height);
                node.code_scroll_x = std.math.clamp(node.code_scroll_x - scroll_delta_x / self.zoom, 0, maxScrollX(node, code_font));
            } else if (mouse.command_held) {
                if (scroll_delta_y != 0) self.zoomAround(view, mouse.x_in_points, mouse.y_in_points, scroll_delta_y);
            } else {
                self.zoom_goal = null;
                self.pan_x -= scroll_delta_x / self.zoom;
                self.pan_y -= scroll_delta_y / self.zoom;
            }
        }
        if (mouse.pinch_scale != 1 and mouse.pinch_scale > 0) {
            self.pan_goal = null;
            self.zoomAround(view, mouse.x_in_points, mouse.y_in_points, @log(mouse.pinch_scale) / zoom_per_point);
        }
    }

    /// A press on one of the things that act straight away, or start a drag of their own,
    /// rather than selecting: a box's corner (a drag resizes it, a double-click goes
    /// between the usual size and the whole function), a left port (the callers' ring
    /// comes out), a port (opens or closes its calls), Cmd on a call (follows it), and
    /// on empty canvas, a tray's fields toggle or a tray's top (a drag moves the tray).
    /// Returns whether the press was taken.
    fn pressOnSomething(self: *GraphView, view: View, code_font: *const core.Font, title_font: *const core.Font, hovered: ?usize, mouse: core.Mouse) bool {
        self.pan_goal = null;
        self.zoom_goal = null;
        self.popover = null;
        if (self.cornerAt(view, mouse)) |index| {
            const node = &self.nodes.items[index];
            if (mouse.click_count == 2) {
                self.toggleFullSize(index, code_font, title_font);
            } else {
                self.press = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .grabbed = .{ .corner = .{ .index = index, .width = node.width, .height = node.height } } };
            }
            return true;
        }
        if (self.leftPortAt(view, code_font, mouse)) |index| {
            self.startCallerRing(index, mouse);
            return true;
        }
        if (self.portAt(view, code_font, mouse)) |port| {
            self.togglePort(port.node, port.line, code_font, title_font);
            return true;
        }
        if (mouse.command_held) if (hovered) |index| if (self.callUnderMouse(view, code_font, index, mouse)) |edge_index| {
            self.followAndGoTo(edge_index, view.area, code_font, title_font);
            return true;
        };
        if (hovered != null) return false;
        if (self.fieldsToggleAt(view, code_font, mouse)) |container| {
            self.toggleFields(code_font, container);
            return true;
        }
        if (self.trayTopAt(view, code_font, mouse)) |container| {
            self.press = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .grabbed = .{ .tray = container } };
            self.rememberDragStarts();
            return true;
        }
        return false;
    }

    /// Where every box and tray is as a drag starts: a drag moves things from there by
    /// how far the mouse has gone, so they don't drift.
    fn rememberDragStarts(self: *GraphView) void {
        for (self.nodes.items) |*each| {
            each.drag_start_x = each.x;
            each.drag_start_y = each.y;
        }
        for (self.pinned_trays.items) |*pinned| {
            pinned.drag_start_x = pinned.x;
            pinned.drag_start_y = pinned.y;
        }
    }

    /// A press being dragged, `moved_x` and `moved_y` (screen points) from where it
    /// started: pans the canvas, moves the selection or a tray, or resizes a box.
    fn dragPress(self: *GraphView, press: Press, moved_x: f32, moved_y: f32, code_font: *const core.Font, title_font: *const core.Font) void {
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
                    self.straightenArrowsOf(index);
                }
            },
            .region => {},
            .corner => |start| {
                const line_height = code_font.line_height_in_points;
                const node = &self.nodes.items[start.index];
                node.custom_width = @round(start.width + moved_x / self.zoom);
                // The height goes in whole lines of code (a closed box keeps its height).
                if (node.is_open) {
                    const code_height = start.height + moved_y / self.zoom - headerHeight(code_font) - 2 * header_padding;
                    node.custom_line_count = @intFromFloat(@max(1, @round(code_height / line_height)));
                }
                sizeNode(node, code_font, title_font, self.fits_boxes);
                node.code_scroll = clampScroll(node, node.code_scroll, line_height);
                self.straightenArrowsOf(start.index);
            },
        }
    }

    /// A box moved or resized by hand: its arrows' lanes (waypoints) were for where it
    /// was, so they go straight to it now.
    fn straightenArrowsOf(self: *GraphView, node_index: usize) void {
        for (self.edges.items) |*edge| {
            if (edge.from == node_index or edge.to == node_index) edge.waypoint_count = 0;
        }
    }

    /// A press: on a box, it selects the box (Shift adds it to the selection, or takes it
    /// out), ready to move the selection; on empty canvas, it grabs the canvas, or with
    /// Shift, starts a region.
    fn startPress(self: *GraphView, view: View, code_font: *const core.Font, hovered: ?usize, mouse: core.Mouse) void {
        self.press = .{ .mouse_x = mouse.x_in_points, .mouse_y = mouse.y_in_points, .grabbed = .{ .canvas = .{ .pan_x = self.pan_x, .pan_y = self.pan_y } } };
        const index = hovered orelse {
            // Empty canvas: a drag draws a region to select (Shift adds to the selection),
            // unless Space is held, which pans.
            if (!mouse.space_held) self.press.?.grabbed = .region;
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
        self.rememberDragStarts();
    }

    /// The button's up: a click on a chevron opens or closes that box, and a click
    /// elsewhere on a box selects just it; a region selects the boxes it touches; a
    /// click on empty canvas clears the selection.
    fn endPress(self: *GraphView, view: View, mouse: core.Mouse) void {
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
            .region => if (!press.is_drag) {
                // A click on empty canvas clears the selection.
                if (!mouse.shift_held) self.clearSelection();
            } else if (self.selectionRegion(mouse)) |region| {
                if (!mouse.shift_held) self.clearSelection();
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
    fn toggleFullSize(self: *GraphView, index: usize, code_font: *const core.Font, title_font: *const core.Font) void {
        const node = &self.nodes.items[index];
        self.setFullSize(index, node.custom_width == null and node.custom_line_count == null or !node.is_open, code_font, title_font);
    }

    /// e: the selected boxes grow to show their whole functions, or (when they all do
    /// already) go back to the usual size. Returns false with nothing selected.
    pub fn fitSelection(self: *GraphView, code_font: *const core.Font, title_font: *const core.Font) bool {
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
    fn setFullSize(self: *GraphView, index: usize, full: bool, code_font: *const core.Font, title_font: *const core.Font) void {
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
    fn cornerAt(self: *const GraphView, view: View, mouse: core.Mouse) ?usize {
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
    fn pointerFor(self: *const GraphView, view: View, mouse: core.Mouse) core.Pointer {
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
    fn glideZoom(self: *GraphView, area: core.Rect, seconds: f32) void {
        if (self.zoom_goal == null) return;
        const goal = &self.zoom_goal.?;
        // Landing within 0.05% of it: closer than anyone could see the last step.
        const log_zoom = core.glideTowardsWithin(@log(self.zoom), @log(goal.zoom), zoom_glide_speed, seconds, 0.0005);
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
    pub fn arrowStart(self: *const GraphView, edge: Edge, code_font: *const core.Font) struct { f32, f32 } {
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

    fn drawNode(self: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, title_font: *const core.Font, node: *Node, index: usize, hovered: ?usize, looks_selected: bool, mouse: core.Mouse) void {
        const zone = core.profiler.zone(@src());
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
        const icon_size = core.IconSize.small.points();
        const icon_inset = (chevron_button_size - icon_size) / 2;
        core.drawIconInPoints(renderer, if (node.is_open) .chevron_down else .chevron_right, view.x(button.x + icon_inset), view.y(button.y + icon_inset), view.size(icon_size), if (on_button) theme.text else theme.title_text);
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
    fn drawPorts(self: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, node_index: usize, hovered: ?usize) void {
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

    // ---- Placing boxes clear of the others ----

    /// How far down `rect` has to go (its new top) to be clear of every tray and every
    /// box outside a tray, other than `own_container`'s tray.
    pub fn firstClearY(self: *const GraphView, start: core.Rect, own_container: ?usize) f32 {
        var rect = start;
        var tries: usize = 0;
        while (tries < self.nodes.items.len + self.trays.items.len + 1) : (tries += 1) {
            const with_gap: core.Rect = .{ .x = rect.x - column_gap / 2, .y = rect.y - row_gap, .width = rect.width + column_gap, .height = rect.height + 2 * row_gap };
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

    /// Moves a box down until it's clear of every other box in the graph.
    pub fn slideBelowBoxesInTheWay(self: *GraphView, node_index: usize) void {
        const node = &self.nodes.items[node_index];
        var tries: usize = 0;
        while (tries < self.nodes.items.len) : (tries += 1) {
            var in_the_way: ?*const Node = null;
            for (self.nodes.items, 0..) |*other, other_index| {
                if (!other.is_visible or other_index == node_index) continue;
                const other_with_gap: core.Rect = .{ .x = other.x - column_gap / 2, .y = other.y - row_gap, .width = other.width + column_gap, .height = other.height + 2 * row_gap };
                if (overlaps(other_with_gap, .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height })) in_the_way = other;
            }
            const other = in_the_way orelse break;
            node.y = other.y + other.height + row_gap;
        }
    }

    // ---- Ports (where a call's arrow leaves its box) ----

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
    fn portAt(self: *const GraphView, view: View, code_font: *const core.Font, mouse: core.Mouse) ?struct { node: usize, line: ?usize } {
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

fn titleWidth(function: Function, code_font: *const core.Font, title_font: *const core.Font) f32 {
    const type_width = if (function.type_name) |type_name| code_font.measureLineWidth(type_name) + code_font.measureLineWidth(".") else 0;
    return type_width + code_font.measureLineWidth(function.name) + title_gap_columns * code_font.measureLineWidth(" ") + title_font.measureLineWidth(function.file);
}

/// A function's title in a header: "Type.name", and its file on the right, laid out
/// between `left` and `right` (canvas points; `top` is the header's top). When there
/// isn't room, the file gives way first (cut short, then gone), then the type, then the
/// name is cut short: they never overlap.
fn drawFunctionTitle(renderer: *core.Renderer, view: View, code_font: *const core.Font, title_font: *const core.Font, function: Function, left: f32, right: f32, top: f32) void {
    const space = code_font.measureLineWidth(" ");
    const name_width = code_font.measureLineWidth(function.name);
    const type_width = if (function.type_name) |type_name| code_font.measureLineWidth(type_name) + code_font.measureLineWidth(".") else 0;
    var items = [_]core.layout.Item{
        // "Type.name": shrinks last, to about four characters.
        .{ .size = type_width + name_width, .minimum = @min(name_width, 4 * space), .shrink_order = 1 },
        // The gap between: never less, and it takes any spare room.
        .{ .size = title_gap_columns * space, .grow = 1 },
        // The file: shrinks first, all the way.
        .{ .size = title_font.measureLineWidth(function.file), .shrink_order = 2 },
    };
    core.layout.line(&items, right - left, 0);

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
        const name = core.fitText(&buffer, function.name, code_font, items[0].length, .end);
        renderer.drawTextScaled(code_font, name, view.x(x), text_y, zoom, theme.syntax_function_name);
    }
    // The file, right-aligned in its room; left out when there's hardly any.
    const file_item = items[2];
    if (file_item.length < 3 * space) return;
    var file_buffer: [256]u8 = undefined;
    const file = core.fitText(&file_buffer, function.file, title_font, file_item.length + 0.5, .end);
    const file_x = left + file_item.start + file_item.length - title_font.measureLineWidth(file);
    const file_y = top + header_padding + (code_font.line_height_in_points - title_font.line_height_in_points) / 2;
    renderer.drawTextScaled(title_font, file, view.x(file_x), view.y(file_y), zoom, theme.title_text);
}

/// The chevron button at the start of a box's header (in canvas points): a square
/// round the icon, which opens and closes the box.
fn chevronButton(node: *const Node, code_font: *const core.Font) core.Rect {
    return .{
        .x = node.x + chevron_button_inset,
        .y = node.y + (GraphView.headerHeight(code_font) - chevron_button_size) / 2,
        .width = chevron_button_size,
        .height = chevron_button_size,
    };
}

fn isOnChevron(view: View, code_font: *const core.Font, node: *const Node, mouse: core.Mouse) bool {
    const button = chevronButton(node, code_font);
    return mouse.isOver(view.rect(button.x, button.y, button.width, button.height));
}

/// The widest line of a box's code, in points (at zoom 1).
pub fn codeWidthOf(node: *const Node, code_font: *const core.Font) f32 {
    var width: f32 = 0;
    for (node.lines.items) |line| width = @max(width, code_font.measureLineWidth(line));
    return width;
}

fn drawGrip(renderer: *core.Renderer, corner_x: f32, corner_y: f32) void {
    const inset = 3;
    const x = corner_x - inset;
    const y = corner_y - inset;
    renderer.drawLine(x - grip_size, y, x, y - grip_size, 1, theme.graph_edge_lit);
    renderer.drawLine(x - grip_size / 2, y, x, y - grip_size / 2, 1, theme.graph_edge_lit);
}

/// One line of code, syntax-coloured, at a zoom.
fn drawCodeLine(renderer: *core.Renderer, font: *const core.Font, kinds: ?[]const syntax.TokenKind, text: []const u8, x: f32, y: f32, zoom: f32) void {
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
pub fn drawFittedCode(renderer: *core.Renderer, font: *const core.Font, text: []const u8, kinds: ?[]const syntax.TokenKind, x: f32, y: f32, zoom: f32, room: f32) void {
    if (room <= 0) return;
    var buffer: [256]u8 = undefined;
    const fitted = core.fitText(&buffer, text, font, room, .end);
    if (fitted.len == text.len) return drawCodeLine(renderer, font, kinds, text, x, y, zoom);
    // Cut short: what's kept in its colours, then the dots.
    const ellipsis = "...";
    const kept = if (std.mem.endsWith(u8, fitted, ellipsis)) fitted.len - ellipsis.len else fitted.len;
    drawCodeLine(renderer, font, if (kinds) |all| all[0..kept] else null, text[0..kept], x, y, zoom);
    renderer.drawTextScaled(font, ellipsis, x + font.measureLineWidth(text[0..kept]) * zoom, y, zoom, theme.title_text);
}

/// Whether `name` appears as a whole word in `text`.
pub fn mentionsWord(text: []const u8, name: []const u8) bool {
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

/// An empty graph's hint, in the middle of the view: how to add something, with the key
/// `add` is really bound to in the graph's keymap (so it stays right if the key changes).
fn drawEmptyState(renderer: *core.Renderer, font: *const core.Font, area: core.Rect) void {
    var key_buffer: [32]u8 = undefined;
    var key_writer: std.Io.Writer = .fixed(&key_buffer);
    const add_keys = command.findBinding(&.{&keymap}, &commands.add);
    if (add_keys) |sequence| keys.formatSequence(&key_writer, sequence) catch {};
    var text_buffer: [96]u8 = undefined;
    const text = if (add_keys != null)
        std.fmt.bufPrint(&text_buffer, "No boxes in the graph. Press {s} to add a function or type.", .{key_writer.buffered()}) catch return
    else
        "No boxes in the graph. Add a function or type with M-x graph-add.";
    const width = font.measureLineWidth(text);
    const x = @round(area.x + (area.width - width) / 2);
    const y = @round(area.y + (area.height - font.line_height_in_points) / 2);
    renderer.drawText(font, text, x, y, theme.text);
}

/// Whether two rects share any area (touching edges don't count).
pub fn overlaps(a: core.Rect, b: core.Rect) bool {
    return a.x < b.x + b.width and b.x < a.x + a.width and a.y < b.y + b.height and b.y < a.y + a.height;
}

/// The part two rects share (zero wide or tall if they don't overlap).
pub fn intersect(a: core.Rect, b: core.Rect) core.Rect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @min(a.x + a.width, b.x + b.width);
    const bottom = @min(a.y + a.height, b.y + b.height);
    return .{ .x = left, .y = top, .width = @max(0, right - left), .height = @max(0, bottom - top) };
}

/// An arrow from (start_x, start_y) to the left end of a box's header, through its
/// waypoints (all in canvas points): smooth S-curves between columns (each leaving and
/// arriving level), level lines across the columns it skips, and an arrowhead at the end.
fn drawArrow(renderer: *core.Renderer, view: View, start_x: f32, start_y: f32, to: Node, waypoints: []const Waypoint, code_font: *const core.Font, color: core.Color) void {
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

/// An arrow's S-curve from one point to another (in screen points): see
/// `draw_helpers.drawCurveOfThickness`.
fn drawCurve(renderer: *core.Renderer, start_x: f32, start_y: f32, end_x: f32, end_y: f32, color: core.Color) void {
    drawCurveOfThickness(renderer, start_x, start_y, end_x, end_y, edge_thickness, color);
}

/// The commands for a graph buffer (bound in `keymap` below, and in M-x).
pub const commands = struct {
    pub const fit_selected = Command{ .name = "graph-fit-selected", .description = "Grow the selected boxes to show their whole functions, or put them back", .run = fitSelected };
    pub const undo = Command{ .name = "graph-undo", .description = "Undo the last change to the graph (again to keep going)", .run = undo_ };
    pub const redo = Command{ .name = "graph-redo", .description = "Redo the last change undone in the graph", .run = redo_ };
    pub const select_all = Command{ .name = "graph-select-all", .description = "Select every box in the graph", .run = selectAll_ };

    fn undo_(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        if (!graph.history.undo(graph)) context.editor.showMessage("Nothing to undo", .{});
    }

    fn redo_(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        if (!graph.history.redo(graph)) context.editor.showMessage("Nothing to redo", .{});
    }

    fn selectAll_(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        graph.selectAll();
    }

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
    pub const zoom_to_fit = Command{ .name = "graph-zoom-to-fit", .description = "Zoom to fit every box in view", .run = zoomToFitAll };
    pub const zoom_to_selection = Command{ .name = "graph-zoom-to-selection", .description = "Zoom to fit the selected boxes in view", .run = zoomToSelection };
    pub const nudge_left = Command{ .name = "graph-nudge-left", .description = "Move the selected boxes left a step", .run = nudgeLeft };
    pub const nudge_right = Command{ .name = "graph-nudge-right", .description = "Move the selected boxes right a step", .run = nudgeRight };
    pub const nudge_up = Command{ .name = "graph-nudge-up", .description = "Move the selected boxes up a step", .run = nudgeUp };
    pub const nudge_down = Command{ .name = "graph-nudge-down", .description = "Move the selected boxes down a step", .run = nudgeDown };
    pub const nudge_left_far = Command{ .name = "graph-nudge-left-far", .description = "Move the selected boxes left a big step", .run = nudgeLeftFar };
    pub const nudge_right_far = Command{ .name = "graph-nudge-right-far", .description = "Move the selected boxes right a big step", .run = nudgeRightFar };
    pub const nudge_up_far = Command{ .name = "graph-nudge-up-far", .description = "Move the selected boxes up a big step", .run = nudgeUpFar };
    pub const nudge_down_far = Command{ .name = "graph-nudge-down-far", .description = "Move the selected boxes down a big step", .run = nudgeDownFar };

    fn zoomToFitAll(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        _ = graph.zoomToFit(false);
    }

    fn zoomToSelection(context: *Context) !void {
        const graph = context.editor.focusedGraph() orelse return;
        if (!graph.zoomToFit(true)) context.editor.showMessage("Nothing selected", .{});
    }

    /// How far an arrow key moves the selection (with Shift, the bigger step), in canvas points.
    const nudge_step = 8;
    const nudge_far_step = 64;

    fn nudge(context: *Context, dx: f32, dy: f32) void {
        const graph = context.editor.focusedGraph() orelse return;
        graph.nudgeSelection(dx, dy);
    }
    fn nudgeLeft(context: *Context) !void {
        nudge(context, -nudge_step, 0);
    }
    fn nudgeRight(context: *Context) !void {
        nudge(context, nudge_step, 0);
    }
    fn nudgeUp(context: *Context) !void {
        nudge(context, 0, -nudge_step);
    }
    fn nudgeDown(context: *Context) !void {
        nudge(context, 0, nudge_step);
    }
    fn nudgeLeftFar(context: *Context) !void {
        nudge(context, -nudge_far_step, 0);
    }
    fn nudgeRightFar(context: *Context) !void {
        nudge(context, nudge_far_step, 0);
    }
    fn nudgeUpFar(context: *Context) !void {
        nudge(context, 0, -nudge_far_step);
    }
    fn nudgeDownFar(context: *Context) !void {
        nudge(context, 0, nudge_far_step);
    }

    pub const add_file = Command{ .name = "graph-add-file", .description = "Add every function in a file to the graph, picked by name", .run = addFile_ };

    fn addFile_(context: *Context) !void {
        const editor = context.editor;
        const graph = editor.focusedGraph() orelse return;
        const index = graph.index orelse return editor.showMessage("This graph isn't of a project", .{});
        try editor.openMinibuffer(.{ .symbol_list = try symbol_list.SymbolList.initFiles(editor.allocator, index) });
    }

    fn add_(context: *Context) !void {
        const editor = context.editor;
        const graph = editor.focusedGraph() orelse return;
        const index = graph.index orelse return editor.showMessage("This graph isn't of a project", .{});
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
    bind("!", &commands.zoom_to_fit), // Shift+1
    bind("@", &commands.zoom_to_selection), // Shift+2
    bind("<left>", &commands.nudge_left),
    bind("<right>", &commands.nudge_right),
    bind("<up>", &commands.nudge_up),
    bind("<down>", &commands.nudge_down),
    bind("S-<left>", &commands.nudge_left_far),
    bind("S-<right>", &commands.nudge_right_far),
    bind("S-<up>", &commands.nudge_up_far),
    bind("S-<down>", &commands.nudge_down_far),
    bind("e", &commands.fit_selected),
    bind("g", &commands.layout_grid),
    bind("h", &commands.layout_hierarchy),
    bind("f", &commands.layout_force),
    bind("DEL", &commands.remove_selected),
    bind("<delete>", &commands.remove_selected),
    bind("q", &commands.back),
    bind("RET", &commands.open_function),
    bind("C-/", &commands.undo),
    bind("C-x u", &commands.undo),
    bind("C-?", &commands.redo),
    bind("C-x h", &commands.select_all),
};

pub const fit_boxes: @import("variables.zig").Variable(bool) = .{
    .name = "graph-fit-boxes",
    .description = "Boxes in the graph grow to show their whole function (unless sized by hand)",
    .default = false,
};

pub const open_boxes: @import("variables.zig").Variable(bool) = .{
    .name = "graph-open-boxes",
    .description = "Boxes come into the graph open, showing their code (TAB opens or closes them after)",
    .default = false,
};

/// How many lines either side of a function its box shows (greyed out) from its file.
const context_lines = 3;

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
        // Worked out again from the boxes; the history isn't kept between runs.
        "room_signature",
        "history",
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
        // Its home is saved as its place (x and y); the push is worked out again.
        "home_x",
        "home_y",
        "has_home",
        "push_x",
        "push_y",
    });
}
