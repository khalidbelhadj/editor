//! A text view: a buffer on screen with a cursor, for editing. (Emacs calls this a
//! window showing a buffer.) Zig files get syntax highlighting. Also holds incremental
//! search (C-s / C-r), which moves this view's cursor.

const std = @import("std");
const core = @import("core");
const minimap = @import("minimap.zig");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const pattern_module = @import("pattern.zig");
const LineSearch = @import("line_search.zig").LineSearch;
const SyntaxTree = @import("syntax_tree.zig").SyntaxTree;
const FileBuffer = @import("file_buffer.zig").FileBuffer;
const grammars = @import("grammars.zig");
const TreePanel = @import("tree_panel.zig").TreePanel;
const directory = @import("directory.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const buffer_module = @import("buffer.zig");
const Buffer = buffer_module.Buffer;
const variables_module = @import("variables.zig");
const Variable = variables_module.Variable;
const Variables = variables_module.Variables;
const Marker = buffer_module.Marker;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;
const CursorLook = @import("editor.zig").CursorLook;
const FoldList = @import("fold_list.zig").FoldList;
const session = @import("session.zig");
const structure = @import("structure.zig");
const definitions = @import("definitions.zig");

/// One view of a file on screen, for editing: where the cursor and mark are, how far it's
/// scrolled, and what's worked out to draw it. (Emacs calls this a window showing a
/// buffer.) The text itself is the `FileBuffer` it points at (`file`), shared with every
/// other view of that file; the cursor and mark are markers in that file's `Buffer`, so
/// they stay in place through edits made from any view.
///
/// There's one per pane showing a file (`Pane.text_view`), made when the pane shows the
/// file and freed when it shows something else; the minibuffer's input and each side of
/// a diff have one too. Besides the cursor, mark and scroll, it holds this view's own
/// state: an incremental search in progress, its folds, focus mode's fade, the flash
/// where M-. landed, the syntax tree panel (C-c t), and what the last draw worked out
/// (rows, sticky lines, where the fold markers are) for the mouse and the next frame.
pub const TextView = struct {
    allocator: std.mem.Allocator,
    /// The file this is a view of, shared with any other pane showing it.
    file: *FileBuffer,
    /// Where the cursor is (Emacs calls it point): it sits before the character at this
    /// position. A marker, so edits anywhere keep it in the right place. See `cursor()`.
    cursor_marker: Marker,
    /// The other end of the region, from C-SPC. Also a marker. Only meaningful once set.
    mark_marker: Marker,
    mark_is_set: bool = false,
    /// Whether the region (between the cursor and the mark) is highlighted and acted on.
    /// Editing turns it off, but the mark stays where it is (C-x C-x brings it back).
    mark_active: bool = false,
    /// The region was started by moving with Shift held; moving without Shift ends it.
    mark_is_temporary: bool = false,
    /// The font the text is drawn (and measured) with.
    font: *const core.Font,
    /// How far across C-n and C-p try to keep the cursor, so moving through a short line
    /// doesn't lose its place. A distance, not a column, so it works in any font.
    goal_x: f32 = 0,
    /// Room for laying out one row (see `layoutRow`).
    layout_text: std.ArrayList(u8) = .empty,
    layout_x_offsets: std.ArrayList(f32) = .empty,
    /// A mouse drag in progress (selecting text).
    drag: ?Drag = null,
    scroll: core.Scroll = .{},
    scrollbar: Scrollbar = .{},
    /// Sideways, when lines don't wrap: how far, and the bar along the bottom. How far it
    /// can go comes from the widest row on screen (last frame), so it's only as wide as
    /// what you can see needs.
    horizontal_scroll: core.Scroll = .{},
    horizontal_scrollbar: Scrollbar = .{ .axis = .horizontal },
    widest_row: f32 = 0,
    /// Set each draw: whether it scrolls sideways (lines don't wrap, and some are too wide).
    scrolls_sideways: bool = false,
    /// How wide an overlay over the right edge is (the minimap), which takes the
    /// scrollbar's place and its clicks. 0: none, so the scrollbar shows.
    overlay_width: f32 = 0,
    /// Where it was last drawn (zero until it has been): for working out where its text
    /// is on screen between draws (the lines from calls to a graph beside it).
    last_area: core.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// The variables it's drawn with (line numbers, wrapping, guides, ...). Set by the
    /// editor before each draw; the defaults until then.
    variables: *const Variables = &variables_module.defaults,
    focus: Focus = .{},
    /// The screen rows the lines are drawn as (see "Rows" below).
    rows: Rows = .{},
    /// From the last draw: how wide the line numbers' column is, and how wide a row of
    /// text can be before it wraps (0 before the first draw: nothing wraps).
    gutter_width: f32 = 0,
    wrap_width: f32 = 0,
    /// Set when the cursor moves, so the next draw scrolls it into view.
    cursor_moved: bool = false,
    /// From the last draw, for paging with C-v and M-v.
    visible_height_in_points: f32 = 0,
    /// The syntax tree, shown in a panel beside the file (C-c t), when it's open.
    tree_panel: ?TreePanel = null,
    /// Where C-l put the cursor's line last time: it cycles middle, top, bottom.
    recenter_position: enum { middle, top, bottom } = .middle,
    /// Incremental search, while it's going on.
    search: ?Search = null,
    /// While a line search (C-s) is open in the minibuffer: what it's looking for, so every
    /// match on screen is highlighted, and the selected match, highlighted more.
    search_preview: ?SearchPreview = null,
    /// The last thing searched for: C-s C-s searches for it again.
    last_query_buffer: [Search.max_query_length]u8 = undefined,
    last_query_length: usize = 0,
    /// A line lit up for a moment, fading: where M-. landed.
    flash: ?Flash = null,
    /// Folded parts of the file (C-c C-f): each hides the lines after its first, down to
    /// its last. Markers, so they move with edits. See "Rows" for how lines are hidden.
    folds: std.ArrayList(Fold) = .empty,
    /// Changed whenever a fold is added or removed, so the rows are worked out again.
    folds_version: u64 = 0,
    /// Set when a pane starts showing the file: on the first draw with a syntax tree, what
    /// `fold-on-open` names gets folded (see `foldOnOpen`).
    folds_on_open_pending: bool = false,
    /// What the minimap shows while lines are folded: the lines still showing, and a
    /// band on each folded one (see `minimapColumn`).
    minimap_lines: std.ArrayList(usize) = .empty,
    minimap_bands: std.ArrayList(minimap.Band) = .empty,
    /// From the last draw: where each folded line's pill is, so a click can unfold it.
    fold_markers: std.ArrayList(FoldMarker) = .empty,
    /// From the last draw: the chevron beside the line under the mouse, if it can fold
    /// (or is folded), for a click to fold or unfold it.
    fold_chevron: ?FoldMarker = null,
    /// C-='s steps: the selection before each, so C-- can go back down them. Only while
    /// the selection is still the one C= made (`last_expansion`).
    expansions: std.ArrayList(structure.Range) = .empty,
    last_expansion: ?structure.Range = null,
    /// The lines pinned along the top as you scroll (the first lines of what the top of
    /// the view is inside: its struct, function, loop), from the last draw.
    sticky_lines: [max_sticky_lines]usize = undefined,
    sticky_line_count: usize = 0,

    /// One folded part of this view (C-c C-f): the lines from `start`'s down to `end`'s,
    /// shown as just the first. Markers, so it moves with edits. Kept in `folds`.
    const Fold = struct { start: Marker, end: Marker };

    /// What focus mode keeps lit, and the fade from what it lit before (see `updateFocus`).
    const Focus = struct {
        /// Lit now, and before: null is the whole file (nothing to focus on, or focus
        /// mode just turned on, so everything fades down to the function).
        current: ?structure.Range = null,
        previous: ?structure.Range = null,
        /// Since `current` changed: the fade from `previous` takes `fade_seconds`.
        seconds: f32 = 0,
        was_on: bool = false,
        /// The file's functions, and what holds things (structs, classes), worked out
        /// again after an edit.
        edit_count: ?u64 = null,
        functions: std.ArrayList(structure.Range) = .empty,
        containers: std.ArrayList(structure.Range) = .empty,

        const fade_seconds = 0.25;

        fn deinit(self: *Focus, allocator: std.mem.Allocator) void {
            self.functions.deinit(allocator);
            self.containers.deinit(allocator);
        }

        /// How lit a position is, from 0 (muted) to 1 (full strength).
        fn brightness(self: *const Focus, position: usize) f32 {
            const t = std.math.clamp(self.seconds / fade_seconds, 0, 1);
            const eased = t * t * (3 - 2 * t);
            const was_lit: f32 = if (isIn(self.previous, position)) 1 else 0;
            const is_lit: f32 = if (isIn(self.current, position)) 1 else 0;
            return was_lit + (is_lit - was_lit) * eased;
        }

        fn isIn(range: ?structure.Range, position: usize) bool {
            const lit = range orelse return true;
            return position >= lit.start and position < lit.end;
        }

        fn isDimming(self: *const Focus) bool {
            return self.current != null or self.previous != null;
        }
    };
    /// Something drawn that a click folds or unfolds (a folded line's pill, or the chevron
    /// beside a line): where it is on screen, and which line it's for. Made each draw.
    const FoldMarker = struct { rect: core.Rect, line: usize };
    const max_sticky_lines = 4;

    /// A line lit up for a moment (`flashLine`, after M-.), and how long until it fades.
    const Flash = struct { line: usize, seconds_left: f32 };
    const flash_seconds = 0.7;

    /// A pane's view of `file`, starting where the last pane showing it left off.
    pub fn init(allocator: std.mem.Allocator, file: *FileBuffer, font: *const core.Font) !TextView {
        const start = @min(file.last_cursor, file.buffer.length());
        return .{
            .allocator = allocator,
            .file = file,
            .cursor_marker = try file.buffer.addMarker(start),
            .mark_marker = try file.buffer.addMarker(start),
            .font = font,
            .scroll = .{ .target_offset_in_points = file.last_scroll, .offset_in_points = file.last_scroll },
        };
    }

    /// M-g g: jumps to a line (counting from 1), leaving the mark where you were so
    /// C-x C-x jumps back, and puts the line in the middle of the view.
    pub fn goToLine(self: *TextView, line_number: usize) void {
        self.setMark(self.cursor());
        self.deactivateMark();
        const line = @min(line_number -| 1, self.file.buffer.lineCount() - 1);
        self.setCursor(self.file.buffer.lineStart(line));
        self.scrollLineTo(line, .middle);
    }

    // ---- Structure: selecting, moving and folding by the syntax tree (structure.zig) ----

    /// The syntax tree's top node, up to date with the text, or null without a grammar.
    pub fn syntaxRoot(self: *TextView) ?core.c.TSNode {
        const tree = if (self.file.syntax_tree) |*tree| tree else return null;
        tree.update(&self.file.buffer);
        return tree.root();
    }

    /// The selection, or just the cursor (an empty range there).
    fn selectionOrCursor(self: *const TextView) structure.Range {
        const region = self.activeRegion() orelse return .{ .start = self.cursor(), .end = self.cursor() };
        return .{ .start = region.start, .end = region.end };
    }

    /// Selects `range`, with the cursor at its start (so a big selection shows its top).
    fn selectRange(self: *TextView, range: structure.Range) void {
        if (range.start == range.end) {
            self.deactivateMark();
            self.setCursor(range.start);
            return;
        }
        self.setMark(range.end);
        self.setCursor(range.start);
        self.mark_active = true;
        self.mark_is_temporary = false;
    }

    /// C-=: selects the next bigger thing around the selection. False if there's nothing
    /// bigger (the whole file is selected).
    pub fn expandSelection(self: *TextView, root: core.c.TSNode) !bool {
        const current = self.selectionOrCursor();
        if (!std.meta.eql(self.last_expansion, current)) self.expansions.clearRetainingCapacity();
        const next = structure.expand(root, current) orelse return false;
        try self.expansions.append(self.allocator, current);
        self.selectRange(next);
        self.last_expansion = next;
        return true;
    }

    /// C--: back down one of C-='s steps. False if the selection isn't one C-= made.
    pub fn shrinkSelection(self: *TextView) bool {
        const current = self.selectionOrCursor();
        if (!std.meta.eql(self.last_expansion, current)) {
            self.expansions.clearRetainingCapacity();
            return false;
        }
        const previous = self.expansions.pop() orelse return false;
        self.selectRange(previous);
        self.last_expansion = if (previous.start == previous.end) null else previous;
        return true;
    }

    /// The file's functions, in order (allocated in `memory`).
    fn functionRanges(self: *TextView, memory: std.mem.Allocator, root: core.c.TSNode) ![]structure.Range {
        const tree = self.file.syntax_tree orelse return &.{};
        return structure.functions(memory, tree.grammar, self.file.buffer.contiguousText(), root);
    }

    /// The folded lines, sorted and merged (the caller frees them). Folds that no longer
    /// span lines (their text was deleted) are dropped on the way.
    fn hiddenLines(self: *TextView) ![]LineRange {
        var ranges: std.ArrayList(LineRange) = .empty;
        errdefer ranges.deinit(self.allocator);
        var index: usize = self.folds.items.len;
        while (index > 0) {
            index -= 1;
            const fold = self.folds.items[index];
            const first_line = self.file.buffer.lineOf(self.file.buffer.markerPosition(fold.start));
            const last_line = self.file.buffer.lineOf(self.file.buffer.markerPosition(fold.end));
            if (last_line <= first_line) {
                self.removeFold(index);
                continue;
            }
            try ranges.append(self.allocator, .{ .first = first_line + 1, .last = last_line });
        }
        std.mem.sort(LineRange, ranges.items, {}, struct {
            fn before(_: void, left: LineRange, right: LineRange) bool {
                return left.first < right.first;
            }
        }.before);
        // Merge overlapping ones (a fold inside a fold).
        var merged: usize = 0;
        for (ranges.items) |range| {
            if (merged > 0 and range.first <= ranges.items[merged - 1].last + 1) {
                ranges.items[merged - 1].last = @max(ranges.items[merged - 1].last, range.last);
            } else {
                ranges.items[merged] = range;
                merged += 1;
            }
        }
        ranges.shrinkRetainingCapacity(merged);
        return ranges.toOwnedSlice(self.allocator);
    }

    fn removeFold(self: *TextView, index: usize) void {
        const fold = self.folds.orderedRemove(index);
        self.file.buffer.removeMarker(fold.start);
        self.file.buffer.removeMarker(fold.end);
        self.folds_version += 1;
    }

    /// Folds `range`: the lines after its first, down to its last, are hidden.
    fn addFold(self: *TextView, range: structure.Range) !void {
        const start = try self.file.buffer.addMarker(range.start);
        const end = try self.file.buffer.addMarker(range.end);
        try self.folds.append(self.allocator, .{ .start = start, .end = end });
        self.folds_version += 1;
    }

    /// The fold whose first line is `line`, if there is one.
    fn foldStartingOn(self: *const TextView, line: usize) ?usize {
        for (self.folds.items, 0..) |fold, index| {
            if (self.file.buffer.lineOf(self.file.buffer.markerPosition(fold.start)) == line) return index;
        }
        return null;
    }

    /// C-c C-f: unfolds the fold on the cursor's line, or folds what starts on it (or the
    /// block the cursor's in). Returns what happened.
    pub fn toggleFold(self: *TextView, root: core.c.TSNode) !enum { folded, unfolded, nothing_to_fold } {
        const cursor_line = self.file.buffer.lineOf(self.cursor());
        if (self.foldStartingOn(cursor_line)) |index| {
            self.removeFold(index);
            return .unfolded;
        }
        const range = structure.foldAt(root, self.file.buffer.contiguousText(), self.cursor()) orelse return .nothing_to_fold;
        // Folding the block the cursor's in from inside it: unfold one that's already there.
        if (self.foldStartingOn(self.file.buffer.lineOf(range.start))) |index| {
            self.removeFold(index);
            return .unfolded;
        }
        try self.addFold(range);
        // The cursor moves up out of what's now hidden.
        if (cursor_line > self.file.buffer.lineOf(range.start)) self.setCursor(range.start);
        return .folded;
    }

    /// C-c C-h: folds everything of `kind` (each function, or comment, or block of
    /// imports...), adding to what's already folded: so "functions", then "comments",
    /// leaves both folded. What's already folded on a line stays as it is. Returns how
    /// many folds it added.
    pub fn foldAllOf(self: *TextView, root: core.c.TSNode, kind: structure.FoldKind) !usize {
        const tree = self.file.syntax_tree orelse return 0;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var count: usize = 0;
        for (try structure.foldsOfKind(arena.allocator(), tree.grammar, self.file.buffer.contiguousText(), root, kind)) |range| {
            if (self.foldStartingOn(self.file.buffer.lineOf(range.start)) != null) continue;
            try self.addFold(range);
            count += 1;
        }
        // The cursor moves out of what's now hidden.
        self.updateRows();
        const visible = self.rowRange(self.rowOfPosition(self.cursor()));
        if (self.cursor() > visible.end) self.setCursor(visible.start);
        return count;
    }

    /// A pane just started showing the file: folds every kind `fold-on-open` names (imports,
    /// comments, ...), as C-c C-h would. Waits for the syntax tree, since that's what finds
    /// them; a file without a grammar never has one, and is left as it is.
    fn foldOnOpen(self: *TextView) void {
        const root = self.syntaxRoot() orelse return;
        self.folds_on_open_pending = false;
        const kinds = self.variables.get(fold_on_open);
        for (std.enums.values(structure.FoldKind)) |kind| {
            if (kinds.contains(kind)) _ = self.foldAllOf(root, kind) catch 0;
        }
    }

    /// How many folds each kind would make in this file, for C-c C-h's list.
    pub fn foldCounts(self: *TextView, memory: std.mem.Allocator, root: core.c.TSNode) !std.EnumArray(structure.FoldKind, usize) {
        const tree = self.file.syntax_tree orelse return .initFill(0);
        return structure.foldCounts(memory, tree.grammar, self.file.buffer.contiguousText(), root);
    }

    /// C-c C-s: opens every fold.
    pub fn unfoldAll(self: *TextView) void {
        while (self.folds.items.len > 0) self.removeFold(self.folds.items.len - 1);
    }

    /// Opens any fold that hides the cursor's line.
    fn revealCursor(self: *TextView) void {
        if (self.folds.items.len == 0) return;
        const line = self.file.buffer.lineOf(self.cursor());
        var index: usize = self.folds.items.len;
        while (index > 0) {
            index -= 1;
            const fold = self.folds.items[index];
            const first_line = self.file.buffer.lineOf(self.file.buffer.markerPosition(fold.start));
            const last_line = self.file.buffer.lineOf(self.file.buffer.markerPosition(fold.end));
            if (line > first_line and line <= last_line) self.removeFold(index);
        }
    }

    /// After a folded line's text: how many lines are folded, in a pill a click opens,
    /// then how the fold ends (`}` or `};`). With highlight-folded-lines-mode, the row is tinted too (drawn
    /// before the text, by `drawFoldedLineTint`).
    fn drawFoldMarker(self: *TextView, renderer: *core.Renderer, row: ScreenRow) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        if (!self.isFoldedRow(row.index)) return;
        const layout = row.layout;
        const y = row.top;
        const line = self.file.buffer.lineOf(layout.start);
        // The last folded line, trimmed: how the fold ends.
        var last_line = line + 1;
        while (last_line + 2 < self.rows.line_first_rows.items.len and self.rows.line_first_rows.items[last_line + 1] == self.rows.line_first_rows.items[last_line + 2]) last_line += 1;
        // `{ 42 }`: the pill stands for the hidden lines, and says how many, between the
        // brackets either side of it, which are drawn as ordinary text.
        var count_buffer: [24]u8 = undefined;
        const label = std.fmt.bufPrint(&count_buffer, "{d}", .{last_line - line}) catch "...";
        const space = self.font.measureLineWidth(" ");
        const padding = space / 2;
        var x = row.text_left + layout.x_offsets[layout.text.len] + space;
        // A comment whose first line is just its opener (`/**`): its first line of text
        // after it, so the folded line says what the comment's about.
        if (self.commentSummary(line, last_line)) |summary| {
            renderer.drawText(self.font, summary, x, y, theme.syntax_comment);
            x += self.font.measureLineWidth(summary) + space;
        }
        const rect: core.Rect = .{ .x = x, .y = y + 1, .width = self.font.measureLineWidth(label) + 2 * padding, .height = self.lineHeight() - 2 };
        renderer.drawRect(rect, .{ .fill_color = theme.fold_marker_background, .corner_radii = core.draw.allCornerRadii(4) });
        renderer.drawText(self.font, label, x + padding, y, theme.title_text);
        // Read last: a buffer read is only good until the next one (`commentSummary` reads).
        const ending_text = std.mem.trim(u8, self.file.buffer.read(self.file.buffer.lineStart(last_line), self.file.buffer.lineEnd(last_line)) catch "", " \t\r");
        const ending = if (ending_text.len <= 12) ending_text else "";
        if (ending.len > 0) renderer.drawText(self.font, ending, rect.x + rect.width + space, y, theme.text);
        self.fold_markers.append(self.allocator, .{ .rect = rect, .line = line }) catch {};
    }

    /// For a folded comment whose first line is only its opener (`/**`, `/*`): its first
    /// line with text, without the ` * ` that starts each line inside it. Null for any
    /// other fold (its first line says what it is already). Good until the buffer's next read.
    ///
    ///   /**                              /** Returns the element's text. {3} */
    ///    * Returns the element's text.
    ///    * ...                   ->
    ///    */
    fn commentSummary(self: *TextView, first_line: usize, last_line: usize) ?[]const u8 {
        const buffer = &self.file.buffer;
        const opener = std.mem.trim(u8, buffer.read(buffer.lineStart(first_line), buffer.lineEnd(first_line)) catch return null, " \t\r");
        const openers = [_][]const u8{ "/**", "/*", "/*!" };
        for (openers) |candidate| {
            if (std.mem.eql(u8, opener, candidate)) break;
        } else return null;
        var line = first_line + 1;
        while (line < last_line) : (line += 1) {
            const text = buffer.read(buffer.lineStart(line), buffer.lineEnd(line)) catch return null;
            const content = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, text, " \t\r"), "*"), " \t");
            if (content.len > 0) return content;
        }
        return null;
    }

    /// The first lines of what the top of the view is inside (its struct, its function,
    /// its loop), outermost first, up to `max_sticky_lines`.
    fn findStickyLines(self: *TextView, lines: *[max_sticky_lines]usize) usize {
        const tree = if (self.file.syntax_tree) |*tree| tree else return 0;
        const root = tree.root() orelse return 0;
        const buffer = &self.file.buffer;
        var count: usize = 0;
        // Twice: the pinned lines cover rows, so what's under them is a little further down.
        for (0..2) |_| {
            const top_row = self.rowAt(self.scroll.offset_in_points + @as(f32, @floatFromInt(count)) * self.lineHeight());
            const top_line = buffer.lineOf(self.rowRange(top_row).start);
            if (top_line == 0 or self.scroll.offset_in_points <= 0) return 0;
            const position = buffer.lineStart(top_line);
            // Inner to outer, then reversed.
            var found: [16]usize = undefined;
            var found_count: usize = 0;
            var node = core.c.ts_node_named_descendant_for_byte_range(root, @intCast(position), @intCast(position));
            while (!core.c.ts_node_is_null(node) and !core.c.ts_node_is_null(core.c.ts_node_parent(node))) : (node = core.c.ts_node_parent(node)) {
                const start_line = buffer.lineOf(core.c.ts_node_start_byte(node));
                const end_line = buffer.lineOf(core.c.ts_node_end_byte(node));
                if (start_line >= top_line or end_line <= top_line) continue;
                if (found_count > 0 and found[found_count - 1] == start_line) continue;
                if (found_count == found.len) break;
                found[found_count] = start_line;
                found_count += 1;
            }
            count = @min(found_count, max_sticky_lines);
            for (0..count) |index| lines[index] = found[found_count - 1 - index];
        }
        return count;
    }

    /// The pinned lines along the top, over the text, each as it looks in the file.
    fn drawStickyLines(self: *TextView, renderer: *core.Renderer, area: core.Rect, cursor_line: usize) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        self.sticky_line_count = if (self.variables.get(sticky_lines)) self.findStickyLines(&self.sticky_lines) else 0;
        if (self.sticky_line_count == 0) return;
        const line_height = self.lineHeight();
        // Always a row per pinned line: the text scrolls under them, like off the top of
        // the view.
        const height = @as(f32, @floatFromInt(self.sticky_line_count)) * line_height;
        const width = area.width - self.overlay_width;
        renderer.setClip(area);
        renderer.drawRect(.{ .x = area.x, .y = area.y, .width = width, .height = height }, .{ .fill_color = theme.background });
        renderer.drawRect(.{ .x = area.x, .y = area.y + height, .width = width, .height = 1 }, .{ .fill_color = theme.sticky_divider });
        for (self.sticky_lines[0..self.sticky_line_count], 0..) |line, index| {
            const y = area.y + @as(f32, @floatFromInt(index)) * line_height;
            const line_start = self.file.buffer.lineStart(line);
            if (self.variables.get(line_numbers)) self.drawLineNumber(renderer, line_start, cursor_line, self.textLeft(area), y);
            renderer.setClip(self.textRegion(area));
            const layout = self.layoutRow(self.rowOfPosition(line_start)) catch continue;
            const kinds = if (self.file.syntax_tree) |*tree| tree.highlight(&self.file.buffer, layout.start, layout.start + layout.text.len) else &[_]syntax.TokenKind{};
            self.drawRow(renderer, layout, if (kinds.len == layout.text.len) kinds else null, self.contentLeft(area), y);
            renderer.setClip(area);
        }
    }

    /// A click on a pinned line goes to that line; on a fold's "...", opens the fold.
    /// Returns whether the click was one of those.
    fn clickOnStickyOrFold(self: *TextView, mouse: core.Mouse, area: core.Rect) bool {
        if (!mouse.left_button_was_pressed or !mouse.isOver(area)) return false;
        const sticky_bottom = area.y + @as(f32, @floatFromInt(self.sticky_line_count)) * self.lineHeight();
        if (self.sticky_line_count > 0 and mouse.y_in_points < sticky_bottom) {
            const index: usize = @intFromFloat((mouse.y_in_points - area.y) / self.lineHeight());
            const line = self.sticky_lines[@min(index, self.sticky_line_count - 1)];
            self.setMark(self.cursor());
            self.deactivateMark();
            self.setCursor(self.file.buffer.lineStart(line));
            return true;
        }
        for (self.fold_markers.items) |marker| {
            if (!mouse.isOver(marker.rect)) continue;
            if (self.foldStartingOn(marker.line)) |index| self.removeFold(index);
            return true;
        }
        if (self.fold_chevron) |chevron| if (mouse.isOver(chevron.rect)) {
            self.toggleFoldOnLine(chevron.line);
            return true;
        };
        return false;
    }

    /// Whether `row` is the last row of a line whose next lines are folded away.
    fn isFoldedRow(self: *TextView, row: usize) bool {
        const first_rows = self.rows.line_first_rows.items;
        const line = self.file.buffer.lineOf(self.rowRange(row).start);
        if (line + 2 >= first_rows.len or row + 1 != first_rows[line + 1]) return false;
        return first_rows[line + 1] == first_rows[line + 2];
    }

    /// A faint blue across a folded line's row, from the left edge to the right.
    fn drawFoldedLineTint(self: *TextView, renderer: *core.Renderer, row: ScreenRow) void {
        if (!self.isFoldedRow(row.index)) return;
        renderer.drawRect(.{ .x = row.pane.x, .y = row.top, .width = row.pane.width, .height = row.height }, .{ .fill_color = theme.folded_line });
    }

    /// A chevron's click: unfolds the line's fold, or folds what starts on it.
    fn toggleFoldOnLine(self: *TextView, line: usize) void {
        if (self.foldStartingOn(line)) |index| return self.removeFold(index);
        const root = self.syntaxRoot() orelse return;
        const range = structure.foldStartingOnLine(root, self.file.buffer.contiguousText(), self.file.buffer.lineStart(line)) orelse return;
        self.addFold(range) catch return;
        // The cursor moves up out of what's now hidden.
        const cursor_line = self.file.buffer.lineOf(self.cursor());
        if (cursor_line > line and self.cursor() <= range.end) self.setCursor(range.start);
    }

    /// Beside the line under the mouse, just before its first character: a chevron, if the
    /// line can fold (pointing down) or is folded (pointing right).
    fn drawFoldChevron(self: *TextView, renderer: *core.Renderer, area: core.Rect, mouse: core.Mouse) void {
        self.fold_chevron = null;
        if (!mouse.isOver(area) or self.drag != null) return;
        const sticky_bottom = area.y + @as(f32, @floatFromInt(self.sticky_line_count)) * self.lineHeight();
        if (mouse.y_in_points < sticky_bottom) return;
        const tree = if (self.file.syntax_tree) |*tree| tree else return;
        const row = self.rowAt(mouse.y_in_points - area.y + self.scroll.offset_in_points);
        if (!self.isFirstRowOfLine(row)) return;
        const line = self.file.buffer.lineOf(self.rowRange(row).start);
        const is_folded = self.foldStartingOn(line) != null;
        if (!is_folded) {
            const root = tree.root() orelse return;
            _ = structure.foldStartingOnLine(root, self.file.buffer.contiguousText(), self.file.buffer.lineStart(line)) orelse return;
        }
        // Just before the line's first character (in its indentation, or the gap after
        // the line number), where it's easy to reach from the text.
        const layout = self.layoutRow(row) catch return;
        var first: usize = 0;
        while (first < layout.text.len and (layout.text[first] == ' ' or layout.text[first] == '\t')) first += 1;
        const size = core.IconSize.small.points();
        const x = @round(@max(area.x, self.contentLeft(area) + layout.x_offsets[first] - size - 2));
        const row_y = area.y + self.rowTop(row) - self.scroll.offset_in_points;
        const y = @round(row_y + (self.rowHeight(row) - size) / 2);
        // A little more than the icon takes the click, so it's easy to hit.
        const target: core.Rect = .{ .x = x - 4, .y = row_y, .width = size + 6, .height = self.rowHeight(row) };
        const color = if (mouse.isOver(target)) theme.text else theme.line_number_current;
        core.drawIcon(renderer, if (is_folded) .chevron_right else .chevron_down, x, y, .small, color);
        self.fold_chevron = .{ .rect = target, .line = line };
    }

    // ---- Focus mode ----

    /// Works out what focus mode lights: the innermost function around the cursor (with
    /// the comment lines just above it), or else the innermost struct or class; nothing
    /// around it lights the whole file. A change fades over `Focus.fade_seconds`.
    fn updateFocus(self: *TextView, seconds: f32) void {
        const focus = &self.focus;
        if (!self.variables.get(focus_mode) or self.file.syntax_tree == null) {
            focus.* = .{ .functions = focus.functions, .containers = focus.containers, .edit_count = focus.edit_count };
            return;
        }
        focus.seconds += seconds;
        self.updateFocusScopes() catch return;
        const lit = self.focusedRange();
        // Turning on: from the whole file lit, down to the function.
        if (!focus.was_on) {
            focus.was_on = true;
            focus.previous = null;
            focus.current = lit;
            focus.seconds = 0;
            return;
        }
        if (std.meta.eql(lit, focus.current)) return;
        focus.previous = focus.current;
        focus.current = lit;
        focus.seconds = 0;
    }

    /// The file's functions and containers, worked out again after an edit.
    fn updateFocusScopes(self: *TextView) !void {
        const focus = &self.focus;
        if (focus.edit_count == self.file.buffer.edit_count) return;
        const tree = &self.file.syntax_tree.?;
        const root = tree.root() orelse return error.NoTree;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const text = self.file.buffer.contiguousText();
        focus.functions.clearRetainingCapacity();
        focus.containers.clearRetainingCapacity();
        for (try definitions.collect(arena.allocator(), tree.grammar, text, root)) |definition| {
            const range: structure.Range = .{ .start = self.withCommentsAbove(definition.start), .end = definition.end };
            if (definition.kind == .function) {
                try focus.functions.append(self.allocator, range);
            } else if (!definition.is_local and (definition.kind == .type or definition.kind == .variable or definition.kind == .namespace) and
                std.mem.indexOfScalar(u8, text[definition.start..definition.end], '\n') != null)
            {
                try focus.containers.append(self.allocator, range);
            }
        }
        focus.edit_count = self.file.buffer.edit_count;
    }

    /// `position` moved back over the comment lines right above its line (a function's
    /// doc comment belongs with it).
    fn withCommentsAbove(self: *TextView, position: usize) usize {
        const buffer = &self.file.buffer;
        var line = buffer.lineOf(position);
        var start = buffer.lineStart(line);
        var scratch: [256]u8 = undefined;
        while (line > 0) {
            const above = line - 1;
            const above_start = buffer.lineStart(above);
            const text = std.mem.trimStart(u8, buffer.text.readRange(above_start, @min(buffer.lineEnd(above), above_start + scratch.len), &scratch), " \t");
            if (!std.mem.startsWith(u8, text, self.file.comment_prefix)) break;
            line = above;
            start = above_start;
        }
        return @min(start, position);
    }

    /// The innermost function around the cursor, else the innermost container, else null.
    fn focusedRange(self: *const TextView) ?structure.Range {
        const position = self.cursor();
        for ([_][]const structure.Range{ self.focus.functions.items, self.focus.containers.items }) |ranges| {
            var best: ?structure.Range = null;
            for (ranges) |range| {
                if (position < range.start or position > range.end) continue;
                if (best == null or range.end - range.start < best.?.end - best.?.start) best = range;
            }
            if (best) |range| return range;
        }
        return null;
    }

    /// A row of text in its syntax colours (plain without `kinds`), muted where focus mode
    /// says.
    fn drawRow(self: *const TextView, renderer: *core.Renderer, layout: RowLayout, kinds: ?[]const syntax.TokenKind, x: f32, y: f32) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        if (!self.focus.isDimming()) {
            if (kinds) |colours| return drawRowWithKinds(renderer, self.font, layout, colours, x, y);
            return renderer.drawText(self.font, layout.text, x, y, theme.text);
        }
        // Runs of the same colour and the same brightness.
        var run_start: usize = 0;
        while (run_start < layout.text.len) {
            const kind: syntax.TokenKind = if (kinds) |colours| colours[run_start] else .plain;
            const brightness = self.focus.brightness(layout.start + run_start);
            var run_end = run_start + 1;
            while (run_end < layout.text.len) : (run_end += 1) {
                const next_kind: syntax.TokenKind = if (kinds) |colours| colours[run_end] else .plain;
                if (next_kind != kind or self.focus.brightness(layout.start + run_end) != brightness) break;
            }
            // Its own colour, faded towards the background: muted, but still itself.
            var color = colorFor(kind);
            color[3] *= theme.focus_dimmed_opacity + (1 - theme.focus_dimmed_opacity) * brightness;
            renderer.drawText(self.font, layout.text[run_start..run_end], x + layout.x_offsets[run_start], y, color);
            run_start = run_end;
        }
    }

    /// Lights `line` up for a moment, so the eye finds it.
    pub fn flashLine(self: *TextView, line: usize) void {
        self.flash = .{ .line = line, .seconds_left = flash_seconds };
    }

    /// Scrolls so `line` is in the middle, at the top or at the bottom of the view.
    fn scrollLineTo(self: *TextView, line: usize, position: @TypeOf(self.recenter_position)) void {
        const row = self.rowOfPosition(self.file.buffer.lineStart(line));
        const row_top = self.rowTop(row);
        const row_height = self.rowHeight(row);
        const target = switch (position) {
            .middle => row_top - (self.visible_height_in_points - row_height) / 2,
            .top => row_top - theme.top_padding,
            .bottom => row_top + row_height + theme.top_padding - self.visible_height_in_points,
        };
        self.scroll.target_offset_in_points = @max(0, target);
        self.cursor_moved = false; // this scroll is deliberate; don't override it
    }

    /// Closes this view (the file stays open), remembering where it was for next time.
    pub fn deinit(self: *TextView) void {
        self.file.last_cursor = self.cursor();
        self.file.last_scroll = self.scroll.target_offset_in_points;
        self.file.buffer.removeMarker(self.cursor_marker);
        self.file.buffer.removeMarker(self.mark_marker);
        for (self.folds.items) |fold| {
            self.file.buffer.removeMarker(fold.start);
            self.file.buffer.removeMarker(fold.end);
        }
        self.folds.deinit(self.allocator);
        self.fold_markers.deinit(self.allocator);
        self.minimap_lines.deinit(self.allocator);
        self.minimap_bands.deinit(self.allocator);
        self.expansions.deinit(self.allocator);
        self.focus.deinit(self.allocator);
        if (self.tree_panel) |*panel| panel.deinit();
        self.rows.deinit(self.allocator);
        self.layout_text.deinit(self.allocator);
        self.layout_x_offsets.deinit(self.allocator);
    }

    pub fn path(self: *const TextView) []const u8 {
        return self.file.path();
    }

    // ---- Sessions (see session.zig) ----

    /// Where this view is in its file, to save in a session.
    pub fn snapshot(self: *const TextView) session.TextViewSession {
        return .{
            .cursor = self.cursor(),
            .mark = if (self.mark_is_set) self.file.buffer.markerPosition(self.mark_marker) else null,
            .scroll = self.scroll.target_offset_in_points,
            .scroll_x = self.horizontal_scroll.target_offset_in_points,
        };
    }

    /// Puts the view back where a session left it (positions past the end of the file,
    /// if it got shorter, go to the end).
    pub fn restore(self: *TextView, saved: session.TextViewSession) void {
        const length = self.file.buffer.length();
        self.setCursor(@min(saved.cursor, length));
        if (saved.mark) |mark| self.setMark(@min(mark, length));
        self.scroll = .{ .offset_in_points = saved.scroll, .target_offset_in_points = saved.scroll };
        self.horizontal_scroll = .{ .offset_in_points = saved.scroll_x, .target_offset_in_points = saved.scroll_x };
        self.cursor_moved = false; // keep the saved scroll, rather than scrolling to the cursor
    }

    // ---- Cursor positions ----

    pub fn cursor(self: *const TextView) usize {
        return self.file.buffer.markerPosition(self.cursor_marker);
    }

    pub fn setCursor(self: *TextView, position: usize) void {
        self.file.buffer.setMarker(self.cursor_marker, position);
        self.cursor_moved = true;
    }

    /// Types `text` at the cursor, leaving the cursor after it.
    pub fn insertAtCursor(self: *TextView, text: []const u8) !void {
        try self.file.buffer.replace(self.cursor(), self.cursor(), text);
        self.setCursor(self.cursor() + text.len);
    }

    /// Replaces all the text, leaving the cursor at the end and no region.
    pub fn replaceAllText(self: *TextView, text: []const u8) !void {
        try self.file.buffer.replace(0, self.file.buffer.length(), text);
        self.setCursor(self.file.buffer.length());
        self.deactivateMark();
    }

    /// The position after the character at `position`, stepping over a whole UTF-8 character.
    fn nextCharacter(self: *const TextView, position: usize) usize {
        var next = @min(position + 1, self.file.buffer.length());
        while (next < self.file.buffer.length() and isContinuationByte(self.file.buffer.byteAt(next))) next += 1;
        return next;
    }

    fn previousCharacter(self: *const TextView, position: usize) usize {
        var previous = position -| 1;
        while (previous > 0 and isContinuationByte(self.file.buffer.byteAt(previous))) previous -= 1;
        return previous;
    }

    // ---- Rows ----
    // The text is drawn as screen rows, all the font's line height. Without wrapping, each
    // line is one row. With it, a line too wide for the view carries on onto more rows,
    // broken after a space where it can be. Everything that turns rows into heights or
    // heights into rows goes through these few functions. Heights are in content
    // coordinates: 0 is the top of the content, before scrolling.
    //
    //   line 12: "pub fn draw(self: *TextView, renderer: *core.Renderer, area: core.Rect) bool {"
    //   row 14:  "pub fn draw(self: *TextView, renderer: *core.Renderer, "
    //   row 15:  "area: core.Rect) bool {"
    //
    // A folded line has no rows at all: a position on it is drawn on the last row of the
    // line before (the fold's first line, which shows "..." where the rest would be).

    fn lineHeight(self: *const TextView) f32 {
        return self.font.line_height_in_points;
    }

    fn rowCount(self: *TextView) usize {
        self.updateRows();
        return if (self.rows.wraps) self.rows.starts.items.len else self.file.buffer.lineCount();
    }

    fn rowTop(self: *const TextView, row: usize) f32 {
        return theme.top_padding + @as(f32, @floatFromInt(row)) * self.lineHeight();
    }

    fn rowHeight(self: *const TextView, row: usize) f32 {
        _ = row;
        return self.lineHeight();
    }

    /// The row at a height (rows above or below the text clamp to the first or last).
    fn rowAt(self: *TextView, content_y: f32) usize {
        const row_float = (content_y - theme.top_padding) / self.lineHeight();
        if (row_float <= 0) return 0;
        return @min(@as(usize, @intFromFloat(row_float)), self.rowCount() - 1);
    }

    /// The row a text position is drawn in: the last of its line's rows that starts at
    /// or before it.
    fn rowOfPosition(self: *TextView, position: usize) usize {
        self.updateRows();
        const line = self.file.buffer.lineOf(position);
        if (!self.rows.wraps) return line;
        const first_row = self.rows.line_first_rows.items[line];
        if (first_row == self.rows.line_first_rows.items[line + 1]) return first_row -| 1; // folded away
        const line_rows = self.rows.starts.items[self.rows.line_first_rows.items[line]..self.rows.line_first_rows.items[line + 1]];
        // Binary search: the first of the line's rows starting after `position`, minus one.
        var low: usize = 1;
        var high: usize = line_rows.len;
        while (low < high) {
            const middle = (low + high) / 2;
            if (line_rows[middle] <= position) low = middle + 1 else high = middle;
        }
        return self.rows.line_first_rows.items[line] + low - 1;
    }

    /// The text a row shows, as buffer positions [start, end), not including a line break.
    /// A row that wraps onto the next ends where the next starts.
    fn rowRange(self: *TextView, row: usize) Range {
        self.updateRows();
        const buffer = &self.file.buffer;
        if (!self.rows.wraps) return .{ .start = buffer.lineStart(row), .end = buffer.lineEnd(row) };
        const start = self.rows.starts.items[row];
        const line = buffer.lineOf(start);
        const is_last_of_line = row + 1 == self.rows.line_first_rows.items[line + 1];
        return .{ .start = start, .end = if (is_last_of_line) buffer.lineEnd(line) else self.rows.starts.items[row + 1] };
    }

    /// Whether a row is the first of its line (where its line number goes).
    fn isFirstRowOfLine(self: *TextView, row: usize) bool {
        const start = self.rowRange(row).start;
        return start == self.file.buffer.lineStart(self.file.buffer.lineOf(start));
    }

    /// Works the rows out again if the text, the width or the folds have changed since
    /// last time. While wrapping is off with nothing folded (or before the first draw),
    /// rows are just lines.
    fn updateRows(self: *TextView) void {
        const width: f32 = if (self.variables.get(wrap_lines) and self.wrap_width > 0) self.wrap_width else 0;
        if (width == 0 and self.folds.items.len == 0) {
            self.rows.wraps = false;
            return;
        }
        const edit_count = self.file.buffer.edit_count;
        if (self.rows.wraps and self.rows.edit_count == edit_count and self.rows.width == width and self.rows.folds_version == self.folds_version) return;
        // When only the width changes (a resize), keep the text at the top of the view in
        // place, rather than the scroll distance.
        const keeps_top = self.rows.wraps and self.rows.edit_count == edit_count;
        const top_row = if (keeps_top) self.rowAtUnchecked(self.scroll.offset_in_points) else 0;
        const top_position = if (keeps_top) self.rows.starts.items[top_row] else 0;

        const hidden = self.hiddenLines() catch &.{};
        defer self.allocator.free(hidden);
        self.rows.rebuild(self.allocator, &self.file.buffer, self.font, width, hidden) catch {
            self.rows.wraps = false; // out of memory: show unwrapped lines instead
            return;
        };
        self.rows.edit_count = edit_count;
        self.rows.folds_version = self.folds_version;
        self.rows.width = width;
        self.rows.wraps = true;
        if (keeps_top) {
            const moved_by = self.rowTop(self.rowOfPosition(top_position)) - self.rowTop(top_row);
            self.scroll.offset_in_points += moved_by;
            self.scroll.target_offset_in_points += moved_by;
        }
    }

    /// `rowAt`, using the rows as they are (for `updateRows`, before it changes them).
    fn rowAtUnchecked(self: *const TextView, content_y: f32) usize {
        const row_float = (content_y - theme.top_padding) / self.lineHeight();
        if (row_float <= 0) return 0;
        return @min(@as(usize, @intFromFloat(row_float)), self.rows.starts.items.len - 1);
    }

    fn contentHeight(self: *TextView) f32 {
        return self.rowTop(self.rowCount()) + theme.top_padding;
    }

    /// What the minimap shows for this file, and which part of it is on screen.
    pub fn minimapColumn(self: *TextView, minimap_font: *const core.Font) minimap.Column {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        // The minimap shows lines, not rows: which lines are on screen.
        const offset = self.scroll.offset_in_points;
        const first_line = self.lineAtHeight(offset);
        const last_line = self.lineAtHeight(offset + self.visible_height_in_points);
        if (self.folds.items.len > 0) folded: {
            return self.foldedMinimapColumn(minimap_font, first_line, last_line) catch break :folded;
        }
        return .{
            .lines = .{ .text_and_line_starts = .{ .text = self.file.buffer.contiguousText(), .line_starts = self.file.buffer.line_starts.items } },
            .syntax = if (self.file.syntax_tree) |*tree| .{ .tree = tree, .buffer = &self.file.buffer } else null,
            .font = minimap_font,
            .view_first_line = first_line,
            .view_line_count = last_line - first_line,
        };
    }

    /// The minimap with lines folded: only the lines still showing, a blue band on each
    /// folded one, and the box over the view counted in those lines.
    fn foldedMinimapColumn(self: *TextView, minimap_font: *const core.Font, first_line: f32, last_line: f32) !minimap.Column {
        self.updateRows();
        if (!self.rows.wraps) return error.NotFolded;
        self.minimap_lines.clearRetainingCapacity();
        self.minimap_bands.clearRetainingCapacity();
        const first_rows = self.rows.line_first_rows.items;
        for (0..first_rows.len - 1) |line| {
            if (first_rows[line] == first_rows[line + 1]) continue; // folded away
            const map_row = self.minimap_lines.items.len;
            try self.minimap_lines.append(self.allocator, line);
            const next_is_folded = line + 2 < first_rows.len and first_rows[line + 1] == first_rows[line + 2];
            if (next_is_folded) try self.minimap_bands.append(self.allocator, .{ .start_line = map_row, .end_line = map_row + 1, .color = theme.minimap_folded_line });
        }
        return .{
            .lines = .{ .text_and_line_starts = .{ .text = self.file.buffer.contiguousText(), .line_starts = self.file.buffer.line_starts.items } },
            .syntax = if (self.file.syntax_tree) |*tree| .{ .tree = tree, .buffer = &self.file.buffer } else null,
            .font = minimap_font,
            .bands = self.minimap_bands.items,
            .shown_lines = self.minimap_lines.items,
            .view_first_line = mapRowOfLine(self.minimap_lines.items, first_line),
            .view_line_count = mapRowOfLine(self.minimap_lines.items, last_line) - mapRowOfLine(self.minimap_lines.items, first_line),
        };
    }

    /// Where a line of the file (fractional) is among the minimap's shown lines.
    fn mapRowOfLine(shown: []const usize, line: f32) f32 {
        const whole: usize = @intFromFloat(@max(0, line));
        const row = std.sort.lowerBound(usize, shown, whole, struct {
            fn order(wanted: usize, item: usize) std.math.Order {
                return std.math.order(wanted, item);
            }
        }.order);
        const is_shown = row < shown.len and shown[row] == whole;
        return @as(f32, @floatFromInt(row)) + if (is_shown) line - @as(f32, @floatFromInt(whole)) else 0;
    }

    /// Which line is at a height, as a fraction (2.5: halfway down line 2's rows).
    fn lineAtHeight(self: *TextView, content_y: f32) f32 {
        const row_float = @max(0, (content_y - theme.top_padding) / self.lineHeight());
        const row_count = self.rowCount();
        if (row_float >= @as(f32, @floatFromInt(row_count))) return @floatFromInt(self.file.buffer.lineCount());
        const row: usize = @intFromFloat(row_float);
        const line = self.file.buffer.lineOf(self.rowRange(row).start);
        const first_row = self.rowOfPosition(self.file.buffer.lineStart(line));
        const next_line_first_row = if (line + 1 < self.file.buffer.lineCount()) self.rowOfPosition(self.file.buffer.lineStart(line + 1)) else row_count;
        const line_rows: f32 = @floatFromInt(@max(1, next_line_first_row -| first_row));
        return @as(f32, @floatFromInt(line)) + (row_float - @as(f32, @floatFromInt(first_row))) / line_rows;
    }

    /// Scrolls (gliding) so `line` (a fraction, as from the minimap) is in the middle of
    /// the view.
    pub fn centerOnLine(self: *TextView, line: f32) void {
        const line_count = self.file.buffer.lineCount();
        const whole_line: usize = @min(@as(usize, @intFromFloat(@max(0, line))), line_count - 1);
        const first_row = self.rowOfPosition(self.file.buffer.lineStart(whole_line));
        const next_line_first_row = if (whole_line + 1 < line_count) self.rowOfPosition(self.file.buffer.lineStart(whole_line + 1)) else self.rowCount();
        const row = @as(f32, @floatFromInt(first_row)) + (line - @as(f32, @floatFromInt(whole_line))) * @as(f32, @floatFromInt(next_line_first_row -| first_row));
        self.scroll.target_offset_in_points = theme.top_padding + row * self.lineHeight() - self.visible_height_in_points / 2;
    }

    /// Where a row's text starts across the view: past the padding and line numbers.
    fn textLeft(self: *const TextView, area: core.Rect) f32 {
        return area.x + theme.side_padding + self.gutter_width;
    }

    /// Where a row's text starts, scrolled sideways (off to the left when scrolled).
    fn contentLeft(self: *const TextView, area: core.Rect) f32 {
        return self.textLeft(area) - self.horizontal_scroll.offset_in_points;
    }

    /// The part of the view the text is drawn in: right of the line numbers. Text
    /// scrolled sideways is cut off at its left edge.
    fn textRegion(self: *const TextView, area: core.Rect) core.Rect {
        const left = self.textLeft(area) - theme.cursor_outline_width;
        return .{ .x = left, .y = area.y, .width = area.x + area.width - left, .height = area.height };
    }

    /// Lays out one row with the font: its text, and where each byte of it is drawn. Valid
    /// until the next call. Drawing, the cursor, highlights and mouse clicks all use this,
    /// so they always agree with each other, whatever the font.
    fn layoutRow(self: *TextView, row: usize) !RowLayout {
        const range = self.rowRange(row);
        const text = std.mem.trimEnd(u8, try self.file.buffer.read(range.start, range.end), "\r");
        try self.layout_text.resize(self.allocator, text.len);
        @memcpy(self.layout_text.items, text);
        try self.layout_x_offsets.resize(self.allocator, text.len + 1);
        self.font.layoutLine(self.layout_text.items, self.layout_x_offsets.items);
        return .{ .start = range.start, .text = self.layout_text.items, .x_offsets = self.layout_x_offsets.items };
    }

    /// How far across its row a position is drawn.
    fn xOfPosition(self: *TextView, position: usize) f32 {
        const layout = self.layoutRow(self.rowOfPosition(position)) catch return 0;
        return layout.xOf(position);
    }

    /// The position nearest to `x` across `row` (never inside a UTF-8 character).
    fn positionAtX(self: *TextView, row: usize, x: f32) usize {
        const layout = self.layoutRow(row) catch return self.rowRange(row).start;
        var position = layout.positionAt(x);
        while (position > layout.start and position < self.file.buffer.length() and isContinuationByte(self.file.buffer.byteAt(position))) position -= 1;
        return position;
    }

    // ---- Where text is on screen, as last drawn (for things drawn over it) ----

    /// Whether it's been drawn yet (so the functions below mean something).
    pub fn hasBeenDrawn(self: *const TextView) bool {
        return self.last_area.width > 0;
    }

    /// The first and last lines with a row on screen.
    pub fn visibleLines(self: *TextView) struct { first: usize, last: usize } {
        const offset = self.scroll.offset_in_points;
        const first_row = self.rowAt(offset);
        const last_row = self.rowAt(offset + self.last_area.height);
        const buffer = &self.file.buffer;
        return .{ .first = buffer.lineOf(self.rowRange(first_row).start), .last = buffer.lineOf(self.rowRange(last_row).start) };
    }

    /// The middle of the row `position` is drawn on, top to bottom, kept between the
    /// lines pinned along the top and the bottom edge (with whether it had to be: it's
    /// scrolled away, or folded out of sight).
    pub fn rowMiddleY(self: *TextView, position: usize) struct { y: f32, is_visible: bool } {
        const area = self.last_area;
        const line_height = self.lineHeight();
        const row = self.rowOfPosition(position);
        const buffer = &self.file.buffer;
        const is_folded_away = buffer.lineOf(self.rowRange(row).start) != buffer.lineOf(position);
        const y = area.y + self.rowTop(row) - self.scroll.offset_in_points + line_height / 2;
        const top = area.y + @as(f32, @floatFromInt(self.sticky_line_count)) * line_height + line_height / 2;
        const bottom = area.y + area.height - line_height / 2;
        const clamped = std.math.clamp(y, top, @max(top, bottom));
        return .{ .y = clamped, .is_visible = clamped == y and !is_folded_away };
    }

    /// How far across the screen `position` is drawn (scrolled sideways, it can be off
    /// the left edge).
    pub fn screenXOf(self: *TextView, position: usize) f32 {
        return self.contentLeft(self.last_area) + self.xOfPosition(position);
    }

    /// The left edge of the text (right of the line numbers): text scrolled sideways
    /// past it isn't seen.
    pub fn textVisibleLeft(self: *const TextView) f32 {
        return self.textLeft(self.last_area);
    }

    /// The right edge of the text, left of the scrollbar or minimap.
    pub fn textRightEdge(self: *const TextView) f32 {
        const right_edge_width = if (self.overlay_width > 0) self.overlay_width else theme.scrollbar_width;
        return self.last_area.x + self.last_area.width - right_edge_width;
    }

    /// Jumps the view straight to where it's gliding (so what's drawn next is where
    /// things will stay).
    pub fn finishScrolling(self: *TextView) void {
        self.scroll.offset_in_points = self.scroll.target_offset_in_points;
    }

    /// Scrolls straight (no glide) to show `line` near the top, with a couple of lines
    /// above it, so what follows it is in view.
    pub fn showLineNearTop(self: *TextView, line: usize) void {
        const row = self.rowOfPosition(self.file.buffer.lineStart(line));
        const top = @max(0, self.rowTop(row) - 3 * self.lineHeight() - theme.top_padding);
        const bottom_most = @max(0, self.contentHeight() - self.visible_height_in_points);
        self.scroll.target_offset_in_points = @min(top, bottom_most);
        self.finishScrolling();
    }

    fn moveRows(self: *TextView, row_delta: isize) void {
        const row: isize = @intCast(self.rowOfPosition(self.cursor()));
        const last_row: isize = @intCast(self.rowCount() - 1);
        const target_row: usize = @intCast(std.math.clamp(row + row_delta, 0, last_row));
        self.setCursor(self.positionAtX(target_row, self.goal_x));
    }

    /// The text between the cursor and the mark, while it's active (highlighted).
    pub fn activeRegion(self: *const TextView) ?Range {
        if (!self.mark_active) return null;
        return self.regionBetweenCursorAndMark();
    }

    /// The text between the cursor and the mark, whether or not it's highlighted (Emacs's
    /// C-w and M-w work on it either way, as long as the mark has been set).
    pub fn regionBetweenCursorAndMark(self: *const TextView) ?Range {
        if (!self.mark_is_set) return null;
        const mark = self.file.buffer.markerPosition(self.mark_marker);
        return .{ .start = @min(mark, self.cursor()), .end = @max(mark, self.cursor()) };
    }

    pub fn setMark(self: *TextView, position: usize) void {
        self.file.buffer.setMarker(self.mark_marker, position);
        self.mark_is_set = true;
    }

    pub fn deactivateMark(self: *TextView) void {
        self.mark_active = false;
        self.mark_is_temporary = false;
    }

    /// Rows in a screenful, minus two so you keep some context when paging.
    fn pageRowCount(self: *const TextView) isize {
        const visible_rows: isize = @intFromFloat(self.visible_height_in_points / self.lineHeight());
        return @max(1, visible_rows - 2);
    }

    // ---- Search ----

    fn searchQuery(self: *const TextView) []const u8 {
        const search = if (self.search) |*search| search else return "";
        return search.query_buffer[0..search.query_length];
    }

    /// Finds the query and moves the cursor there: forward from `from` (or backward from
    /// it). Forward puts the cursor after the match, backward before it, like Emacs.
    fn runSearch(self: *TextView, from: usize, direction: Search.Direction) void {
        const search = if (self.search) |*search| search else return;
        const query = search.query_buffer[0..search.query_length];
        if (query.len == 0) {
            search.match_start = null;
            search.failing = false;
            return;
        }
        const text = self.file.buffer.contiguousText();
        const found = switch (direction) {
            .forward => findForward(text, query, from),
            .backward => findBackward(text, query, from),
        };
        if (found) |match_start| {
            search.match_start = match_start;
            search.failing = false;
            self.setCursor(if (direction == .forward) match_start + query.len else match_start);
        } else {
            search.failing = true;
        }
    }

    /// For the echo area: "Search: foo", "No match backward: foo".
    pub fn searchPromptLabel(self: *const TextView) ?[]const u8 {
        const search = self.search orelse return null;
        return switch (search.direction) {
            .forward => if (search.failing) "No match: " else "Search: ",
            .backward => if (search.failing) "No match backward: " else "Search backward: ",
        };
    }

    pub fn searchPromptQuery(self: *const TextView) []const u8 {
        return self.searchQuery();
    }

    // ---- Drawing ----

    /// Draws the view in `area`, once a frame. First it gets the frame ready
    /// (`updateForFrame`: the mouse, keeping the cursor in view, scrolling); then it
    /// paints, back to front:
    ///
    ///   1. the gutter: git's marks and the line numbers, which don't scroll sideways;
    ///   2. each row on screen: what's behind its text (highlights, the selection, search
    ///      matches, indent guides), its text, then what's in front (whitespace marks,
    ///      a fold's marker);
    ///   3. what goes over all the rows: the fold chevron, the cursor, the pinned lines
    ///      along the top, the scrollbars.
    ///
    /// Returns whether the text was clicked (the editor then closes the minibuffer).
    pub fn draw(
        self: *TextView,
        renderer: *core.Renderer,
        area: core.Rect,
        scroll_delta_in_points: f32,
        scroll_delta_x_in_points: f32,
        seconds_since_last_frame: f32,
        mouse: core.Mouse,
        cursor_look: CursorLook,
        /// The text selected in the selected pane (this one's or another's): its copies on
        /// screen get a faint background.
        selected_text: ?*const SelectedText,
    ) bool {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        const section = core.profiler.section("text");
        defer section.end();
        if (self.folds_on_open_pending) self.foldOnOpen();
        const frame = self.updateForFrame(area, scroll_delta_in_points, scroll_delta_x_in_points, seconds_since_last_frame, mouse);
        const offset = self.scroll.offset_in_points;
        // Only the rows that can be on screen.
        const first_row = self.rowAt(offset);
        const last_row = self.rowAt(offset + area.height);
        const region = self.activeRegion();
        // Where the text starts: the pane's left edge, plus padding and line numbers, less
        // how far it's scrolled sideways.
        const text_left = self.contentLeft(area);
        const cursor_line = self.file.buffer.lineOf(self.cursor());

        // ---- 1. The gutter: git's marks, then the line numbers ----

        // Git's marks beside changed lines, at the left edge, before the line numbers.
        if (self.variables.get(git_gutter) and self.file.git_gutter.state != .none) {
            self.file.git_gutter.update(self.file.allocator, &self.file.buffer);
            for (first_row..last_row + 1) |row| self.drawGitMark(renderer, row, area.x, area.y + self.rowTop(row) - offset);
        }
        // The line numbers stay put; the text scrolls sideways under its own clip.
        if (self.variables.get(line_numbers)) for (first_row..last_row + 1) |row| {
            if (!self.isFirstRowOfLine(row)) continue;
            self.drawLineNumber(renderer, self.rowRange(row).start, cursor_line, self.textLeft(area), area.y + self.rowTop(row) - offset);
        };

        // ---- 2. The rows ----

        renderer.setClip(frame.text_region);
        // Worked out once for all the rows on screen, before any is drawn: each byte's
        // colour, focus mode's dimming, the selected text's other copies, the indent guides.
        var visible_kinds: []const syntax.TokenKind = &.{};
        var kinds_start: usize = 0;
        if (self.file.syntax_tree) |*tree| {
            tree.update(&self.file.buffer);
            kinds_start = self.rowRange(first_row).start;
            visible_kinds = tree.highlight(&self.file.buffer, kinds_start, self.rowRange(last_row).end);
        }
        self.updateFocus(seconds_since_last_frame);
        self.fold_markers.clearRetainingCapacity();
        // The selected text's copies on screen (not while searching: its matches are shown).
        var occurrence_buffer: [max_occurrences]Range = undefined;
        const occurrences: []const Range = if (self.search == null and self.search_preview == null) if (selected_text) |selected|
            self.findCopies(selected, .{ .start = self.rowRange(first_row).start, .end = self.rowRange(last_row).end }, &occurrence_buffer)
        else &.{} else &.{};
        var guide_rows_buffer: [max_guide_rows]IndentGuides.RowGuides = undefined;
        const guides: IndentGuides = if (self.variables.get(indent_guides)) self.indentGuides(first_row, last_row, &guide_rows_buffer) else .{ .first_row = first_row, .rows = &.{} };
        const space_width = self.font.measureLineWidth(" ");

        var widest_row: f32 = 0;
        for (first_row..last_row + 1) |row_index| {
            const layout = self.layoutRow(row_index) catch continue;
            const row: ScreenRow = .{
                .index = row_index,
                .layout = layout,
                .end = self.rowRange(row_index).end,
                .text_left = text_left,
                .top = area.y + self.rowTop(row_index) - offset,
                .height = self.rowHeight(row_index),
                .pane = area,
            };
            widest_row = @max(widest_row, layout.x_offsets[layout.text.len]);

            // Behind the text, back to front.
            if (self.flash) |flash| if (self.file.buffer.lineOf(layout.start) == flash.line) {
                var color = theme.definition_flash;
                color[3] *= flash.seconds_left / flash_seconds;
                renderer.drawRect(.{ .x = area.x, .y = row.top, .width = area.width, .height = row.height }, .{ .fill_color = color });
            };
            if (self.variables.get(highlight_folded_lines) and self.rows.wraps) self.drawFoldedLineTint(renderer, row);
            // With the tree panel open: the node the cursor is in, faintly.
            if (self.tree_panel) |*panel| if (panel.cursorNodeRange()) |node| {
                drawRangeOnRow(renderer, .{ .start = node.start, .end = node.end }, row, theme.hover_background);
            };
            for (occurrences) |copy| drawRangeOnRow(renderer, copy, row, theme.selection_occurrence);
            if (region) |range| drawRangeOnRow(renderer, range, row, theme.region);
            if (self.search != null) self.drawSearchMatches(renderer, row);
            if (self.search_preview) |preview| drawPreviewMatches(renderer, preview, row);
            if (guides.forRow(row_index)) |neighbours| self.drawIndentGuides(renderer, neighbours, row, space_width);

            // The text, in its colours.
            const has_kinds = visible_kinds.len > 0 and layout.start >= kinds_start and layout.start - kinds_start + layout.text.len <= visible_kinds.len;
            self.drawRow(renderer, layout, if (has_kinds) visible_kinds[layout.start - kinds_start ..][0..layout.text.len] else null, text_left, row.top);

            // In front of the text.
            switch (self.variables.get(whitespace)) {
                .off => {},
                .all => self.drawWhitespace(renderer, row, .{ .start = layout.start, .end = layout.start + layout.text.len }, region),
                .trailing => self.drawWhitespace(renderer, row, self.trailingWhitespace(layout.start), region),
                .selection => if (region) |range| self.drawWhitespace(renderer, row, range, region),
            }
            if (self.rows.wraps) self.drawFoldMarker(renderer, row);
        }
        self.widest_row = widest_row;

        // ---- 3. Over the rows ----

        renderer.setClip(area);
        self.drawFoldChevron(renderer, area, mouse);
        self.drawCursor(renderer, area, cursor_look);
        self.drawStickyLines(renderer, area, cursor_line);
        renderer.setClip(area);
        if (self.overlay_width == 0) self.scrollbar.draw(renderer, area, frame.content_height, offset);
        if (self.scrolls_sideways) self.horizontal_scrollbar.draw(renderer, frame.text_region, frame.content_width, self.horizontal_scroll.offset_in_points);
        return frame.clicked;
    }

    /// What `updateForFrame` measured, for the painting after it.
    const FrameLayout = struct {
        /// How tall all the text is, and how wide (without wrapping; 0 with it).
        content_height: f32,
        content_width: f32,
        /// Right of the line numbers, where the text is drawn (and cut off).
        text_region: core.Rect,
        /// The text was clicked: not a scrollbar, a pinned line or a fold's marker.
        clicked: bool,
    };

    /// Gets the view ready to paint this frame. It measures the view (the line numbers'
    /// column, where rows wrap, how big the text is), gives the mouse to the scrollbars
    /// first and then the text, opens a fold the cursor has moved into, keeps the cursor
    /// in view (with a row of context above and below it), and scrolls.
    fn updateForFrame(self: *TextView, area: core.Rect, scroll_delta_in_points: f32, scroll_delta_x_in_points: f32, seconds_since_last_frame: f32, mouse: core.Mouse) FrameLayout {
        self.visible_height_in_points = area.height;
        self.last_area = area;
        if (self.flash) |*flash| {
            flash.seconds_left -= seconds_since_last_frame;
            if (flash.seconds_left <= 0) self.flash = null;
        }

        // ---- Measuring ----

        // Line numbers take a column on the left; rows wrap at the scrollbar (or minimap).
        self.gutter_width = if (self.variables.get(line_numbers)) self.lineNumberColumnWidth() else 0;
        const right_edge_width = if (self.overlay_width > 0) self.overlay_width else theme.scrollbar_width;
        self.wrap_width = @max(self.font.measureLineWidth("m"), area.x + area.width - right_edge_width - theme.side_padding - self.textLeft(area));
        const content_height = self.contentHeight();
        // Sideways: only without wrapping, as far as the widest row (or the cursor) needs.
        const character_width = self.font.measureLineWidth("m");
        const text_width = self.wrap_width;
        const cursor_x = if (self.variables.get(wrap_lines)) 0 else self.xOfPosition(self.cursor());
        const content_width = if (self.variables.get(wrap_lines)) 0 else @max(self.widest_row, cursor_x) + 2 * character_width;
        self.scrolls_sideways = content_width > text_width;
        const text_region = self.textRegion(area);

        // ---- The mouse ----

        // The scrollbars get the mouse first; then the text.
        if (self.overlay_width == 0) self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        if (self.scrolls_sideways) self.horizontal_scrollbar.handleMouse(&self.horizontal_scroll, text_region, content_width, mouse);
        const is_dragging_a_bar = self.scrollbar.isDragging() or self.horizontal_scrollbar.isDragging();
        // A click on a pinned line goes to it; on a fold's "...", unfolds it. Otherwise
        // it's an ordinary click in the text.
        const clicked = if (is_dragging_a_bar)
            false
        else if (self.clickOnStickyOrFold(mouse, area))
            true
        else
            self.handleMouse(mouse, area, content_height) catch false;
        // The cursor never sits in folded lines: moving into them (a search, C-f off the
        // end of the first line) opens the fold.
        self.revealCursor();

        // ---- Scrolling ----

        if (self.cursor_moved) {
            // Keep a row of context above and below the cursor. (While dragging past the
            // top or bottom edge, this is also what scrolls the view along.) Sideways, a
            // couple of characters either side.
            const row = self.rowOfPosition(self.cursor());
            // Not under the lines pinned along the top, either.
            const sticky_height = @as(f32, @floatFromInt(self.sticky_line_count)) * self.lineHeight();
            self.scroll.keepInView(self.rowTop(row) - self.rowHeight(row) - sticky_height, 3 * self.rowHeight(row) + sticky_height, area.height);
            if (!self.variables.get(wrap_lines)) self.horizontal_scroll.keepInView(self.xOfPosition(self.cursor()) - 2 * character_width, 4 * character_width, text_width);
            self.cursor_moved = false;
        }
        self.scroll.update(scroll_delta_in_points, @max(0, content_height - area.height), seconds_since_last_frame);
        self.horizontal_scroll.update(scroll_delta_x_in_points, @max(0, content_width - text_width), seconds_since_last_frame);
        return .{ .content_height = content_height, .content_width = content_width, .text_region = text_region, .clicked = clicked };
    }

    /// How wide the line numbers' column is: room for the biggest number (at least three
    /// digits, so it doesn't jump about in small files), and a gap before the text.
    /// A row's git mark: a bar beside an added or changed line (every row of it, when it
    /// wraps), and a tick at the top of the line below where lines were removed. In the
    /// padding at the pane's left edge, before the line numbers (like Emacs's fringe).
    fn drawGitMark(self: *TextView, renderer: *core.Renderer, row: usize, pane_left: f32, y: f32) void {
        const gutter = &self.file.git_gutter;
        if (gutter.blocks.len == 0) return;
        const range = self.rowRange(row);
        const line = self.file.buffer.lineOf(range.start);
        const x = @round(pane_left + theme.side_padding / 2 - git_mark_width / 2);
        if (gutter.markFor(line)) |mark| {
            const color = switch (mark) {
                .added => theme.gutter_added,
                .changed => theme.gutter_changed,
            };
            renderer.drawRect(.{ .x = x, .y = y, .width = git_mark_width, .height = self.rowHeight(row) }, .{ .fill_color = color });
        }
        if (self.isFirstRowOfLine(row) and gutter.isDeletedAbove(line)) {
            renderer.drawRect(.{ .x = x - 1, .y = @round(y - 1.5), .width = git_mark_width + 4, .height = 3 }, .{ .fill_color = theme.gutter_deleted, .corner_radii = @splat(1.5) });
        }
    }

    fn lineNumberColumnWidth(self: *const TextView) f32 {
        const digit_count = @max(3, std.math.log10_int(self.file.buffer.lineCount()) + 1);
        return @as(f32, @floatFromInt(digit_count + line_number_gap_columns)) * self.font.measureLineWidth("0");
    }

    /// A line's number, right-aligned in its column, faint unless it's the cursor's line.
    fn drawLineNumber(self: *const TextView, renderer: *core.Renderer, line_start: usize, cursor_line: usize, text_left: f32, y: f32) void {
        const line = self.file.buffer.lineOf(line_start);
        var number_buffer: [24]u8 = undefined;
        const number = std.fmt.bufPrint(&number_buffer, "{d}", .{line + 1}) catch return;
        const right = text_left - @as(f32, line_number_gap_columns) * self.font.measureLineWidth("0");
        const color = if (line == cursor_line) theme.line_number_current else theme.line_number;
        renderer.drawText(self.font, number, right - self.font.measureLineWidth(number), y, color);
    }

    /// A block over the character at the cursor, like Emacs. When solid, the character is
    /// drawn again in the background colour so it shows through.
    fn drawCursor(self: *TextView, renderer: *core.Renderer, area: core.Rect, cursor_look: CursorLook) void {
        const position = self.cursor();
        const row = self.rowOfPosition(position);
        const layout = self.layoutRow(row) catch return;
        const index = @min(position - layout.start, layout.text.len);
        // As wide as the character under it; at the end of a line, as wide as a space.
        const character_width = layout.x_offsets[@min(index + 1, layout.text.len)] - layout.x_offsets[index];
        const width = if (character_width > 0) character_width else self.font.measureLineWidth(" ");
        const x = self.contentLeft(area) + layout.x_offsets[index];
        const y = area.y + self.rowTop(row) - self.scroll.offset_in_points;
        const block: core.Rect = .{ .x = x, .y = y, .width = width, .height = self.rowHeight(row) };
        switch (cursor_look) {
            .hidden => {},
            .outline => renderer.drawRect(block, .{ .fill_color = .{ 0, 0, 0, 0 }, .border_width = theme.cursor_outline_width, .border_color = theme.cursor }),
            .solid => {
                renderer.drawRect(block, .{ .fill_color = theme.cursor });
                if (index < layout.text.len) {
                    const character = layout.text[index];
                    if (character > ' ' and character <= '~') renderer.drawText(self.font, &.{character}, x, y, theme.background);
                }
            },
        }
    }

    /// A line search's matches on this row get a background; the selected one stands out.
    fn drawPreviewMatches(renderer: *core.Renderer, preview: SearchPreview, row: ScreenRow) void {
        const pattern = preview.pattern orelse return;
        const layout = row.layout;
        var from: usize = 0;
        while (pattern.find(layout.text, from)) |match| {
            if (match.end == match.start) {
                from = match.end + 1;
                if (from > layout.text.len) break;
                continue;
            }
            from = match.end;
            const is_current = if (preview.current) |current| current.start == layout.start + match.start else false;
            const left = layout.x_offsets[match.start];
            const right = layout.x_offsets[match.end];
            renderer.drawRect(.{ .x = row.text_left + left, .y = row.top, .width = right - left, .height = row.height }, .{
                .fill_color = if (is_current) theme.search_current_match else theme.search_other_match,
            });
        }
    }

    /// Moves the cursor to `position` for a search: the view only scrolls if it's off
    /// screen, and then puts it in the middle, so there's context above and below.
    pub fn showSearchPosition(self: *TextView, position: usize) void {
        self.setCursor(position);
        const row = self.rowOfPosition(position);
        const top = self.rowTop(row);
        const view_top = self.scroll.target_offset_in_points;
        const is_on_screen = top >= view_top and top + self.rowHeight(row) <= view_top + self.visible_height_in_points;
        if (is_on_screen) {
            self.cursor_moved = false;
        } else {
            self.scrollLineTo(self.file.buffer.lineOf(position), .middle);
        }
    }

    /// Where RET in a line search leaves you: at the match, with the mark where the search
    /// started (so C-x C-x jumps back).
    pub fn goToPosition(self: *TextView, position: usize) void {
        self.setMark(self.cursor());
        self.deactivateMark();
        self.showSearchPosition(position);
    }

    /// The selected text, if its copies should light up (like VS Code's selection
    /// highlight): a selection on one line, of up to `max_occurrence_length` characters,
    /// that isn't just spaces. Null while searching.
    pub fn selectedText(self: *TextView) ?SelectedText {
        if (self.search != null or self.search_preview != null) return null;
        const region = self.activeRegion() orelse return null;
        const buffer = &self.file.buffer;
        const length = region.end - region.start;
        if (length == 0 or length > max_occurrence_length) return null;
        if (buffer.lineOf(region.start) != buffer.lineOf(region.end)) return null;
        var selected: SelectedText = .{ .length = length, .whole_word = isWholeWord(buffer, region), .source = self, .start = region.start };
        // Copied: `Buffer.read` hands back its one scratch buffer, which the next read reuses.
        @memcpy(selected.bytes[0..length], buffer.read(region.start, region.end) catch return null);
        if (std.mem.trim(u8, selected.text(), " \t").len == 0) return null;
        return selected;
    }

    /// The copies of `selected` in [visible.start, visible.end), at most `out.len`. In the
    /// pane it's selected in, the selection itself isn't one.
    fn findCopies(self: *TextView, selected: *const SelectedText, visible: Range, out: []Range) []Range {
        if (visible.end <= visible.start) return out[0..0];
        const needle = selected.text();
        const text = self.file.buffer.read(visible.start, visible.end) catch return out[0..0];
        var count: usize = 0;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, needle)) |at| : (from = at + 1) {
            const start = visible.start + at;
            if (selected.source == self and start == selected.start) continue; // the selection itself
            if (selected.whole_word and !hasWordEdges(text, at, needle.len)) continue;
            out[count] = .{ .start = start, .end = start + needle.len };
            count += 1;
            if (count == out.len) break;
        }
        return out[0..count];
    }

    // ---- Indent guides and whitespace marks ----

    /// The guides for the rows `first_row` to `last_row`: how many each has (its line's
    /// level), and which is the bright one (on the lines of the cursor's block). Rows past
    /// `rows_buffer.len` get none.
    fn indentGuides(self: *TextView, first_row: usize, last_row: usize, rows_buffer: []IndentGuides.RowGuides) IndentGuides {
        const buffer = &self.file.buffer;
        const rows = rows_buffer[0..@min(last_row + 1 - first_row, rows_buffer.len)];
        const active = self.activeBlock();
        var previous_line: ?usize = null;
        var previous_level: u16 = 0;
        for (rows, first_row..) |*guides, row| {
            // Every row of a wrapped line has its line's level: worked out once.
            const line = buffer.lineOf(self.rowRange(row).start);
            if (previous_line != line) {
                previous_level = self.resolvedLevel(line);
                previous_line = line;
            }
            const is_in_block = if (active) |block| line >= block.first_line and line <= block.last_line and previous_level >= block.level else false;
            guides.* = .{ .count = previous_level, .active = if (is_in_block) active.?.level else null };
        }
        return .{ .first_row = first_row, .rows = rows };
    }

    /// A line's indent level, a blank line taking the deeper of the nearest non-blank
    /// lines above and below it (so a guide carries on through a gap in a block).
    fn resolvedLevel(self: *TextView, line: usize) u16 {
        if (self.leadingLevel(line)) |level| return level;
        return @max(self.nearestLevel(line, .up) orelse 0, self.nearestLevel(line, .down) orelse 0);
    }

    /// The level of the nearest non-blank line above or below `line`, looking at most
    /// `max_blank_scan` lines away.
    fn nearestLevel(self: *TextView, line: usize, direction: enum { up, down }) ?u16 {
        const line_count = self.file.buffer.lineCount();
        var other = line;
        for (0..max_blank_scan) |_| {
            switch (direction) {
                .up => {
                    if (other == 0) return null;
                    other -= 1;
                },
                .down => {
                    if (other + 1 >= line_count) return null;
                    other += 1;
                },
            }
            if (self.leadingLevel(other)) |level| return level;
        }
        return null;
    }

    /// A line's leading whitespace in steps of `indent_columns` (a tab is as wide as
    /// `core.Font.spaces_per_tab` spaces), or null for a blank or all-whitespace line.
    fn leadingLevel(self: *TextView, line: usize) ?u16 {
        const buffer = &self.file.buffer;
        const text = buffer.read(buffer.lineStart(line), buffer.lineEnd(line)) catch return null;
        return levelOfText(text);
    }

    /// The block the cursor's in, for its brighter guide: the lines around the cursor's
    /// at its level or deeper (blank lines carry on through). On a block's first line
    /// (the next line's deeper), it's the block below. Null at the top level.
    fn activeBlock(self: *TextView) ?IndentGuides.Block {
        const line_count = self.file.buffer.lineCount();
        const cursor_line = self.file.buffer.lineOf(self.cursor());
        var level = self.resolvedLevel(cursor_line);
        var start = cursor_line;
        if (cursor_line + 1 < line_count) {
            const next = self.resolvedLevel(cursor_line + 1);
            if (next > level) {
                level = next;
                start = cursor_line + 1;
            }
        }
        if (level == 0) return null;
        var first = start;
        while (first > 0 and start - first < max_block_scan) {
            const above = self.leadingLevel(first - 1);
            if (above != null and above.? < level) break;
            first -= 1;
        }
        var last = start;
        while (last + 1 < line_count and last - start < max_block_scan) {
            const below = self.leadingLevel(last + 1);
            if (below != null and below.? < level) break;
            last += 1;
        }
        return .{ .level = level, .first_line = first, .last_line = last };
    }

    /// A row's guides: a 1-point solid rect at each indent step, one row tall, so the
    /// rows' pieces meet in one unbroken line.
    fn drawIndentGuides(self: *const TextView, renderer: *core.Renderer, neighbours: IndentGuides.Neighbours, row: ScreenRow, space_width: f32) void {
        const opacity = self.fadeAt(row.layout.start);
        const y = row.top;
        for (1..@as(usize, neighbours.guides.count) + 1) |step| {
            const x = @round(row.text_left + @as(f32, @floatFromInt(indent_columns * (step - 1))) * space_width);
            const is_active = if (neighbours.guides.active) |active| active == step else false;
            const color = if (is_active) theme.indent_guide_active else theme.indent_guide;
            // Where a guide starts or ends, it stops short, clear of the characters on the
            // line above or below (the block's first line and its closing bracket).
            const top = if (neighbours.above < step) y + guide_end_gap else y;
            const bottom = if (neighbours.below < step) y + row.height - guide_end_gap else y + row.height;
            renderer.drawRect(.{ .x = x, .y = top, .width = 1, .height = bottom - top }, .{ .fill_color = fadeTowardsBackground(color, opacity) });
        }
    }

    /// whitespace-mode's marks on a row: a dot for each space and an arrow across each
    /// tab, for those in `only` (the whole row, the line's trailing whitespace, or the
    /// selection). Brighter inside the region, to show over its background.
    fn drawWhitespace(self: *const TextView, renderer: *core.Renderer, row: ScreenRow, only: Range, region: ?Range) void {
        const layout = row.layout;
        const text_left = row.text_left;
        const middle = @round(row.top + row.height / 2);
        const opacity = self.fadeAt(layout.start);
        for (layout.text, 0..) |character, index| {
            if (character != ' ' and character != '\t') continue;
            const position = layout.start + index;
            if (position < only.start or position >= only.end) continue;
            const color = fadeTowardsBackground(markColor(region, position), opacity);
            const left = text_left + layout.x_offsets[index];
            const right = text_left + layout.x_offsets[index + 1];
            if (character == ' ') {
                const center = @round((left + right) / 2);
                renderer.drawRect(.{ .x = center - 1, .y = middle - 1, .width = 2, .height = 2 }, .{ .fill_color = color, .corner_radii = @splat(1) });
            } else {
                drawTabArrow(renderer, (left + right) / 2, middle, color);
            }
        }
    }

    /// Where the whitespace at the end of the line `position` is on starts and ends (all
    /// of a blank line's).
    fn trailingWhitespace(self: *TextView, position: usize) Range {
        const buffer = &self.file.buffer;
        const line = buffer.lineOf(position);
        const start = buffer.lineStart(line);
        const end = buffer.lineEnd(line);
        const text = buffer.read(start, end) catch return .{ .start = end, .end = end };
        return .{ .start = start + std.mem.trimEnd(u8, text, " \t\r").len, .end = end };
    }

    /// How strongly marks at `position` show: fainter outside focus mode's function.
    fn fadeAt(self: *const TextView, position: usize) f32 {
        if (!self.focus.isDimming()) return 1;
        return theme.focus_dimmed_opacity + (1 - theme.focus_dimmed_opacity) * self.focus.brightness(position);
    }

    /// Every match of the search on this row gets a background; the current one stands out.
    fn drawSearchMatches(self: *const TextView, renderer: *core.Renderer, row: ScreenRow) void {
        const search = self.search orelse return;
        const layout = row.layout;
        const query = search.query_buffer[0..search.query_length];
        if (query.len == 0) return;
        var from: usize = 0;
        while (findForward(layout.text, query, from)) |match_in_row| : (from = match_in_row + 1) {
            const is_current = search.match_start == layout.start + match_in_row;
            const left = layout.x_offsets[match_in_row];
            const right = layout.x_offsets[match_in_row + query.len];
            renderer.drawRect(.{ .x = row.text_left + left, .y = row.top, .width = right - left, .height = row.height }, .{
                .fill_color = if (is_current) theme.search_current_match else theme.search_other_match,
            });
        }
    }

    // ---- Mouse ----
    // Clicking and dragging aren't commands: they're continuous input, handled right here
    // (like the scrollbar). They move the cursor and the mark, so a mouse selection is an
    // ordinary region: C-w, M-w, DEL and M-; all work on it.

    fn isInTextArea(self: *const TextView, mouse: core.Mouse, area: core.Rect, content_height: f32) bool {
        const scrollbar_width: f32 = if (self.overlay_width > 0) self.overlay_width else if (content_height > area.height) theme.scrollbar_width else 0;
        // The sideways scrollbar's strip along the bottom isn't text either.
        const bottom_bar_height: f32 = if (self.scrolls_sideways) theme.scrollbar_width else 0;
        return mouse.x_in_points >= area.x and mouse.x_in_points < area.x + area.width - scrollbar_width and
            mouse.y_in_points >= area.y and mouse.y_in_points < area.y + area.height - bottom_bar_height;
    }

    /// Whether the I-beam pointer should show (the mouse is over the text).
    pub fn wantsTextPointer(self: *TextView, mouse: core.Mouse, area: core.Rect) bool {
        return self.isInTextArea(mouse, area, self.contentHeight());
    }

    /// The text position under the mouse: find the row from the height, then the character
    /// in that row from the row's layout. Outside the text, it clamps to the nearest row
    /// and the row's ends.
    pub fn positionUnderMouse(self: *TextView, mouse: core.Mouse, area: core.Rect) usize {
        const row = self.rowAt(mouse.y_in_points - area.y + self.scroll.offset_in_points);
        return self.positionAtX(row, mouse.x_in_points - self.contentLeft(area));
    }

    /// Press: a click places the cursor (and the mark, for dragging); a double click selects
    /// a word, a triple click a line; Shift+click extends from the cursor. Held: the
    /// selection follows the mouse, by characters, words or lines. Released: done.
    fn handleMouse(self: *TextView, mouse: core.Mouse, area: core.Rect, content_height: f32) !bool {
        var clicked = false;
        if (mouse.left_button_was_pressed and self.isInTextArea(mouse, area, content_height)) {
            clicked = true;
            const position = self.positionUnderMouse(mouse, area);
            if (mouse.command_held) {
                // Cmd+click: just the cursor, for the editor to go to the definition there.
                // No drag starts, so moving the mouse afterwards (with the button still
                // down) doesn't select anything.
                self.setCursor(position);
                self.deactivateMark();
            } else if (mouse.shift_held) {
                if (!self.mark_active) self.setMark(self.cursor());
                const mark = self.file.buffer.markerPosition(self.mark_marker);
                self.drag = .{ .unit = .character, .anchor = .{ .start = mark, .end = mark } };
                self.setCursor(position);
                self.mark_active = position != mark;
            } else {
                const unit: Drag.Unit = switch (mouse.click_count) {
                    0, 1 => .character,
                    2 => .word,
                    else => .line,
                };
                const anchor = self.unitAround(position, unit);
                self.drag = .{ .unit = unit, .anchor = anchor };
                self.setMark(anchor.start);
                self.setCursor(anchor.end);
                self.mark_active = anchor.start != anchor.end;
            }
            self.mark_is_temporary = false;
        }

        if (self.drag) |drag| {
            if (!mouse.left_button_is_down) {
                self.drag = null;
            } else if (!mouse.left_button_was_pressed) {
                // The selection always covers the anchor (the word or line first clicked)
                // and stretches to the unit under the mouse, in either direction.
                const under = self.unitAround(self.positionUnderMouse(mouse, area), drag.unit);
                if (under.start < drag.anchor.start) {
                    self.setMark(drag.anchor.end);
                    self.setCursor(under.start);
                } else {
                    self.setMark(drag.anchor.start);
                    self.setCursor(@max(under.end, drag.anchor.end));
                }
                self.mark_active = self.cursor() != self.file.buffer.markerPosition(self.mark_marker);
            }
        }
        return clicked;
    }

    /// The character, word or line at a position, as a range.
    fn unitAround(self: *const TextView, position: usize, unit: Drag.Unit) Range {
        const buffer = &self.file.buffer;
        switch (unit) {
            .character => return .{ .start = position, .end = position },
            .word => {
                var start = position;
                while (start > 0 and isWordCharacter(buffer.byteAt(start - 1))) start -= 1;
                var end = position;
                while (end < buffer.length() and isWordCharacter(buffer.byteAt(end))) end += 1;
                // Not on a word: just the character there.
                if (start == end and end < buffer.lineEnd(buffer.lineOf(position))) end = self.nextCharacter(end);
                return .{ .start = start, .end = end };
            },
            .line => {
                const line = buffer.lineOf(position);
                const end = if (line + 1 < buffer.lineCount()) buffer.lineStart(line + 1) else buffer.length();
                return .{ .start = buffer.lineStart(line), .end = end };
            },
        }
    }
};

