//! The minibuffer: a prompt you type into, with a filtered, selectable list underneath.
//! Like Emacs's completing-read, it's one piece of UI shared by several commands. What's
//! in the list, how typing filters it, and what Return does all come from its source:
//!
//!   - `FileBrowser` (file_browser.zig): one directory at a time. Used by C-x C-f to find
//!     a file, and by C-x p f to pick the directory to search.
//!   - `FileList` (file_list.zig): every file under a directory, as one flat list,
//!     fuzzy-filtered. The second step of C-x p f.
//!
//!   - `CommandList` (command_list.zig): commands, for M-x.
//!   - `Prompt` (prompt.zig): no list, just a question like "Goto line: ".
//!   - `LineSearch` (line_search.zig): the open file's lines that match a regex, for C-s.
//!   - `BufferList` (buffer_list.zig): the open buffers, for C-x b.
//!   - `DefinitionList` (definition_list.zig): where a name might be defined, for M-.
//!     when it can't tell which.
//!   - `SymbolList` (symbol_list.zig): functions and types, of a file or the project, to
//!     go to one (M-g i, C-x p i) or add it to the graph (+ in the graph view).
//!   - `ProjectList` (project_list.zig): the projects, to pick one to work in (C-x p p).
//!   - `VariableList` (variable_list.zig): the variables and their values, for M-x set-variable.
//!   - `FoldList` (fold_list.zig): what can be folded all at once, for C-c C-h.
//!
//! Later sources: open buffers (C-x b).

const std = @import("std");
const core = @import("core");
const directory = @import("directory.zig");
const theme = @import("theme.zig");
const draw_helpers = @import("draw_helpers.zig");
const CursorLook = @import("editor.zig").CursorLook;
const FileBrowser = @import("file_browser.zig").FileBrowser;
const FileList = @import("file_list.zig").FileList;
const files_under = @import("files_under.zig");
const CommandList = @import("command_list.zig").CommandList;
const text_view_module = @import("text_view.zig");
const TextView = text_view_module.TextView;
const FileBuffer = @import("file_buffer.zig").FileBuffer;
const Prompt = @import("prompt.zig").Prompt;
const LineSearch = @import("line_search.zig").LineSearch;
const BufferList = @import("buffer_list.zig").BufferList;
const DefinitionList = @import("definition_list.zig").DefinitionList;
const symbol_list_module = @import("symbol_list.zig");
const SymbolList = symbol_list_module.SymbolList;
const project_list_module = @import("project_list.zig");
const ProjectList = project_list_module.ProjectList;
const VariableList = @import("variable_list.zig").VariableList;
const FoldList = @import("fold_list.zig").FoldList;
const FoldKind = @import("structure.zig").FoldKind;
const pattern_module = @import("pattern.zig");
const Project = @import("project.zig").Project;
const variables_module = @import("variables.zig");
const code_line = @import("code_line.zig");
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// How many candidates show under the prompt. The minibuffer stays this tall while
/// it's open, so it doesn't jump around as the list gets shorter while you type.
pub const visible_candidate_rows = 10;
const max_input_length = 255;
/// The longest name that's drawn at all (longer ones are shortened to this).
const max_name_length = 500;
/// The narrowest the name column gets in a narrow window, details or not.
const min_name_column_count = 20;

/// Where the list's contents come from, and the rules that go with them.
pub const Source = union(enum) {
    file_browser: FileBrowser,
    file_list: FileList,
    command_list: CommandList,
    prompt: Prompt,
    line_search: LineSearch,
    buffer_list: BufferList,
    definition_list: DefinitionList,
    symbol_list: SymbolList,
    project_list: ProjectList,
    variable_list: VariableList,
    fold_list: FoldList,

    pub fn deinit(self: *Source) void {
        switch (self.*) {
            inline else => |*source| source.deinit(),
        }
    }

    /// How many candidates there are, before filtering.
    pub fn count(self: *const Source) usize {
        return switch (self.*) {
            .file_browser => |*browser| browser.listing.entries.len,
            .file_list => |*list| list.listing.entries.len,
            .command_list => |*list| list.count(),
            .prompt => 0,
            .line_search => |*search| search.lines.len,
            .buffer_list => |*list| list.count(),
            .definition_list => |*list| list.count(),
            .symbol_list => |*list| list.count(),
            .project_list => |*list| list.count(),
            .variable_list => |*list| list.count(),
            .fold_list => |*list| list.count(),
        };
    }

    /// What candidate `index` is called: what's matched against, and shown first in its row.
    pub fn name(self: *const Source, index: usize) []const u8 {
        return switch (self.*) {
            .file_browser => |*browser| browser.listing.entries[index].name,
            .file_list => |*list| list.listing.entries[index].name,
            .command_list => |*list| list.name(index),
            .prompt => unreachable, // it has no candidates
            .line_search => |*search| search.lines[index],
            .buffer_list => |*list| list.name(index),
            .definition_list => |*list| list.name(index),
            .symbol_list => |*list| list.name(index),
            .project_list => |*list| list.name(index),
            .variable_list => |*list| list.name(index),
            .fold_list => |*list| list.name(index),
        };
    }

    /// A file source's details for candidate `index` (null for other sources).
    pub fn fileEntry(self: *const Source, index: usize) ?directory.Entry {
        return switch (self.*) {
            .file_browser => |*browser| browser.listing.entries[index],
            .file_list => |*list| list.listing.entries[index],
            .command_list, .prompt, .line_search, .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => null,
        };
    }
};

