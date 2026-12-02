//! Search results (C-x p s): every match under a directory, grouped by file like
//! Sourcegraph's. Each file has a header with its path and how many matches it has, then
//! its matching lines, syntax-coloured, with a line of context around each.
//!
//!   src/editor/diff_view.zig                                   2
//!     212    fn jumpToChange(self: *DiffView, ...) bool {
//!     213        const count = self.blocks.len;
//!
//!     247        self.leader = .left;
//!
//! n / p move between matches, RET (or a double click) opens the file there, g searches
//! again, q goes back.

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const code_line = @import("code_line.zig");
const draw_helpers = @import("draw_helpers.zig");
const project_search = @import("project_search.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// Space above and below a file's path in its header.
const header_padding = 4;
/// The gap before each file, and between two runs of lines that aren't next to each other.
const file_gap = 12;
const run_gap = 8;
/// How many columns the line numbers take.
const line_number_columns = 6;

/// One row as laid out on screen: a file's header or one of its result lines, with where
/// it sits (top and height, in points) and which file and line it is. Laid out again
/// whenever the results change.
const Row = struct {
    kind: enum { header, line },
    top: f32,
    height: f32,
    file_index: usize,
    line_index: usize = 0,
};

/// Which result line to open.
pub const ResultId = struct { file_index: usize, line_index: usize };

/// The search results buffer: a buffer in the buffer list (C-x b) showing one project
/// search (C-x p s, or C-c C-o from C-s for one file). There's at most one: a new search
/// replaces it.
///
/// It holds the search's results (`results`, run again with g), each line's syntax
/// colours, the rows they're laid out in, which match is selected, and how far it's
/// scrolled. The keys shared by every results buffer are `commands` and `keymap` below.
pub const ResultsView = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    font: *const core.Font,
    bold_font: *const core.Font,
    results: project_search.Results,
    rows: std.ArrayList(Row) = .empty,
    /// Each result line's syntax colours (null without a grammar), by file then line. Each
    /// file's lines are coloured together, so a line keeps the context of its neighbours.
    line_kinds: std.ArrayList([]?[]const syntax.TokenKind) = .empty,
    /// What those point into, freed together.
    colour_arena: std.heap.ArenaAllocator,
    /// The selected match (an index into `rows`, always a match line).
    selected_row: ?usize = null,
    selection_moved: bool = false,
    scroll: core.Scroll = .{},
    scrollbar: Scrollbar = .{},

    /// Searches every file under `directory_to_search`, or just `only_file` in it.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, directory_to_search: []const u8, query_text: []const u8, only_file: ?[]const u8, font: *const core.Font, bold_font: *const core.Font) !ResultsView {
        var self: ResultsView = .{
            .allocator = allocator,
            .io = io,
            .font = font,
            .bold_font = bold_font,
            .results = try project_search.run(allocator, io, directory_to_search, query_text, only_file),
            .colour_arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.deinit();
        try self.colourLines();
        try self.layoutRows();
        self.selected_row = self.nextMatchRow(0, .forward);
        self.selection_moved = true;
        return self;
    }

    pub fn deinit(self: *ResultsView) void {
        self.line_kinds.deinit(self.allocator);
        self.colour_arena.deinit();
        self.rows.deinit(self.allocator);
        self.results.deinit();
    }

    /// g: searches again, keeping the selection near where it was.
    pub fn refresh(self: *ResultsView) !void {
        var new_results = try project_search.run(self.allocator, self.io, self.results.directory, self.results.query, self.results.only_file);
        self.results.deinit();
        self.results = new_results;
        new_results = undefined;
        const previous_row = self.selected_row orelse 0;
        try self.colourLines();
        try self.layoutRows();
        self.selected_row = self.nextMatchRow(@min(previous_row, self.rows.items.len -| 1), .forward) orelse self.nextMatchRow(self.rows.items.len -| 1, .backward);
        self.selection_moved = true;
    }

    pub fn directory(self: *const ResultsView) []const u8 {
        return self.results.directory;
    }

    pub fn query(self: *const ResultsView) []const u8 {
        return self.results.query;
    }

    pub fn file(self: *const ResultsView, index: usize) project_search.FileResult {
        return self.results.files[index];
    }

    /// The selected match, to open.
    pub fn selectedResult(self: *const ResultsView) ?ResultId {
        const row = self.rows.items[self.selected_row orelse return null];
        return .{ .file_index = row.file_index, .line_index = row.line_index };
    }

    /// Colours each file's result lines: joined into one text, parsed with the file's
    /// grammar, then split back into lines.
    fn colourLines(self: *ResultsView) !void {
        self.line_kinds.clearRetainingCapacity();
        _ = self.colour_arena.reset(.retain_capacity);
        const memory = self.colour_arena.allocator();
        for (self.results.files) |result_file| {
            const per_line = try memory.alloc(?[]const syntax.TokenKind, result_file.lines.len);
            @memset(per_line, null);
            var joined: std.ArrayList(u8) = .empty;
            for (result_file.lines, 0..) |line, index| {
                if (index > 0) try joined.append(memory, '\n');
                try joined.appendSlice(memory, line.text);
            }
            if (@import("syntax_tree.zig").highlightText(memory, syntax.Language.forPath(result_file.path), joined.items)) |kinds| {
                var offset: usize = 0;
                for (result_file.lines, 0..) |line, index| {
                    per_line[index] = kinds[offset..][0..line.text.len];
                    offset += line.text.len + 1;
                }
            }
            try self.line_kinds.append(self.allocator, per_line);
        }
    }

    // ---- Layout ----

    fn lineHeight(self: *const ResultsView) f32 {
        return self.font.line_height_in_points;
    }

    /// Every row from top to bottom, in content coordinates (0 is the top). Rows have
    /// their own heights: headers are taller than lines.
    fn layoutRows(self: *ResultsView) !void {
        self.rows.clearRetainingCapacity();
        const height = self.lineHeight();
        var y: f32 = theme.top_padding;
        for (self.results.files, 0..) |result_file, file_index| {
            if (file_index > 0) y += file_gap;
            const header_height = height + 2 * header_padding;
            try self.rows.append(self.allocator, .{ .kind = .header, .top = y, .height = header_height, .file_index = file_index });
            y += header_height;
            for (result_file.lines, 0..) |line, line_index| {
                // A gap where lines are skipped, so separate runs read as separate snippets.
                if (line_index > 0 and line.number != result_file.lines[line_index - 1].number + 1) y += run_gap;
                try self.rows.append(self.allocator, .{ .kind = .line, .top = y, .height = height, .file_index = file_index, .line_index = line_index });
                y += height;
            }
        }
    }

    fn contentHeight(self: *const ResultsView) f32 {
        if (self.rows.items.len == 0) return 0;
        const last = self.rows.items[self.rows.items.len - 1];
        return last.top + last.height + theme.top_padding;
    }

    fn isMatchRow(self: *const ResultsView, row_index: usize) bool {
        const row = self.rows.items[row_index];
        return row.kind == .line and self.file(row.file_index).lines[row.line_index].kind == .match;
    }

    /// The first match row at or after (or before) `from`.
    fn nextMatchRow(self: *const ResultsView, from: usize, direction: enum { forward, backward }) ?usize {
        if (self.rows.items.len == 0) return null;
        var index = @min(from, self.rows.items.len - 1);
        while (true) {
            if (self.isMatchRow(index)) return index;
            switch (direction) {
                .forward => {
                    index += 1;
                    if (index >= self.rows.items.len) return null;
                },
                .backward => {
                    if (index == 0) return null;
                    index -= 1;
                },
            }
        }
    }

    /// Moves to the next or previous match. Returns false at the first or last one.
    pub fn selectNeighbour(self: *ResultsView, direction: enum { next, previous }) bool {
        const current = self.selected_row orelse return false;
        const found = switch (direction) {
            .next => if (current + 1 < self.rows.items.len) self.nextMatchRow(current + 1, .forward) else null,
            .previous => if (current > 0) self.nextMatchRow(current - 1, .backward) else null,
        };
        self.selection_moved = true;
        self.selected_row = found orelse return false;
        return true;
    }

    // ---- Drawing ----

    /// Returns a match to open (from a double click).
    pub fn draw(self: *ResultsView, renderer: *core.Renderer, area: core.Rect, scroll_delta: f32, seconds: f32, mouse: core.Mouse) ?ResultId {
        const height = self.lineHeight();
        const content_height = self.contentHeight();
        if (self.selection_moved) {
            if (self.selected_row) |index| {
                const row = self.rows.items[index];
                self.scroll.keepInView(row.top - 2 * height, 5 * height, area.height);
            }
            self.selection_moved = false;
        }
        self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        const request = if (self.scrollbar.isDragging()) null else self.handleClick(mouse, area);
        self.scroll.update(scroll_delta, @max(0, content_height - area.height), seconds);
        const offset = self.scroll.offset_in_points;

        const left = area.x + theme.side_padding;
        const right_edge = area.x + area.width - theme.side_padding - theme.scrollbar_width;
        const character_width = draw_helpers.characterWidth(self.font);
        const code_x = left + (line_number_columns + 2) * character_width;

        renderer.setClip(area);
        if (self.rows.items.len == 0) {
            var message_buffer: [300]u8 = undefined;
            const message = std.fmt.bufPrint(&message_buffer, "No matches for {s}", .{self.results.query}) catch "No matches";
            renderer.drawText(self.font, message, left, area.y + theme.top_padding, theme.title_text);
        }
        for (self.rows.items, 0..) |row, row_index| {
            const y = area.y + row.top - offset;
            if (y + row.height < area.y or y > area.y + area.height) continue;
            const result_file = self.file(row.file_index);
            const row_rect: core.Rect = .{ .x = area.x, .y = y, .width = area.width, .height = row.height };
            switch (row.kind) {
                .header => {
                    renderer.drawRect(row_rect, .{ .fill_color = theme.results_header });
                    self.drawHeader(renderer, result_file, left, right_edge, y + header_padding);
                },
                .line => {
                    const line = result_file.lines[row.line_index];
                    if (self.selected_row == row_index) {
                        renderer.drawRect(row_rect, .{ .fill_color = theme.selection_background });
                    } else if (line.kind == .match and mouse.isOver(row_rect) and mouse.isOver(area) and !self.scrollbar.isDragging()) {
                        renderer.drawRect(row_rect, .{ .fill_color = theme.hover_background });
                    }
                    var number_buffer: [16]u8 = undefined;
                    const number_text = std.fmt.bufPrint(&number_buffer, "{d}", .{line.number}) catch "";
                    draw_helpers.drawRightAligned(renderer, self.font, number_text, left, line_number_columns, y, theme.title_text);
                    renderer.setClip(.{ .x = code_x, .y = area.y, .width = @max(0, right_edge - code_x), .height = area.height });
                    // The selected match stands out, like the one C-s is on.
                    const highlight_color = if (self.selected_row == row_index) theme.search_current_match else theme.search_other_match;
                    code_line.draw(renderer, self.font, self.line_kinds.items[row.file_index][row.line_index], line.text, code_x, y, line.matches, highlight_color);
                    renderer.setClip(area);
                },
            }
        }
        renderer.setClip(null);
        self.scrollbar.draw(renderer, area, content_height, offset);
        return request;
    }

    /// "src/editor/diff_view.zig  3": the folder dimmed, the name bright, the count dimmed.
    fn drawHeader(self: *const ResultsView, renderer: *core.Renderer, result_file: project_search.FileResult, left: f32, right_edge: f32, y: f32) void {
        var count_buffer: [16]u8 = undefined;
        const count_text = std.fmt.bufPrint(&count_buffer, "{d}", .{result_file.match_count}) catch "";
        const count_width = self.font.measureLineWidth(count_text);
        var fitted_buffer: [1024]u8 = undefined;
        const path = core.fitPath(&fitted_buffer, result_file.path, self.bold_font, @max(0, right_edge - left - count_width - 2 * self.font.measureLineWidth(" ")));
        const name_start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
        renderer.drawText(self.font, path[0..name_start], left, y, theme.title_text);
        renderer.drawText(self.bold_font, path[name_start..], left + self.font.measureLineWidth(path[0..name_start]), y, theme.text);
        renderer.drawText(self.font, count_text, right_edge - count_width, y, theme.title_text);
    }

    /// A click selects the match it's on; a double click opens it.
    fn handleClick(self: *ResultsView, mouse: core.Mouse, area: core.Rect) ?ResultId {
        if (!mouse.left_button_was_pressed or !mouse.isOver(area)) return null;
        const content_y = mouse.y_in_points - area.y + self.scroll.offset_in_points;
        for (self.rows.items, 0..) |row, row_index| {
            if (content_y < row.top or content_y >= row.top + row.height) continue;
            if (!self.isMatchRow(row_index)) return null;
            self.selected_row = row_index;
            return if (mouse.click_count >= 2) self.selectedResult() else null;
        }
        return null;
    }
};