/// One row, laid out by the font: its text, and the x of each byte's left edge (from the
/// row's left edge), plus one more for the row's end.
/// The gap between the line numbers and the text, in digits.
const line_number_gap_columns = 2;

/// Lines `first` to `last`, both included.
const LineRange = struct { first: usize, last: usize };

/// Where each screen row starts, for wrapped or folded lines (see "Rows" in TextView).
const Rows = struct {
    /// The buffer position each row starts at.
    starts: std.ArrayList(usize) = .empty,
    /// Each line's first row, then one more number: the row count.
    line_first_rows: std.ArrayList(usize) = .empty,
    /// What they were worked out for: when the text or the width changes, they're redone.
    edit_count: ?u64 = null,
    width: f32 = 0,
    folds_version: u64 = 0,
    /// Whether they're in use (wrapping is on, or lines are folded, and they're worked out).
    wraps: bool = false,
    /// Room for measuring a line.
    x_offsets: std.ArrayList(f32) = .empty,

    fn deinit(self: *Rows, allocator: std.mem.Allocator) void {
        self.starts.deinit(allocator);
        self.line_first_rows.deinit(allocator);
        self.x_offsets.deinit(allocator);
    }

    /// Breaks every line into rows no wider than `width` (0: no wrapping, a row a line).
    /// `hidden` (sorted) are folded lines: they get no rows. Only lines that could be too
    /// wide get measured (most lines are short), so this stays quick in big files.
    fn rebuild(self: *Rows, allocator: std.mem.Allocator, buffer: *Buffer, font: *const core.Font, width: f32, hidden: []const LineRange) !void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        self.starts.clearRetainingCapacity();
        self.line_first_rows.clearRetainingCapacity();
        const widest_character = font.widestCharacterInPoints();
        var next_hidden: usize = 0;
        for (0..buffer.lineCount()) |line| {
            try self.line_first_rows.append(allocator, self.starts.items.len);
            while (next_hidden < hidden.len and hidden[next_hidden].last < line) next_hidden += 1;
            if (next_hidden < hidden.len and hidden[next_hidden].first <= line) continue;
            const line_start = buffer.lineStart(line);
            const line_end = buffer.lineEnd(line);
            try self.starts.append(allocator, line_start);
            if (width == 0 or @as(f32, @floatFromInt(line_end - line_start)) * widest_character <= width) continue;

            const text = try buffer.read(line_start, line_end);
            try self.x_offsets.resize(allocator, text.len + 1);
            font.layoutLine(text, self.x_offsets.items);
            var row_start: usize = 0;
            while (true) {
                const row_start_x = self.x_offsets.items[row_start];
                if (self.x_offsets.items[text.len] - row_start_x <= width) break;
                const row_end = breakPoint(text, self.x_offsets.items, row_start, row_start_x + width);
                if (row_end >= text.len) break; // only spaces left: they hang off this row
                try self.starts.append(allocator, line_start + row_end);
                row_start = row_end;
            }
        }
        try self.line_first_rows.append(allocator, self.starts.items.len);
    }

    /// Where a row starting at `row_start` ends, when the text runs past `right_x`: after
    /// the last space that fits (so words aren't split), or, in a word longer than the
    /// row, at the last character that fits. Always at least one character on.
    fn breakPoint(text: []const u8, x_offsets: []const f32, row_start: usize, right_x: f32) usize {
        // The last byte boundary that fits, by binary search.
        var low = row_start + 1;
        var high = text.len;
        while (low < high) {
            const middle = (low + high + 1) / 2;
            if (x_offsets[middle] <= right_x) low = middle else high = middle - 1;
        }
        var fits = low;
        while (fits < text.len and isContinuationByte(text[fits])) fits += 1;
        // Spaces can hang past the edge: a row ends after them, not before.
        if (fits < text.len and text[fits] == ' ') {
            while (fits < text.len and text[fits] == ' ') fits += 1;
            return fits;
        }
        var space_end = fits;
        while (space_end > row_start + 1) : (space_end -= 1) {
            if (text[space_end - 1] == ' ' or text[space_end - 1] == '\t') return space_end;
        }
        return fits;
    }
};