/// What Return asks the editor to do.
pub const Action = union(enum) {
    /// Nothing more for the editor to do; the minibuffer stays open (say, it entered a directory).
    stay_open,
    /// Nothing is selected or typed that could be opened.
    no_match,
    /// Open this file or directory in the main view. The editor frees the path.
    open_path: []u8,
    /// Search every file under this directory (C-x p f's second step). The editor frees the path.
    find_files_in: []u8,
    /// Run this command (M-x).
    run_command: *const Command,
    /// Download and build this language's grammar (M-x install-grammar).
    install_grammar: []const u8,
    /// Show this buffer (C-x b): an `*OpenBuffer`.
    switch_to_buffer: *const anyopaque,
    /// Move the cursor to this line, counting from 1 (M-g g).
    goto_line: usize,
    /// Move the cursor to this position in the file (C-s's RET, at the match).
    go_to_position: usize,
    /// Search every file under a directory (C-x p s). Both point into the minibuffer.
    project_search: struct { directory: []const u8, query: []const u8 },
    /// Go to a definition M-. listed (the path points into the minibuffer).
    go_to_definition: struct { path: []const u8, position: usize },
    /// Add a function or type to the graph being shown.
    add_to_graph: symbol_list_module.Target,
    /// Go to a function or type (M-g i, C-x p i). The path points into the minibuffer.
    go_to_symbol: symbol_list_module.Location,
    /// Set the variable at `index` from text (M-x set-variable). The value points into the minibuffer.
    set_variable: struct { index: usize, value: []const u8 },
    /// Ask for the value of the variable at `index`: its choices, its set's values, or a number.
    pick_variable: usize,
    /// Put the value `member` into the set variable at `index`, or take it out, and list
    /// the set again (it stays open to change others).
    toggle_in_set: struct { index: usize, member: []const u8 },
    /// Work in this project (C-x p p, or C-x p f, s or i from outside any project).
    pick_project: struct { project: *Project, then: project_list_module.Then },
    /// Fold everything of this kind in the file being edited (C-c C-h).
    fold: FoldKind,
};