// ---- Commands ----

/// The commands for the search results buffer (bound in `keymap` below, and in M-x).
pub const commands = struct {
    pub const next_match = Command{ .name = "search-results-next", .description = "Move to the next match", .run = nextMatch };
    pub const previous_match = Command{ .name = "search-results-previous", .description = "Move to the previous match", .run = previousMatch };
    pub const visit = Command{ .name = "search-results-visit", .description = "Open the file at the match", .run = visitMatch };
    pub const refresh = Command{ .name = "search-results-refresh", .description = "Search again", .run = refreshResults };
    pub const back = Command{ .name = "search-results-back", .description = "Go back to where the search started", .run = goBack };

    fn resultsView(context: *Context) ?*ResultsView {
        return context.editor.focusedResults();
    }

    fn nextMatch(context: *Context) !void {
        const view = resultsView(context) orelse return;
        for (0..context.repeatCount()) |_| _ = view.selectNeighbour(.next);
    }

    fn previousMatch(context: *Context) !void {
        const view = resultsView(context) orelse return;
        for (0..context.repeatCount()) |_| _ = view.selectNeighbour(.previous);
    }

    fn visitMatch(context: *Context) !void {
        const view = resultsView(context) orelse return;
        try context.editor.openSearchResult(view, view.selectedResult() orelse return);
    }

    fn refreshResults(context: *Context) !void {
        const view = resultsView(context) orelse return;
        try view.refresh();
    }

    fn goBack(context: *Context) !void {
        context.editor.goBack();
    }
};

pub const keymap = [_]command.Binding{
    bind("n", &commands.next_match),
    bind("C-n", &commands.next_match),
    bind("<down>", &commands.next_match),
    bind("p", &commands.previous_match),
    bind("C-p", &commands.previous_match),
    bind("<up>", &commands.previous_match),
    bind("RET", &commands.visit),
    bind("g", &commands.refresh),
    bind("q", &commands.back),
};
