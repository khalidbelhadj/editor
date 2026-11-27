//! The editor: what's on screen, how key presses become commands, and the layout.
//!
//!   +--------------------------------+
//!   | title bar                      |
//!   | the main view: a file being    |
//!   | edited, or a directory (dired) |
//!   | modeline                       |
//!   | minibuffer                     |  one line when closed (the "echo area"),
//!   +--------------------------------+  taller when C-x C-f opens it
//!
//! Key presses go to whatever has focus first (the minibuffer if it's open, otherwise the
//! main view), then to the global keymap below. Each feature defines its own commands and
//! keymap next to its code: text_view.zig, dired.zig, minibuffer.zig.

const std = @import("std");
const kit = @import("kit");
const c = kit.c;
const theme = @import("theme.zig");
const keys = @import("keys.zig");
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;
const directory = @import("directory.zig");
const minibuffer_module = @import("minibuffer.zig");
const Minibuffer = minibuffer_module.Minibuffer;
const visible_candidate_rows = minibuffer_module.visible_candidate_rows;
const FileBrowser = @import("file_browser.zig").FileBrowser;
const files_under = @import("files_under.zig");
const dired_module = @import("dired.zig");
const Dired = dired_module.Dired;
const text_view_module = @import("text_view.zig");
const KillRing = @import("kill_ring.zig").KillRing;
const CommandList = @import("command_list.zig").CommandList;
const TextView = text_view_module.TextView;
const diff_view_module = @import("diff_view.zig");
const DiffView = diff_view_module.DiffView;
const status_view_module = @import("status_view.zig");
const StatusView = status_view_module.StatusView;
const commit_view_module = @import("commit_view.zig");
const CommitView = commit_view_module.CommitView;
const results_view_module = @import("results_view.zig");
const ResultsView = results_view_module.ResultsView;
const Prompt = @import("prompt.zig").Prompt;
const buffer_list = @import("buffer_list.zig");
const grammars = @import("grammars.zig");
const git = @import("git.zig");
const minimap = @import("minimap.zig");
const Buffer = @import("buffer.zig").Buffer;

/// Commands that work wherever you are.
pub const commands = struct {
    pub const find_file = Command{ .name = "find-file", .description = "Open a file or directory", .run = findFile };
    pub const find_file_in_directory = Command{ .name = "find-file-in-directory", .description = "Pick a directory, then fuzzy-find any file under it", .run = findFileInDirectory };
    pub const keyboard_quit = Command{ .name = "keyboard-quit", .description = "Cancel what's in progress", .run = keyboardQuit };
    pub const quit = Command{ .name = "save-buffers-kill-terminal", .description = "Quit the editor", .run = quit_ };
    pub const install_grammar = Command{ .name = "install-grammar", .description = "Download and build a language's tree-sitter grammar", .run = installGrammar_ };
    pub const switch_to_buffer = Command{ .name = "switch-to-buffer", .description = "Show another open buffer", .run = switchToBuffer_ };
    pub const kill_buffer = Command{ .name = "kill-buffer", .description = "Close this buffer", .run = killBuffer };
    pub const project_search = Command{ .name = "project-search", .description = "Search every file in the project for a regex", .run = projectSearch };
    pub const next_result = Command{ .name = "next-error", .description = "Open the next search result", .run = nextResult };
    pub const previous_result = Command{ .name = "previous-error", .description = "Open the previous search result", .run = previousResult };
    pub const go_back = Command{ .name = "go-back", .description = "Go back to the view you came from (like search results)", .run = goBack_ };
    pub const minimap_mode = Command{ .name = "minimap-mode", .description = "Show or hide the minimap next to files", .run = toggleMinimap };
    pub const git_status = Command{ .name = "git-status", .description = "Show the repository's changed files", .run = gitStatus };
    pub const execute_extended_command = Command{ .name = "execute-extended-command", .description = "Run any command by name", .run = executeExtendedCommand };

    /// M-x: lists the commands that make sense where you are, recently used first.
    fn executeExtendedCommand(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const available, const keymaps = editor.commandsForMainView();
        const list = try CommandList.init(editor.allocator, available, keymaps, editor.command_history.items);
        try editor.openMinibuffer(.{ .command_list = list });
    }

    /// M-x install-grammar: asks which language, then installs its grammar in the background.
    fn installGrammar_(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        try editor.openMinibuffer(.{ .prompt = .{ .question = .install_grammar } });
    }

    /// C-x b: the open buffers, files first, then everything else.
    fn switchToBuffer_(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        if (editor.buffers.items.len < 2) return editor.showMessage("No other buffers", .{});
        try editor.openMinibuffer(.{ .buffer_list = try editor.listBuffers() });
    }

    /// C-x k: closes the buffer on screen. A file with unsaved changes needs a second
    /// C-x k, like quitting.
    fn killBuffer(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        if (editor.mainTextView()) |text_view| {
            if (text_view.buffer.is_modified and context.previous_command != &kill_buffer) {
                return editor.showMessage("{s} has unsaved changes: C-x k again to close it anyway", .{directory.lastPathComponent(text_view.path())});
            }
        }
        editor.closeBuffer(0);
    }

    /// C-x p s: asks what to search for, in the project around the current directory
    /// (the nearest folder with .git, like C-x p f).
    fn projectSearch(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const directory_to_search = files_under.suggestSearchDirectory(editor.currentDirectory());
        try editor.openMinibuffer(.{ .prompt = try Prompt.initProjectSearch(editor.allocator, directory_to_search, editor.home_path) });
    }

    fn nextResult(context: *Context) !void {
        try context.editor.stepSearchResult(.next);
    }

    fn previousResult(context: *Context) !void {
        try context.editor.stepSearchResult(.previous);
    }

    /// M-,: back to the view this one was opened from.
    fn goBack_(context: *Context) !void {
        context.editor.goBack();
    }

    fn toggleMinimap(context: *Context) !void {
        context.editor.show_minimap = !context.editor.show_minimap;
    }

    /// C-x g: the status of the repository the current file or directory is in.
    fn gitStatus(context: *Context) !void {
        try context.editor.openStatus();
    }

    fn findFile(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const browser = try FileBrowser.init(editor.allocator, editor.currentDirectory(), .find_file);
        try editor.openMinibuffer(.{ .file_browser = browser });
    }

    fn findFileInDirectory(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const start = files_under.suggestSearchDirectory(editor.currentDirectory());
        const browser = try FileBrowser.init(editor.allocator, start, .pick_directory);
        try editor.openMinibuffer(.{ .file_browser = browser });
    }

    /// C-g: closes the minibuffer, cancels a search (back to where it started), or stops
    /// showing the region.
    fn keyboardQuit(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) {
            editor.closeMinibuffer();
        } else if (editor.focusedTextView()) |text_view| {
            text_view_module.commands.cancelSearch(text_view);
            text_view.deactivateMark();
        }
        editor.showMessage("Quit", .{});
    }

    /// Asks for a second C-x C-c before throwing away unsaved changes.
    /// Asks for a second C-x C-c while any open file has unsaved changes.
    fn quit_(context: *Context) !void {
        const editor = context.editor;
        const unsaved = editor.unsavedFiles();
        if (unsaved.count > 0 and context.previous_command != &quit) {
            if (unsaved.count == 1) return editor.showMessage("{s} has unsaved changes: C-x C-c again to quit anyway", .{unsaved.first});
            return editor.showMessage("{s} and {d} more have unsaved changes: C-x C-c again to quit anyway", .{ unsaved.first, unsaved.count - 1 });
        }
        editor.should_quit = true;
    }
};

pub const global_keymap = [_]command.Binding{
    bind("C-x C-f", &commands.find_file),
    bind("C-x p f", &commands.find_file_in_directory),
    bind("C-x g", &commands.git_status),
    bind("C-x b", &commands.switch_to_buffer),
    bind("C-x k", &commands.kill_buffer),
    bind("C-x p s", &commands.project_search),
    bind("M-,", &commands.go_back),
    bind("M-g n", &commands.next_result),
    bind("M-g p", &commands.previous_result),
    bind("M-x", &commands.execute_extended_command),
    bind("C-x C-c", &commands.quit),
    bind("C-g", &commands.keyboard_quit),
    bind("ESC", &commands.keyboard_quit),
};