/// The minibuffer while it's open: the prompt at the bottom of the window you type into,
/// and the list under it. There's at most one, the editor's (`Editor.minibuffer`): it's
/// made when a command like C-x C-f, M-x or C-x b opens it and freed when it closes, so
/// each opening starts fresh. (When it's closed, that strip is the echo area.)
///
/// It holds its `Source` (what's listed and what Return does, which it owns), what's
/// typed (a one-line `TextView` with its own `FileBuffer`, so the usual editing keys work
/// on it), which candidates match what's typed, best first, and which one is selected
/// and how far the list is scrolled.
pub const Minibuffer = struct {
    allocator: std.mem.Allocator,
    source: Source,
    /// What's typed, as an ordinary one-line text buffer: while the minibuffer is open,
    /// the text editing commands (C-a, M-f, C-k, C-SPC, C-y, C-/, ...) act on it.
    input_view: TextView,
    /// The text the input view shows (on the heap, so the view's pointer to it stays good).
    input_file: *FileBuffer,
    /// A copy of what's typed, for matching and drawing. Kept in step by `syncInput`.
    input_buffer: [max_input_length]u8 = undefined,
    input_length: usize = 0,
    /// Positions (in the source) of the candidates that match the input, best first.
    matching_entry_indices: std.ArrayList(usize) = .empty,
    /// Position in `matching_entry_indices` of the highlighted candidate, or null when the
    /// prompt itself is selected. The prompt can only be selected when the source says
    /// what's typed names something real, and then it's selected by default (like Vertico).
    selected_match: ?usize = null,
    /// The first candidate shown, so the selection can move past the bottom of the list.
    first_visible_match: usize = 0,

    /// Takes ownership of `source`. `font` is what the input is drawn (and measured) in.
    pub fn open(allocator: std.mem.Allocator, source: Source, font: *const core.Font) !Minibuffer {
        var source_to_own = source;
        errdefer source_to_own.deinit();
        // On the heap: the view points to it, and the minibuffer itself gets moved.
        const input_file = try allocator.create(FileBuffer);
        errdefer allocator.destroy(input_file);
        input_file.* = try FileBuffer.initWithText(allocator, "");
        errdefer input_file.deinit();
        const input_view = try TextView.init(allocator, input_file, font);
        var self: Minibuffer = .{ .allocator = allocator, .source = source_to_own, .input_file = input_file, .input_view = input_view };
        // Out of memory here just leaves the list empty (each part above has already
        // promised to clean up after itself if anything fails).
        self.refilter() catch {};
        return self;
    }

    pub fn deinit(self: *Minibuffer) void {
        self.matching_entry_indices.deinit(self.allocator);
        self.input_view.deinit();
        self.input_file.deinit();
        self.allocator.destroy(self.input_file);
        self.source.deinit();
    }

    /// Call after any command: if what's typed changed (say, C-k or C-y on the input),
    /// copies it and filters the list again. Line breaks (from yanking several lines)
    /// become spaces, since the input is one line.
    pub fn syncInput(self: *Minibuffer) !void {
        const buffer = &self.input_view.file.buffer;
        while (std.mem.indexOfScalar(u8, buffer.contiguousText(), '\n')) |line_break| {
            try buffer.replace(line_break, line_break + 1, " ");
        }
        const text = buffer.contiguousText();
        const length = @min(text.len, max_input_length);
        if (std.mem.eql(u8, text[0..length], self.input())) return;
        @memcpy(self.input_buffer[0..length], text[0..length]);
        self.input_length = length;
        try self.refilter();
    }

    /// Whether there's a list under the prompt (a plain question has none, and the
    /// minibuffer stays one line tall).
    pub fn showsCandidates(self: *const Minibuffer) bool {
        return self.source != .prompt;
    }

    pub fn input(self: *const Minibuffer) []const u8 {
        return self.input_buffer[0..self.input_length];
    }

    /// The highlighted candidate's position in the source, or null when the prompt is
    /// selected (or nothing matches).
    pub fn selectedIndex(self: *const Minibuffer) ?usize {
        const match_index = self.selected_match orelse return null;
        return self.matching_entry_indices.items[match_index];
    }

    /// For file sources: the highlighted file or directory.
    pub fn selectedEntry(self: *const Minibuffer) ?directory.Entry {
        return self.source.fileEntry(self.selectedIndex() orelse return null);
    }

    /// Whether the prompt's own text can be selected (it names something that exists).
    pub fn promptIsSelectable(self: *const Minibuffer) bool {
        return switch (self.source) {
            .file_browser => |*browser| browser.inputNamesSomething(self.input()),
            .file_list, .command_list, .prompt, .line_search, .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => false,
        };
    }

    // ---- Editing ----

    /// A printable character was typed. Sources can handle some themselves
    /// (the file browser's "/" enters a directory); the rest are typed at the cursor.
    pub fn typeCharacter(self: *Minibuffer, character: u8, home_path: []const u8) !void {
        const handled = switch (self.source) {
            .file_browser => |*browser| try browser.handleCharacter(self, character, home_path),
            .file_list, .command_list, .prompt, .line_search, .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => false,
        };
        if (handled or self.input_length == max_input_length) return;
        try self.input_view.insertAtCursor(&.{character});
        try self.syncInput();
    }

    /// Backspace with nothing typed: the source decides (the file browser goes up a
    /// directory). Returns false when there's text, so it's deleted as usual instead.
    pub fn deleteBackwardFromEmpty(self: *Minibuffer) !bool {
        if (self.input_length > 0) return false;
        switch (self.source) {
            .file_browser => |*browser| try browser.goUpDirectory(self),
            .file_list, .command_list, .prompt, .line_search, .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => {},
        }
        return true;
    }

    /// Tab: fills in the selected candidate.
    pub fn complete(self: *Minibuffer) !void {
        switch (self.source) {
            .file_browser => |*browser| try browser.complete(self),
            .file_list, .command_list => if (self.selectedIndex()) |index| try self.setInput(self.source.name(index)),
            .prompt, .line_search, .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => {},
        }
    }

    /// Return: works out what should happen, which the editor then carries out.
    pub fn accept(self: *Minibuffer) !Action {
        return switch (self.source) {
            .file_browser => |*browser| browser.accept(self),
            .file_list => |*list| list.accept(self),
            .command_list => |*list| list.accept(self),
            .prompt => |*prompt| prompt.accept(self),
            .line_search => |*search| search.accept(self),
            .buffer_list => |*list| list.accept(self),
            .definition_list => |*list| list.accept(self),
            .symbol_list => |*list| list.accept(self),
            .project_list => |*list| list.accept(self),
            .variable_list => |*list| list.accept(self),
            .fold_list => |*list| list.accept(self),
        };
    }

    /// Replaces what's typed (the cursor goes to the end) and filters the list again.
    pub fn setInput(self: *Minibuffer, text: []const u8) !void {
        try self.input_view.replaceAllText(text[0..@min(text.len, max_input_length)]);
        const length = self.input_view.file.buffer.length();
        @memcpy(self.input_buffer[0..length], self.input_view.file.buffer.contiguousText());
        self.input_length = length;
        try self.refilter();
    }

    // ---- Matching and selection ----

    /// Keeps the entries the source says match the input, best first, and resets the
    /// selection: the prompt if it's selectable, otherwise the first candidate.
    pub fn refilter(self: *Minibuffer) !void {
        const Scored = struct { entry_index: usize, score: u32 };
        var scored: std.ArrayList(Scored) = .empty;
        defer scored.deinit(self.allocator);
        if (self.source == .line_search) self.source.line_search.prepare(self.input());

        for (0..self.source.count()) |entry_index| {
            const candidate_name = self.source.name(entry_index);
            const score = switch (self.source) {
                .file_browser => FileBrowser.score(candidate_name, self.input()),
                .file_list => FileList.score(candidate_name, self.input()),
                .command_list => |*list| list.score(entry_index, self.input()),
                .prompt => unreachable,
                // Every matching line, in the file's order (all the same score).
                .line_search => |*search| if (search.lineMatches(entry_index)) @as(?u32, 1) else null,
                .buffer_list => |*list| list.score(entry_index, self.input()),
                .definition_list => |*list| list.score(entry_index, self.input()),
                .symbol_list => |*list| list.score(entry_index, self.input()),
                .project_list => |*list| list.score(entry_index, self.input()),
                .variable_list => |*list| list.score(entry_index, self.input()),
                .fold_list => |*list| list.score(entry_index, self.input()),
            };
            if (score) |value| try scored.append(self.allocator, .{ .entry_index = entry_index, .score = value });
        }
        // A stable sort, so equal scores keep the source's order.
        std.mem.sort(Scored, scored.items, {}, struct {
            fn higherFirst(_: void, left: Scored, right: Scored) bool {
                return left.score > right.score;
            }
        }.higherFirst);

        self.matching_entry_indices.clearRetainingCapacity();
        for (scored.items) |item| try self.matching_entry_indices.append(self.allocator, item.entry_index);

        self.first_visible_match = 0;
        const has_matches = self.matching_entry_indices.items.len > 0;
        self.selected_match = if (self.promptIsSelectable() or !has_matches) null else 0;
        // A line search starts at the first match from the cursor's line on (or the last
        // match, if they're all above it), like Swiper.
        if (self.source == .line_search and has_matches) {
            const start_line = self.source.line_search.start_line;
            const matches = self.matching_entry_indices.items;
            var match_index: usize = matches.len - 1;
            for (matches, 0..) |line_index, index| {
                if (line_index >= start_line) {
                    match_index = index;
                    break;
                }
            }
            self.selectMatch(match_index);
            // Show the selection in the middle of the list rather than at its bottom.
            self.first_visible_match = match_index -| visible_candidate_rows / 2;
        }
    }

    /// Down: from the prompt into the list, then down the list.
    pub fn selectNext(self: *Minibuffer) void {
        const next_match = if (self.selected_match) |match_index| match_index + 1 else 0;
        if (next_match < self.matching_entry_indices.items.len) self.selectMatch(next_match);
    }

    /// Up: up the list, and from the first candidate back to the prompt (if it's selectable).
    pub fn selectPrevious(self: *Minibuffer) void {
        const match_index = self.selected_match orelse return;
        if (match_index > 0) {
            self.selectMatch(match_index - 1);
        } else if (self.promptIsSelectable()) {
            self.selected_match = null;
        }
    }

    /// Selects the candidate at `entry_index` in the source, if it's in the list.
    pub fn selectEntry(self: *Minibuffer, entry_index: usize) void {
        const match_index = std.mem.indexOfScalar(usize, self.matching_entry_indices.items, entry_index) orelse return;
        self.selectMatch(match_index);
    }

    /// Selects a candidate and scrolls the list just enough to show it.
    fn selectMatch(self: *Minibuffer, match_index: usize) void {
        self.selected_match = match_index;
        if (match_index < self.first_visible_match) self.first_visible_match = match_index;
        if (match_index >= self.first_visible_match + visible_candidate_rows) {
            self.first_visible_match = match_index + 1 - visible_candidate_rows;
        }
    }

    // ---- Drawing ----

    /// Draws the minibuffer in `area`: the prompt line on top, then the candidates below
    /// it. `area` may be shorter than the full list while it slides open; anything below
    /// the window's bottom edge is simply off screen.
    ///
    ///   */11    Find file: ~/Developer/kit/ma█
    ///   main.zig            -rw-r--r--    3.0k    5 minutes ago
    pub fn draw(
        self: *const Minibuffer,
        renderer: *core.Renderer,
        font: *const core.Font,
        bold_font: *const core.Font,
        area: core.Rect,
        home_path: []const u8,
        now_in_seconds: i64,
        cursor_look: CursorLook,
        /// A message to show after what's typed, like "[No match]". Empty for none.
        message: []const u8,
    ) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        self.drawPromptLine(renderer, font, bold_font, area, home_path, cursor_look, message);
        self.drawCandidates(renderer, font, area, now_in_seconds);
    }

    // ---- The prompt line ----

    /// The first line: how many candidates match ("3/11"), the prompt ("Find file: "),
    /// the folder being browsed (the file browser only), what's typed, a message in
    /// brackets after it, and the cursor.
    fn drawPromptLine(self: *const Minibuffer, renderer: *core.Renderer, font: *const core.Font, bold_font: *const core.Font, area: core.Rect, home_path: []const u8, cursor_look: CursorLook, message: []const u8) void {
        const line_height = font.line_height_in_points;
        const character_width = draw_helpers.characterWidth(font);
        const bold_character_width = draw_helpers.characterWidth(bold_font);
        const left = theme.side_padding;

        // The count: "3/11", or "*/11" while the prompt is selected.
        const match_count = self.matching_entry_indices.items.len;
        var count_buffer: [32]u8 = undefined;
        const count_text = if (self.selected_match) |match_index|
            std.fmt.bufPrint(&count_buffer, "{d}/{d}", .{ match_index + 1, match_count }) catch ""
        else if (self.promptIsSelectable())
            std.fmt.bufPrint(&count_buffer, "*/{d}", .{match_count}) catch ""
        else
            std.fmt.bufPrint(&count_buffer, "0/{d}", .{match_count}) catch "";
        // A plain question has no list, so no count either.
        if (self.showsCandidates()) renderer.drawText(font, count_text, left, area.y, theme.prompt);

        // The prompt, in blue: "Find file: " or "Find file in ~/Developer/kit/: "
        var label_buffer: [1100]u8 = undefined;
        const label = switch (self.source) {
            .file_browser => |*browser| browser.promptLabel(),
            .file_list => |*list| list.promptLabel(&label_buffer, home_path, font, area.width / 2),
            .command_list => "M-x ",
            .prompt => |*prompt| prompt.label(),
            .line_search => |*search| search.label(),
            .buffer_list => "Switch to buffer: ",
            .definition_list => |*list| list.promptLabel(&label_buffer),
            .symbol_list => |*list| list.label,
            .project_list => |*list| list.then.label(),
            .variable_list => |*list| list.label,
            .fold_list => "Fold: ",
        };
        const label_x = if (self.showsCandidates()) left + 8 * character_width else left;
        renderer.drawText(font, label, label_x, area.y, theme.prompt);

        // The path being browsed (file browser only), then what's typed, both in bold.
        var path_buffer: [1024]u8 = undefined;
        const full_path_text = switch (self.source) {
            .file_browser => |*browser| directory.formatPathForDisplay(&path_buffer, browser.directory_path, home_path, true),
            .file_list, .command_list, .prompt, .line_search, .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => "",
        };
        const path_x = label_x + font.measureLineWidth(label);
        // The path gets what's left after what you've typed (plus some room to keep typing),
        // and at least a quarter of the line; folders are abbreviated first.
        var fitted_path_buffer: [1024]u8 = undefined;
        const input_width = bold_font.measureLineWidth(self.input());
        const room_for_path = @max(area.width / 4, area.x + area.width - theme.side_padding - path_x - input_width - 12 * bold_character_width);
        const path_text = core.fitPath(&fitted_path_buffer, full_path_text, bold_font, room_for_path);
        const input_x = path_x + bold_font.measureLineWidth(path_text);
        const cursor_x = input_x + input_width;
        // Highlight the path while the prompt is selected.
        if (self.selected_match == null and self.promptIsSelectable()) {
            renderer.drawRect(.{ .x = path_x, .y = area.y, .width = cursor_x - path_x, .height = line_height }, .{ .fill_color = theme.selection_background });
        }
        // The region (C-SPC, or Shift with a movement key), behind what's typed.
        const typed = self.input();
        if (self.input_view.activeRegion()) |region| {
            const region_start = @min(region.start, typed.len);
            const region_end = @min(region.end, typed.len);
            const region_x = input_x + bold_font.measureLineWidth(typed[0..region_start]);
            renderer.drawRect(.{ .x = region_x, .y = area.y, .width = bold_font.measureLineWidth(typed[region_start..region_end]), .height = line_height }, .{ .fill_color = theme.minibuffer_region });
        }
        renderer.drawText(bold_font, path_text, path_x, area.y, theme.text);
        renderer.drawText(bold_font, typed, input_x, area.y, theme.text);

        // A message (say, why Return didn't work) goes after the input, in brackets, until
        // the next key press. The echo area it would normally use is covered right now.
        // A line search whose regex doesn't parse (yet) says so, the same way.
        const is_invalid_search = self.source == .line_search and self.source.line_search.is_invalid;
        const shown_message = if (message.len == 0 and is_invalid_search) "Invalid regex" else message;
        if (shown_message.len > 0) {
            var message_buffer: [300]u8 = undefined;
            const bracketed = std.fmt.bufPrint(&message_buffer, "[{s}]", .{shown_message}) catch shown_message;
            const message_width = font.measureLineWidth(bracketed);
            const after_input_x = cursor_x + 2 * bold_character_width;
            const right_edge = area.x + area.width - theme.side_padding;
            // If it doesn't fit after a long path, it goes at the right end of the line
            // instead, over a patch of background so it stays readable.
            const message_x = if (after_input_x + message_width <= right_edge) after_input_x else right_edge - message_width;
            if (message_x != after_input_x) {
                renderer.drawRect(.{ .x = message_x - bold_character_width, .y = area.y, .width = area.x + area.width - message_x + bold_character_width, .height = line_height }, .{ .fill_color = theme.background });
            }
            renderer.drawText(font, bracketed, message_x, area.y, theme.warning);
        }

        // The cursor sits where it is in what's typed (not always at the end).
        const cursor_index = @min(self.input_view.cursor(), typed.len);
        const text_cursor_x = input_x + bold_font.measureLineWidth(typed[0..cursor_index]);
        const cursor: core.Rect = .{ .x = text_cursor_x, .y = area.y, .width = bold_character_width, .height = line_height };
        switch (cursor_look) {
            .solid => {
                renderer.drawRect(cursor, .{ .fill_color = theme.cursor });
                // The character under it shows through, like in the text view.
                if (cursor_index < typed.len) renderer.drawText(bold_font, typed[cursor_index .. cursor_index + 1], text_cursor_x, area.y, theme.background);
            },
            .outline => renderer.drawRect(cursor, .{
                .fill_color = .{ 0, 0, 0, 0 },
                .border_width = theme.cursor_outline_width,
                .border_color = theme.cursor,
            }),
            .hidden => {},
        }
    }

    // ---- The candidates ----

    /// One candidate's row in the list, and where its two columns are.
    const CandidateRow = struct {
        /// The candidate, as the source numbers it.
        index: usize,
        is_selected: bool,
        /// The row's top on screen.
        y: f32,
        /// Where the name column starts and how many characters it holds, where the
        /// details column starts, and the right edge they stop at.
        left: f32,
        name_column_count: usize,
        details_x: f32,
        right: f32,
    };

    /// The candidates under the prompt line, as many as fit (`visible_candidate_rows`),
    /// from the first one scrolled to. Each row is its name, with the characters that
    /// matched what's typed in blue, then its details (a file's permissions, size and age;
    /// a command's key and description; where a buffer, project or definition is).
    fn drawCandidates(self: *const Minibuffer, renderer: *core.Renderer, font: *const core.Font, area: core.Rect, now_in_seconds: i64) void {
        const line_height = font.line_height_in_points;
        const character_width = draw_helpers.characterWidth(font);
        const left = theme.side_padding;
        const right = area.x + area.width - theme.side_padding;
        const match_count = self.matching_entry_indices.items.len;
        const line_columns: usize = @intFromFloat(@max(0, (area.width - 2 * theme.side_padding) / character_width));
        const name_column_count = self.nameColumnCount(line_columns);
        const details_x = left + columns(name_column_count) * character_width;
        for (0..visible_candidate_rows) |row_number| {
            const match_index = self.first_visible_match + row_number;
            if (match_index >= match_count) break;
            const row: CandidateRow = .{
                .index = self.matching_entry_indices.items[match_index],
                .is_selected = match_index == self.selected_match,
                .y = area.y + columns(row_number + 1) * line_height,
                .left = left,
                .name_column_count = name_column_count,
                .details_x = details_x,
                .right = right,
            };
            if (row.is_selected) {
                renderer.drawRect(.{ .x = 0, .y = row.y, .width = area.width, .height = line_height }, .{ .fill_color = theme.selection_background });
            }
            // A few sources draw their rows themselves: a line in its syntax colours.
            switch (self.source) {
                .line_search => |*search| drawSearchLine(renderer, font, search, row.index, row.is_selected, left, row.y, right),
                .symbol_list => |*list| list.drawRow(renderer, font, row.index, self.input(), left, row.y, details_x - 2 * character_width, details_x, right),
                .definition_list => |*list| list.drawRow(renderer, font, row.index, self.input(), left, row.y, details_x - 2 * character_width, details_x, right),
                else => self.drawCandidateRow(renderer, font, row, now_in_seconds),
            }
        }
    }

    /// A candidate's row, for the sources that don't draw their own: its name (shortened
    /// to fit the column), then its details.
    fn drawCandidateRow(self: *const Minibuffer, renderer: *core.Renderer, font: *const core.Font, row: CandidateRow, now_in_seconds: i64) void {
        const character_width = draw_helpers.characterWidth(font);
        const full_name = self.source.name(row.index);
        // Long names are shortened to fit the column: file-list entries are paths, so
        // their folders are abbreviated first; other names lose their middle. The column
        // is the longest name plus a gap of 4; allow a little of the gap, since measured
        // text can come out a fraction wider than its character count.
        const name_room = columns(row.name_column_count - 2) * character_width;
        var name_buffer: [512]u8 = undefined;
        const name = switch (self.source) {
            .file_list => core.fitPath(&name_buffer, full_name, font, name_room),
            else => core.fitText(&name_buffer, full_name, font, name_room, .middle),
        };
        // The characters that matched what you typed are drawn in blue, showing why
        // this candidate is in the list.
        var matched = [_]bool{false} ** (max_name_length + 1);
        switch (self.source) {
            .file_browser => FileBrowser.markMatches(name, self.input(), &matched),
            .file_list => FileList.markMatches(name, self.input(), &matched),
            .command_list => CommandList.markMatches(name, self.input(), &matched),
            .buffer_list => BufferList.markMatches(name, self.input(), &matched),
            .project_list => ProjectList.markMatches(name, self.input(), &matched),
            .variable_list => VariableList.markMatches(name, self.input(), &matched),
            .fold_list => FoldList.markMatches(name, self.input(), &matched),
            .prompt, .line_search, .symbol_list, .definition_list => unreachable, // their own rows
        }
        // In C-x b, buffers that aren't files are fainter, so the files stand out.
        const is_other_buffer = self.source == .buffer_list and !self.source.buffer_list.entries[row.index].is_file;
        draw_helpers.drawTextWithHighlights(renderer, font, name, row.left, row.y, if (is_other_buffer) theme.title_text else theme.text, theme.match, &matched);
        const after_name_x = row.left + font.measureLineWidth(name);

        switch (self.source) {
            .file_browser, .file_list => {
                const entry = self.source.fileEntry(row.index).?;
                if (entry.is_directory) renderer.drawText(font, "/", after_name_x, row.y, theme.text);
                draw_helpers.drawPermissions(renderer, font, row.details_x, row.y, entry);
                var size_buffer: [16]u8 = undefined;
                const size_x = row.details_x + 13 * character_width;
                draw_helpers.drawRightAligned(renderer, font, directory.formatSize(&size_buffer, entry.size_in_bytes), size_x, 6, row.y, theme.size);
                var time_buffer: [32]u8 = undefined;
                const time_x = size_x + 10 * character_width;
                renderer.drawText(font, directory.formatTimeAgo(&time_buffer, entry.modified_time_in_seconds, now_in_seconds), time_x, row.y, theme.time);
            },
            // Where it is, shortened to fit (folders abbreviated first).
            .buffer_list => |*list| drawPathDetail(renderer, font, list.entries[row.index].detail, row),
            .project_list => |*list| drawPathDetail(renderer, font, list.entries[row.index].detail, row),
            // How many folds it would make.
            .fold_list => |*list| renderer.drawText(font, list.entries[row.index].count_text, row.details_x, row.y, theme.annotation),
            .variable_list => |*list| {
                // Its value, in the match colour (a tick for a set's value in the set),
                // then what it does.
                const entry = list.entries[row.index];
                renderer.drawText(font, entry.value, row.details_x, row.y, theme.match);
                const icon_size = core.IconSize.small.points();
                if (entry.is_in_set) core.drawIcon(renderer, .check, row.details_x, row.y + (font.line_height_in_points - icon_size) / 2, .small, theme.match);
                const value_columns: usize = if (list.mode == .members) 3 else if (entry.value.len > 0) @max(entry.value.len, 8) + 3 else 0;
                const description_x = row.details_x + @as(f32, @floatFromInt(value_columns)) * character_width;
                renderer.drawText(font, entry.description, description_x, row.y, theme.annotation);
            },
            .command_list => |*list| {
                var binding_buffer: [64]u8 = undefined;
                if (list.bindingText(row.index, &binding_buffer)) |binding| {
                    renderer.drawText(font, binding, after_name_x + character_width, row.y, theme.match);
                }
                // The description, cut off with "..." if it doesn't fit.
                const available_columns: usize = @intFromFloat(@max(0, (row.right - row.details_x) / character_width));
                const description = list.description(row.index);
                if (description.len <= available_columns) {
                    renderer.drawText(font, description, row.details_x, row.y, theme.annotation);
                } else if (available_columns > 3) {
                    renderer.drawText(font, description[0 .. available_columns - 3], row.details_x, row.y, theme.annotation);
                    renderer.drawText(font, "...", row.details_x + columns(available_columns - 3) * character_width, row.y, theme.annotation);
                }
            },
            .prompt, .line_search, .symbol_list, .definition_list => unreachable, // their own rows
        }
    }

    /// A path in the details column, faint, shortened to fit (folders abbreviated first).
    fn drawPathDetail(renderer: *core.Renderer, font: *const core.Font, path: []const u8, row: CandidateRow) void {
        var detail_buffer: [1024]u8 = undefined;
        renderer.drawText(font, core.fitPath(&detail_buffer, path, font, @max(0, row.right - row.details_x)), row.details_x, row.y, theme.annotation);
    }

    /// Width of the name column, in characters: the longest name on screen plus a
    /// gap of 4, like Emacs's Marginalia. (Directories count their trailing "/".)
    /// (A command's key binding counts as part of its name here.) Names only get
    /// shortened when they don't fit beside the details in `available_columns`.
    fn nameColumnCount(self: *const Minibuffer, available_columns: usize) usize {
        var longest_name_length: usize = 0;
        var longest_detail_length: usize = 0;
        const last_visible_match = @min(self.first_visible_match + visible_candidate_rows, self.matching_entry_indices.items.len);
        for (self.matching_entry_indices.items[self.first_visible_match..last_visible_match]) |index| {
            var length = self.source.name(index).len;
            switch (self.source) {
                .file_browser, .file_list => if (self.source.fileEntry(index).?.is_directory) {
                    length += 1;
                },
                .command_list => |*list| {
                    var binding_buffer: [64]u8 = undefined;
                    if (list.bindingText(index, &binding_buffer)) |binding| length += 1 + binding.len;
                },
                .prompt => unreachable,
                .line_search => {},
                .buffer_list => |*list| longest_detail_length = @max(longest_detail_length, list.entries[index].detail.len),
                .definition_list => |*list| longest_detail_length = @max(longest_detail_length, list.entries[index].detail.len),
                .project_list => |*list| longest_detail_length = @max(longest_detail_length, list.entries[index].detail.len),
                .variable_list => |*list| longest_detail_length = @max(longest_detail_length, list.entries[index].value.len + 3 + list.entries[index].description.len),
                .fold_list => |*list| longest_detail_length = @max(longest_detail_length, list.entries[index].count_text.len),
                .symbol_list => |*list| {
                    length = list.columns(index);
                    longest_detail_length = @max(longest_detail_length, list.entries[index].detail.len);
                },
            }
            longest_name_length = @max(longest_name_length, length);
        }
        // How much room the details after the name need.
        const details_columns: usize = switch (self.source) {
            .file_browser, .file_list => 40, // permissions, size, and how long ago
            .command_list => 30, // the start of the description, at least
            .buffer_list, .definition_list, .symbol_list, .project_list, .variable_list, .fold_list => @min(longest_detail_length, 40), // where it is (shortened beyond that)
            .prompt, .line_search => 0,
        };
        const most_name_columns = @max(min_name_column_count, available_columns -| details_columns);
        return @min(longest_name_length + 4, most_name_columns);
    }
};