/// One row of text as it's being drawn: its characters, and where it is on screen.
/// Everything drawn on a row (highlights behind it, indent guides, its text, whitespace
/// marks in front) is drawn from this.
const ScreenRow = struct {
    /// Which row it is (counting the rows of wrapped lines).
    index: usize,
    /// Its characters, and each one's x offset from the start of the text.
    layout: RowLayout,
    /// Where it ends in the buffer (for a line's last row, at its line break).
    end: usize,
    /// Where its text starts on screen: right of the line numbers, less how far the view
    /// is scrolled sideways.
    text_left: f32,
    /// Its top on screen, and its height.
    top: f32,
    height: f32,
    /// The whole view it's in: a highlight that takes in the line break runs to its edge.
    pane: core.Rect,
};

/// One row of text laid out with the font: where it starts in the buffer, its text, and
/// how far across each byte is drawn. Made by `layoutRow` when it's needed; it points
/// into room the view reuses, so it's only good until the next row is laid out.
pub const RowLayout = struct {
    /// The buffer position the row starts at.
    start: usize,
    text: []const u8,
    x_offsets: []const f32,

    /// How far across the row a buffer position is (past the row's end, the end).
    fn xOf(self: RowLayout, position: usize) f32 {
        return self.x_offsets[@min(position - self.start, self.text.len)];
    }

    /// The buffer position of the character boundary nearest to `x`: a binary search
    /// over the row's x offsets.
    fn positionAt(self: RowLayout, x: f32) usize {
        var low: usize = 0;
        var high: usize = self.text.len;
        while (low < high) {
            const middle = (low + high) / 2;
            // Halfway across character `middle`: left of it, the boundary before is nearer.
            const middle_of_character = (self.x_offsets[middle] + self.x_offsets[middle + 1]) / 2;
            if (x < middle_of_character) high = middle else low = middle + 1;
        }
        return self.start + low;
    }
};

