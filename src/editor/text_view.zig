//! A text view: a buffer on screen with a cursor, for editing. (Emacs calls this a
//! window showing a buffer.) Zig files get syntax highlighting. Also holds incremental
//! search (C-s / C-r), which moves this view's cursor.

const std = @import("std");
const kit = @import("kit");
const minimap = @import("minimap.zig");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const pattern_module = @import("pattern.zig");
const LineSearch = @import("line_search.zig").LineSearch;
const SyntaxTree = @import("syntax_tree.zig").SyntaxTree;
const grammars = @import("grammars.zig");
const TreePanel = @import("tree_panel.zig").TreePanel;
const directory = @import("directory.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const buffer_module = @import("buffer.zig");
const Buffer = buffer_module.Buffer;
const Marker = buffer_module.Marker;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;
const CursorLook = @import("editor.zig").CursorLook;

pub const TextView = struct {
    allocator: std.mem.Allocator,
    buffer: Buffer,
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
    font: *const kit.Font,
    /// How far across C-n and C-p try to keep the cursor, so moving through a short line
    /// doesn't lose its place. A distance, not a column, so it works in any font.
    goal_x: f32 = 0,
    /// Room for laying out one row (see `layoutRow`).
    layout_text: std.ArrayList(u8) = .empty,
    layout_x_offsets: std.ArrayList(f32) = .empty,
    /// A mouse drag in progress (selecting text).
    drag: ?Drag = null,
    scroll: kit.Scroll = .{},
    scrollbar: Scrollbar = .{},
    /// How wide an overlay over the right edge is (the minimap), which takes the
    /// scrollbar's place and its clicks. 0: none, so the scrollbar shows.
    overlay_width: f32 = 0,
    /// Set when the cursor moves, so the next draw scrolls it into view.
    cursor_moved: bool = false,
    /// From the last draw, for paging with C-v and M-v.
    visible_height_in_points: f32 = 0,
    /// Which language to highlight the file as (from its extension).
    language: syntax.Language,
    /// The file's syntax tree, when its language's grammar is installed (see
    /// grammars.zig). It colours the file; without one, the hand-written highlighter does.
    syntax_tree: ?SyntaxTree = null,
    /// The syntax tree, shown in a panel beside the file (C-c t), when it's open.
    tree_panel: ?TreePanel = null,
    /// What starts a line comment in this file's language, for M-;.
    comment_prefix: []const u8,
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

    pub fn open(allocator: std.mem.Allocator, file_path: []const u8, font: *const kit.Font) !TextView {
        var buffer = try Buffer.initFromFile(allocator, file_path);
        errdefer buffer.deinit();
        const cursor_marker = try buffer.addMarker(0);
        const mark_marker = try buffer.addMarker(0);
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .cursor_marker = cursor_marker,
            .mark_marker = mark_marker,
            .font = font,
            .language = syntax.Language.forPath(file_path),
            .comment_prefix = commentPrefixFor(file_path),
        };
    }

    /// A text view of `text` that isn't a file, like the minibuffer's input.
    pub fn initWithText(allocator: std.mem.Allocator, text: []const u8, font: *const kit.Font) !TextView {
        var buffer = try Buffer.initWithText(allocator, text);
        errdefer buffer.deinit();
        const cursor_marker = try buffer.addMarker(text.len);
        const mark_marker = try buffer.addMarker(0);
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .cursor_marker = cursor_marker,
            .mark_marker = mark_marker,
            .font = font,
            .language = .plain,
            .comment_prefix = "//",
        };
    }

    /// M-g g: jumps to a line (counting from 1), leaving the mark where you were so
    /// C-x C-x jumps back, and puts the line in the middle of the view.
    pub fn goToLine(self: *TextView, line_number: usize) void {
        self.setMark(self.cursor());
        self.deactivateMark();
        const line = @min(line_number -| 1, self.buffer.lineCount() - 1);
        self.setCursor(self.buffer.lineStart(line));
        self.scrollLineTo(line, .middle);
    }

    /// Scrolls so `line` is in the middle, at the top or at the bottom of the view.
    fn scrollLineTo(self: *TextView, line: usize, position: @TypeOf(self.recenter_position)) void {
        const row = self.rowOfPosition(self.buffer.lineStart(line));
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

    /// Starts keeping a syntax tree with `grammar`, which then colours the file.
    pub fn useGrammar(self: *TextView, grammar: *const grammars.Grammar) void {
        if (self.syntax_tree != null) return;
        self.syntax_tree = SyntaxTree.init(self.allocator, grammar) catch return;
        self.buffer.records_syntax_edits = true;
        self.buffer.syntax_edits.clearRetainingCapacity();
    }

    pub fn deinit(self: *TextView) void {
        if (self.tree_panel) |*panel| panel.deinit();
        if (self.syntax_tree) |*tree| tree.deinit();
        self.buffer.deinit();
        self.layout_text.deinit(self.allocator);
        self.layout_x_offsets.deinit(self.allocator);
    }

    pub fn path(self: *const TextView) []const u8 {
        return self.buffer.file_path orelse "";
    }

    // ---- Cursor positions ----

    pub fn cursor(self: *const TextView) usize {
        return self.buffer.markerPosition(self.cursor_marker);
    }

    pub fn setCursor(self: *TextView, position: usize) void {
        self.buffer.setMarker(self.cursor_marker, position);
        self.cursor_moved = true;
    }

    /// Types `text` at the cursor, leaving the cursor after it.
    pub fn insertAtCursor(self: *TextView, text: []const u8) !void {
        try self.buffer.replace(self.cursor(), self.cursor(), text);
        self.setCursor(self.cursor() + text.len);
    }

    /// Replaces all the text, leaving the cursor at the end and no region.
    pub fn replaceAllText(self: *TextView, text: []const u8) !void {
        try self.buffer.replace(0, self.buffer.length(), text);
        self.setCursor(self.buffer.length());
        self.deactivateMark();
    }

    /// The position after the character at `position`, stepping over a whole UTF-8 character.
    fn nextCharacter(self: *const TextView, position: usize) usize {
        var next = @min(position + 1, self.buffer.length());
        while (next < self.buffer.length() and isContinuationByte(self.buffer.byteAt(next))) next += 1;
        return next;
    }

    fn previousCharacter(self: *const TextView, position: usize) usize {
        var previous = position -| 1;
        while (previous > 0 and isContinuationByte(self.buffer.byteAt(previous))) previous -= 1;
        return previous;
    }

    // ---- Rows ----
    // The text is drawn as screen rows. Without wrapping (for now) each buffer line is one
    // row, all the font's line height. Everything that turns rows into heights or heights
    // into rows goes through these few functions, so wrapping, or lines of different
    // heights, only has to change them. Heights are in content coordinates: 0 is the top
    // of the content, before scrolling.

    fn lineHeight(self: *const TextView) f32 {
        return self.font.line_height_in_points;
    }

    fn rowCount(self: *const TextView) usize {
        return self.buffer.lineCount();
    }

    fn rowTop(self: *const TextView, row: usize) f32 {
        return theme.top_padding + @as(f32, @floatFromInt(row)) * self.lineHeight();
    }

    fn rowHeight(self: *const TextView, row: usize) f32 {
        _ = row;
        return self.lineHeight();
    }

    /// The row at a height (rows above or below the text clamp to the first or last).
    fn rowAt(self: *const TextView, content_y: f32) usize {
        const row_float = (content_y - theme.top_padding) / self.lineHeight();
        if (row_float <= 0) return 0;
        return @min(@as(usize, @intFromFloat(row_float)), self.rowCount() - 1);
    }

    /// The row a text position is drawn in.
    fn rowOfPosition(self: *const TextView, position: usize) usize {
        return self.buffer.lineOf(position);
    }

    /// The text a row shows, as buffer positions [start, end), not including a line break.
    fn rowRange(self: *const TextView, row: usize) Range {
        return .{ .start = self.buffer.lineStart(row), .end = self.buffer.lineEnd(row) };
    }

    fn contentHeight(self: *const TextView) f32 {
        return self.rowTop(self.rowCount()) + theme.top_padding;
    }

    /// What the minimap shows for this file, and which part of it is on screen.
    pub fn minimapColumn(self: *TextView, minimap_font: *const kit.Font) minimap.Column {
        const line_height = self.lineHeight();
        return .{
            .lines = .{ .text_and_line_starts = .{ .text = self.buffer.contiguousText(), .line_starts = self.buffer.line_starts.items } },
            .language = self.language,
            .font = minimap_font,
            .view_first_line = (self.scroll.offset_in_points - theme.top_padding) / line_height,
            .view_line_count = self.visible_height_in_points / line_height,
        };
    }

    /// Scrolls (gliding) so `line` is in the middle of the view. For the minimap.
    pub fn centerOnLine(self: *TextView, line: f32) void {
        self.scroll.target_offset_in_points = theme.top_padding + line * self.lineHeight() - self.visible_height_in_points / 2;
    }

    /// Lays out one row with the font: its text, and where each byte of it is drawn. Valid
    /// until the next call. Drawing, the cursor, highlights and mouse clicks all use this,
    /// so they always agree with each other, whatever the font.
    fn layoutRow(self: *TextView, row: usize) !RowLayout {
        const range = self.rowRange(row);
        const text = std.mem.trimEnd(u8, try self.buffer.read(range.start, range.end), "\r");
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
        while (position > layout.start and position < self.buffer.length() and isContinuationByte(self.buffer.byteAt(position))) position -= 1;
        return position;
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
        const mark = self.buffer.markerPosition(self.mark_marker);
        return .{ .start = @min(mark, self.cursor()), .end = @max(mark, self.cursor()) };
    }

    pub fn setMark(self: *TextView, position: usize) void {
        self.buffer.setMarker(self.mark_marker, position);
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
        const text = self.buffer.contiguousText();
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

    /// For the echo area: "I-search: foo", "Failing I-search backward: foo".
    pub fn searchPromptLabel(self: *const TextView) ?[]const u8 {
        const search = self.search orelse return null;
        return switch (search.direction) {
            .forward => if (search.failing) "Failing I-search: " else "I-search: ",
            .backward => if (search.failing) "Failing I-search backward: " else "I-search backward: ",
        };
    }

    pub fn searchPromptQuery(self: *const TextView) []const u8 {
        return self.searchQuery();
    }

    // ---- Drawing ----

    /// Draws the visible rows, and handles the mouse over them. Returns whether the text
    /// was clicked (the editor then closes the minibuffer, if it's open).
    pub fn draw(
        self: *TextView,
        renderer: *kit.Renderer,
        area: kit.Rect,
        scroll_delta_in_points: f32,
        seconds_since_last_frame: f32,
        mouse: kit.Mouse,
        cursor_look: CursorLook,
    ) bool {
        self.visible_height_in_points = area.height;
        const content_height = self.contentHeight();

        // The scrollbar gets the mouse first; then the text.
        if (self.overlay_width == 0) self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        const clicked = if (self.scrollbar.isDragging()) false else self.handleMouse(mouse, area, content_height) catch false;

        if (self.cursor_moved) {
            // Keep a row of context above and below the cursor. (While dragging past the
            // top or bottom edge, this is also what scrolls the view along.)
            const row = self.rowOfPosition(self.cursor());
            self.scroll.keepInView(self.rowTop(row) - self.rowHeight(row), 3 * self.rowHeight(row), area.height);
            self.cursor_moved = false;
        }
        self.scroll.update(scroll_delta_in_points, @max(0, content_height - area.height), seconds_since_last_frame);
        const offset = self.scroll.offset_in_points;

        // Only the rows that can be on screen.
        const first_row = self.rowAt(offset);
        const last_row = self.rowAt(offset + area.height);
        const region = self.activeRegion();
        // With a syntax tree: bring it up to date, then the colour of every byte on screen.
        var visible_kinds: []const syntax.TokenKind = &.{};
        var kinds_start: usize = 0;
        if (self.syntax_tree) |*tree| {
            tree.update(&self.buffer);
            kinds_start = self.rowRange(first_row).start;
            visible_kinds = tree.highlight(&self.buffer, kinds_start, self.rowRange(last_row).end);
        }
        for (first_row..last_row + 1) |row| {
            const layout = self.layoutRow(row) catch continue;
            const row_y = area.y + self.rowTop(row) - offset;
            const row_height = self.rowHeight(row);
            // With the tree panel open: the node the cursor is in, faintly.
            if (self.tree_panel) |*panel| if (panel.cursorNodeRange()) |node| {
                drawRangeOnRow(renderer, .{ .start = node.start, .end = node.end }, layout, self.rowRange(row).end, row_y, row_height, area, theme.hover_background);
            };
            if (region) |range| drawRegionOnRow(renderer, range, layout, self.rowRange(row).end, row_y, row_height, area);
            if (self.search != null) self.drawSearchMatches(renderer, layout, row_y, row_height);
            if (self.search_preview) |preview| drawPreviewMatches(renderer, preview, layout, row_y, row_height);
            if (visible_kinds.len > 0 and layout.start >= kinds_start and layout.start - kinds_start + layout.text.len <= visible_kinds.len) {
                drawRowWithKinds(renderer, self.font, layout, visible_kinds[layout.start - kinds_start ..][0..layout.text.len], theme.side_padding, row_y);
            } else {
                drawHighlightedRow(renderer, self.font, self.language, layout, theme.side_padding, row_y);
            }
        }

        self.drawCursor(renderer, area, cursor_look);
        if (self.overlay_width == 0) self.scrollbar.draw(renderer, area, content_height, offset);
        return clicked;
    }

    /// A block over the character at the cursor, like Emacs. When solid, the character is
    /// drawn again in the background colour so it shows through.
    fn drawCursor(self: *TextView, renderer: *kit.Renderer, area: kit.Rect, cursor_look: CursorLook) void {
        const position = self.cursor();
        const row = self.rowOfPosition(position);
        const layout = self.layoutRow(row) catch return;
        const index = @min(position - layout.start, layout.text.len);
        // As wide as the character under it; at the end of a line, as wide as a space.
        const character_width = layout.x_offsets[@min(index + 1, layout.text.len)] - layout.x_offsets[index];
        const width = if (character_width > 0) character_width else self.font.measureLineWidth(" ");
        const x = theme.side_padding + layout.x_offsets[index];
        const y = area.y + self.rowTop(row) - self.scroll.offset_in_points;
        const block: kit.Rect = .{ .x = x, .y = y, .width = width, .height = self.rowHeight(row) };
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
    fn drawPreviewMatches(renderer: *kit.Renderer, preview: SearchPreview, layout: RowLayout, y: f32, row_height: f32) void {
        const pattern = preview.pattern orelse return;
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
            renderer.drawRect(.{ .x = theme.side_padding + left, .y = y, .width = right - left, .height = row_height }, .{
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
            self.scrollLineTo(self.buffer.lineOf(position), .middle);
        }
    }

    /// Where RET in a line search leaves you: at the match, with the mark where the search
    /// started (so C-x C-x jumps back).
    pub fn goToPosition(self: *TextView, position: usize) void {
        self.setMark(self.cursor());
        self.deactivateMark();
        self.showSearchPosition(position);
    }

    /// Every match of the search on this row gets a background; the current one stands out.
    fn drawSearchMatches(self: *const TextView, renderer: *kit.Renderer, layout: RowLayout, y: f32, row_height: f32) void {
        const search = self.search orelse return;
        const query = search.query_buffer[0..search.query_length];
        if (query.len == 0) return;
        var from: usize = 0;
        while (findForward(layout.text, query, from)) |match_in_row| : (from = match_in_row + 1) {
            const is_current = search.match_start == layout.start + match_in_row;
            const left = layout.x_offsets[match_in_row];
            const right = layout.x_offsets[match_in_row + query.len];
            renderer.drawRect(.{ .x = theme.side_padding + left, .y = y, .width = right - left, .height = row_height }, .{
                .fill_color = if (is_current) theme.search_current_match else theme.search_other_match,
            });
        }
    }

    // ---- Mouse ----
    // Clicking and dragging aren't commands: they're continuous input, handled right here
    // (like the scrollbar). They move the cursor and the mark, so a mouse selection is an
    // ordinary region: C-w, M-w, DEL and M-; all work on it.

    fn isInTextArea(self: *const TextView, mouse: kit.Mouse, area: kit.Rect, content_height: f32) bool {
        const scrollbar_width: f32 = if (self.overlay_width > 0) self.overlay_width else if (content_height > area.height) theme.scrollbar_width else 0;
        return mouse.x_in_points >= area.x and mouse.x_in_points < area.x + area.width - scrollbar_width and
            mouse.y_in_points >= area.y and mouse.y_in_points < area.y + area.height;
    }

    /// Whether the I-beam pointer should show (the mouse is over the text).
    pub fn wantsTextPointer(self: *const TextView, mouse: kit.Mouse, area: kit.Rect) bool {
        return self.isInTextArea(mouse, area, self.contentHeight());
    }

    /// The text position under the mouse: find the row from the height, then the character
    /// in that row from the row's layout. Outside the text, it clamps to the nearest row
    /// and the row's ends.
    fn positionUnderMouse(self: *TextView, mouse: kit.Mouse, area: kit.Rect) usize {
        const row = self.rowAt(mouse.y_in_points - area.y + self.scroll.offset_in_points);
        return self.positionAtX(row, mouse.x_in_points - area.x - theme.side_padding);
    }

    /// Press: a click places the cursor (and the mark, for dragging); a double click selects
    /// a word, a triple click a line; Shift+click extends from the cursor. Held: the
    /// selection follows the mouse, by characters, words or lines. Released: done.
    fn handleMouse(self: *TextView, mouse: kit.Mouse, area: kit.Rect, content_height: f32) !bool {
        var clicked = false;
        if (mouse.left_button_was_pressed and self.isInTextArea(mouse, area, content_height)) {
            clicked = true;
            const position = self.positionUnderMouse(mouse, area);
            if (mouse.shift_held) {
                if (!self.mark_active) self.setMark(self.cursor());
                const mark = self.buffer.markerPosition(self.mark_marker);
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
                self.mark_active = self.cursor() != self.buffer.markerPosition(self.mark_marker);
            }
        }
        return clicked;
    }

    /// The character, word or line at a position, as a range.
    fn unitAround(self: *const TextView, position: usize, unit: Drag.Unit) Range {
        const buffer = &self.buffer;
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
    const Unit = enum { character, word, line };
};

/// Incremental search state, like Emacs's isearch: each typed character searches again.
pub const Range = struct { start: usize, end: usize };

pub const SearchPreview = struct {
    /// Null while nothing (or an invalid regex) is typed.
    pattern: ?*const pattern_module.Pattern,
    current: ?Range,
};

/// The region's background on one row. A row whose line break is in the region is
/// highlighted to the window's edge, like Emacs.
fn drawRegionOnRow(renderer: *kit.Renderer, region: Range, layout: RowLayout, row_end: usize, y: f32, row_height: f32, area: kit.Rect) void {
    drawRangeOnRow(renderer, region, layout, row_end, y, row_height, area, theme.region);
}

/// A background behind the part of `range` on this row (to the window's edge when the
/// range carries on past the end of the line).
fn drawRangeOnRow(renderer: *kit.Renderer, region: Range, layout: RowLayout, row_end: usize, y: f32, row_height: f32, area: kit.Rect, color: kit.Color) void {
    if (region.end <= layout.start or region.start > row_end or region.start == region.end) return;
    const left = theme.side_padding + layout.xOf(@max(region.start, layout.start));
    const includes_line_break = region.end > row_end;
    const right = if (includes_line_break) area.x + area.width else theme.side_padding + layout.xOf(@min(region.end, row_end));
    if (right <= left) return;
    renderer.drawRect(.{ .x = left, .y = y, .width = right - left, .height = row_height }, .{ .fill_color = color });
}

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
    pub const Direction = enum { forward, backward };
};

// ---- Commands ----

pub const commands = struct {
    pub const self_insert = Command{ .name = "self-insert-command", .description = "Insert the typed character", .run = selfInsert, .in_m_x = false };
    pub const newline = Command{ .name = "newline", .description = "Insert a line break", .run = newlineCommand };
    pub const indent = Command{ .name = "indent-for-tab-command", .description = "Insert 4 spaces", .run = indentCommand };
    pub const delete_backward_char = Command{ .name = "delete-backward-char", .description = "Delete the character before the cursor", .run = deleteBackwardChar };
    pub const delete_char = Command{ .name = "delete-char", .description = "Delete the character at the cursor", .run = deleteChar };
    pub const forward_char = Command{ .name = "forward-char", .description = "Move right one character", .run = forwardChar };
    pub const backward_char = Command{ .name = "backward-char", .description = "Move left one character", .run = backwardChar };
    pub const kill_line = Command{ .name = "kill-line", .description = "Cut to the end of the line (or the line break)", .run = killLine };
    pub const kill_word = Command{ .name = "kill-word", .description = "Cut to the end of the word", .run = killWord };
    pub const backward_kill_word = Command{ .name = "backward-kill-word", .description = "Cut back to the start of the word", .run = backwardKillWord };
    pub const forward_paragraph = Command{ .name = "forward-paragraph", .description = "Move to the blank line after this paragraph", .run = forwardParagraph };
    pub const backward_paragraph = Command{ .name = "backward-paragraph", .description = "Move to the blank line before this paragraph", .run = backwardParagraph };
    pub const back_to_indentation = Command{ .name = "back-to-indentation", .description = "Move to the first non-space character on the line", .run = backToIndentation };
    pub const beginning_of_buffer = Command{ .name = "beginning-of-buffer", .description = "Move to the start of the file (setting the mark)", .run = beginningOfBuffer };
    pub const end_of_buffer = Command{ .name = "end-of-buffer", .description = "Move to the end of the file (setting the mark)", .run = endOfBuffer };
    pub const recenter_top_bottom = Command{ .name = "recenter-top-bottom", .description = "Scroll the cursor's line to the middle, then top, then bottom", .run = recenterTopBottom };
    pub const goto_line = Command{ .name = "goto-line", .description = "Jump to a line number", .run = gotoLine };
    pub const newline_and_indent = Command{ .name = "newline-and-indent", .description = "Start a new line, keeping the indentation", .run = newlineAndIndent };
    pub const comment_line = Command{ .name = "comment-line", .description = "Comment or uncomment the line (or the region's lines)", .run = commentLine };
    pub const mark_whole_buffer = Command{ .name = "mark-whole-buffer", .description = "Select everything", .run = markWholeBuffer };
    pub const yank_pop = Command{ .name = "yank-pop", .description = "Right after a paste: swap it for the previous kill", .run = yankPop };
    pub const forward_word = Command{ .name = "forward-word", .description = "Move to the end of the next word", .run = forwardWord };
    pub const backward_word = Command{ .name = "backward-word", .description = "Move to the start of the previous word", .run = backwardWord };
    pub const next_line = Command{ .name = "next-line", .description = "Move down a line", .run = nextLine };
    pub const previous_line = Command{ .name = "previous-line", .description = "Move up a line", .run = previousLine };
    pub const move_beginning_of_line = Command{ .name = "move-beginning-of-line", .description = "Move to the start of the line", .run = moveBeginningOfLine };
    pub const move_end_of_line = Command{ .name = "move-end-of-line", .description = "Move to the end of the line", .run = moveEndOfLine };
    pub const scroll_up = Command{ .name = "scroll-up-command", .description = "Move down a screenful", .run = scrollUp };
    pub const scroll_down = Command{ .name = "scroll-down-command", .description = "Move up a screenful", .run = scrollDown };
    pub const set_mark = Command{ .name = "set-mark-command", .description = "Start a region here (twice: just set the mark)", .run = setMarkCommand };
    pub const exchange_point_and_mark = Command{ .name = "exchange-point-and-mark", .description = "Swap the cursor and the mark, showing the region", .run = exchangePointAndMark };
    pub const kill_region = Command{ .name = "kill-region", .description = "Cut the region", .run = killRegion };
    pub const kill_ring_save = Command{ .name = "kill-ring-save", .description = "Copy the region", .run = killRingSave };
    pub const yank = Command{ .name = "yank", .description = "Paste the last cut or copy", .run = yankCommand };
    pub const save_buffer = Command{ .name = "save-buffer", .description = "Save the file", .run = saveBuffer };
    pub const undo = Command{ .name = "undo", .description = "Undo the last change (again to keep going)", .run = undoCommand };
    pub const treesit_explore = Command{ .name = "treesit-explore", .description = "Show the file's syntax tree beside it, following the cursor", .run = treesitExplore };
    pub const swiper = Command{ .name = "swiper", .description = "Search the file's lines (a regex), jumping between matches", .run = swiperCommand };
    pub const swiper_thing_at_point = Command{ .name = "swiper-thing-at-point", .description = "Search the file for the word under the cursor", .run = swiperThingAtPoint };
    pub const isearch_forward = Command{ .name = "isearch-forward", .description = "Search forward as you type", .run = isearchForward };
    pub const isearch_backward = Command{ .name = "isearch-backward", .description = "Search backward as you type", .run = isearchBackward };

    // While searching:
    pub const isearch_printing_char = Command{ .name = "isearch-printing-char", .description = "Add the typed character to the search", .run = isearchPrintingChar, .in_m_x = false };
    pub const isearch_delete_char = Command{ .name = "isearch-delete-char", .description = "Remove the last character of the search", .run = isearchDeleteChar, .in_m_x = false };
    pub const isearch_exit = Command{ .name = "isearch-exit", .description = "Stop searching, staying at the match", .run = isearchExit, .in_m_x = false };

    fn view(context: *Context) ?*TextView {
        return context.editor.focusedTextView();
    }

    fn insert(text_view: *TextView, text: []const u8) !void {
        try text_view.buffer.replace(text_view.cursor(), text_view.cursor(), text);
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
        try text_view.buffer.replace(region.start, region.end, "");
        text_view.setCursor(region.start);
        text_view.deactivateMark();
        return true;
    }

    fn deleteBackwardChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (try deleteActiveRegion(text_view)) return;
        var start = text_view.cursor();
        for (0..context.repeatCount()) |_| start = text_view.previousCharacter(start);
        try text_view.buffer.replace(start, text_view.cursor(), "");
        text_view.setCursor(start);
    }

    fn deleteChar(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (try deleteActiveRegion(text_view)) return;
        var end = text_view.cursor();
        for (0..context.repeatCount()) |_| end = text_view.nextCharacter(end);
        try text_view.buffer.replace(text_view.cursor(), end, "");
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
        for (0..context.repeatCount()) |_| position = endOfNextWord(&text_view.buffer, position);
        text_view.setCursor(position);
    }

    fn backwardWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = startOfPreviousWord(&text_view.buffer, position);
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

    fn moveBeginningOfLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        text_view.setCursor(text_view.buffer.lineStart(text_view.buffer.lineOf(text_view.cursor())));
    }

    fn moveEndOfLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        text_view.setCursor(text_view.buffer.lineEnd(text_view.buffer.lineOf(text_view.cursor())));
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
        const mark = text_view.buffer.markerPosition(text_view.mark_marker);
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
        const text = try text_view.buffer.read(start, end);
        const previous = context.previous_command;
        const follows_a_kill = previous == &kill_line or previous == &kill_word or previous == &backward_kill_word or previous == &kill_region;
        if (follows_a_kill) {
            try context.editor.kill_ring.appendToNewest(text, direction == .backward);
        } else {
            try context.editor.kill_ring.push(text);
        }
        try text_view.buffer.replace(start, end, "");
        text_view.setCursor(start);
    }

    /// C-k: cuts the rest of the line. If there's nothing there but spaces, cuts the line
    /// break too, joining the next line on.
    fn killLine(context: *Context) !void {
        const text_view = view(context) orelse return;
        const start = text_view.cursor();
        const line_end = text_view.buffer.lineEnd(text_view.buffer.lineOf(start));
        const rest_is_blank = std.mem.trim(u8, try text_view.buffer.read(start, line_end), " \t\r").len == 0;
        const end = if (rest_is_blank and line_end < text_view.buffer.length()) line_end + 1 else line_end;
        if (end == start) return context.editor.showMessage("End of buffer", .{});
        try kill(context, text_view, start, end, .forward);
    }

    fn killWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        var end = text_view.cursor();
        for (0..context.repeatCount()) |_| end = endOfNextWord(&text_view.buffer, end);
        try kill(context, text_view, text_view.cursor(), end, .forward);
    }

    fn backwardKillWord(context: *Context) !void {
        const text_view = view(context) orelse return;
        var start = text_view.cursor();
        for (0..context.repeatCount()) |_| start = startOfPreviousWord(&text_view.buffer, start);
        try kill(context, text_view, start, text_view.cursor(), .backward);
    }

    fn forwardParagraph(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = endOfParagraph(&text_view.buffer, position);
        text_view.setCursor(position);
    }

    fn backwardParagraph(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        var position = text_view.cursor();
        for (0..context.repeatCount()) |_| position = startOfParagraph(&text_view.buffer, position);
        text_view.setCursor(position);
    }

    fn backToIndentation(context: *Context) !void {
        const text_view = view(context) orelse return;
        handleShiftSelection(context, text_view);
        const line = text_view.buffer.lineOf(text_view.cursor());
        var position = text_view.buffer.lineStart(line);
        const line_end = text_view.buffer.lineEnd(line);
        while (position < line_end and isIndentation(text_view.buffer.byteAt(position))) position += 1;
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
        jumpLeavingMark(context, text_view, text_view.buffer.length());
    }

    /// C-l: the cursor's line to the middle of the view; again, to the top; again, the bottom.
    fn recenterTopBottom(context: *Context) !void {
        const text_view = view(context) orelse return;
        text_view.recenter_position = if (context.previous_command != &recenter_top_bottom) .middle else switch (text_view.recenter_position) {
            .middle => .top,
            .top => .bottom,
            .bottom => .middle,
        };
        text_view.scrollLineTo(text_view.buffer.lineOf(text_view.cursor()), text_view.recenter_position);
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
        const buffer = &text_view.buffer;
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
        const buffer = &text_view.buffer;
        const prefix = text_view.comment_prefix;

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
        text_view.setMark(text_view.buffer.length());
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
        const start = text_view.buffer.markerPosition(text_view.mark_marker);
        try text_view.buffer.replace(start, text_view.cursor(), replacement);
        text_view.setMark(start);
        text_view.setCursor(start + replacement.len);
    }

    fn killRingSave(context: *Context) !void {
        const text_view = view(context) orelse return;
        const region = text_view.regionBetweenCursorAndMark() orelse return context.editor.showMessage("The mark is not set now, so there is no region", .{});
        try context.editor.kill_ring.push(try text_view.buffer.read(region.start, region.end));
        text_view.deactivateMark();
    }

    /// C-y: pastes at the cursor, and (like Emacs) sets the mark at the start of what was
    /// pasted, so C-x C-x selects it.
    fn yankCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        const text = try context.editor.kill_ring.newest() orelse return context.editor.showMessage("Kill ring is empty", .{});
        const start = text_view.cursor();
        try text_view.buffer.replace(start, start, text);
        text_view.setMark(start);
        text_view.deactivateMark();
        text_view.setCursor(start + text.len);
    }

    fn saveBuffer(context: *Context) !void {
        const text_view = view(context) orelse return;
        if (!text_view.buffer.is_modified) return context.editor.showMessage("(No changes need to be saved)", .{});
        try text_view.buffer.save();
        var path_buffer: [1024]u8 = undefined;
        const shown_path = directory.formatPathForDisplay(&path_buffer, text_view.path(), context.editor.home_path, false);
        context.editor.showMessage("Wrote {s}", .{shown_path});
    }

    fn undoCommand(context: *Context) !void {
        const text_view = view(context) orelse return;
        const continuing = context.previous_command == &undo;
        const cursor = text_view.buffer.undo(continuing) catch |err| switch (err) {
            error.NoFurtherUndoInformation => return context.editor.showMessage("No further undo information", .{}),
            else => return err,
        };
        text_view.setCursor(@min(cursor, text_view.buffer.length()));
        context.editor.showMessage("Undo", .{});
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
        if (text_view.syntax_tree == null) {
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
            const selected = try text_view.buffer.read(region.start, region.end);
            const first_line = selected[0 .. std.mem.indexOfScalar(u8, selected, '\n') orelse selected.len];
            seed = pattern_module.escape(&seed_buffer, first_line);
            text_view.deactivateMark();
        }
        try openLineSearch(context, text_view, seed);
    }

    /// M-s .: the line search for the word under the cursor, as a whole word.
    fn swiperThingAtPoint(context: *Context) !void {
        const text_view = view(context) orelse return;
        const buffer = &text_view.buffer;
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
        var search = try LineSearch.init(editor.allocator, text_view.buffer.contiguousText(), text_view.cursor());
        search.start_scroll = text_view.scroll.target_offset_in_points;
        search.language = text_view.language;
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
            .backward => text_view.buffer.length(),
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
    const multi_line_only = [_]*const Command{
        &commands.newline_and_indent,  &commands.newline,         &commands.indent,
        &commands.next_line,           &commands.previous_line,   &commands.scroll_up,
        &commands.scroll_down,         &commands.forward_paragraph, &commands.backward_paragraph,
        &commands.recenter_top_bottom, &commands.goto_line,       &commands.comment_line,
        &commands.save_buffer,         &commands.isearch_forward, &commands.isearch_backward,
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

/// The line-comment marker for a file, from its extension. Defaults to "//".
fn commentPrefixFor(file_path: []const u8) []const u8 {
    const Language = struct { extensions: []const []const u8, prefix: []const u8 };
    const languages = [_]Language{
        .{ .extensions = &.{ ".py", ".sh", ".bash", ".zsh", ".bashrc", ".zshrc", ".profile", ".rb", ".toml", ".yaml", ".yml", ".nix", "Makefile" }, .prefix = "#" },
        .{ .extensions = &.{ ".el", ".lisp", ".clj", ".scm" }, .prefix = ";;" },
        .{ .extensions = &.{ ".lua", ".sql", ".hs" }, .prefix = "--" },
    };
    for (languages) |language| {
        for (language.extensions) |extension| {
            if (std.mem.endsWith(u8, file_path, extension)) return language.prefix;
        }
    }
    return "//";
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

/// Draws a row token by token, each in its colour, at the x the layout gives its first
/// character (so tokens sit exactly where drawing the whole row would put them).
pub fn drawHighlightedRow(renderer: *kit.Renderer, font: *const kit.Font, language: syntax.Language, layout: RowLayout, x: f32, y: f32) void {
    var offset: usize = 0;
    var tokenizer: syntax.LineTokenizer = .init(language, layout.text);
    while (tokenizer.next()) |token| : (offset += token.text.len) {
        renderer.drawText(font, token.text, x + layout.x_offsets[offset], y, colorFor(token.kind));
    }
}

/// Draws a row given each byte's colour (from a syntax tree): one piece of text per run
/// of bytes with the same colour.
fn drawRowWithKinds(renderer: *kit.Renderer, font: *const kit.Font, layout: RowLayout, kinds: []const syntax.TokenKind, x: f32, y: f32) void {
    var run_start: usize = 0;
    while (run_start < layout.text.len) {
        var run_end = run_start + 1;
        while (run_end < layout.text.len and kinds[run_end] == kinds[run_start]) run_end += 1;
        renderer.drawText(font, layout.text[run_start..run_end], x + layout.x_offsets[run_start], y, colorFor(kinds[run_start]));
        run_start = run_end;
    }
}

pub fn colorFor(kind: syntax.TokenKind) kit.Color {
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