/// One line of a line search: its number, dimmed, then the line in its syntax colours
/// with every match behind a highlight (brighter on the selected line).
///
///     21   const bonus_consecutive = 8;
fn drawSearchLine(renderer: *core.Renderer, font: *const core.Font, search: *const LineSearch, line_index: usize, is_selected: bool, left: f32, y: f32, right_edge: f32) void {
    var number_buffer: [16]u8 = undefined;
    const number_text = std.fmt.bufPrint(&number_buffer, "{d}", .{line_index + 1}) catch "";
    const character_width = draw_helpers.characterWidth(font);
    draw_helpers.drawRightAligned(renderer, font, number_text, left, 6, y, theme.title_text);
    const text_x = left + 8 * character_width;
    const line = search.lines[line_index];

    // Where the matches are (the first 64 on the line, plenty for one line).
    const Collector = struct {
        spans: *[64]code_line.Span,
        count: *usize,
        fn add(self: @This(), match: pattern_module.Match) void {
            if (self.count.* == self.spans.len) return;
            self.spans[self.count.*] = .{ .start = match.start, .end = match.end };
            self.count.* += 1;
        }
    };
    var spans: [64]code_line.Span = undefined;
    var span_count: usize = 0;
    if (search.pattern) |*pattern| pattern.findAll(line, Collector{ .spans = &spans, .count = &span_count }, Collector.add);

    renderer.setClip(.{ .x = text_x, .y = y, .width = @max(0, right_edge - text_x), .height = font.line_height_in_points });
    defer renderer.setClip(null);
    const highlight_color = if (is_selected) theme.search_current_match else theme.search_other_match;
    code_line.draw(renderer, font, code_line.kindsForLine(search.kinds, search.text, line), line, text_x, y, spans[0..span_count], highlight_color);
}