/// What M-x lists in each kind of view: that view's commands plus the global ones. And
/// where to look up their key bindings. Collected by the compiler.
const text_view_commands = command.collect(&.{ text_view_module.commands, commands });
const dired_commands = command.collect(&.{ dired_module.commands, commands });
const text_view_keymaps = [_][]const command.Binding{ &text_view_module.keymap, &global_keymap };
const dired_keymaps = [_][]const command.Binding{ &dired_module.keymap, &global_keymap };
const diff_commands = command.collect(&.{ diff_view_module.commands, commands });
const diff_keymaps = [_][]const command.Binding{ &diff_view_module.keymap, &global_keymap };
const status_commands = command.collect(&.{ status_view_module.commands, commands });
const status_keymaps = [_][]const command.Binding{ &status_view_module.keymap, &global_keymap };
const commit_commands = command.collect(&.{ commit_view_module.commands, commands });
const commit_keymaps = [_][]const command.Binding{ &commit_view_module.keymap, &global_keymap };
const results_commands = command.collect(&.{ results_view_module.commands, commands });
const results_keymaps = [_][]const command.Binding{ &results_view_module.keymap, &global_keymap };

/// How many M-x commands to remember.
const max_command_history = 100;

/// Where key presses go first, and what plain typing does there.
const Focus = struct {
    keymap: []const command.Binding,
    /// What an unbound typed character runs, if anything.
    self_insert: ?*const Command,
};

/// How the text cursor looks this frame.
pub const CursorLook = enum {
    /// A filled block: the window is focused and the cursor is in the "on" half of a blink.
    solid,
    /// Just a border: the window isn't focused (like Emacs).
    outline,
    /// The "off" half of a blink.
    hidden,
};

/// What the main view is showing.
const MainView = union(enum) {
    text: TextView,
    directory: Dired,
    /// Two files side by side (started with --diff, or opened from the git status).
    diff: DiffView,
    /// The git status (C-x g).
    status: StatusView,
    /// One commit, opened from the git status.
    commit: CommitView,
    /// Search results from C-x p s.
    results: ResultsView,

    fn deinit(self: *MainView) void {
        switch (self.*) {
            .text => |*text_view| text_view.deinit(),
            .directory => |*dired| dired.deinit(),
            .diff => |*diff_view| diff_view.deinit(),
            .status => |*status_view| status_view.deinit(),
            .commit => |*commit_view| commit_view.deinit(),
            .results => |*results_view| results_view.deinit(),
        }
    }

    /// The directory this view is in: where C-x C-f starts, and C-x p s searches from.
    pub fn directoryPath(self: *const MainView) []const u8 {
        return switch (self.*) {
            .directory => |*dired| dired.path,
            .text => |*text_view| directory.parentPath(text_view.path()),
            .diff => |*diff_view| directory.parentPath(diff_view.rightPath()),
            .status => |*status_view| status_view.root(),
            .commit => |*commit_view| commit_view.root,
            .results => |*results_view| results_view.directory(),
        };
    }
};

/// One open buffer: a view of something (a file, a directory, the git status, a commit,
/// a diff, search results), kept open while you switch between them. Allocated, so it
/// stays at the same address and anything can point into it.
pub const OpenBuffer = struct {
    view: MainView,
};

fn copyInto(buffer: []u8, text: []const u8) []const u8 {
    const length = @min(buffer.len, text.len);
    @memcpy(buffer[0..length], text[0..length]);
    return buffer[0..length];
}

/// The fonts the editor draws with.
pub const Fonts = struct {
    /// JetBrains Mono: file contents, lists, the minibuffer.
    code: *const kit.Font,
    /// JetBrains Mono Bold: paths and names, which Emacs shows in bold.
    code_bold: *const kit.Font,
    /// DM Sans: the title bar.
    title: *const kit.Font,
    /// JetBrains Mono, tiny: the minimap's text.
    minimap: *const kit.Font,
};

/// How fast the minibuffer slides open and closed. See `kit.glideTowards`.
const minibuffer_slide_speed = 25;
/// Longer than any binding; a longer run of unbound keys just starts over.
const max_sequence_length = 8;