/// A mouse drag: what it's selecting by, and what was first clicked (the drag's selection
/// always includes it).
const Drag = struct {
    unit: Unit,
    anchor: Range,
    /// What a drag selects by: characters (one click), words (a double click) or lines
    /// (a triple click).
    const Unit = enum { character, word, line };
};

/// A stretch of the buffer, as byte positions: [start, end).
pub const Range = struct { start: usize, end: usize };

/// What a line search (C-s, in the minibuffer) is looking for, as the main view shows it:
/// the pattern, so every match on screen is highlighted, and the selected line's match,
/// highlighted more. The editor sets it on the main view after each command while the
/// search is open, and clears it when it closes.
pub const SearchPreview = struct {
    /// Null while nothing (or an invalid regex) is typed.
    pattern: ?*const pattern_module.Pattern,
    current: ?Range,
};

/// A background behind the part of `range` on this row: the selection, a search match,
/// a copy of the selected text. When the range carries on past the end of the line (it
/// takes in the line break), it runs to the pane's right edge, like Emacs's selection.
fn drawRangeOnRow(renderer: *core.Renderer, range: Range, row: ScreenRow, color: core.Color) void {
    const layout = row.layout;
    if (range.end <= layout.start or range.start > row.end or range.start == range.end) return;
    const left = row.text_left + layout.xOf(@max(range.start, layout.start));
    const includes_line_break = range.end > row.end;
    const right = if (includes_line_break) row.pane.x + row.pane.width else row.text_left + layout.xOf(@min(range.end, row.end));
    if (right <= left) return;
    renderer.drawRect(.{ .x = left, .y = row.top, .width = right - left, .height = row.height }, .{ .fill_color = color });
}