fn columns(count: usize) f32 {
    return @floatFromInt(count);
}

// ---- Commands ----

/// The commands for the minibuffer while it's open (bound in `keymap` below).
pub const commands = struct {
    pub const next = Command{ .name = "prompt-next", .description = "Select the next candidate", .run = next_ };
    pub const previous = Command{ .name = "prompt-previous", .description = "Select the previous candidate (or the prompt)", .run = previous_ };
    pub const complete = Command{ .name = "prompt-complete", .description = "Fill in the selected candidate", .run = complete_ };
    pub const delete_backward = Command{ .name = "prompt-delete-left", .description = "Delete a character (or the region), or go up a directory", .run = deleteBackward };
    pub const exit = Command{ .name = "prompt-accept", .description = "Choose the selection", .run = exit_ };
    pub const self_insert = Command{ .name = "prompt-type-character", .description = "Type into the minibuffer", .run = selfInsert };
    pub const line_search_to_results = Command{ .name = "line-search-to-results", .description = "Show C-s's matches as search results, to step through", .run = lineSearchToResults };
    pub const line_search_project = Command{ .name = "line-search-project", .description = "Search the whole project for what C-s is searching for", .run = lineSearchProject };

    fn minibuffer(context: *Context) ?*Minibuffer {
        return if (context.editor.minibuffer) |*open_minibuffer| open_minibuffer else null;
    }

    fn next_(context: *Context) !void {
        const open_minibuffer = minibuffer(context) orelse return;
        // C-s C-s: an empty line search searches for the last thing searched for.
        if (open_minibuffer.source == .line_search and open_minibuffer.input().len == 0) {
            const last = context.editor.lastLineSearch();
            if (last.len > 0) return open_minibuffer.setInput(last);
        }
        open_minibuffer.selectNext();
    }

    fn previous_(context: *Context) !void {
        (minibuffer(context) orelse return).selectPrevious();
    }

    fn complete_(context: *Context) !void {
        try (minibuffer(context) orelse return).complete();
    }

    fn deleteBackward(context: *Context) !void {
        const open_minibuffer = minibuffer(context) orelse return;
        if (try open_minibuffer.deleteBackwardFromEmpty()) return;
        // Otherwise the usual DEL: the character before the cursor, or the region.
        try text_view_module.commands.delete_backward_char.run(context);
    }

    fn selfInsert(context: *Context) !void {
        const character = context.typed_character orelse return;
        try (minibuffer(context) orelse return).typeCharacter(character, context.editor.home_path);
    }

    /// C-c C-o in C-s: its matches in this file, as search results (like Ivy's occur).
    fn lineSearchToResults(context: *Context) !void {
        try searchFromLineSearch(context, .this_file);
    }

    /// C-c C-p in C-s: the same search, across the whole project.
    fn lineSearchProject(context: *Context) !void {
        try searchFromLineSearch(context, .project);
    }

    fn searchFromLineSearch(context: *Context, scope: enum { this_file, project }) !void {
        const editor = context.editor;
        const open_minibuffer = minibuffer(context) orelse return;
        if (open_minibuffer.source != .line_search) return;
        const text_view = editor.mainTextView() orelse return;
        if (open_minibuffer.input().len == 0) return editor.showMessage("Type something to search for first", .{});
        // Copied, since closing the minibuffer frees what's typed.
        var query_buffer: [256]u8 = undefined;
        const query = query_buffer[0..open_minibuffer.input().len];
        @memcpy(query, open_minibuffer.input());
        const file_path = text_view.path();
        const file_directory = directory.parentPath(file_path);
        const search_directory = switch (scope) {
            .this_file => file_directory,
            .project => files_under.suggestSearchDirectory(file_directory),
        };
        const only_file: ?[]const u8 = if (scope == .this_file) directory.lastPathComponent(file_path) else null;
        // Closed first: that puts the file back as it was (cursor, no highlights) while
        // it's still the main view. The paths point into the file's view, which stays.
        editor.closeMinibuffer();
        _ = editor.tryProjectSearch(search_directory, query, only_file);
    }

    /// Return: the source decides what it means; the editor carries it out.
    fn exit_(context: *Context) !void {
        const editor = context.editor;
        const open_minibuffer = minibuffer(context) orelse return;
        switch (try open_minibuffer.accept()) {
            .stay_open => {},
            .no_match => if (open_minibuffer.source == .prompt) {
                if (open_minibuffer.source.prompt.question == .goto_line) editor.showMessage("Please enter a number", .{});
            } else editor.showMessage("[No match]", .{}),
            .project_search => |request| {
                // Searched before closing, since the request points into the minibuffer. A
                // problem (like a regex rg can't read) leaves it open to fix.
                if (editor.tryProjectSearch(request.directory, request.query, null)) editor.closeMinibuffer();
            },
            .open_path => |path| {
                defer editor.allocator.free(path);
                try editor.openPath(path, null);
                editor.closeMinibuffer();
            },
            .find_files_in => |path| {
                // Swap in the file list; the minibuffer stays open, so it doesn't slide.
                defer editor.allocator.free(path);
                try editor.replaceMinibuffer(.{ .file_list = try FileList.init(editor.allocator, path) });
            },
            .goto_line => |line_number| {
                editor.closeMinibuffer();
                if (editor.focusedTextView()) |text_view| text_view.goToLine(line_number);
            },
            .install_grammar => |name| {
                editor.installGrammar(name);
                editor.closeMinibuffer();
            },
            .switch_to_buffer => |target| {
                editor.closeMinibuffer();
                editor.switchToBuffer(target);
            },
            .go_to_position => |position| {
                // Closing puts the cursor back where the search started; that's where the
                // mark goes, so C-x C-x jumps back there.
                editor.closeMinibuffer();
                if (editor.focusedTextView()) |text_view| text_view.goToPosition(position);
            },
            .add_to_graph => |target| {
                editor.closeMinibuffer();
                if (editor.focusedGraph()) |graph| graph.addSymbol(target) catch |err| editor.showMessage("Couldn't add it: {s}", .{@errorName(err)});
            },
            .go_to_symbol => |location| {
                // Copied: closing frees the list.
                var path_buffer: [4096]u8 = undefined;
                const path = path_buffer[0..@min(location.path.len, path_buffer.len)];
                @memcpy(path, location.path[0..path.len]);
                editor.closeMinibuffer();
                try editor.goToSymbol(path, location.line, location.column);
            },
            .pick_project => |picked| try editor.startInProject(picked.project, picked.then),
            .fold => |kind| {
                editor.closeMinibuffer();
                const text_view = editor.focusedTextView() orelse return;
                const root = text_view.syntaxRoot() orelse return;
                const added = try text_view.foldAllOf(root, kind);
                if (added == 0) editor.showMessage("All folded already", .{});
            },
            .set_variable => |change| {
                const name = variables_module.nameAt(change.index);
                editor.variables.setText(change.index, change.value) catch return editor.showMessage("{s} can't be {s}", .{ name, change.value });
                editor.closeMinibuffer();
                var buffer: [32]u8 = undefined;
                editor.showMessage("{s}: {s}", .{ name, editor.variables.text(change.index, &buffer) });
            },
            .pick_variable => |index| switch (variables_module.kindAt(index)) {
                .choice => {
                    const list = try VariableList.init(editor.allocator, &editor.variables, .{ .choices = index });
                    const current = list.current;
                    try editor.replaceMinibuffer(.{ .variable_list = list });
                    if (current) |at| if (editor.minibuffer) |*open| open.selectEntry(at);
                },
                .set => try editor.replaceMinibuffer(.{ .variable_list = try VariableList.init(editor.allocator, &editor.variables, .{ .members = index }) }),
                .integer => try editor.replaceMinibuffer(.{ .prompt = Prompt.initVariableValue(index) }),
                .boolean => {},
            },
            .toggle_in_set => |change| {
                var buffer: [256]u8 = undefined;
                const value = variables_module.toggledSetText(&editor.variables, change.index, change.member, &buffer);
                editor.variables.setText(change.index, value) catch {};
                // The list again, ticked anew, on the same row.
                const row = if (editor.minibuffer) |*open| open.selectedIndex() else null;
                try editor.replaceMinibuffer(.{ .variable_list = try VariableList.init(editor.allocator, &editor.variables, .{ .members = change.index }) });
                if (row) |at| if (editor.minibuffer) |*open| open.selectEntry(at);
            },
            .go_to_definition => |chosen| {
                // Copied: closing frees the list. Closed first, so the jump starts from the
                // file M-. was pressed in.
                var path_buffer: [4096]u8 = undefined;
                const path = path_buffer[0..@min(chosen.path.len, path_buffer.len)];
                @memcpy(path, chosen.path[0..path.len]);
                editor.closeMinibuffer();
                try editor.jumpToDefinition(path, chosen.position);
            },
            .run_command => |chosen| {
                // Close first, so the command acts on whatever had focus before M-x.
                editor.closeMinibuffer();
                editor.rememberCommand(chosen);
                editor.runCommand(chosen, null);
            },
        }
    }
};

/// The minibuffer's own keys first, then the text editing keys for one line (C-a, C-e,
/// M-f, M-b, C-k, M-d, C-w, M-w, C-y, C-SPC, C-/, ...), which act on what's typed.
pub const keymap = [_]command.Binding{
    bind("C-s", &commands.next),
    bind("C-r", &commands.previous),
    bind("C-n", &commands.next),
    bind("<down>", &commands.next),
    bind("C-p", &commands.previous),
    bind("<up>", &commands.previous),
    bind("TAB", &commands.complete),
    bind("DEL", &commands.delete_backward),
    bind("RET", &commands.exit),
    bind("C-c C-o", &commands.line_search_to_results),
    bind("C-c C-p", &commands.line_search_project),
} ++ text_view_module.single_line_keymap;