pub const Editor = struct {
    allocator: std.mem.Allocator,
    /// For running programs (git).
    io: std.Io,
    code_font: *const kit.Font,
    code_bold_font: *const kit.Font,
    title_font: *const kit.Font,
    minimap_font: *const kit.Font,
    /// Shown as "~" in paths. Empty if $HOME isn't set.
    home_path: []const u8,

    /// tree-sitter grammars, loaded when a file in their language first opens.
    grammar_registry: *grammars.Registry,
    /// A grammar being installed in the background, if any.
    grammar_installation: ?*grammars.Installation = null,
    /// Languages whose missing grammar has been mentioned (once is enough).
    suggested_grammar: [@typeInfo(@import("syntax.zig").Language).@"enum".fields.len]bool = @splat(false),
    /// Every open buffer, most recently shown first: the first is the one on screen.
    /// Opening something you already have open shows its buffer again, as you left it.
    buffers: std.ArrayList(*OpenBuffer) = .empty,
    /// A double click in the git status or a commit asking to open something, opened at
    /// the end of the frame (after the view being drawn is done with).
    pending_open_from_status: ?status_view_module.OpenRequest = null,
    pending_open_from_commit: ?usize = null,
    pending_open_from_results: ?results_view_module.ResultId = null,
    /// Open while C-x C-f is asking for a file.
    minibuffer: ?Minibuffer = null,
    /// Animated, so the minibuffer slides rather than jumps.
    minibuffer_height_in_points: f32,

    /// The start of a key sequence, like "C-x", waiting for the rest.
    pending_keys: [max_sequence_length]keys.Key = undefined,
    pending_key_count: usize = 0,
    /// The command that ran most recently (commands can check it, say to confirm).
    last_command: ?*const Command = null,
    /// Cut and copied text, shared by every view, and in step with the system clipboard.
    kill_ring: KillRing,
    /// A double click in dired, waiting until the end of the frame to open the entry.
    pending_open_from_dired: bool = false,
    /// Commands run from M-x, most recent first, no repeats: M-x lists these first.
    command_history: std.ArrayList(*const Command) = .empty,
    /// The last line search (C-s): an empty C-s searches for it again.
    last_line_search_buffer: [256]u8 = undefined,
    last_line_search_length: usize = 0,
    /// Shown in the echo area until the next key press, like "C-x q is undefined".
    message_buffer: [256]u8 = undefined,
    message_length: usize = 0,

    /// The minimap on the right of files and diffs (M-x minimap-mode).
    show_minimap: bool = true,
    /// How tall the main view was last frame, so a file opened at a line can put that
    /// line in the middle before it's drawn for the first time.
    main_area_height: f32 = 0,
    /// The text view's minimap's mouse state.
    text_minimap: minimap.Minimap = .{},

    should_quit: bool = false,
    /// Time since the last key press, for blinking the cursor.
    seconds_since_last_key_press: f32 = 0,

    /// Opens `start_path` (a file or directory), or the current directory if null.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, fonts: Fonts, start_path: ?[]const u8) !Editor {
        const absolute_start_path = try directory.absolutePath(allocator, start_path orelse ".");
        defer allocator.free(absolute_start_path);
        return initShowing(allocator, io, fonts, try openMainView(allocator, absolute_start_path, null, fonts.code));
    }

    /// Opens a side-by-side diff of two files.
    pub fn initDiff(allocator: std.mem.Allocator, io: std.Io, fonts: Fonts, left_path: []const u8, right_path: []const u8) !Editor {
        const absolute_left = try directory.absolutePath(allocator, left_path);
        defer allocator.free(absolute_left);
        const absolute_right = try directory.absolutePath(allocator, right_path);
        defer allocator.free(absolute_right);
        var editor = try initShowing(allocator, io, fonts, .{ .diff = try DiffView.open(allocator, absolute_left, absolute_right, fonts.code) });
        // The grammars weren't ready when the diff opened.
        editor.shownView().diff.colourSides();
        return editor;
    }

    fn initShowing(allocator: std.mem.Allocator, io: std.Io, fonts: Fonts, first_view: MainView) !Editor {
        var view = first_view;
        errdefer view.deinit();
        const home_path = if (c.getenv("HOME")) |home| std.mem.span(home) else "";
        const grammar_registry = try allocator.create(grammars.Registry);
        errdefer allocator.destroy(grammar_registry);
        grammar_registry.* = try grammars.Registry.init(allocator, home_path);
        var editor: Editor = .{
            .grammar_registry = grammar_registry,
            .allocator = allocator,
            .io = io,
            .code_font = fonts.code,
            .code_bold_font = fonts.code_bold,
            .title_font = fonts.title,
            .minimap_font = fonts.minimap,
            .home_path = if (c.getenv("HOME")) |home| std.mem.span(home) else "",
            .minibuffer_height_in_points = fonts.code.line_height_in_points,
            .kill_ring = .{ .allocator = allocator },
        };
        grammars.active = grammar_registry;
        try editor.addBuffer(view);
        return editor;
    }

    pub fn deinit(self: *Editor) void {
        if (self.minibuffer) |*minibuffer| minibuffer.deinit();
        for (self.buffers.items) |open_buffer| {
            open_buffer.view.deinit();
            self.allocator.destroy(open_buffer);
        }
        self.buffers.deinit(self.allocator);
        // After the buffers: their syntax trees use the grammars.
        if (self.grammar_installation) |installation| installation.finish();
        grammars.active = null;
        self.grammar_registry.deinit();
        self.allocator.destroy(self.grammar_registry);
        self.kill_ring.deinit();
        self.command_history.deinit(self.allocator);
    }

    /// One frame: handle this frame's input, then draw. Returns false to quit.
    /// The kit calls this every frame, including while the window is being resized.
    pub fn frame(self: *Editor, renderer: *kit.Renderer, app: *kit.App) bool {
        // Typing shows the cursor straight away and restarts the blinking.
        self.seconds_since_last_key_press += app.seconds_since_last_frame;
        if (app.inputEvents().len > 0) self.seconds_since_last_key_press = 0;
        self.handleInput(app.inputEvents());
        self.checkGrammarInstallation();
        self.draw(renderer, app);
        return !self.should_quit;
    }

    // ---- Key presses ----

    pub fn handleInput(self: *Editor, events: []const kit.InputEvent) void {
        for (events) |event| self.handleKey(keys.fromInputEvent(event));
    }

    /// Adds the key to any half-typed sequence, then looks the sequence up: first where the
    /// focus is, then in the global keymap. A match runs its command; the start of a longer
    /// binding waits for more keys; a plain typed character falls back to self-insert.
    fn handleKey(self: *Editor, key: keys.Key) void {
        self.message_length = 0; // like Emacs, a new key press clears the last message

        // C-g cancels from anywhere, even halfway through a sequence like "C-x C-g".
        if (key.eql(.{ .code = 'g', .ctrl = true })) {
            self.pending_key_count = 0;
            return self.runCommand(&commands.keyboard_quit, null);
        }

        if (self.pending_key_count == max_sequence_length) self.pending_key_count = 0;
        self.pending_keys[self.pending_key_count] = key;
        self.pending_key_count += 1;
        const sequence = self.pending_keys[0..self.pending_key_count];

        // While searching, keys go to the search first. Anything it doesn't handle ends the
        // search (staying at the match) and then does its usual thing, like Emacs.
        if (self.focusedTextView()) |text_view| {
            if (text_view.search != null) switch (command.lookup(&text_view_module.search_keymap, sequence)) {
                .command => |found| return self.runSequence(found, null),
                .prefix => return,
                .none => {
                    if (sequence.len == 1) if (key.typedCharacter()) |character| {
                        return self.runSequence(&text_view_module.commands.isearch_printing_char, character);
                    };
                    text_view_module.commands.endSearch(text_view);
                },
            };
        }

        const focused = self.focus();
        var is_prefix = false;
        for ([_][]const command.Binding{ focused.keymap, &global_keymap }) |keymap| {
            switch (command.lookup(keymap, sequence)) {
                .command => |found| return self.runSequence(found, null),
                .prefix => is_prefix = true,
                .none => {},
            }
        }
        if (is_prefix) return; // wait for the next key

        // Shift held on a key that's only bound without it (S-<right>, C-S-f): run the
        // unshifted command, selecting as it moves (Emacs's shift-select-mode).
        if (sequence.len == 1 and key.shift) {
            var unshifted = key;
            unshifted.shift = false;
            for ([_][]const command.Binding{ focused.keymap, &global_keymap }) |keymap| {
                switch (command.lookup(keymap, &.{unshifted})) {
                    .command => |found| {
                        self.pending_key_count = 0;
                        return self.runCommandWithOptions(found, .{ .shift_selected = true });
                    },
                    else => {},
                }
            }
        }

        if (sequence.len == 1) if (key.typedCharacter()) |character| if (focused.self_insert) |self_insert| {
            return self.runSequence(self_insert, character);
        };

        var message_writer: std.Io.Writer = .fixed(&self.message_buffer);
        keys.formatSequence(&message_writer, sequence) catch {};
        message_writer.writeAll(" is undefined") catch {};
        self.pending_key_count = 0;
        self.message_length = message_writer.buffered().len;
    }

    fn runSequence(self: *Editor, found: *const Command, typed_character: ?u8) void {
        self.pending_key_count = 0;
        self.runCommand(found, typed_character);
    }

    /// The command loop's one step: run the command with a fresh context, then tidy up
    /// after it (undo grouping), and remember it as the last command.
    pub fn runCommand(self: *Editor, to_run: *const Command, typed_character: ?u8) void {
        self.runCommandWithOptions(to_run, .{ .typed_character = typed_character });
    }

    const RunOptions = struct { typed_character: ?u8 = null, shift_selected: bool = false };

    fn runCommandWithOptions(self: *Editor, to_run: *const Command, options: RunOptions) void {
        var context: Context = .{
            .editor = self,
            .typed_character = options.typed_character,
            .shift_selected = options.shift_selected,
            .previous_command = self.last_command,
        };
        const view_before = self.focusedTextView();
        const edit_count_before = if (view_before) |text_view| text_view.buffer.edit_count else 0;
        to_run.run(&context) catch |err| switch (err) {
            error.UnsavedChanges => {}, // openPath already said so
            else => self.showError(err),
        };
        // Any edit to what's typed in the minibuffer filters its list again.
        if (self.minibuffer) |*open_minibuffer| open_minibuffer.syncInput() catch |err| self.showError(err);
        self.updateSearchPreview();
        if (self.focusedTextView()) |text_view| {
            const text_commands = text_view_module.commands;
            const kind: @TypeOf(text_view.buffer.undo_log).CommandKind = if (to_run == &text_commands.self_insert)
                .self_insert
            else if (to_run == &text_commands.undo)
                .undo
            else
                .other;
            text_view.buffer.undo_log.finishCommand(kind);
            // Any edit ends the highlighted region (the mark itself stays), like Emacs.
            if (text_view == view_before and text_view.buffer.edit_count != edit_count_before) text_view.deactivateMark();
        }
        self.last_command = to_run;
    }

    /// The minibuffer while it's open, otherwise the main view.
    fn focus(self: *const Editor) Focus {
        if (self.minibuffer != null) return .{ .keymap = &minibuffer_module.keymap, .self_insert = &minibuffer_module.commands.self_insert };
        return switch (self.shownView().*) {
            .text => .{ .keymap = &text_view_module.keymap, .self_insert = &text_view_module.commands.self_insert },
            .directory => .{ .keymap = &dired_module.keymap, .self_insert = null },
            .diff => .{ .keymap = &diff_view_module.keymap, .self_insert = null },
            .status => .{ .keymap = &status_view_module.keymap, .self_insert = null },
            .commit => .{ .keymap = &commit_view_module.keymap, .self_insert = null },
            .results => .{ .keymap = &results_view_module.keymap, .self_insert = null },
        };
    }

    /// The commands M-x offers for the main view, and the keymaps that bind them.
    fn commandsForMainView(self: *const Editor) struct { []const *const Command, []const []const command.Binding } {
        return switch (self.shownView().*) {
            .text => .{ text_view_commands, &text_view_keymaps },
            .directory => .{ dired_commands, &dired_keymaps },
            .diff => .{ diff_commands, &diff_keymaps },
            .status => .{ status_commands, &status_keymaps },
            .commit => .{ commit_commands, &commit_keymaps },
            .results => .{ results_commands, &results_keymaps },
        };
    }

    /// Moves a command to the front of the M-x history.
    pub fn rememberCommand(self: *Editor, used: *const Command) void {
        for (self.command_history.items, 0..) |entry, index| {
            if (entry == used) {
                _ = self.command_history.orderedRemove(index);
                break;
            }
        }
        if (self.command_history.items.len == max_command_history) _ = self.command_history.pop();
        self.command_history.insert(self.allocator, 0, used) catch {};
    }

    /// Where text commands act: what's typed in the minibuffer while it's open (like
    /// Emacs, the minibuffer is a buffer too), otherwise the file in the main view.
    pub fn focusedTextView(self: *Editor) ?*TextView {
        if (self.minibuffer) |*open_minibuffer| return &open_minibuffer.input_view;
        return self.mainTextView();
    }

    /// The file in the main view, if it's showing one (even while the minibuffer is open).
    pub fn mainTextView(self: *Editor) ?*TextView {
        return if (self.shownView().* == .text) &self.shownView().*.text else null;
    }

    pub fn focusedDiff(self: *Editor) ?*DiffView {
        return if (self.shownView().* == .diff) &self.shownView().*.diff else null;
    }

    pub fn focusedStatus(self: *Editor) ?*StatusView {
        return if (self.shownView().* == .status) &self.shownView().*.status else null;
    }

    pub fn focusedCommit(self: *Editor) ?*CommitView {
        return if (self.shownView().* == .commit) &self.shownView().*.commit else null;
    }

    pub fn focusedResults(self: *Editor) ?*ResultsView {
        return if (self.shownView().* == .results) &self.shownView().*.results else null;
    }

    pub fn focusedDired(self: *Editor) ?*Dired {
        return if (self.shownView().* == .directory) &self.shownView().*.directory else null;
    }

    pub fn openMinibuffer(self: *Editor, source: minibuffer_module.Source) !void {
        self.minibuffer = try Minibuffer.open(self.allocator, source, self.code_bold_font);
    }

    /// Swaps what the open minibuffer shows, without it sliding closed and open again.
    pub fn replaceMinibuffer(self: *Editor, source: minibuffer_module.Source) !void {
        const new_minibuffer = try Minibuffer.open(self.allocator, source, self.code_bold_font);
        if (self.minibuffer) |*old| old.deinit();
        self.minibuffer = new_minibuffer;
    }

    // ---- Buffers ----

    /// The view on screen: the most recently shown buffer's.
    pub fn shownView(self: *const Editor) *MainView {
        return &self.buffers.items[0].view;
    }

    /// Adds a buffer for `view` and shows it. Takes ownership of `view`, even on failure.
    fn addBuffer(self: *Editor, view: MainView) !void {
        var owned_view = view;
        errdefer owned_view.deinit();
        const open_buffer = try self.allocator.create(OpenBuffer);
        errdefer self.allocator.destroy(open_buffer);
        open_buffer.* = .{ .view = owned_view };
        try self.buffers.insert(self.allocator, 0, open_buffer);
        if (open_buffer.view == .text) {
            self.useInstalledGrammar(&open_buffer.view.text);
            self.closeOldFiles();
        }
    }

    /// Shows the buffer at `index` (moving it to the front). The git status is read again
    /// whenever it's shown, so it's never out of date.
    fn showBuffer(self: *Editor, index: usize) void {
        const open_buffer = self.buffers.orderedRemove(index);
        self.buffers.insert(self.allocator, 0, open_buffer) catch unreachable; // it had room
        if (open_buffer.view == .status) open_buffer.view.status.refresh() catch {};
    }

    /// Closes the buffer at `index`. If it was the only one, shows the directory it was in.
    fn closeBuffer(self: *Editor, index: usize) void {
        var fallback_buffer: [1024]u8 = undefined;
        const fallback = copyInto(&fallback_buffer, self.buffers.items[index].view.directoryPath());
        const open_buffer = self.buffers.orderedRemove(index);
        open_buffer.view.deinit();
        self.allocator.destroy(open_buffer);
        if (self.buffers.items.len == 0) {
            const dired = Dired.open(self.allocator, fallback, null) catch Dired.open(self.allocator, "/", null) catch @panic("can't open any directory");
            self.addBuffer(.{ .directory = dired }) catch @panic("out of memory");
        } else if (index == 0 and self.buffers.items[0].view == .status) {
            self.buffers.items[0].view.status.refresh() catch {};
        }
    }

    /// The buffer showing `view_kind` for which `matches` says yes, if one's open.
    fn findBuffer(self: *const Editor, context: anytype, comptime matches: fn (@TypeOf(context), *const MainView) bool) ?usize {
        for (self.buffers.items, 0..) |open_buffer, index| {
            if (matches(context, &open_buffer.view)) return index;
        }
        return null;
    }

    /// Shows the buffer `matches` finds, if there is one. Returns whether it did.
    fn showExisting(self: *Editor, context: anytype, comptime matches: fn (@TypeOf(context), *const MainView) bool) bool {
        const index = self.findBuffer(context, matches) orelse return false;
        self.showBuffer(index);
        return true;
    }

    /// Unmodified files past this many are closed, least recently shown first (reopening
    /// one just reads it again). Files with unsaved changes are never closed this way.
    const max_open_files = 20;

    fn closeOldFiles(self: *Editor) void {
        var file_count: usize = 0;
        for (self.buffers.items) |open_buffer| {
            if (open_buffer.view == .text) file_count += 1;
        }
        var index = self.buffers.items.len;
        while (file_count > max_open_files and index > 1) {
            index -= 1;
            const view = &self.buffers.items[index].view;
            if (view.* != .text or view.text.buffer.is_modified) continue;
            self.closeBuffer(index);
            file_count -= 1;
        }
    }

    /// Shows a file or directory: its buffer if it's open, otherwise a new one. `path`
    /// may point into a buffer: a new one is opened before anything else changes.
    pub fn openPath(self: *Editor, path: []const u8, name_to_select: ?[]const u8) !void {
        if (directory.isDirectory(path)) {
            if (self.showExisting(path, isDirectoryAt)) {
                if (name_to_select) |name| self.shownView().directory.selectName(name);
                return;
            }
            return self.addBuffer(.{ .directory = try Dired.open(self.allocator, path, name_to_select) });
        }
        if (self.showExisting(path, isFileAt)) return;
        var text_view = try TextView.open(self.allocator, path, self.code_font);
        text_view.visible_height_in_points = self.main_area_height;
        try self.addBuffer(.{ .text = text_view });
    }

    fn isFileAt(path: []const u8, view: *const MainView) bool {
        return view.* == .text and std.mem.eql(u8, view.text.path(), path);
    }

    fn isDirectoryAt(path: []const u8, view: *const MainView) bool {
        return view.* == .directory and std.mem.eql(u8, view.directory.path, path);
    }

    /// q (or M-,): back to the buffer shown before this one. This one goes to the back of
    /// the list (it stays open), except search results, which q closes: a new search
    /// replaces them anyway.
    pub fn goBack(self: *Editor) void {
        if (self.minibuffer != null or self.buffers.items.len < 2) return;
        if (self.shownView().* == .results) return self.closeBuffer(0);
        const shown = self.buffers.orderedRemove(0);
        self.buffers.append(self.allocator, shown) catch unreachable; // it had room
        if (self.buffers.items[0].view == .status) self.buffers.items[0].view.status.refresh() catch {};
    }

    /// Gives a file a syntax tree, if its language's grammar is installed. If it isn't,
    /// says how to install it (once per language).
    fn useInstalledGrammar(self: *Editor, text_view: *TextView) void {
        if (self.grammar_registry.forLanguage(text_view.language)) |grammar| return text_view.useGrammar(grammar);
        const name = grammars.grammarNameFor(text_view.language) orelse return;
        const index = @intFromEnum(text_view.language);
        if (self.suggested_grammar[index]) return;
        self.suggested_grammar[index] = true;
        self.showMessage("No {s} grammar installed, so this file isn't coloured: M-x install-grammar", .{name});
    }

    /// M-x install-grammar's answer: starts downloading and building the grammar.
    pub fn installGrammar(self: *Editor, name: []const u8) void {
        if (self.grammar_installation != null) return self.showMessage("Already installing a grammar", .{});
        const grammar = grammars.installableByName(name) orelse return self.showMessage("No grammar called {s}", .{name});
        self.grammar_installation = grammars.Installation.start(self.allocator, self.io, self.grammar_registry, grammar) catch |err| {
            return self.showError(err);
        };
        self.showMessage("Installing the {s} grammar...", .{grammar.name});
    }

    /// Each frame: when a grammar has finished installing, say so, and give the open files
    /// in its language their syntax trees.
    fn checkGrammarInstallation(self: *Editor) void {
        const installation = self.grammar_installation orelse return;
        if (!installation.isDone()) return;
        const grammar = installation.grammar;
        if (installation.failure) |failure| {
            self.showMessage("Couldn't install the {s} grammar: {s}", .{ grammar.name, failure });
        } else {
            self.grammar_registry.retry();
            for (self.buffers.items) |open_buffer| {
                if (open_buffer.view == .text) self.useInstalledGrammar(&open_buffer.view.text);
            }
            self.showMessage("Installed the {s} grammar", .{grammar.name});
        }
        installation.finish();
        self.grammar_installation = null;
    }

    /// C-x b's choice: show that buffer.
    pub fn switchToBuffer(self: *Editor, target: *const anyopaque) void {
        for (self.buffers.items, 0..) |open_buffer, index| {
            if (@as(*const anyopaque, open_buffer) == target) return self.showBuffer(index);
        }
    }

    /// The buffers for C-x b, apart from the one on screen: files first, then the rest,
    /// each group most recently shown first.
    fn listBuffers(self: *Editor) !buffer_list.BufferList {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var entries: std.ArrayList(buffer_list.Entry) = .empty;
        for ([_]bool{ true, false }) |files_pass| {
            for (self.buffers.items[1..]) |open_buffer| {
                const view = &open_buffer.view;
                if ((view.* == .text) != files_pass) continue;
                var path_buffer: [1024]u8 = undefined;
                const detail = try memory.dupe(u8, directory.formatPathForDisplay(&path_buffer, view.directoryPath(), self.home_path, true));
                const name = switch (view.*) {
                    .text => |*text_view| try memory.dupe(u8, directory.lastPathComponent(text_view.path())),
                    .directory => |*dired| try std.fmt.allocPrint(memory, "{s}/", .{directory.lastPathComponent(dired.path)}),
                    .status => |*status_view| try std.fmt.allocPrint(memory, "status {s}", .{directory.lastPathComponent(status_view.root())}),
                    .commit => |*commit_view| try std.fmt.allocPrint(memory, "commit {s} {s}", .{ commit_view.details.short_hash, firstLine(commit_view.details.message) }),
                    .diff => |*diff_view| try std.fmt.allocPrint(memory, "diff {s}", .{diff_view.rightLabel()}),
                    .results => |*results_view| try std.fmt.allocPrint(memory, "search {s}", .{results_view.query()}),
                };
                try entries.append(memory, .{ .buffer = open_buffer, .name = name, .detail = detail, .is_file = files_pass });
            }
        }
        const entry_slice = entries.items;
        // The arena is moved in last, after everything is allocated from it.
        return buffer_list.BufferList.init(self.allocator, arena, entry_slice);
    }

    fn firstLine(text: []const u8) []const u8 {
        return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    }

    /// The files with unsaved changes: how many, and the first one's name.
    fn unsavedFiles(self: *const Editor) struct { count: usize, first: []const u8 } {
        var count: usize = 0;
        var first: []const u8 = "";
        for (self.buffers.items) |open_buffer| {
            if (open_buffer.view != .text or !open_buffer.view.text.buffer.is_modified) continue;
            if (count == 0) first = directory.lastPathComponent(open_buffer.view.text.path());
            count += 1;
        }
        return .{ .count = count, .first = first };
    }

    // ---- Git ----

    /// C-x g: the git status of the repository around the current directory. There's one
    /// buffer per repository, read again each time it's shown.
    pub fn openStatus(self: *Editor) !void {
        if (self.shownView().* == .status) return self.shownView().status.refresh();
        var view = StatusView.open(self.allocator, self.io, self.currentDirectory(), self.code_font, self.code_bold_font) catch |err| switch (err) {
            error.GitFailed => return self.showMessage("Not inside a git repository", .{}),
            else => return err,
        };
        // Already open for this repository: show that one (refreshed) instead.
        if (self.findBuffer(view.root(), isStatusOf)) |index| {
            view.deinit();
            return self.showBuffer(index);
        }
        try self.addBuffer(.{ .status = view });
    }

    fn isStatusOf(root: []const u8, view: *const MainView) bool {
        return view.* == .status and std.mem.eql(u8, view.status.root(), root);
    }

    /// RET in the git status: a file's diff, or a commit.
    pub fn openFromStatus(self: *Editor, request: status_view_module.OpenRequest) !void {
        if (request.item.section == .commits) return self.openCommit(request.item.index);
        try self.openDiffFromStatus(request);
    }

    /// A commit from the git status's "Recent commits": its buffer if it's open.
    fn openCommit(self: *Editor, index: usize) !void {
        const status_view = self.focusedStatus() orelse return;
        const hash = status_view.commit(index).hash;
        if (self.showExisting(hash, isCommit)) return;
        try self.addBuffer(.{ .commit = try CommitView.open(self.allocator, self.io, status_view.root(), hash, self.code_font, self.code_bold_font) });
    }

    fn isCommit(hash: []const u8, view: *const MainView) bool {
        return view.* == .commit and std.mem.eql(u8, view.commit.details.hash, hash);
    }

    /// Shows a diff in a buffer of its own. One already open for the same two versions of
    /// the same file is replaced (the file may have changed since).
    fn addDiffBuffer(self: *Editor, diff_view: DiffView) !void {
        var owned = diff_view;
        if (self.findBuffer(&owned, isSameDiff)) |index| self.closeBuffer(index);
        try self.addBuffer(.{ .diff = owned });
    }

    fn isSameDiff(diff_view: *const DiffView, view: *const MainView) bool {
        if (view.* != .diff) return false;
        const other = &view.diff;
        return std.mem.eql(u8, other.leftLabel(), diff_view.leftLabel()) and std.mem.eql(u8, other.rightLabel(), diff_view.rightLabel()) and
            std.mem.eql(u8, other.rightPath(), diff_view.rightPath());
    }

    /// RET on a file in a commit: the file before the commit and after it, side by side,
    /// at the first change. The commit is kept, for q.
    pub fn openDiffFromCommit(self: *Editor, file_index: usize) !void {
        const commit_view = self.focusedCommit() orelse return;
        const allocator = self.allocator;
        const relative_path = commit_view.file(file_index).path;
        const absolute_path = try directory.joinPath(allocator, commit_view.root, relative_path);
        defer allocator.free(absolute_path);
        const short_hash = commit_view.details.short_hash;

        // "abc1234^:path" is the file in the commit's parent, "abc1234:path" in the commit.
        const before_spec = try std.fmt.allocPrint(allocator, "{s}^:{s}", .{ commit_view.details.hash, relative_path });
        defer allocator.free(before_spec);
        const after_spec = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ commit_view.details.hash, relative_path });
        defer allocator.free(after_spec);
        const before_text = try self.gitShow(commit_view.root, before_spec);
        defer allocator.free(before_text);
        const after_text = try self.gitShow(commit_view.root, after_spec);
        defer allocator.free(after_text);

        const before_label = try std.fmt.allocPrint(allocator, "{s} ({s}^)", .{ relative_path, short_hash });
        defer allocator.free(before_label);
        const after_label = try std.fmt.allocPrint(allocator, "{s} ({s})", .{ relative_path, short_hash });
        defer allocator.free(after_label);

        var diff_view = try DiffView.openTexts(
            allocator,
            .{ .text = before_text, .path = absolute_path, .label = before_label },
            .{ .text = after_text, .path = absolute_path, .label = after_label },
            self.code_font,
        );
        diff_view.showFirstChange();
        try self.addDiffBuffer(diff_view);
    }

    /// RET on a file in the git status: its full diff, side by side, scrolled to `line`.
    /// The status is kept, for q to come back to.
    ///   untracked: nothing (left)   vs  the file
    ///   unstaged:  the staged version vs  the file
    ///   staged:    the last commit    vs  the staged version
    pub fn openDiffFromStatus(self: *Editor, request: status_view_module.OpenRequest) !void {
        const status_view = self.focusedStatus() orelse return;
        const allocator = self.allocator;
        const root = status_view.root();
        const relative_path = status_view.file(request.item).path;
        const absolute_path = try directory.joinPath(allocator, root, relative_path);
        defer allocator.free(absolute_path);
        // An untracked file is all new: its diff would just be the file, so open the file.
        if (request.item.section == .untracked) return self.openPath(absolute_path, null);

        const head_spec = try std.fmt.allocPrint(allocator, "HEAD:{s}", .{relative_path});
        defer allocator.free(head_spec);
        const staged_spec = try std.fmt.allocPrint(allocator, ":{s}", .{relative_path});
        defer allocator.free(staged_spec);
        const left_text, const right_text = switch (request.item.section) {
            .untracked => .{ try allocator.dupe(u8, ""), try readWholeFile(allocator, absolute_path) },
            .unstaged => .{ try self.gitShow(root, staged_spec), try readWholeFile(allocator, absolute_path) },
            .staged => .{ try self.gitShow(root, head_spec), try self.gitShow(root, staged_spec) },
            .commits => unreachable, // commits open with openCommit
        };
        defer allocator.free(left_text);
        defer allocator.free(right_text);

        const left_label = try std.fmt.allocPrint(allocator, "{s}{s}", .{ relative_path, switch (request.item.section) {
            .untracked => " (new)",
            .unstaged => " (staged)",
            .staged, .commits => " (HEAD)",
        } });
        defer allocator.free(left_label);
        const right_label = try std.fmt.allocPrint(allocator, "{s}{s}", .{ relative_path, if (request.item.section == .staged) " (staged)" else "" });
        defer allocator.free(right_label);

        var diff_view = try DiffView.openTexts(
            allocator,
            .{ .text = left_text, .path = absolute_path, .label = left_label },
            .{ .text = right_text, .path = absolute_path, .label = right_label },
            self.code_font,
        );
        diff_view.showRightLine(request.line);
        try self.addDiffBuffer(diff_view);
    }

    // ---- Project search ----

    /// Runs a search (of every file under the directory, or just `only_file` in it) and
    /// shows its results. There's one results buffer: a new search replaces it.
    pub fn openProjectSearch(self: *Editor, directory_to_search: []const u8, query: []const u8, only_file: ?[]const u8) !void {
        const results_view = try ResultsView.open(self.allocator, self.io, directory_to_search, query, only_file, self.code_font, self.code_bold_font);
        if (self.findBuffer({}, isResults)) |index| self.closeBuffer(index);
        try self.addBuffer(.{ .results = results_view });
    }

    fn isResults(_: void, view: *const MainView) bool {
        return view.* == .results;
    }

    /// Like `openProjectSearch`, but explains what went wrong instead of failing. Returns
    /// whether the results opened.
    pub fn tryProjectSearch(self: *Editor, directory_to_search: []const u8, query: []const u8, only_file: ?[]const u8) bool {
        self.openProjectSearch(directory_to_search, query, only_file) catch |err| {
            switch (err) {
                error.RipgrepNotFound => self.showMessage("Searching needs ripgrep (rg), which isn't installed", .{}),
                error.InvalidSearch => self.showMessage("Invalid search", .{}),
                else => self.showError(err),
            }
            return false;
        };
        return true;
    }

    /// M-g n / M-g p (Emacs's next-error): the next or previous search result, opened,
    /// from anywhere (the results buffer stays open while you visit the files).
    pub fn stepSearchResult(self: *Editor, direction: enum { next, previous }) !void {
        if (self.minibuffer != null) return;
        const index = self.findBuffer({}, isResults) orelse return self.showMessage("No search results to step through", .{});
        const results_view = &self.buffers.items[index].view.results;
        const moved = switch (direction) {
            .next => results_view.selectNeighbour(.next),
            .previous => results_view.selectNeighbour(.previous),
        };
        if (!moved) return self.showMessage("No more matches", .{});
        try self.openSearchResult(results_view, results_view.selectedResult() orelse return);
    }

    /// RET on a match: its file (its buffer, if it's open), with the cursor on the match.
    /// M-, comes back to the results.
    pub fn openSearchResult(self: *Editor, results_view: *ResultsView, id: results_view_module.ResultId) !void {
        const result_file = results_view.file(id.file_index);
        const line = result_file.lines[id.line_index];
        const path = try directory.joinPath(self.allocator, results_view.directory(), result_file.path);
        defer self.allocator.free(path);
        try self.openPath(path, null);
        const text_view = self.mainTextView() orelse return;
        text_view.visible_height_in_points = self.main_area_height;
        text_view.goToLine(line.number);
        const column = if (line.matches.len > 0) line.matches[0].start else 0;
        text_view.setCursor(@min(text_view.cursor() + column, text_view.buffer.lineEnd(line.number -| 1)));
    }

    /// Opens a file (its buffer, if it's open) with the cursor at the start of
    /// `line_number` (counting from 1), say from a diff.
    pub fn openFileAtLine(self: *Editor, path: []const u8, line_number: usize) !void {
        if (!directory.exists(path)) return self.showMessage("{s} isn't there any more", .{directory.lastPathComponent(path)});
        try self.openPath(path, null);
        const text_view = self.mainTextView() orelse return;
        text_view.visible_height_in_points = self.main_area_height;
        text_view.goToLine(line_number);
    }

    /// `git show <spec>`: a file as it is in a commit or staged. Empty if it isn't there
    /// (a file new since that commit).
    fn gitShow(self: *Editor, root: []const u8, spec: []const u8) ![]u8 {
        return git.runGit(self.allocator, self.io, root, &.{ "show", spec }) catch |err| switch (err) {
            error.GitFailed => self.allocator.dupe(u8, ""),
            else => err,
        };
    }

    /// A file's contents (empty if it can't be read, like a deleted file).
    fn readWholeFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        var buffer = Buffer.initFromFile(allocator, path) catch return allocator.dupe(u8, "");
        defer buffer.deinit();
        return allocator.dupe(u8, buffer.contiguousText());
    }

    fn openMainView(allocator: std.mem.Allocator, path: []const u8, name_to_select: ?[]const u8, font: *const kit.Font) !MainView {
        if (directory.isDirectory(path)) return .{ .directory = try Dired.open(allocator, path, name_to_select) };
        return .{ .text = try TextView.open(allocator, path, font) };
    }

    pub fn closeMinibuffer(self: *Editor) void {
        if (self.minibuffer) |*minibuffer| {
            if (minibuffer.source == .line_search) self.endLineSearch(minibuffer);
            minibuffer.deinit();
        }
        self.minibuffer = null;
    }

    pub fn lastLineSearch(self: *const Editor) []const u8 {
        return self.last_line_search_buffer[0..self.last_line_search_length];
    }

    /// Closing a line search: remember what was searched for, stop highlighting, and put
    /// the cursor and view back where they were (RET then moves to the match).
    fn endLineSearch(self: *Editor, minibuffer: *Minibuffer) void {
        const typed = minibuffer.input();
        if (typed.len > 0) {
            const length = @min(typed.len, self.last_line_search_buffer.len);
            @memcpy(self.last_line_search_buffer[0..length], typed[0..length]);
            self.last_line_search_length = length;
        }
        // The file it was searching (still open: it's a buffer).
        const search = &minibuffer.source.line_search;
        const text_view = search.text_view orelse return;
        text_view.search_preview = null;
        text_view.setCursor(search.start_position);
        text_view.scroll.target_offset_in_points = search.start_scroll;
        text_view.cursor_moved = false;
    }

    /// While a line search is open, the file shows its selected match (and highlights the
    /// others). Called after every command, since any of them can change it.
    fn updateSearchPreview(self: *Editor) void {
        const open_minibuffer = if (self.minibuffer) |*open| open else return;
        if (open_minibuffer.source != .line_search) return;
        const text_view = self.mainTextView() orelse return;
        const search = &open_minibuffer.source.line_search;
        const pattern: ?*const @import("pattern.zig").Pattern = if (search.pattern) |*compiled| compiled else null;
        const line = open_minibuffer.selectedIndex() orelse {
            text_view.search_preview = .{ .pattern = pattern, .current = null };
            return;
        };
        const line_start = search.lineStart(line);
        const match = search.firstMatch(line);
        text_view.search_preview = .{
            .pattern = pattern,
            .current = if (match) |found| .{ .start = line_start + found.start, .end = line_start + found.end } else null,
        };
        text_view.showSearchPosition(line_start + if (match) |found| found.start else 0);
    }

    /// Where C-x C-f starts: the directory being shown, or the open file's directory.
    pub fn currentDirectory(self: *const Editor) []const u8 {
        return self.shownView().directoryPath();
    }

    pub fn showMessage(self: *Editor, comptime format: []const u8, arguments: anytype) void {
        const message = std.fmt.bufPrint(&self.message_buffer, format, arguments) catch self.message_buffer[0..0];
        self.message_length = message.len;
    }

    fn showError(self: *Editor, err: anyerror) void {
        self.showMessage("Error: {s}", .{@errorName(err)});
    }

    // ---- Drawing ----

    pub fn draw(self: *Editor, renderer: *kit.Renderer, app: *kit.App) void {
        const font = self.code_font;
        const line_height = font.line_height_in_points;
        const window_width = app.window_width_in_points;
        const window_height = app.window_height_in_points;
        const now_in_seconds = directory.currentTimeInSeconds();

        // Layout, from the bottom up. The minibuffer's height glides towards its target,
        // pushing the modeline up as it slides open.
        const shows_list = if (self.minibuffer) |*open| open.showsCandidates() else false;
        const minibuffer_line_count: f32 = if (shows_list) 1 + visible_candidate_rows else 1;
        self.minibuffer_height_in_points = kit.glideTowards(self.minibuffer_height_in_points, minibuffer_line_count * line_height, minibuffer_slide_speed, app.seconds_since_last_frame);
        const minibuffer: kit.Rect = .{ .x = 0, .y = window_height - self.minibuffer_height_in_points, .width = window_width, .height = self.minibuffer_height_in_points };
        const modeline_height = line_height + 2 * theme.modeline_vertical_padding;
        const modeline: kit.Rect = .{ .x = 0, .y = minibuffer.y - modeline_height, .width = window_width, .height = modeline_height };
        const title_bar_height = app.title_bar_height_in_points;
        const main_area: kit.Rect = .{ .x = 0, .y = title_bar_height, .width = window_width, .height = modeline.y - title_bar_height };
        self.main_area_height = main_area.height;

        switch (self.shownView().*) {
            // While the minibuffer has focus, the text cursor is an outline, like Emacs.
            .text => |*text_view| {
                // With the tree panel open, it takes the right part of the window.
                var text_area = main_area;
                var panel_area: ?kit.Rect = null;
                if (text_view.tree_panel != null and text_view.syntax_tree != null) {
                    const panel_width = @round(main_area.width * 0.38);
                    text_area.width -= panel_width;
                    panel_area = .{ .x = text_area.x + text_area.width + 1, .y = main_area.y, .width = panel_width - 1, .height = main_area.height };
                }
                // The minimap lies over the text's right edge, in place of the scrollbar,
                // when there's room for it. It gets the mouse before the text.
                const shows_minimap = self.show_minimap and text_area.width > 4 * theme.minimap_width;
                const minimap_area: kit.Rect = .{ .x = text_area.x + text_area.width - theme.minimap_width, .y = text_area.y, .width = theme.minimap_width, .height = text_area.height };
                text_view.overlay_width = if (shows_minimap) theme.minimap_width else 0;
                if (shows_minimap) {
                    const column = text_view.minimapColumn(self.minimap_font);
                    if (self.text_minimap.handleMouse(minimap_area, &column, app.mouse)) |line| text_view.centerOnLine(line);
                }
                // The wheel scrolls whichever side the mouse is over.
                const text_scroll = if (panel_area != null and app.mouse.isOver(panel_area.?)) 0 else app.scroll_delta_y_in_points;
                renderer.setClip(text_area);
                const clicked = text_view.draw(renderer, text_area, text_scroll, app.seconds_since_last_frame, app.mouse, if (self.minibuffer != null) .outline else self.cursorLook(app.window_is_focused));
                renderer.setClip(null);
                if (clicked) self.afterClick();
                if (shows_minimap) {
                    const column = text_view.minimapColumn(self.minimap_font);
                    minimap.draw(renderer, minimap_area, &column, self.text_minimap.isDragging());
                }
                if (panel_area) |area| {
                    renderer.drawRect(.{ .x = area.x - 1, .y = area.y, .width = 1, .height = area.height }, .{ .fill_color = theme.diff_divider });
                    if (text_view.tree_panel.?.draw(renderer, area, self.code_font, &text_view.syntax_tree.?, &text_view.buffer, text_view.cursor(), app.scroll_delta_y_in_points, app.seconds_since_last_frame, app.mouse)) |position| {
                        text_view.setCursor(position);
                    }
                }
                app.setPointer(if (text_view.wantsTextPointer(app.mouse, text_area)) .text else .arrow);
            },
            .diff => |*diff_view| {
                diff_view.draw(renderer, main_area, app.scroll_delta_y_in_points, app.seconds_since_last_frame, app.mouse, self.home_path);
                app.setPointer(.arrow);
            },
            .status => |*status_view| {
                // Opened after this view is drawn, since opening replaces it.
                if (status_view.draw(renderer, main_area, app.scroll_delta_y_in_points, app.seconds_since_last_frame, app.mouse)) |request| {
                    self.pending_open_from_status = request;
                }
                app.setPointer(.arrow);
            },
            .commit => |*commit_view| {
                if (commit_view.draw(renderer, main_area, app.scroll_delta_y_in_points, app.seconds_since_last_frame, app.mouse)) |file_index| {
                    self.pending_open_from_commit = file_index;
                }
                app.setPointer(.arrow);
            },
            .results => |*results_view| {
                if (results_view.draw(renderer, main_area, app.scroll_delta_y_in_points, app.seconds_since_last_frame, app.mouse)) |id| {
                    self.pending_open_from_results = id;
                }
                app.setPointer(.arrow);
            },
            .directory => |*dired| {
                const outcome = dired.draw(renderer, font, self.code_bold_font, main_area, self.home_path, app.scroll_delta_y_in_points, app.seconds_since_last_frame, app.mouse, now_in_seconds);
                if (outcome.clicked) self.afterClick();
                app.setPointer(.arrow);
                // Opened after this view is drawn, since opening replaces it.
                if (outcome.open_selected) self.pending_open_from_dired = true;
            },
        }

        // Drawn after the main view, so they cover anything scrolled behind them.
        self.drawTitleBar(renderer, window_width, title_bar_height, app.title_bar_buttons_right_edge_in_points);
        self.drawModeline(renderer, modeline);
        renderer.drawRect(minibuffer, .{ .fill_color = theme.background });
        if (self.minibuffer) |*open_minibuffer| {
            open_minibuffer.draw(renderer, font, self.code_bold_font, minibuffer, self.home_path, now_in_seconds, self.cursorLook(app.window_is_focused), self.message_buffer[0..self.message_length]);
        } else {
            self.drawEchoArea(renderer, minibuffer);
        }

        if (self.pending_open_from_status) |request| {
            self.pending_open_from_status = null;
            self.afterClick();
            self.openFromStatus(request) catch |err| self.showError(err);
        }
        if (self.pending_open_from_results) |id| {
            self.pending_open_from_results = null;
            self.afterClick();
            if (self.focusedResults()) |results_view| self.openSearchResult(results_view, id) catch |err| self.showError(err);
        }
        if (self.pending_open_from_commit) |file_index| {
            self.pending_open_from_commit = null;
            self.afterClick();
            self.openDiffFromCommit(file_index) catch |err| self.showError(err);
        }
        if (self.pending_open_from_dired) {
            self.pending_open_from_dired = false;
            self.runCommand(&dired_module.commands.find_file, null);
        }
    }

    /// Like Emacs: an outline while the window isn't focused; otherwise on for half a
    /// second, off for half a second, until it has blinked 10 times, then on for good.
    fn cursorLook(self: *const Editor, window_is_focused: bool) CursorLook {
        if (!window_is_focused) return .outline;
        const blink_period = 2 * theme.cursor_blink_interval_seconds;
        const blinks_so_far = self.seconds_since_last_key_press / blink_period;
        if (blinks_so_far >= theme.cursor_blinks_before_stopping) return .solid;
        const is_in_on_half = @mod(self.seconds_since_last_key_press, blink_period) < theme.cursor_blink_interval_seconds;
        return if (is_in_on_half) .solid else .hidden;
    }

    /// A click in the main view: it takes the focus back from the minibuffer (like C-g), and
    /// ends any chain of commands (a click between two C-k's means they don't join).
    fn afterClick(self: *Editor) void {
        self.closeMinibuffer();
        self.last_command = null;
        self.pending_key_count = 0;
    }

    /// The path of what's shown, centred, like "~/Developer/kit/src/main.zig".
    /// Shortened to fit between the close/minimise/zoom buttons and the same gap on the
    /// right (it's centred), with folders abbreviated first.
    fn drawTitleBar(self: *const Editor, renderer: *kit.Renderer, window_width: f32, title_bar_height: f32, buttons_right_edge: f32) void {
        renderer.drawRect(.{ .x = 0, .y = 0, .width = window_width, .height = title_bar_height }, .{ .fill_color = theme.background });
        var path_buffer: [1024]u8 = undefined;
        const full_title = switch (self.shownView().*) {
            .text => |text_view| directory.formatPathForDisplay(&path_buffer, text_view.path(), self.home_path, false),
            .directory => |dired| directory.formatPathForDisplay(&path_buffer, dired.path, self.home_path, true),
            // "old.zig  vs  new.zig", or just the path for two versions of one file.
            .diff => |diff_view| if (std.mem.eql(u8, diff_view.leftPath(), diff_view.rightPath()))
                directory.formatPathForDisplay(&path_buffer, diff_view.rightPath(), self.home_path, false)
            else
                std.fmt.bufPrint(&path_buffer, "{s}  vs  {s}", .{ directory.lastPathComponent(diff_view.leftPath()), directory.lastPathComponent(diff_view.rightPath()) }) catch "",
            .status => |status_view| directory.formatPathForDisplay(&path_buffer, status_view.root(), self.home_path, true),
            .commit => |commit_view| directory.formatPathForDisplay(&path_buffer, commit_view.root, self.home_path, true),
            .results => |results_view| directory.formatPathForDisplay(&path_buffer, results_view.directory(), self.home_path, true),
        };
        var fitted_buffer: [1024]u8 = undefined;
        const side_margin = buttons_right_edge + 16;
        const title = kit.fitPath(&fitted_buffer, full_title, self.title_font, window_width - 2 * side_margin);
        const title_width = self.title_font.measureLineWidth(title);
        const title_left = @round((window_width - title_width) / 2);
        const title_top = @round((title_bar_height - self.title_font.line_height_in_points) / 2);
        renderer.drawText(self.title_font, title, title_left, title_top, theme.title_text);
    }

    /// "**  main.zig" (unsaved changes), "--  main.zig" (saved), or "%%  src/" for a
    /// directory (read-only), like Emacs's modeline.
    fn drawModeline(self: *const Editor, renderer: *kit.Renderer, modeline: kit.Rect) void {
        renderer.drawRect(modeline, .{ .fill_color = theme.modeline_background });
        var name_buffer: [512]u8 = undefined;
        const status, const name = switch (self.shownView().*) {
            .text => |text_view| .{ if (text_view.buffer.is_modified) "**" else "--", directory.lastPathComponent(text_view.path()) },
            .diff => |diff_view| .{ "%%", directory.lastPathComponent(diff_view.rightPath()) },
            .status => |status_view| .{ "%%", directory.lastPathComponent(status_view.root()) },
            .commit => |commit_view| .{ "%%", commit_view.details.short_hash },
            .results => |results_view| .{ "%%", results_view.query() },
            .directory => |dired| .{ "%%", if (std.mem.eql(u8, dired.path, "/"))
                "/"
            else
                std.fmt.bufPrint(&name_buffer, "{s}/", .{directory.lastPathComponent(dired.path)}) catch "" },
        };
        const text_top = modeline.y + theme.modeline_vertical_padding;
        renderer.drawText(self.code_font, status, theme.side_padding, text_top, theme.text);
        const name_x = theme.side_padding + 4 * self.code_font.measureLineWidth("m");
        var fitted_buffer: [512]u8 = undefined;
        const fitted_name = kit.fitText(&fitted_buffer, name, self.code_bold_font, modeline.width - name_x - theme.side_padding, .middle);
        renderer.drawText(self.code_bold_font, fitted_name, name_x, text_top, theme.text);
    }

    /// The minibuffer's one line while closed: a half-typed key sequence ("C-x-"), the
    /// search being typed ("I-search: foo"), or the last message.
    fn drawEchoArea(self: *Editor, renderer: *kit.Renderer, area: kit.Rect) void {
        if (self.pending_key_count > 0) {
            var echo_buffer: [160]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&echo_buffer);
            keys.formatSequence(&writer, self.pending_keys[0..self.pending_key_count]) catch {};
            writer.writeByte('-') catch {};
            return renderer.drawText(self.code_font, writer.buffered(), theme.side_padding, area.y, theme.text);
        }
        if (self.focusedTextView()) |text_view| {
            if (text_view.searchPromptLabel()) |label| {
                renderer.drawText(self.code_font, label, theme.side_padding, area.y, theme.prompt);
                const query_x = theme.side_padding + @as(f32, @floatFromInt(label.len)) * self.code_font.measureLineWidth("m");
                return renderer.drawText(self.code_bold_font, text_view.searchPromptQuery(), query_x, area.y, theme.text);
            }
        }
        var fitted_buffer: [300]u8 = undefined;
        const message = kit.fitText(&fitted_buffer, self.message_buffer[0..self.message_length], self.code_font, area.width - 2 * theme.side_padding, .end);
        renderer.drawText(self.code_font, message, theme.side_padding, area.y, theme.text);
    }
};