/// An incremental search going on in one view, like Emacs's isearch (M-x search-forward
/// or search-backward): what's typed so far, which way it goes, where the cursor started
/// (C-g goes back there), and the current match. Held in `TextView.search` while the
/// search lasts.
pub const Search = struct {
    query_buffer: [max_query_length]u8 = undefined,
    query_length: usize = 0,
    direction: Direction,
    /// Where the cursor was when the search started; C-g goes back there.
    start_cursor: usize,
    /// Where the current match starts, if there is one.
    match_start: ?usize = null,
    /// The query isn't found (any more) in this direction.
    failing: bool = false,

    pub const max_query_length = 256;
    /// Which way the search looks for the next match from the cursor.
    pub const Direction = enum { forward, backward };
};

// ---- Commands ----

/// The commands for editing a file (bound in `keymap` and `search_keymap` below, and in
/// M-x).
pub const commands = struct {
    pub const read_only_mode = Command{ .name = "toggle-read-only", .description = "Make the file read-only (look, don't touch), or editable again", .run = readOnlyMode };
    pub const self_insert = Command{ .name = "type-character", .description = "Insert the typed character", .run = selfInsert, .in_m_x = false };
    pub const newline = Command{ .name = "newline", .description = "Insert a line break", .run = newlineCommand };
    pub const indent = Command{ .name = "indent", .description = "Insert 4 spaces", .run = indentCommand };
    pub const delete_backward_char = Command{ .name = "delete-left", .description = "Delete the character before the cursor", .run = deleteBackwardChar };
    pub const delete_char = Command{ .name = "delete-right", .description = "Delete the character at the cursor", .run = deleteChar };
    pub const forward_char = Command{ .name = "move-right", .description = "Move right one character", .run = forwardChar };
    pub const backward_char = Command{ .name = "move-left", .description = "Move left one character", .run = backwardChar };
    pub const kill_line = Command{ .name = "cut-to-line-end", .description = "Cut to the end of the line (or the line break)", .run = killLine };
    pub const kill_word = Command{ .name = "cut-word-right", .description = "Cut to the end of the word", .run = killWord };
    pub const backward_kill_word = Command{ .name = "cut-word-left", .description = "Cut back to the start of the word", .run = backwardKillWord };
    pub const forward_paragraph = Command{ .name = "move-paragraph-down", .description = "Move to the blank line after this paragraph", .run = forwardParagraph };
    pub const backward_paragraph = Command{ .name = "move-paragraph-up", .description = "Move to the blank line before this paragraph", .run = backwardParagraph };
    pub const back_to_indentation = Command{ .name = "move-to-first-character", .description = "Move to the first non-space character on the line", .run = backToIndentation };
    pub const beginning_of_buffer = Command{ .name = "move-to-start", .description = "Move to the start of the file (setting the mark)", .run = beginningOfBuffer };
    pub const end_of_buffer = Command{ .name = "move-to-end", .description = "Move to the end of the file (setting the mark)", .run = endOfBuffer };
    pub const recenter_top_bottom = Command{ .name = "center-on-cursor", .description = "Scroll the cursor's line to the middle, then top, then bottom", .run = recenterTopBottom };
    pub const goto_line = Command{ .name = "go-to-line", .description = "Jump to a line number", .run = gotoLine };
    pub const newline_and_indent = Command{ .name = "newline-and-indent", .description = "Start a new line, keeping the indentation", .run = newlineAndIndent };
    pub const comment_line = Command{ .name = "comment-line", .description = "Comment or uncomment the line (or the region's lines)", .run = commentLine };
    pub const mark_whole_buffer = Command{ .name = "select-all", .description = "Select everything", .run = markWholeBuffer };
    pub const yank_pop = Command{ .name = "paste-previous", .description = "Right after a paste: swap it for the previous kill", .run = yankPop };
    pub const forward_word = Command{ .name = "move-word-right", .description = "Move to the end of the next word", .run = forwardWord };
    pub const backward_word = Command{ .name = "move-word-left", .description = "Move to the start of the previous word", .run = backwardWord };
    pub const next_line = Command{ .name = "move-down", .description = "Move down a line", .run = nextLine };
    pub const previous_line = Command{ .name = "move-up", .description = "Move up a line", .run = previousLine };
    pub const move_beginning_of_line = Command{ .name = "move-to-line-start", .description = "Move to the start of the line", .run = moveBeginningOfLine };
    pub const move_end_of_line = Command{ .name = "move-to-line-end", .description = "Move to the end of the line", .run = moveEndOfLine };
    pub const scroll_up = Command{ .name = "page-down", .description = "Move down a screenful", .run = scrollUp };
    pub const scroll_down = Command{ .name = "page-up", .description = "Move up a screenful", .run = scrollDown };
    pub const set_mark = Command{ .name = "start-selection", .description = "Start a region here (twice: just set the mark)", .run = setMarkCommand };
    pub const exchange_point_and_mark = Command{ .name = "swap-selection-ends", .description = "Swap the cursor and the mark, showing the region", .run = exchangePointAndMark };
    pub const kill_region = Command{ .name = "cut", .description = "Cut the region", .run = killRegion };
    pub const kill_ring_save = Command{ .name = "copy", .description = "Copy the region", .run = killRingSave };
    pub const yank = Command{ .name = "paste", .description = "Paste the last cut or copy", .run = yankCommand };
    pub const save_buffer = Command{ .name = "save-file", .description = "Save the file", .run = saveBuffer };
    pub const reload_file = Command{ .name = "reload-file", .description = "Read the file again from disk, dropping unsaved edits (undo brings them back)", .run = reloadFile };
    pub const undo = Command{ .name = "undo", .description = "Undo the last change (again to keep going)", .run = undoCommand };
    pub const expand_region = Command{ .name = "expand-selection", .description = "Select the next bigger thing: a name, its call, the statement, the block, the function...", .run = expandRegion };
    pub const contract_region = Command{ .name = "shrink-selection", .description = "Back down a step of expand-region", .run = contractRegion };
    pub const forward_sexp = Command{ .name = "move-to-next-node", .description = "Move over the next thing (a statement, a call, a function)", .run = forwardSexp };
    pub const backward_sexp = Command{ .name = "move-to-previous-node", .description = "Move back over the previous thing", .run = backwardSexp };
    pub const backward_up_list = Command{ .name = "move-out-of-node", .description = "Move up to the start of what the cursor's in", .run = backwardUpList };
    pub const down_list = Command{ .name = "move-into-node", .description = "Move down into the thing at the cursor", .run = downList };
    pub const beginning_of_defun = Command{ .name = "previous-function", .description = "Move to the start of this function, or the one before", .run = beginningOfDefun };
    pub const next_defun = Command{ .name = "next-function", .description = "Move to the start of the next function", .run = nextDefun };
    pub const mark_defun = Command{ .name = "select-function", .description = "Select the function the cursor's in", .run = markDefun };
    pub const fold_toggle = Command{ .name = "fold-toggle", .description = "Fold what starts on this line (or the block the cursor's in), or unfold it", .run = foldToggle };
    pub const fold = Command{ .name = "fold", .description = "Fold everything of one kind: functions, types, comments, imports...", .run = foldOfKind };
    pub const unfold_all = Command{ .name = "unfold-all", .description = "Unfold everything", .run = unfoldAll_ };
    pub const treesit_explore = Command{ .name = "show-syntax-tree", .description = "Show the file's syntax tree beside it, following the cursor", .run = treesitExplore };
    pub const swiper = Command{ .name = "search-lines", .description = "Search the file's lines (a regex), jumping between matches", .run = swiperCommand };
    pub const swiper_thing_at_point = Command{ .name = "search-lines-for-word", .description = "Search the file for the word under the cursor", .run = swiperThingAtPoint };
    pub const isearch_forward = Command{ .name = "search-forward", .description = "Search forward as you type", .run = isearchForward };
    pub const isearch_backward = Command{ .name = "search-backward", .description = "Search backward as you type", .run = isearchBackward };

    // While searching:
    pub const isearch_printing_char = Command{ .name = "search-type-character", .description = "Add the typed character to the search", .run = isearchPrintingChar, .in_m_x = false };
    pub const isearch_delete_char = Command{ .name = "search-delete-character", .description = "Remove the last character of the search", .run = isearchDeleteChar, .in_m_x = false };
    pub const isearch_exit = Command{ .name = "search-exit", .description = "Stop searching, staying at the match", .run = isearchExit, .in_m_x = false };

    fn view(context: *Context) ?*TextView {
        return context.editor.focusedTextView();
    }

    fn insert(text_view: *TextView, text: []const u8) !void {
        try text_view.file.buffer.replace(text_view.cursor(), text_view.cursor(), text);
        text_view.setCursor(text_view.cursor() + text.len);
    }

    fn selfInsert(context: *Context) !void {
        const text_view = view(context) orelse return;
        const character = context.typed_character orelse return;
        for (0..context.repeatCount()) |_| try insert(text_view, &.{character});
    }

    fn newlineCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        try insert(text_view, "\n");
    }

    fn indentCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        try insert(text_view, "    ");
    }

    /// With a region highlighted, DEL and C-d delete all of it instead of one character
    /// (Emacs's delete-active-region). It isn't copied to the kill ring; C-w does that.
    /// Returns whether there was a region to delete.
    fn deleteActiveRegion(text_view: *TextView) !bool {
        const region = text_view.activeRegion() orelse return false;
        try text_view.file.buffer.replace(region.start, region.end, "");
        text_view.setCursor(region.start);
        text_view.deactivateMark();
        return true;
    }

    fn deleteBackwardChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (try deleteActiveRegion(text_view)) return;
        var start = text_view.cursor();
        for (0..context.repeatCount()) |_| start = text_view.previousCharacter(start);
        try text_view.file.buffer.replace(start, text_view.cursor(), "");
        text_view.setCursor(start);
    }

    fn deleteChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (try deleteActiveRegion(text_view)) return;
        var end = text_view.cursor();
        for (0..context.repeatCount()) |_| end = text_view.nextCharacter(end);
        try text_view.file.buffer.replace(text_view.cursor(), end, "");
        text_view.cursor_moved = true;
    }

    fn forwardChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        for (0..context.repeatCount()) |_| text_view.setCursor(text_view.nextCharacter(text_view.cursor()));
    }

    fn backwardChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        for (0..context.repeatCount()) |_| text_view.setCursor(text_view.previousCharacter(text_view.cursor()));
    }

    fn forwardWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = endOfNextWord(&text_view.file.buffer, position);
        text_view.setCursor(position);
    }

    fn backwardWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = startOfPreviousWord(&text_view.file.buffer, position);
        text_view.setCursor(position);
    }

    /// The column to aim for: kept across a run of C-n / C-p, otherwise the cursor's own.
    fn updateGoalColumn(context: *Context, text_view: *TextView) void {
        const previous = context.previous_command;
        const was_moving_vertically = previous == &next_line or previous == &previous_line or previous == &scroll_up or previous == &scroll_down;
        if (!was_moving_vertically) text_view.goal_x = text_view.xOfPosition(text_view.cursor());
    }

    fn nextLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        updateGoalColumn(context, text_view);
        text_view.moveRows(@intCast(context.repeatCount()));
    }

    fn previousLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        updateGoalColumn(context, text_view);
        text_view.moveRows(-@as(isize, @intCast(context.repeatCount())));
    }

    /// C-a: to the start of the row (with wrapping, a long line's rows each have a start,
    /// like Emacs's visual-line-mode).
    fn moveBeginningOfLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        text_view.setCursor(text_view.rowRange(text_view.rowOfPosition(text_view.cursor())).start);
    }

    /// C-e: to the end of the row. A row that wraps onto the next ends on its last
    /// character (the space it broke after), since its end is where the next row starts.
    fn moveEndOfLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        const buffer = &text_view.file.buffer;
        const range = text_view.rowRange(text_view.rowOfPosition(text_view.cursor()));
        const wraps_onto_next_row = range.end != buffer.lineEnd(buffer.lineOf(range.start));
        text_view.setCursor(if (wraps_onto_next_row) text_view.previousCharacter(range.end) else range.end);
    }

    /// C-v: moves the cursor (and so the view) down a screenful, keeping the column.
    fn scrollUp(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        updateGoalColumn(context, text_view);
        const rows = text_view.pageRowCount();
        text_view.moveRows(rows);
        text_view.scroll.target_offset_in_points += @as(f32, @floatFromInt(rows)) * text_view.lineHeight();
    }

    fn scrollDown(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        updateGoalColumn(context, text_view);
        const rows = text_view.pageRowCount();
        text_view.moveRows(-rows);
        text_view.scroll.target_offset_in_points -= @as(f32, @floatFromInt(rows)) * text_view.lineHeight();
    }

    /// Shift-select: moving with Shift held starts (or extends) a temporary region; moving
    /// without Shift ends a region that Shift started. Called by every movement command.
    fn handleShiftSelection(context: *Context, text_view: *TextView) void {
        if (context.shift_selected) {
            if (!text_view.mark_active) {
                text_view.setMark(text_view.cursor());
                text_view.mark_active = true;
                text_view.mark_is_temporary = true;
            }
        } else if (text_view.mark_is_temporary) {
            text_view.deactivateMark();
        }
    }

    fn setMarkCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        // C-SPC twice in a row: keep the mark, but stop showing the region (Emacs).
        if (context.previous_command == &set_mark and text_view.mark_active) {
            text_view.deactivateMark();
            return context.editor.showMessage("Mark deactivated", .{});
        }
        text_view.setMark(text_view.cursor());
        text_view.mark_active = true;
        text_view.mark_is_temporary = false;
        context.editor.showMessage("Mark set", .{});
    }

    fn exchangePointAndMark(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (!text_view.mark_is_set) return context.editor.showMessage("No mark set in this buffer", .{});
        const mark = text_view.file.buffer.markerPosition(text_view.mark_marker);
        text_view.setMark(text_view.cursor());
        text_view.setCursor(mark);
        text_view.mark_active = true;
        text_view.mark_is_temporary = false;
    }

    fn killRegion(context: *Context) !void {
        const text_view = view(context) orelse return;
        const region = text_view.regionBetweenCursorAndMark() orelse return context.editor.showMessage("The mark is not set now, so there is no region", .{});
        try kill(context, text_view, region.start, region.end, .forward);
        text_view.deactivateMark();
    }

    /// Cuts [start, end) into the kill ring. Straight after another kill, it joins that
    /// kill's entry instead (in front, for backward kills), so C-k C-k pastes back as one.
    fn kill(context: *Context, text_view: *TextView, start: usize, end: usize, direction: enum { forward, backward }) !void {
        if (start == end) return;
        const text = try text_view.file.buffer.read(start, end);
        const previous = context.previous_command;
        const follows_a_kill = previous == &kill_line or previous == &kill_word or previous == &backward_kill_word or previous == &kill_region;
        if (follows_a_kill) {
            try context.editor.kill_ring.appendToNewest(text, direction == .backward);
        } else {
            try context.editor.kill_ring.push(text);
        }
        try text_view.file.buffer.replace(start, end, "");
        text_view.setCursor(start);
    }

    /// C-k: cuts the rest of the line. If there's nothing there but spaces, cuts the line
    /// break too, joining the next line on.
    fn killLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        const start = text_view.cursor();
        const line_end = text_view.file.buffer.lineEnd(text_view.file.buffer.lineOf(start));
        const rest_is_blank = std.mem.trim(u8, try text_view.file.buffer.read(start, line_end), " \t\r").len == 0;
        const end = if (rest_is_blank and line_end < text_view.file.buffer.length()) line_end + 1 else line_end;
        if (end == start) return context.editor.showMessage("End of buffer", .{});
        try kill(context, text_view, start, end, .forward);
    }

    fn killWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        var end = text_view.cursor();
        for (0..context.repeatCount()) |_| end = endOfNextWord(&text_view.file.buffer, end);
        try kill(context, text_view, text_view.cursor(), end, .forward);
    }

    fn backwardKillWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        var start = text_view.cursor();
        for (0..context.repeatCount()) |_| start = startOfPreviousWord(&text_view.file.buffer, start);
        try kill(context, text_view, start, text_view.cursor(), .backward);
    }

    fn forwardParagraph(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = endOfParagraph(&text_view.file.buffer, position);
        text_view.setCursor(position);
    }

    fn backwardParagraph(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = startOfParagraph(&text_view.file.buffer, position);
        text_view.setCursor(position);
    }

    fn backToIndentation(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        const line = text_view.file.buffer.lineOf(text_view.cursor());
        var position = text_view.file.buffer.lineStart(line);
        const line_end = text_view.file.buffer.lineEnd(line);
        while (position < line_end and isIndentation(text_view.file.buffer.byteAt(position))) position += 1;
        text_view.setCursor(position);
    }

    /// M-< and M->: leave the mark where you were (so C-x C-x jumps back), like Emacs.
    fn jumpLeavingMark(context: *Context, text_view: *TextView, position: usize) void {
        handleShiftSelection(context, text_view);
        if (!context.shift_selected) {
            text_view.setMark(text_view.cursor());
            text_view.deactivateMark();
            context.editor.showMessage("Mark set", .{});
        }
        text_view.setCursor(position);
    }

    fn beginningOfBuffer(context: *Context) !void {
        const text_view = view(context) orelse return;
        jumpLeavingMark(context, text_view, 0);
    }

    fn endOfBuffer(context: *Context) !void {
        const text_view = view(context) orelse return;
        jumpLeavingMark(context, text_view, text_view.file.buffer.length());
    }

    /// C-l: the cursor's line to the middle of the view; again, to the top; again, the bottom.
    fn recenterTopBottom(context: *Context) !void {
        const text_view = view(context) orelse return;
        text_view.recenter_position = if (context.previous_command != &recenter_top_bottom) .middle else switch (text_view.recenter_position) {
            .middle => .top,
            .top => .bottom,
            .bottom => .middle,
        };
        text_view.scrollLineTo(text_view.file.buffer.lineOf(text_view.cursor()), text_view.recenter_position);
    }

    fn gotoLine(context: *Context) !void {
        if (view(context) == null or context.editor.minibuffer != null) return;
        try context.editor.openMinibuffer(.{ .prompt = .{ .question = .goto_line } });
    }

    /// RET: a new line indented like the current one. After an opening bracket it's
    /// indented one level more, and between brackets ({|}) the closing one gets its own
    /// line. A line left with nothing but spaces is emptied.
    fn newlineAndIndent(context: *Context) !void {
        const text_view = view(context) orelse return;
        const buffer = &text_view.file.buffer;
        const cursor = text_view.cursor();
        const line_start = buffer.lineStart(buffer.lineOf(cursor));

        var indentation_end = line_start;
        while (indentation_end < cursor and isIndentation(buffer.byteAt(indentation_end))) indentation_end += 1;
        var indentation_buffer: [256]u8 = undefined;
        const indentation_length = @min(indentation_end - line_start, indentation_buffer.len - 8);
        @memcpy(indentation_buffer[0..indentation_length], try buffer.read(line_start, line_start + indentation_length));
        const indentation = indentation_buffer[0..indentation_length];

        // Nothing but spaces before the cursor: don't leave them behind.
        if (indentation_end == cursor and cursor > line_start) {
            try buffer.replace(line_start, cursor, "");
            text_view.setCursor(line_start);
            return insert(text_view, "\n");
        }

        const before = if (cursor > line_start) buffer.byteAt(cursor - 1) else 0;
        const after = if (cursor < buffer.length()) buffer.byteAt(cursor) else 0;
        const opens = before == '{' or before == '(' or before == '[';
        const closes = (before == '{' and after == '}') or (before == '(' and after == ')') or (before == '[' and after == ']');

        var text_buffer: [600]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text_buffer);
        try writer.print("\n{s}{s}", .{ indentation, if (opens) "    " else "" });
        const cursor_offset = writer.buffered().len;
        if (closes) try writer.print("\n{s}", .{indentation});
        try buffer.replace(cursor, cursor, writer.buffered());
        text_view.setCursor(cursor + cursor_offset);
    }

    /// M-; (and C-x C-;): comments out the line, or every line the region touches; if
    /// they're all comments already, uncomments them. Without a region, moves to the next
    /// line afterwards so pressing it again does the next one.
    fn commentLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        const buffer = &text_view.file.buffer;
        const prefix = text_view.file.comment_prefix;

        var first_line = buffer.lineOf(text_view.cursor());
        var last_line = first_line;
        const region = text_view.activeRegion();
        if (region) |range| {
            first_line = buffer.lineOf(range.start);
            last_line = buffer.lineOf(range.end);
            // A region ending at the very start of a line doesn't include that line.
            if (last_line > first_line and range.end == buffer.lineStart(last_line)) last_line -= 1;
        }

        // Comment everything unless every non-blank line already is one.
        var all_commented = true;
        var any_text = false;
        var shallowest_indentation: usize = std.math.maxInt(usize);
        for (first_line..last_line + 1) |line| {
            const text = try buffer.read(buffer.lineStart(line), buffer.lineEnd(line));
            const indentation = indentationLength(text);
            if (indentation == text.len) continue; // blank
            any_text = true;
            shallowest_indentation = @min(shallowest_indentation, indentation);
            if (!std.mem.startsWith(u8, text[indentation..], prefix)) all_commented = false;
        }

        if (any_text) {
            // Bottom to top, so editing a line doesn't move the ones still to do.
            var line = last_line + 1;
            while (line > first_line) {
                line -= 1;
                const line_start = buffer.lineStart(line);
                const text = try buffer.read(line_start, buffer.lineEnd(line));
                const indentation = indentationLength(text);
                if (indentation == text.len) continue;
                if (all_commented) {
                    const after_prefix = text[indentation + prefix.len ..];
                    const space: usize = if (after_prefix.len > 0 and after_prefix[0] == ' ') 1 else 0;
                    try buffer.replace(line_start + indentation, line_start + indentation + prefix.len + space, "");
                } else {
                    var comment_start: [16]u8 = undefined;
                    const inserted = std.fmt.bufPrint(&comment_start, "{s} ", .{prefix}) catch prefix;
                    try buffer.replace(line_start + shallowest_indentation, line_start + shallowest_indentation, inserted);
                }
            }
        }
        if (region == null and first_line + 1 < buffer.lineCount()) text_view.setCursor(buffer.lineStart(first_line + 1));
    }

    fn markWholeBuffer(context: *Context) !void {
        const text_view = view(context) orelse return;
        text_view.setMark(text_view.file.buffer.length());
        text_view.setCursor(0);
        text_view.mark_active = true;
        text_view.mark_is_temporary = false;
        context.editor.showMessage("Mark set", .{});
    }

    /// M-y, straight after C-y (or M-y): replaces what was just pasted with the kill
    /// before it, going further back each time.
    fn yankPop(context: *Context) !void {
        const text_view = view(context) orelse return;
        const previous = context.previous_command;
        if (previous != &yank and previous != &yank_pop) return context.editor.showMessage("Previous command was not a yank", .{});
        const replacement = context.editor.kill_ring.older() orelse return;
        const start = text_view.file.buffer.markerPosition(text_view.mark_marker);
        try text_view.file.buffer.replace(start, text_view.cursor(), replacement);
        text_view.setMark(start);
        text_view.setCursor(start + replacement.len);
    }

    fn killRingSave(context: *Context) !void {
        const text_view = view(context) orelse return;
        const region = text_view.regionBetweenCursorAndMark() orelse return context.editor.showMessage("The mark is not set now, so there is no region", .{});
        try context.editor.kill_ring.push(try text_view.file.buffer.read(region.start, region.end));
        text_view.deactivateMark();
    }

    /// C-y: pastes at the cursor, and (like Emacs) sets the mark at the start of what was
    /// pasted, so C-x C-x selects it.
    fn yankCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        const text = try context.editor.kill_ring.newest() orelse return context.editor.showMessage("Kill ring is empty", .{});
        const start = text_view.cursor();
        try text_view.file.buffer.replace(start, start, text);
        text_view.setMark(start);
        text_view.deactivateMark();
        text_view.setCursor(start + text.len);
    }

    fn saveBuffer(context: *Context) !void {
        const text_view = view(context) orelse return;
        const file = text_view.file;
        if (!file.buffer.is_modified and file.disk_status != .deleted) return context.editor.showMessage("(No changes need to be saved)", .{});
        // Someone else wrote the file since: saving would overwrite that, so it takes a
        // second C-x C-s (or M-x reload-file to take theirs instead).
        if (file.disk_status == .changed and context.previous_command != &commands.save_buffer) {
            return context.editor.showMessage("{s} changed on disk: C-x C-s again to overwrite it, or M-x reload-file to take it", .{directory.lastPathComponent(file.path())});
        }
        try file.save();
        context.editor.projects.fileSaved(text_view.path());
        var path_buffer: [1024]u8 = undefined;
        const shown_path = directory.formatPathForDisplay(&path_buffer, text_view.path(), context.editor.home_path, false);
        context.editor.showMessage("Wrote {s}", .{shown_path});
    }

    /// M-x reload-file: the file as it is on disk now. Unsaved edits take a second
    /// reload-file to drop (and undo brings them back even then).
    fn reloadFile(context: *Context) !void {
        const text_view = view(context) orelse return;
        const file = text_view.file;
        const name = directory.lastPathComponent(file.path());
        if (file.path().len == 0) return context.editor.showMessage("Not a file on disk", .{});
        if (file.buffer.is_modified and context.previous_command != &commands.reload_file) {
            return context.editor.showMessage("{s} has unsaved edits: M-x reload-file again to drop them", .{name});
        }
        file.reload() catch |err| switch (err) {
            error.FileNotFound => return context.editor.showMessage("{s} isn't on disk", .{name}),
            else => return err,
        };
        context.editor.showMessage("Reloaded {s}", .{name});
    }

    /// C-x C-q: read-only (every edit says so instead) or editable again.
    fn readOnlyMode(context: *Context) !void {
        const text_view = view(context) orelse return;
        const buffer = &text_view.file.buffer;
        buffer.read_only = !buffer.read_only;
        context.editor.showMessage("{s}", .{if (buffer.read_only) "Read-only" else "Editable"});
    }

    fn undoCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        const continuing = context.previous_command == &undo;
        const cursor = text_view.file.buffer.undo(continuing) catch |err| switch (err) {
            error.NoFurtherUndoInformation => return context.editor.showMessage("No further undo information", .{}),
            else => return err,
        };
        text_view.setCursor(@min(cursor, text_view.file.buffer.length()));
        context.editor.showMessage("Undo", .{});
    }

    // ---- Structure (see structure.zig) ----

    /// The tree to move by, or null (having said so) without one.
    fn syntaxRootFor(context: *Context, text_view: *TextView) ?core.c.TSNode {
        return text_view.syntaxRoot() orelse {
            context.editor.showMessage("No syntax tree for this file: M-x install-grammar first", .{});
            return null;
        };
    }

    /// C-=
    fn expandRegion(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        if (!try text_view.expandSelection(root)) context.editor.showMessage("Everything's selected", .{});
    }

    /// C--
    fn contractRegion(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (!text_view.shrinkSelection()) context.editor.showMessage("Nothing to go back to: C-= first", .{});
    }

    /// Moves the cursor to `target` (if there is one), extending a Shift selection.
    fn moveByStructure(context: *Context, text_view: *TextView, target: ?usize, nothing_message: []const u8) void {
        const position = target orelse return context.editor.showMessage("{s}", .{nothing_message});
        handleShiftSelection(context, text_view);
        text_view.setCursor(position);
    }

    /// C-M-f
    fn forwardSexp(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        moveByStructure(context, text_view, structure.forward(root, text_view.file.buffer.contiguousText(), text_view.cursor()), "Nothing after this");
    }

    /// C-M-b
    fn backwardSexp(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        moveByStructure(context, text_view, structure.backward(root, text_view.file.buffer.contiguousText(), text_view.cursor()), "Nothing before this");
    }

    /// C-M-u
    fn backwardUpList(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        moveByStructure(context, text_view, structure.up(root, text_view.cursor()), "At the top");
    }

    /// C-M-d
    fn downList(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        moveByStructure(context, text_view, structure.down(root, text_view.file.buffer.contiguousText(), text_view.cursor()), "Nothing inside");
    }

    /// C-M-a
    fn beginningOfDefun(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        var arena = std.heap.ArenaAllocator.init(text_view.allocator);
        defer arena.deinit();
        const all = try text_view.functionRanges(arena.allocator(), root);
        moveByStructure(context, text_view, structure.previousFunction(all, text_view.cursor()), "No function before this");
    }

    /// C-M-e
    fn nextDefun(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        var arena = std.heap.ArenaAllocator.init(text_view.allocator);
        defer arena.deinit();
        const all = try text_view.functionRanges(arena.allocator(), root);
        moveByStructure(context, text_view, structure.nextFunction(all, text_view.cursor()), "No function after this");
    }

    /// C-M-h
    fn markDefun(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        var arena = std.heap.ArenaAllocator.init(text_view.allocator);
        defer arena.deinit();
        const all = try text_view.functionRanges(arena.allocator(), root);
        const function = structure.functionAround(all, text_view.cursor()) orelse return context.editor.showMessage("Not in a function", .{});
        text_view.selectRange(function);
    }

    /// C-c C-f
    fn foldToggle(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        if (try text_view.toggleFold(root) == .nothing_to_fold) context.editor.showMessage("Nothing here spans more than one line", .{});
    }

    /// C-c C-h
    fn foldOfKind(context: *Context) !void {
        const text_view = view(context) orelse return;
        const root = syntaxRootFor(context, text_view) orelse return;
        var arena = std.heap.ArenaAllocator.init(context.editor.allocator);
        defer arena.deinit();
        const counts = try text_view.foldCounts(arena.allocator(), root);
        const list = try FoldList.init(context.editor.allocator, counts);
        if (list.entries.len == 0) {
            var empty = list;
            empty.deinit();
            return context.editor.showMessage("Nothing here spans more than one line", .{});
        }
        try context.editor.openMinibuffer(.{ .fold_list = list });
    }

    /// C-c C-s
    fn unfoldAll_(context: *Context) !void {
        const text_view = view(context) orelse return;
        text_view.unfoldAll();
    }

    // ---- Incremental search ----

    /// C-c t: shows or hides the syntax tree panel.
    fn treesitExplore(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (text_view.tree_panel) |*panel| {
            panel.deinit();
            text_view.tree_panel = null;
            return;
        }
        if (text_view.file.syntax_tree == null) {
            return context.editor.showMessage("No syntax tree for this file: M-x install-grammar first", .{});
        }
        text_view.tree_panel = TreePanel.init(text_view.allocator);
    }

    /// C-s: the line search, starting from the selected text when there's a region.
    fn swiperCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        var seed_buffer: [256]u8 = undefined;
        var seed: []const u8 = "";
        if (text_view.activeRegion()) |region| {
            // The selection, searched for exactly (special characters escaped), up to the
            // end of its first line.
            const selected = try text_view.file.buffer.read(region.start, region.end);
            const first_line = selected[0 .. std.mem.indexOfScalar(u8, selected, '\n') orelse selected.len];
            seed = pattern_module.escape(&seed_buffer, first_line);
            text_view.deactivateMark();
        }
        try openLineSearch(context, text_view, seed);
    }

    /// M-s .: the line search for the word under the cursor, as a whole word.
    fn swiperThingAtPoint(context: *Context) !void {
        const text_view = view(context) orelse return;
        const buffer = &text_view.file.buffer;
        var start = text_view.cursor();
        var end = start;
        while (start > 0 and isWordCharacter(buffer.byteAt(start - 1))) start -= 1;
        while (end < buffer.length() and isWordCharacter(buffer.byteAt(end))) end += 1;
        if (end == start) return openLineSearch(context, text_view, "");
        var word_buffer: [200]u8 = undefined;
        const word = pattern_module.escape(&word_buffer, try buffer.read(start, end));
        var seed_buffer: [256]u8 = undefined;
        const seed = std.fmt.bufPrint(&seed_buffer, "\\b{s}\\b", .{word}) catch word;
        try openLineSearch(context, text_view, seed);
    }

    fn openLineSearch(context: *Context, text_view: *TextView, seed: []const u8) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        var search = try LineSearch.init(editor.allocator, text_view.file.buffer.contiguousText(), text_view.cursor());
        search.start_scroll = text_view.scroll.target_offset_in_points;
        search.kinds = @import("syntax_tree.zig").highlightText(editor.allocator, text_view.file.language, search.text);
        search.text_view = text_view;
        try editor.openMinibuffer(.{ .line_search = search });
        if (seed.len > 0) try editor.minibuffer.?.setInput(seed);
    }

    fn isearchForward(context: *Context) !void {
        try startOrRepeatSearch(context, .forward);
    }

    fn isearchBackward(context: *Context) !void {
        try startOrRepeatSearch(context, .backward);
    }

    /// The first C-s starts a search; another C-s finds the next match (and with nothing
    /// typed yet, searches for the last query again).
    fn startOrRepeatSearch(context: *Context, direction: Search.Direction) !void {
        const text_view = view(context) orelse return;
        const search = if (text_view.search) |*search| search else {
            text_view.search = .{ .direction = direction, .start_cursor = text_view.cursor() };
            return;
        };
        if (search.query_length == 0) {
            @memcpy(search.query_buffer[0..text_view.last_query_length], text_view.last_query_buffer[0..text_view.last_query_length]);
            search.query_length = text_view.last_query_length;
        }
        search.direction = direction;
        const from = if (search.match_start) |match_start| switch (direction) {
            .forward => match_start + 1,
            .backward => match_start -| 1,
        } else text_view.cursor();
        // Wrap around to the other end if the last search failed, like Emacs's second C-s.
        const wrapped_from = if (search.failing) switch (direction) {
            .forward => 0,
            .backward => text_view.file.buffer.length(),
        } else from;
        text_view.runSearch(wrapped_from, direction);
    }

    fn isearchPrintingChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        const search = if (text_view.search) |*search| search else return;
        const character = context.typed_character orelse return;
        if (search.query_length == Search.max_query_length) return;
        search.query_buffer[search.query_length] = character;
        search.query_length += 1;
        // Search again from the current match, so the match grows in place.
        const from = search.match_start orelse search.start_cursor;
        text_view.runSearch(if (search.direction == .backward) from + search.query_length else from, search.direction);
    }

    fn isearchDeleteChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        const search = if (text_view.search) |*search| search else return;
        if (search.query_length == 0) return;
        search.query_length -= 1;
        search.match_start = null;
        text_view.setCursor(search.start_cursor);
        text_view.runSearch(search.start_cursor, search.direction);
    }

    fn isearchExit(context: *Context) !void {
        const text_view = view(context) orelse return;
        endSearch(text_view);
    }

    /// Stops searching, staying where the search got to, and remembers the query.
    pub fn endSearch(text_view: *TextView) void {
        const search = text_view.search orelse return;
        if (search.query_length > 0) {
            @memcpy(text_view.last_query_buffer[0..search.query_length], search.query_buffer[0..search.query_length]);
            text_view.last_query_length = search.query_length;
        }
        text_view.search = null;
    }

    /// C-g while searching: back to where the search started.
    pub fn cancelSearch(text_view: *TextView) void {
        const start_cursor = (text_view.search orelse return).start_cursor;
        endSearch(text_view);
        text_view.setCursor(start_cursor);
    }
};

/// The text editing keys for a single line of text, like the minibuffer's input: the
/// keymap below without the keys that only make sense for a whole file (new lines,
/// moving between lines, paging, searching, saving, commenting).
pub const single_line_keymap = single_line: {
    @setEvalBranchQuota(20_000);
    const multi_line_only = [_]*const Command{
        &commands.newline_and_indent,  &commands.newline,           &commands.indent,
        &commands.next_line,           &commands.previous_line,     &commands.scroll_up,
        &commands.scroll_down,         &commands.forward_paragraph, &commands.backward_paragraph,
        &commands.recenter_top_bottom, &commands.goto_line,         &commands.comment_line,
        &commands.save_buffer,         &commands.isearch_forward,   &commands.isearch_backward,
        &commands.expand_region,       &commands.contract_region,   &commands.forward_sexp,
        &commands.backward_sexp,       &commands.backward_up_list,  &commands.down_list,
        &commands.beginning_of_defun,  &commands.next_defun,        &commands.mark_defun,
        &commands.fold_toggle,         &commands.fold,          &commands.unfold_all,
    };
    var bindings: [keymap.len]command.Binding = undefined;
    var count: usize = 0;
    for (keymap) |binding| {
        if (std.mem.indexOfScalar(*const Command, &multi_line_only, binding.command) != null) continue;
        bindings[count] = binding;
        count += 1;
    }
    break :single_line bindings[0..count].*;
};

pub const keymap = [_]command.Binding{
    bind("C-x C-q", &commands.read_only_mode),
    bind("RET", &commands.newline_and_indent),
    bind("C-j", &commands.newline),
    bind("C-k", &commands.kill_line),
    bind("M-d", &commands.kill_word),
    bind("M-DEL", &commands.backward_kill_word),
    bind("M-m", &commands.back_to_indentation),
    bind("M-}", &commands.forward_paragraph),
    bind("M-{", &commands.backward_paragraph),
    bind("M-<", &commands.beginning_of_buffer),
    bind("M->", &commands.end_of_buffer),
    bind("C-l", &commands.recenter_top_bottom),
    bind("M-g g", &commands.goto_line),
    bind("M-g M-g", &commands.goto_line),
    bind("M-;", &commands.comment_line),
    bind("C-x C-;", &commands.comment_line),
    bind("C-x h", &commands.mark_whole_buffer),
    bind("M-y", &commands.yank_pop),
    bind("TAB", &commands.indent),
    bind("DEL", &commands.delete_backward_char),
    bind("C-d", &commands.delete_char),
    bind("<delete>", &commands.delete_char),
    bind("C-f", &commands.forward_char),
    bind("<right>", &commands.forward_char),
    bind("C-b", &commands.backward_char),
    bind("<left>", &commands.backward_char),
    bind("M-f", &commands.forward_word),
    bind("M-<right>", &commands.forward_word),
    bind("M-b", &commands.backward_word),
    bind("M-<left>", &commands.backward_word),
    bind("C-n", &commands.next_line),
    bind("<down>", &commands.next_line),
    bind("C-p", &commands.previous_line),
    bind("<up>", &commands.previous_line),
    bind("C-a", &commands.move_beginning_of_line),
    bind("<home>", &commands.move_beginning_of_line),
    bind("C-e", &commands.move_end_of_line),
    bind("<end>", &commands.move_end_of_line),
    bind("C-v", &commands.scroll_up),
    bind("<next>", &commands.scroll_up),
    bind("M-v", &commands.scroll_down),
    bind("<prior>", &commands.scroll_down),
    bind("C-SPC", &commands.set_mark),
    bind("C-x C-x", &commands.exchange_point_and_mark),
    bind("C-w", &commands.kill_region),
    bind("M-w", &commands.kill_ring_save),
    bind("C-y", &commands.yank),
    bind("C-x C-s", &commands.save_buffer),
    bind("C-/", &commands.undo),
    bind("C-x u", &commands.undo),
    bind("C-s", &commands.swiper),
    bind("C-r", &commands.swiper),
    bind("M-s .", &commands.swiper_thing_at_point),
    bind("C-c t", &commands.treesit_explore),
    bind("C-=", &commands.expand_region),
    bind("C--", &commands.contract_region),
    bind("C-M-f", &commands.forward_sexp),
    bind("C-M-b", &commands.backward_sexp),
    bind("C-M-u", &commands.backward_up_list),
    bind("C-M-d", &commands.down_list),
    bind("C-M-a", &commands.beginning_of_defun),
    bind("C-M-e", &commands.next_defun),
    bind("C-M-h", &commands.mark_defun),
    bind("C-c C-f", &commands.fold_toggle),
    bind("C-c C-h", &commands.fold),
    bind("C-c C-s", &commands.unfold_all),
};

/// While searching. Keys not here (except typed characters) end the search, then do
/// their usual thing, like Emacs.
pub const search_keymap = [_]command.Binding{
    bind("C-s", &commands.isearch_forward),
    bind("C-r", &commands.isearch_backward),
    bind("RET", &commands.isearch_exit),
    bind("DEL", &commands.isearch_delete_char),
};

// ---- Helpers ----

/// What counts as part of a word, like Emacs: letters and digits (and any non-ASCII byte,
/// so accented letters count). Underscores and punctuation don't, so M-f stops at each
/// part of snake_case.
fn isWordCharacter(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 0x80;
}

/// M-f: skip anything that isn't a word, then to the end of the word after it.
fn endOfNextWord(buffer: *const Buffer, from: usize) usize {
    var position = from;
    while (position < buffer.length() and !isWordCharacter(buffer.byteAt(position))) position += 1;
    while (position < buffer.length() and isWordCharacter(buffer.byteAt(position))) position += 1;
    return position;
}

/// M-b: skip back over anything that isn't a word, then to the start of the word before it.
fn startOfPreviousWord(buffer: *const Buffer, from: usize) usize {
    var position = from;
    while (position > 0 and !isWordCharacter(buffer.byteAt(position - 1))) position -= 1;
    while (position > 0 and isWordCharacter(buffer.byteAt(position - 1))) position -= 1;
    return position;
}

fn isIndentation(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn indentationLength(text: []const u8) usize {
    var length: usize = 0;
    while (length < text.len and isIndentation(text[length])) length += 1;
    return length;
}

// ---- Paragraphs ----
// Like Emacs (in code, at least): a paragraph is a run of non-blank lines, and blank lines
// (empty, or only spaces) separate them.

fn isBlankLine(buffer: *const Buffer, line: usize) bool {
    for (buffer.lineStart(line)..buffer.lineEnd(line)) |position| {
        if (!isIndentation(buffer.byteAt(position)) and buffer.byteAt(position) != '\r') return false;
    }
    return true;
}

/// M-}: past any blank lines, then past the paragraph, to the start of the blank line
/// after it (or the end of the file).
fn endOfParagraph(buffer: *const Buffer, from: usize) usize {
    var line = buffer.lineOf(from);
    while (line < buffer.lineCount() and isBlankLine(buffer, line)) line += 1;
    while (line < buffer.lineCount() and !isBlankLine(buffer, line)) line += 1;
    return if (line < buffer.lineCount()) buffer.lineStart(line) else buffer.length();
}

/// M-{: back past any blank lines, then back past the paragraph, to the start of the blank
/// line before it (or the start of the file).
fn startOfParagraph(buffer: *const Buffer, from: usize) usize {
    var line = buffer.lineOf(from);
    // Already at the start of a blank line: look before it.
    if (from == buffer.lineStart(line) and isBlankLine(buffer, line) and line > 0) line -= 1;
    while (line > 0 and isBlankLine(buffer, line)) line -= 1;
    while (line > 0 and !isBlankLine(buffer, line)) line -= 1;
    return buffer.lineStart(line);
}

fn isContinuationByte(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

/// Smart case, like Emacs: a query with no capital letters matches any case.
fn caseSensitive(query: []const u8) bool {
    for (query) |character| {
        if (std.ascii.isUpper(character)) return true;
    }
    return false;
}

fn matchesAt(text: []const u8, query: []const u8, position: usize, case_sensitive: bool) bool {
    if (position + query.len > text.len) return false;
    const candidate = text[position..][0..query.len];
    return if (case_sensitive) std.mem.eql(u8, candidate, query) else std.ascii.eqlIgnoreCase(candidate, query);
}

// ---- Variables (see variables.zig) ----

pub const wrap_lines: Variable(bool) = .{ .name = "wrap-lines", .description = "Wrap long lines onto more rows, to fit the view", .default = false };
pub const line_numbers: Variable(bool) = .{ .name = "line-numbers", .description = "Line numbers down the left edge", .default = true };
pub const indent_guides: Variable(bool) = .{ .name = "indent-guides", .description = "A faint line at each indentation step", .default = true };
pub const highlight_folded_lines: Variable(bool) = .{ .name = "highlight-folded-lines", .description = "Tint folded lines, so you can see at a glance what's folded", .default = false };
pub const git_gutter: Variable(bool) = .{ .name = "git-gutter", .description = "Marks beside lines changed since they were staged (git add)", .default = true };
pub const sticky_lines: Variable(bool) = .{ .name = "sticky-lines", .description = "Pin the lines of the functions and blocks the top line is in along the top", .default = true };
/// What's folded as soon as a file's shown in a pane: any of C-c C-h's kinds. In
/// config.zon: `.@"fold-on-open" = .{ .imports, .comments }`.
pub const fold_on_open: Variable(std.EnumSet(structure.FoldKind)) = .{
    .name = "fold-on-open",
    .description = "What's folded as soon as a file's shown: imports, comments, ...",
    .default = .initEmpty(),
    .choices = .{
        .everything = "Every kind below",
        .functions = "Each function, down to its signature",
        .types = "Each class, struct, interface or enum",
        .comments = "Each comment over more than one line, down to its first",
        .imports = "Each block of imports, down to the first",
        .headings = "Markdown's sections, down to their headings",
    },
};
pub const focus_mode: Variable(bool) = .{ .name = "focus-mode", .description = "Mute everything but the function the cursor's in", .default = false };

/// The values of the whitespace variable: which spaces and tabs get a faint mark.
pub const WhitespaceMarks = enum { off, all, trailing, selection };
pub const whitespace: Variable(WhitespaceMarks) = .{
    .name = "whitespace",
    .description = "Which spaces and tabs get a faint mark",
    .default = .off,
    .choices = .{
        .off = "No marks",
        .all = "Every space and tab",
        .trailing = "Only at the ends of lines",
        .selection = "Only inside the selection",
    },
};

/// How wide git's marks are in the gutter.
const git_mark_width = 3;

/// Indent guides: one every this many columns (a tab counts as `core.Font.spaces_per_tab`).
const indent_columns = 4;
/// The most rows given guides in one frame, how far a blank line looks for a non-blank
/// one, and how far the cursor's block is followed each way.
const max_guide_rows = 1024;
/// How long a tab's arrow is in whitespace-mode (a tab is 4 spaces wide).
const tab_arrow_length = 10;
/// How far short of its row's top or bottom a guide stops, where it starts or ends.
const guide_end_gap = 4;
const max_blank_scan = 200;
const max_block_scan = 5000;

/// The indent guides of the rows on screen, worked out once a frame (see `indentGuides`).
/// A row at level n has n guides, at columns 0, 4, ..., 4(n - 1).
const IndentGuides = struct {
    first_row: usize,
    /// rows[i] is row first_row + i's guides.
    rows: []const RowGuides,

    /// The block of lines the cursor is in, whose guide is drawn brighter: its indent
    /// level and its first and last lines. Worked out by `activeBlock` when drawing.
    const Block = struct { level: u16, first_line: usize, last_line: usize };
    /// How many guides a row has (its line's level, blank lines resolved), and which of
    /// them is the bright one, if any.
    const RowGuides = struct { count: u16, active: ?u16 };

    /// A row's guides, and how many the rows above and below it have: a guide the next
    /// row doesn't have ends on this one. Off the top or bottom of the screen, guides
    /// carry on.
    const Neighbours = struct { guides: RowGuides, above: u16, below: u16 };

    fn forRow(self: IndentGuides, row: usize) ?Neighbours {
        if (row < self.first_row or row - self.first_row >= self.rows.len) return null;
        const at = row - self.first_row;
        const guides = self.rows[at];
        if (guides.count == 0) return null;
        return .{
            .guides = guides,
            .above = if (at > 0) self.rows[at - 1].count else std.math.maxInt(u16),
            .below = if (at + 1 < self.rows.len) self.rows[at + 1].count else std.math.maxInt(u16),
        };
    }
};

/// A line's leading whitespace in indent steps, or null if it's blank or all whitespace.
fn levelOfText(text: []const u8) ?u16 {
    var columns: usize = 0;
    for (text) |character| switch (character) {
        ' ' => columns += 1,
        '\t' => columns += core.Font.spaces_per_tab,
        '\r' => {},
        else => return @intCast(@min(columns / indent_columns, std.math.maxInt(u16))),
    };
    return null;
}

/// A colour `opacity` of the way from the background, solid (so pieces that overlap
/// don't show darker where they meet).
fn fadeTowardsBackground(color: core.Color, opacity: f32) core.Color {
    if (opacity >= 1) return color;
    const back = theme.background;
    return .{ back[0] + (color[0] - back[0]) * opacity, back[1] + (color[1] - back[1]) * opacity, back[2] + (color[2] - back[2]) * opacity, 1 };
}

fn markColor(region: ?Range, position: usize) core.Color {
    const range = region orelse return theme.whitespace_mark;
    return if (position >= range.start and position < range.end) theme.whitespace_mark_selected else theme.whitespace_mark;
}

/// A tab's arrow: short, centred in the tab, with a head at the right.
fn drawTabArrow(renderer: *core.Renderer, center: f32, y: f32, color: core.Color) void {
    const left = @round(center - tab_arrow_length / 2);
    const right = left + tab_arrow_length;
    renderer.drawLine(left, y, right, y, 1, color);
    renderer.drawLine(right - 3, y - 3, right, y, 1, color);
    renderer.drawLine(right - 3, y + 3, right, y, 1, color);
}

test "a line's indent level counts columns in steps of 4, a tab as 4" {
    try std.testing.expectEqual(@as(?u16, 0), levelOfText("fn a() {"));
    try std.testing.expectEqual(@as(?u16, 1), levelOfText("    x;"));
    try std.testing.expectEqual(@as(?u16, 1), levelOfText("      x;")); // 6 columns: a step and a half
    try std.testing.expectEqual(@as(?u16, 2), levelOfText("\t    x;"));
    try std.testing.expectEqual(@as(?u16, null), levelOfText("    "));
    try std.testing.expectEqual(@as(?u16, null), levelOfText(""));
}

test "a blank line takes the deeper of its neighbours, and the cursor's block is found" {
    const text =
        \\fn a() {
        \\    if (b) {
        \\        x();
        \\
        \\        y();
        \\    }
        \\
        \\}
    ;
    var file = try FileBuffer.initWithText(std.testing.allocator, text);
    defer file.deinit();
    var view = try TextView.init(std.testing.allocator, &file, undefined);
    defer view.deinit();
    try std.testing.expectEqual(2, view.resolvedLevel(3)); // between x() and y()
    try std.testing.expectEqual(1, view.resolvedLevel(6)); // between } and }
    // The cursor on x(): the block is x() to y(), at level 2.
    view.setCursor(file.buffer.lineStart(2));
    const block = view.activeBlock().?;
    try std.testing.expectEqual(2, block.level);
    try std.testing.expectEqual(2, block.first_line);
    try std.testing.expectEqual(4, block.last_line);
    // On `if (b) {`, the block below it.
    view.setCursor(file.buffer.lineStart(1));
    try std.testing.expectEqual(2, view.activeBlock().?.level);
    // On `fn a() {`: the function's body, level 1, down to the blank line before `}`.
    view.setCursor(0);
    const body = view.activeBlock().?;
    try std.testing.expectEqual(1, body.level);
    try std.testing.expectEqual(1, body.first_line);
    try std.testing.expectEqual(6, body.last_line);
}

/// The most copies of the selection painted in one frame, and the longest selection looked for.
const max_occurrences = 256;
const max_occurrence_length = 200;

/// Text selected in one pane, whose copies light up in every pane on screen.
pub const SelectedText = struct {
    bytes: [max_occurrence_length]u8 = undefined,
    length: usize,
    /// It's a whole word, so only whole words match.
    whole_word: bool,
    /// The view it's selected in, and where: that copy is the selection itself.
    source: *const TextView,
    start: usize,

    pub fn text(self: *const SelectedText) []const u8 {
        return self.bytes[0..self.length];
    }
};

fn isNameCharacter(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_';
}

/// Whether the selection is a whole word: all name characters, with none just outside it.
fn isWholeWord(buffer: *Buffer, region: Range) bool {
    const before_start = if (region.start > 0) region.start - 1 else region.start;
    const after_end = @min(region.end + 1, buffer.length());
    const around = buffer.read(before_start, after_end) catch return false;
    const inner_start = region.start - before_start;
    const inner = around[inner_start..][0 .. region.end - region.start];
    for (inner) |character| if (!isNameCharacter(character)) return false;
    return hasWordEdges(around, inner_start, inner.len);
}

/// Whether text[at..at + length] has no name character just before or just after it.
fn hasWordEdges(text: []const u8, at: usize, length: usize) bool {
    if (at > 0 and isNameCharacter(text[at - 1])) return false;
    const end = at + length;
    return end >= text.len or !isNameCharacter(text[end]);
}

test "a selected word only matches whole words" {
    try std.testing.expect(hasWordEdges("a draw(b)", 2, 4));
    try std.testing.expect(!hasWordEdges("drawRect(b)", 0, 4));
    try std.testing.expect(!hasWordEdges("redraw", 2, 4));
    try std.testing.expect(hasWordEdges("draw", 0, 4));
}

test "the selection's copies are found, but not the selection itself" {
    var file = try FileBuffer.initWithText(std.testing.allocator, "const draw = 1;\ndraw(drawRect, draw);\n");
    defer file.deinit();
    var view = try TextView.init(std.testing.allocator, &file, undefined);
    defer view.deinit();
    var other = try TextView.init(std.testing.allocator, &file, undefined);
    defer other.deinit();
    var out: [8]Range = undefined;
    const all: Range = .{ .start = 0, .end = file.buffer.length() };
    // "draw" in the first line: the two whole-word copies on the second, not drawRect.
    view.setMark(6);
    view.mark_active = true;
    view.setCursor(10);
    const word = view.selectedText().?;
    try std.testing.expect(word.whole_word);
    const copies = view.findCopies(&word, all, &out);
    try std.testing.expectEqual(2, copies.len);
    try std.testing.expectEqual(16, copies[0].start);
    try std.testing.expectEqual(31, copies[1].start);
    // In another pane, the selected copy counts too.
    try std.testing.expectEqual(3, other.findCopies(&word, all, &out).len);
    // "dra" isn't a whole word, so it matches inside drawRect too.
    view.setCursor(9);
    try std.testing.expectEqual(3, view.findCopies(&view.selectedText().?, all, &out).len);
    // Across a line break: nothing.
    view.setCursor(20);
    try std.testing.expectEqual(null, view.selectedText());
}

/// The first match starting at or after `from`.
fn findForward(text: []const u8, query: []const u8, from: usize) ?usize {
    const case_sensitive = caseSensitive(query);
    var position = from;
    while (position + query.len <= text.len) : (position += 1) {
        if (matchesAt(text, query, position, case_sensitive)) return position;
    }
    return null;
}

/// The last match ending at or before `before`.
fn findBackward(text: []const u8, query: []const u8, before: usize) ?usize {
    const case_sensitive = caseSensitive(query);
    if (query.len > text.len) return null;
    var position = @min(before, text.len) -| query.len;
    while (true) : (position -= 1) {
        if (matchesAt(text, query, position, case_sensitive)) return position;
        if (position == 0) return null;
    }
}

/// Draws a row given each byte's colour (from a syntax tree): one piece of text per run
/// of bytes with the same colour.
pub fn drawRowWithKinds(renderer: *core.Renderer, font: *const core.Font, layout: RowLayout, kinds: []const syntax.TokenKind, x: f32, y: f32) void {
    var run_start: usize = 0;
    while (run_start < layout.text.len) {
        var run_end = run_start + 1;
        while (run_end < layout.text.len and kinds[run_end] == kinds[run_start]) run_end += 1;
        renderer.drawText(font, layout.text[run_start..run_end], x + layout.x_offsets[run_start], y, colorFor(kinds[run_start]));
        run_start = run_end;
    }
}

pub fn colorFor(kind: syntax.TokenKind) core.Color {
    return switch (kind) {
        .plain, .number => theme.text,
        .keyword => theme.syntax_keyword,
        .type => theme.syntax_type,
        .builtin => theme.syntax_builtin,
        .string => theme.syntax_string,
        .constant => theme.syntax_constant,
        .comment => theme.syntax_comment,
        .function_name => theme.syntax_function_name,
        .variable_name => theme.syntax_variable_name,
    };
}

test "word movement" {
    var buffer = try Buffer.initWithText(std.testing.allocator, "const snake_case = foo(42);");
    defer buffer.deinit();
    // M-f from the start: "const", then "snake", "case", "foo", "42", then the end.
    var position: usize = 0;
    const word_ends = [_]usize{ 5, 11, 16, 22, 25, 27 };
    for (word_ends) |expected| {
        position = endOfNextWord(&buffer, position);
        try std.testing.expectEqual(expected, position);
    }
    // M-b back again lands on each word's start.
    const word_starts = [_]usize{ 23, 19, 12, 6, 0, 0 };
    for (word_starts) |expected| {
        position = startOfPreviousWord(&buffer, position);
        try std.testing.expectEqual(expected, position);
    }
}

test "paragraph movement" {
    // Lines: 0 "a", 1 "b", 2 "", 3 "c", 4 "  ", 5 "d", 6 "e"
    var buffer = try Buffer.initWithText(std.testing.allocator, "a\nb\n\nc\n  \nd\ne");
    defer buffer.deinit();
    // M-} from the top: the blank line 2, then the blank line 4, then the end.
    var position: usize = 0;
    position = endOfParagraph(&buffer, position);
    try std.testing.expectEqual(buffer.lineStart(2), position);
    position = endOfParagraph(&buffer, position);
    try std.testing.expectEqual(buffer.lineStart(4), position);
    position = endOfParagraph(&buffer, position);
    try std.testing.expectEqual(buffer.length(), position);
    // M-{ back: the blank line 4, then 2, then the start.
    position = startOfParagraph(&buffer, position);
    try std.testing.expectEqual(buffer.lineStart(4), position);
    position = startOfParagraph(&buffer, position);
    try std.testing.expectEqual(buffer.lineStart(2), position);
    position = startOfParagraph(&buffer, position);
    try std.testing.expectEqual(0, position);
}

test "search, forward and backward, with smart case" {
    try std.testing.expectEqual(@as(?usize, 4), findForward("one two one", "two", 0));
    try std.testing.expectEqual(@as(?usize, 8), findForward("one two one", "one", 1));
    try std.testing.expectEqual(@as(?usize, 0), findBackward("one two one", "one", 7));
    try std.testing.expectEqual(@as(?usize, null), findForward("one two", "Two", 0));
    try std.testing.expectEqual(@as(?usize, 4), findForward("one Two", "two", 0));
}

test "rows break after the last space that fits" {
    // Every byte one point wide: "hello world foo" in rows 8 wide.
    const text = "hello world foo";
    var x_offsets: [text.len + 1]f32 = undefined;
    for (&x_offsets, 0..) |*x, index| x.* = @floatFromInt(index);
    try std.testing.expectEqual(6, Rows.breakPoint(text, &x_offsets, 0, 8)); // "hello " | "world foo"
    try std.testing.expectEqual(12, Rows.breakPoint(text, &x_offsets, 6, 14)); // "world " | "foo"
    // A word longer than the row is split where it stops fitting.
    try std.testing.expectEqual(4, Rows.breakPoint("abcdefgh", &x_offsets, 0, 4));
    // Spaces at the edge hang off it rather than starting the next row.
    try std.testing.expectEqual(8, Rows.breakPoint("abcde   fgh", &x_offsets, 0, 5));
}

test "every TextView field is saved in a session, or deliberately left out" {
    session.expectEveryFieldDecided(TextView, &.{ "cursor_marker", "mark_marker", "mark_is_set", "scroll", "horizontal_scroll" }, &.{
        // What it's a view of, and how it draws: set up again when it's made.
        "allocator",
        "file",
        "font",
        "overlay_width",
        "last_area",
        "variables",
        "focus",
        // Worked out again as it's drawn.
        "layout_text",
        "layout_x_offsets",
        "rows",
        "flash",
        // Where things were drawn, and C-='s steps: only for the moment.
        "fold_markers",
        "fold_chevron",
        "minimap_lines",
        "minimap_bands",
        "expansions",
        "last_expansion",
        "sticky_lines",
        "sticky_line_count",
        // Folds aren't kept in a session (yet).
        "folds",
        "folds_version",
        "folds_on_open_pending",
        "gutter_width",
        "wrap_width",
        "widest_row",
        "scrolls_sideways",
        "visible_height_in_points",
        "cursor_moved",
        "scrollbar",
        "horizontal_scrollbar",
        // Only for the moment: a drag, a region being shift-selected, C-n's column,
        // C-l's cycle, a search going on, the syntax tree panel.
        "drag",
        "mark_active",
        "mark_is_temporary",
        "goal_x",
        "recenter_position",
        "search",
        "search_preview",
        "last_query_buffer",
        "last_query_length",
        "tree_panel",
    });
}
