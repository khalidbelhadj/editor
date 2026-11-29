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
const FileList = @import("file_list.zig").FileList;
const graph_view_module = @import("graph_view.zig");
const call_links_module = @import("call_links.zig");
const CallLink = call_links_module.CallLink;
const FoundCall = call_links_module.FoundCall;
const code_index = @import("code_index.zig");
const project_module = @import("project.zig");
const Project = project_module.Project;
const Projects = project_module.Projects;
const project_list = @import("project_list.zig");
const ProjectList = project_list.ProjectList;
const SymbolList = @import("symbol_list.zig").SymbolList;
const GraphView = graph_view_module.GraphView;
const buffer_list = @import("buffer_list.zig");
const grammars = @import("grammars.zig");
const git = @import("git.zig");
const minimap = @import("minimap.zig");
const profiler_overlay = @import("profiler_overlay.zig");
const ProfilerOverlay = profiler_overlay.ProfilerOverlay;
const Buffer = @import("buffer.zig").Buffer;
const FileBuffer = @import("file_buffer.zig").FileBuffer;
const panes = @import("panes.zig");
const scrollbar_module = @import("scrollbar.zig");
const session = @import("session.zig");
const definitions = @import("definitions.zig");
const DefinitionList = @import("definition_list.zig").DefinitionList;
const Pane = panes.Pane;

/// Commands that work wherever you are.
pub const commands = struct {
    pub const find_file = Command{ .name = "find-file", .description = "Open a file or directory", .run = findFile };
    pub const find_file_in_directory = Command{ .name = "find-file-in-directory", .description = "Pick a directory, then fuzzy-find any file under it", .run = findFileInDirectory };
    pub const project_find_file = Command{ .name = "project-find-file", .description = "Fuzzy-find any file in the project", .run = projectFindFile };
    pub const switch_project = Command{ .name = "project-switch-project", .description = "Pick a project, then find a file in it", .run = switchProject };
    pub const project_find_symbol = Command{ .name = "project-find-symbol", .description = "Go to a function or type anywhere in the project", .run = projectFindSymbol };
    pub const find_symbol = Command{ .name = "find-symbol", .description = "Go to a function or type in this file", .run = findSymbol };
    pub const keyboard_quit = Command{ .name = "keyboard-quit", .description = "Cancel what's in progress", .run = keyboardQuit };
    pub const quit = Command{ .name = "save-buffers-kill-terminal", .description = "Quit the editor", .run = quit_ };
    pub const install_grammar = Command{ .name = "install-grammar", .description = "Download and build a language's tree-sitter grammar", .run = installGrammar_ };
    pub const switch_to_buffer = Command{ .name = "switch-to-buffer", .description = "Show another open buffer", .run = switchToBuffer_ };
    pub const kill_buffer = Command{ .name = "kill-buffer", .description = "Close this buffer", .run = killBuffer };
    pub const project_search = Command{ .name = "project-search", .description = "Search every file in the project for a regex", .run = projectSearch };
    pub const next_result = Command{ .name = "next-error", .description = "Open the next search result", .run = nextResult };
    pub const previous_result = Command{ .name = "previous-error", .description = "Open the previous search result", .run = previousResult };
    pub const go_back = Command{ .name = "go-back", .description = "Go back to where M-. jumped from, or the view you came from (like search results)", .run = goBack_ };
    pub const go_to_definition = Command{ .name = "go-to-definition", .description = "Jump to where the name at the cursor is defined", .run = goToDefinition_ };
    pub const visual_line_mode = Command{ .name = "visual-line-mode", .description = "Wrap long lines to fit, or don't", .run = toggleLineWrapping };
    pub const display_line_numbers_mode = Command{ .name = "display-line-numbers-mode", .description = "Show or hide line numbers", .run = toggleLineNumbers };
    pub const graph_view = Command{ .name = "graph-view", .description = "Show a graph of things connected by arrows (an experiment)", .run = openGraph };
    pub const auto_hide_scroll_bars_mode = Command{ .name = "auto-hide-scroll-bars-mode", .description = "Show scrollbars only while scrolling, or always", .run = toggleAutoHideScrollBars };
    pub const focus_mode = Command{ .name = "focus-mode", .description = "Mute everything but the function the cursor's in", .run = toggleFocusMode };
    pub const indent_guides_mode = Command{ .name = "indent-guides-mode", .description = "Show or hide lines marking each indentation step", .run = toggleIndentGuides };
    pub const whitespace_mode = Command{ .name = "whitespace-mode", .description = "Show spaces, tabs and line ends as faint marks", .run = toggleWhitespace };
    pub const highlight_folded_lines_mode = Command{ .name = "highlight-folded-lines-mode", .description = "Tint folded lines, so you can see at a glance what's folded", .run = toggleHighlightFoldedLines };
    pub const profiler_mode = Command{ .name = "profiler-mode", .description = "Show or hide the profiler: frame times, the slowest functions, CPU, GPU and memory", .run = toggleProfiler };
    pub const minimap_mode = Command{ .name = "minimap-mode", .description = "Show or hide the minimap next to files", .run = toggleMinimap };
    pub const git_status = Command{ .name = "git-status", .description = "Show the repository's changed files", .run = gitStatus };
    pub const split_pane_right = Command{ .name = "split-pane-right", .description = "Split this pane in two, side by side", .run = splitPaneRight };
    pub const split_pane_below = Command{ .name = "split-pane-below", .description = "Split this pane in two, one above the other", .run = splitPaneBelow };
    pub const other_pane = Command{ .name = "other-pane", .description = "Select the next pane", .run = otherPane };
    pub const close_pane = Command{ .name = "close-pane", .description = "Close this pane", .run = closePane };
    pub const close_other_panes = Command{ .name = "close-other-panes", .description = "Close every pane but this one", .run = closeOtherPanes };
    pub const reload_editor = Command{ .name = "reload-editor", .description = "Build the editor again and restart it, keeping what's open", .run = reloadEditor };
    pub const execute_extended_command = Command{ .name = "execute-extended-command", .description = "Run any command by name", .run = executeExtendedCommand };

    /// C-x 3: splits the selected pane, with a copy of it on the right.
    fn splitPaneRight(context: *Context) !void {
        try context.editor.splitSelectedPane(.side_by_side);
    }

    /// C-x 2: splits the selected pane, with a copy of it below.
    fn splitPaneBelow(context: *Context) !void {
        try context.editor.splitSelectedPane(.stacked);
    }

    /// C-x o: selects the next pane, left to right, top to bottom.
    fn otherPane(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        var list = editor.allPanes();
        defer list.deinit(editor.allocator);
        const index = std.mem.indexOfScalar(*Pane, list.items, editor.selected) orelse 0;
        editor.selectPane(list.items[(index + 1) % list.items.len]);
    }

    /// C-x 0: closes the selected pane (its buffer stays open). The pane before it in
    /// C-x o's order is selected.
    fn closePane(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        if (editor.layout.* == .pane) return editor.showMessage("Can't close the only pane", .{});
        var list = editor.allPanes();
        defer list.deinit(editor.allocator);
        const index = std.mem.indexOfScalar(*Pane, list.items, editor.selected) orelse 0;
        const closing = editor.selected;
        const next = list.items[if (index == 0) 1 else index - 1];
        editor.selectPane(next);
        _ = panes.remove(editor.allocator, editor.layout, closing);
    }

    /// C-x 1: closes every pane but the selected one, which fills the window.
    fn closeOtherPanes(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null or editor.layout.* == .pane) return;
        const kept = editor.selected;
        var list = editor.allPanes();
        defer list.deinit(editor.allocator);
        for (list.items) |pane| {
            if (pane != kept) _ = panes.remove(editor.allocator, editor.layout, pane);
        }
    }

    /// M-x: lists the commands that make sense where you are, recently used first.
    fn executeExtendedCommand(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const available, const keymaps = editor.commandsForMainView();
        const list = try CommandList.init(editor.allocator, available, keymaps, editor.command_history.items);
        try editor.openMinibuffer(.{ .command_list = list });
    }

    /// M-x reload-editor: builds the editor (in the background), then restarts it with
    /// the new code, keeping what's open (see session.zig). If the build fails, you get
    /// its first error and carry on as you were.
    fn reloadEditor(context: *Context) !void {
        const editor = context.editor;
        if (editor.reload_build != null) return editor.showMessage("Already building", .{});
        editor.reload_build = try session.Build.start(editor.allocator, editor.io);
        editor.showMessage("Building...", .{});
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
            if (text_view.file.buffer.is_modified and context.previous_command != &kill_buffer) {
                return editor.showMessage("{s} has unsaved changes: C-x k again to close it anyway", .{directory.lastPathComponent(text_view.path())});
            }
        }
        editor.closeBuffer(editor.shownIndex());
    }

    /// C-x p s: asks what to search for, in the project you're in (or, outside any,
    /// the one you pick).
    fn projectSearch(context: *Context) !void {
        try context.editor.workInProject(.search);
    }

    /// C-x p f: every file in the project you're in (or, outside any, the one you pick).
    fn projectFindFile(context: *Context) !void {
        try context.editor.workInProject(.find_file);
    }

    /// C-x p i: the project's functions and types, to go to one.
    fn projectFindSymbol(context: *Context) !void {
        try context.editor.workInProject(.find_symbol);
    }

    /// C-x p p: pick a project, then a file in it.
    fn switchProject(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        if (editor.projects.list.items.len == 0) return editor.showMessage("No projects yet: open a file in one", .{});
        try editor.openMinibuffer(.{ .project_list = try ProjectList.init(editor.allocator, editor.projects.list.items, editor.home_path, .find_file) });
    }

    /// M-g i: this file's functions and types, to go to one, starting on the one the
    /// cursor's in.
    fn findSymbol(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const text_view = editor.focusedTextView() orelse return;
        const file = text_view.file;
        const tree = if (file.syntax_tree) |*tree| tree else {
            const name = grammars.grammarNameFor(file.language) orelse return editor.showMessage("Can't find symbols in this file", .{});
            return editor.showMessage("No {s} grammar installed: M-x install-grammar", .{name});
        };
        if (tree.grammar.definitions == null) return editor.showMessage("Can't find symbols in {s} files", .{file.language.displayName() orelse "these"});
        var list = try SymbolList.initForFile(editor.allocator, tree, &file.buffer, text_view.path(), text_view.cursor());
        if (list.count() == 0) {
            list.deinit();
            return editor.showMessage("No functions or types in this file", .{});
        }
        const preferred = list.preferred;
        try editor.openMinibuffer(.{ .symbol_list = list });
        if (preferred) |entry| if (editor.minibuffer) |*open| open.selectEntry(entry);
    }

    fn nextResult(context: *Context) !void {
        try context.editor.stepSearchResult(.next);
    }

    fn previousResult(context: *Context) !void {
        try context.editor.stepSearchResult(.previous);
    }

    /// M-,: back to where M-. jumped from; otherwise to the view this one was opened from.
    fn goBack_(context: *Context) !void {
        if (context.editor.goBackFromDefinition()) return;
        context.editor.goBack();
    }

    /// M-. (or Cmd+click): where the name at the cursor is defined.
    fn goToDefinition_(context: *Context) !void {
        try context.editor.goToDefinition();
    }

    /// M-x graph-view: the project's code as a graph (see graph_view.zig), in a buffer
    /// of its own.
    fn openGraph(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        // From a file, the graph starts at the function the cursor is in.
        const start: ?GraphView.StartAt = if (editor.mainTextView()) |text_view|
            .{ .path = text_view.path(), .line = text_view.file.buffer.lineOf(text_view.cursor()) }
        else
            null;
        const graph = try GraphView.init(editor.allocator, editor.shownView().directoryPath(), start);
        try editor.addBuffer(.{ .graph = graph });
        if (graph.stats()) |stats| {
            const resolved = stats.typed + stats.unique_name;
            const percent = if (stats.calls == 0) 100 else resolved * 100 / stats.calls;
            editor.showMessage("{d} functions in {d} files; {d}% of {d} calls worked out", .{ stats.functions, stats.files, percent, stats.calls });
        }
    }

    /// M-x auto-hide-scroll-bars-mode: scrollbars show only while scrolling (on), or
    /// whenever there's something to scroll.
    fn toggleAutoHideScrollBars(_: *Context) !void {
        scrollbar_module.auto_hide = !scrollbar_module.auto_hide;
    }

    /// M-x focus-mode: only the function the cursor's in keeps its colours.
    fn toggleFocusMode(context: *Context) !void {
        context.editor.focus_mode = !context.editor.focus_mode;
    }

    /// M-x indent-guides-mode: a faint line at each indentation step, brighter for the
    /// block the cursor's in.
    fn toggleIndentGuides(context: *Context) !void {
        context.editor.show_indent_guides = !context.editor.show_indent_guides;
    }

    /// M-x whitespace-mode: a dot for each space, an arrow for each tab, a mark at each line end.
    fn toggleWhitespace(context: *Context) !void {
        context.editor.show_whitespace = !context.editor.show_whitespace;
    }

    /// M-x highlight-folded-lines-mode: folded lines get a faint tint across their row.
    fn toggleHighlightFoldedLines(context: *Context) !void {
        context.editor.highlight_folded_lines = !context.editor.highlight_folded_lines;
    }

    /// C-c p: show or hide the profiler's charts. Only Debug builds record timings.
    fn toggleProfiler(context: *Context) !void {
        if (!kit.profiler.enabled) {
            context.editor.showMessage("This build has no profiler (zig build -Dprofiling=true)", .{});
            return;
        }
        context.editor.show_profiler = !context.editor.show_profiler;
    }

    fn toggleMinimap(context: *Context) !void {
        context.editor.show_minimap = !context.editor.show_minimap;
    }

    /// M-x visual-line-mode: long lines wrap onto more rows (on), or run off the edge.
    fn toggleLineWrapping(context: *Context) !void {
        context.editor.wrap_lines = !context.editor.wrap_lines;
    }

    /// M-x display-line-numbers-mode: line numbers down the left of files.
    fn toggleLineNumbers(context: *Context) !void {
        context.editor.show_line_numbers = !context.editor.show_line_numbers;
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
        } else if (editor.focusedGraph()) |graph| {
            _ = graph.cancelCallerRing();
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
    bind("C-x p f", &commands.project_find_file),
    bind("C-x p p", &commands.switch_project),
    bind("C-x p i", &commands.project_find_symbol),
    bind("M-g i", &commands.find_symbol),
    bind("C-x g", &commands.git_status),
    bind("C-x b", &commands.switch_to_buffer),
    bind("C-x k", &commands.kill_buffer),
    bind("C-x 3", &commands.split_pane_right),
    bind("C-x 2", &commands.split_pane_below),
    bind("C-x o", &commands.other_pane),
    bind("C-x 0", &commands.close_pane),
    bind("C-x 1", &commands.close_other_panes),
    bind("C-x p s", &commands.project_search),
    bind("M-,", &commands.go_back),
    bind("M-.", &commands.go_to_definition),
    bind("M-g n", &commands.next_result),
    bind("M-g p", &commands.previous_result),
    bind("M-x", &commands.execute_extended_command),
    bind("C-c p", &commands.profiler_mode),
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
const graph_commands = command.collect(&.{ graph_view_module.commands, commands });
const graph_keymaps = [_][]const command.Binding{ &graph_view_module.keymap, &global_keymap };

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
    /// A file (each pane showing it has its own view of it: see panes.zig).
    text: FileBuffer,
    directory: Dired,
    /// Two files side by side (started with --diff, or opened from the git status).
    diff: DiffView,
    /// The git status (C-x g).
    status: StatusView,
    /// One commit, opened from the git status.
    commit: CommitView,
    /// Search results from C-x p s.
    results: ResultsView,
    /// Things connected by arrows (M-x graph-view, an experiment).
    graph: GraphView,

    fn deinit(self: *MainView) void {
        switch (self.*) {
            .text => |*file| file.deinit(),
            .directory => |*dired| dired.deinit(),
            .diff => |*diff_view| diff_view.deinit(),
            .status => |*status_view| status_view.deinit(),
            .commit => |*commit_view| commit_view.deinit(),
            .results => |*results_view| results_view.deinit(),
            .graph => |*graph_view| graph_view.deinit(),
        }
    }

    /// The directory this view is in: where C-x C-f starts, and C-x p s searches from.
    pub fn directoryPath(self: *const MainView) []const u8 {
        return switch (self.*) {
            .directory => |*dired| dired.path,
            .text => |*file| directory.parentPath(file.path()),
            .diff => |*diff_view| directory.parentPath(diff_view.rightPath()),
            .status => |*status_view| status_view.root(),
            .commit => |*commit_view| commit_view.root,
            .results => |*results_view| results_view.directory(),
            .graph => |*graph_view| graph_view.directory_path,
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

/// One M-.: where it was, and where it went. M-, goes back while the pane it went to still
/// shows what it went to.
const DefinitionJump = struct {
    from_pane: *Pane,
    from_buffer: *OpenBuffer,
    from_position: usize,
    to_pane: *Pane,
    to_buffer: *OpenBuffer,
};

/// How many M-. jumps M-, can go back through.
const max_definition_jumps = 50;

/// A circle clicked (every call on its line) or a call Cmd-clicked (just the one at
/// `position`), to open at the end of the frame.
const CallOpen = struct { pane: *Pane, line: usize, position: ?usize };
/// A box double-clicked (or RET) in a graph beside a file: its function, to open there.
const GraphOpen = struct { graph_pane: *Pane, function: usize };
/// After that: the function's calls, to link once its file's view has been drawn.
const FunctionCalls = struct {
    source: *Pane,
    source_buffer: *OpenBuffer,
    graph_pane: *Pane,
    graph_buffer: *OpenBuffer,
    first_line: usize,
    last_line: usize,
    frames_waited: u8 = 0,
};
/// A call dot under the mouse: which call, and where the dot is.
const CallHover = struct { pane: *Pane, index: *code_index.Index, call: FoundCall, x: f32, y: f32 };
/// Resting on a call dot: how long, and once it's long enough, the function's card. It's
/// drawn by a graph of its own (never shown), so it's the very card a graph's popover
/// shows; the graph holds the index while the card shows code from it.
const CallPreview = struct {
    pane: *Pane,
    call_start: usize,
    graph: GraphView,
    function: usize,
    dot_x: f32,
    dot_y: f32,
    seconds: f32 = 0,
    size: ?[2]f32 = null,
    rect: kit.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
};
/// The graph pane a file's calls open in.
const LinkedGraph = struct { pane: *Pane, buffer: *OpenBuffer, is_new: bool };
/// How many of a function's calls get boxes when it's opened from a graph.
const max_linked_calls = 24;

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
    /// The panes the window is split into (C-x 3, C-x 2), and the one keys go to.
    layout: *panes.Layout = undefined,
    selected: *Pane = undefined,
    /// The pane a mouse press started in, while the button's down (it keeps the mouse
    /// during a drag, even outside it).
    pane_pressed: ?*Pane = null,
    /// The split whose divider is being dragged, while it is.
    dragged_divider: ?*panes.Layout = null,
    /// Every open buffer, most recently shown first.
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
    /// A Cmd+click in a file, asking for the definition of the name clicked on, once the
    /// frame's drawn (the click has moved the cursor there).
    pending_go_to_definition: bool = false,
    /// The projects you work in, each with its code indexed in the background (for the
    /// dots beside calls, and C-x p i).
    projects: Projects,
    /// The text selected in the selected pane, worked out once a frame, whose copies every
    /// text pane on screen lights up (like VS Code's selection highlight, across panes).
    selected_text: ?text_view_module.SelectedText = null,
    /// C-x p i in a project whose index is still being built: the list opens when it's done.
    pending_project_symbols: ?*Project = null,
    /// Calls joined to their boxes in a graph beside the file (see call_links.zig).
    call_links: std.ArrayList(CallLink) = .empty,
    /// Clicks on calls and on linked boxes, acted on at the end of the frame.
    pending_call_open: ?CallOpen = null,
    /// One that opened a new graph pane: its boxes go in next frame.
    deferred_call_open: ?CallOpen = null,
    pending_graph_open: ?GraphOpen = null,
    pending_function_calls: ?FunctionCalls = null,
    /// The call dot under the mouse this frame (set while drawing the panes), and the
    /// preview of its function's code, shown once the mouse has rested there.
    call_hover: ?CallHover = null,
    call_preview: ?CallPreview = null,
    /// Where the minimaps were drawn this frame, for drawing the lines over them.
    minimap_areas: [16]kit.Rect = undefined,
    minimap_area_count: usize = 0,
    /// Where M-. jumped from, most recent last, for M-, to go back to.
    definition_jumps: std.ArrayList(DefinitionJump) = .empty,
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
    /// Whether long lines wrap (M-x visual-line-mode), and whether files show line numbers
    /// (M-x display-line-numbers-mode), in every pane.
    wrap_lines: bool = true,
    show_line_numbers: bool = true,
    /// Folded lines tinted (M-x highlight-folded-lines-mode).
    highlight_folded_lines: bool = false,
    show_indent_guides: bool = true,
    show_whitespace: bool = false,
    /// Only the function the cursor's in coloured (M-x focus-mode).
    focus_mode: bool = false,
    /// C-c p: the profiler's charts over everything (in builds that have the profiler).
    show_profiler: bool = false,
    profiler_overlay: ProfilerOverlay = .{},
    /// How tall the main view was last frame, so a file opened at a line can put that
    /// line in the middle before it's drawn for the first time.
    main_area_height: f32 = 0,

    should_quit: bool = false,
    /// M-x reload-editor's build, while it's running; then the session it saved, for
    /// main.zig to restart with (see session.zig).
    reload_build: ?*session.Build = null,
    reload_session_path: ?[]u8 = null,
    /// Time since the last key press, for blinking the cursor.
    seconds_since_last_key_press: f32 = 0,

    /// Opens `start_path` (a file or directory), or the current directory if null.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, fonts: Fonts, start_path: ?[]const u8) !Editor {
        const absolute_start_path = try directory.absolutePath(allocator, start_path orelse ".");
        defer allocator.free(absolute_start_path);
        return initShowing(allocator, io, fonts, try openMainView(allocator, absolute_start_path, null));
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
            .projects = Projects.init(allocator, home_path),
        };
        grammars.active = grammar_registry;
        const first_buffer = try editor.createBuffer(view);
        editor.selected = try Pane.create(allocator, first_buffer, fonts.code);
        editor.layout = try panes.createLeaf(allocator, editor.selected);
        return editor;
    }

    pub fn deinit(self: *Editor) void {
        if (self.minibuffer) |*minibuffer| minibuffer.deinit();
        // The panes first: a pane's view of a file writes where it was into the file.
        panes.destroy(self.allocator, self.layout);
        for (self.buffers.items) |open_buffer| {
            open_buffer.view.deinit();
            self.allocator.destroy(open_buffer);
        }
        self.buffers.deinit(self.allocator);
        // After the buffers (graphs let go of the indexes they borrowed), and before the
        // grammars (a build reads code with one).
        self.call_links.deinit(self.allocator);
        self.closeCallPreview();
        self.projects.deinit();
        // After the buffers: their syntax trees use the grammars.
        if (self.grammar_installation) |installation| installation.finish();
        grammars.active = null;
        self.grammar_registry.deinit();
        self.allocator.destroy(self.grammar_registry);
        self.kill_ring.deinit();
        self.command_history.deinit(self.allocator);
        self.definition_jumps.deinit(self.allocator);
        if (self.reload_build) |build| build.finish();
        if (self.reload_session_path) |path| self.allocator.free(path);
    }

    /// One frame: handle this frame's input, then draw. Returns false to quit.
    /// The kit calls this every frame, including while the window is being resized.
    pub fn frame(self: *Editor, renderer: *kit.Renderer, app: *kit.App) bool {
        // Typing shows the cursor straight away and restarts the blinking.
        self.seconds_since_last_key_press += app.seconds_since_last_frame;
        if (app.inputEvents().len > 0) self.seconds_since_last_key_press = 0;
        {
            const input = kit.profiler.section("input");
            defer input.end();
            self.handleInput(app.inputEvents());
        }
        self.checkGrammarInstallation();
        self.checkReloadBuild(app);
        // Over the profiler's cards, the mouse is the profiler's, not the editor's.
        const overlay_area = self.profilerArea(app);
        const overlay_fonts: profiler_overlay.Fonts = .{ .code = self.code_font, .bold = self.code_bold_font };
        const mouse = app.mouse;
        const scroll_y = app.scroll_delta_y_in_points;
        const scroll_x = app.scroll_delta_x_in_points;
        const overlay_has_mouse = self.show_profiler and self.profiler_overlay.hasMouse(overlay_area, overlay_fonts, mouse);
        if (overlay_has_mouse) {
            app.mouse = .{ .command_held = mouse.command_held };
            app.scroll_delta_y_in_points = 0;
            app.scroll_delta_x_in_points = 0;
        }
        {
            const drawing = kit.profiler.section("drawing");
            defer drawing.end();
            self.draw(renderer, app);
        }
        app.mouse = mouse;
        app.scroll_delta_y_in_points = scroll_y;
        app.scroll_delta_x_in_points = scroll_x;
        if (self.show_profiler) {
            const overlay = kit.profiler.section("overlay");
            defer overlay.end();
            self.profiler_overlay.draw(renderer, overlay_fonts, overlay_area, mouse, app.display_refresh_rate);
            if (overlay_has_mouse) app.setPointer(.arrow);
        }
        return !self.should_quit;
    }

    /// Where the profiler's cards go: between the title bar and the minibuffer.
    fn profilerArea(self: *const Editor, app: *const kit.App) kit.Rect {
        const top = app.title_bar_height_in_points;
        return .{ .x = 0, .y = top, .width = app.window_width_in_points, .height = @max(0, app.window_height_in_points - top - self.minibuffer_height_in_points) };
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
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        var context: Context = .{
            .editor = self,
            .typed_character = options.typed_character,
            .shift_selected = options.shift_selected,
            .previous_command = self.last_command,
        };
        const view_before = self.focusedTextView();
        const edit_count_before = if (view_before) |text_view| text_view.file.buffer.edit_count else 0;
        to_run.run(&context) catch |err| switch (err) {
            error.UnsavedChanges => {}, // openPath already said so
            else => self.showError(err),
        };
        // Any edit to what's typed in the minibuffer filters its list again.
        if (self.minibuffer) |*open_minibuffer| open_minibuffer.syncInput() catch |err| self.showError(err);
        self.updateSearchPreview();
        if (self.focusedTextView()) |text_view| {
            const text_commands = text_view_module.commands;
            const kind: @TypeOf(text_view.file.buffer.undo_log).CommandKind = if (to_run == &text_commands.self_insert)
                .self_insert
            else if (to_run == &text_commands.undo)
                .undo
            else
                .other;
            text_view.file.buffer.undo_log.finishCommand(kind);
            // Any edit ends the highlighted region (the mark itself stays), like Emacs.
            if (text_view == view_before and text_view.file.buffer.edit_count != edit_count_before) text_view.deactivateMark();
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
            .graph => .{ .keymap = &graph_view_module.keymap, .self_insert = null },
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
            .graph => .{ graph_commands, &graph_keymaps },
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
        return if (self.selected.text_view) |*text_view| text_view else null;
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

    pub fn focusedGraph(self: *Editor) ?*GraphView {
        return if (self.shownView().* == .graph) &self.shownView().*.graph else null;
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

    /// What the selected pane shows.
    pub fn shownView(self: *const Editor) *MainView {
        return &self.selected.shows.view;
    }

    /// Adds a buffer for `view` (most recent first), without showing it. Takes ownership
    /// of `view`, even on failure.
    fn createBuffer(self: *Editor, view: MainView) !*OpenBuffer {
        var owned_view = view;
        errdefer owned_view.deinit();
        const open_buffer = try self.allocator.create(OpenBuffer);
        errdefer self.allocator.destroy(open_buffer);
        open_buffer.* = .{ .view = owned_view };
        try self.buffers.insert(self.allocator, 0, open_buffer);
        if (open_buffer.view == .text) self.useInstalledGrammar(&open_buffer.view.text);
        return open_buffer;
    }

    /// Adds a buffer for `view` and shows it in the selected pane. Takes ownership of
    /// `view`, even on failure.
    fn addBuffer(self: *Editor, view: MainView) !void {
        const open_buffer = try self.createBuffer(view);
        try self.selected.show(open_buffer, self.code_font);
        if (open_buffer.view == .text) self.closeOldFiles();
    }

    /// Shows the buffer at `index` in the selected pane (moving it to the front). The git
    /// status is read again whenever it's shown, so it's never out of date.
    fn showBuffer(self: *Editor, index: usize) void {
        const open_buffer = self.buffers.orderedRemove(index);
        self.buffers.insert(self.allocator, 0, open_buffer) catch unreachable; // it had room
        self.selected.show(open_buffer, self.code_font) catch |err| self.showError(err);
        if (open_buffer.view == .status) open_buffer.view.status.refresh() catch {};
    }

    /// Where the selected pane's buffer is in the list.
    fn shownIndex(self: *const Editor) usize {
        return std.mem.indexOfScalar(*OpenBuffer, self.buffers.items, self.selected.shows) orelse 0;
    }

    /// Makes `pane` the one keys go to. Its buffer becomes the most recent.
    pub fn selectPane(self: *Editor, pane: *Pane) void {
        if (pane == self.selected) return;
        self.selected = pane;
        const index = self.shownIndex();
        const open_buffer = self.buffers.orderedRemove(index);
        self.buffers.insert(self.allocator, 0, open_buffer) catch unreachable; // it had room
    }

    /// Splits the selected pane in two; the new half shows the same buffer, at the same
    /// place. The selection stays where it was, like Emacs.
    fn splitSelectedPane(self: *Editor, direction: panes.Direction) !void {
        if (self.minibuffer != null) return;
        // A file's new view starts where this one is.
        if (self.selected.text_view) |*text_view| {
            text_view.file.last_cursor = text_view.cursor();
            text_view.file.last_scroll = text_view.scroll.offset_in_points;
        }
        const new_pane = try Pane.create(self.allocator, self.selected.shows, self.code_font);
        errdefer new_pane.destroy();
        try panes.split(self.allocator, self.layout, self.selected, new_pane, direction);
    }

    /// Every pane, in reading order. The caller frees the list.
    fn allPanes(self: *const Editor) std.ArrayList(*Pane) {
        var list: std.ArrayList(*Pane) = .empty;
        panes.panesInOrder(self.layout, &list, self.allocator) catch {};
        return list;
    }

    fn isShownInAPane(self: *const Editor, open_buffer: *const OpenBuffer) bool {
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        for (list.items) |pane| {
            if (pane.shows == open_buffer) return true;
        }
        return false;
    }

    /// Closes the buffer at `index`. Panes showing it show the most recent other buffer
    /// instead; if it was the only one, the directory it was in.
    fn closeBuffer(self: *Editor, index: usize) void {
        var fallback_buffer: [1024]u8 = undefined;
        const fallback = copyInto(&fallback_buffer, self.buffers.items[index].view.directoryPath());
        const closing = self.buffers.orderedRemove(index);
        if (self.buffers.items.len == 0) {
            const dired = Dired.open(self.allocator, fallback, null) catch Dired.open(self.allocator, "/", null) catch @panic("can't open any directory");
            _ = self.createBuffer(.{ .directory = dired }) catch @panic("out of memory");
        }
        // Move the panes off it before it goes (a pane's view of a file writes into it).
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        for (list.items) |pane| {
            if (pane.shows != closing) continue;
            pane.show(self.buffers.items[0], self.code_font) catch @panic("out of memory");
            if (self.buffers.items[0].view == .status) self.buffers.items[0].view.status.refresh() catch {};
        }
        closing.view.deinit();
        self.allocator.destroy(closing);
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
            if (view.* != .text or view.text.buffer.is_modified or self.isShownInAPane(self.buffers.items[index])) continue;
            self.closeBuffer(index);
            file_count -= 1;
        }
    }

    /// Shows a file or directory: its buffer if it's open, otherwise a new one. `path`
    /// may point into a buffer: a new one is opened before anything else changes.
    pub fn openPath(self: *Editor, path: []const u8, name_to_select: ?[]const u8) !void {
        // Its project is the one used last now.
        if (self.projects.forPath(if (directory.isDirectory(path)) path else directory.parentPath(path))) |project| self.projects.use(project);
        if (directory.isDirectory(path)) {
            if (self.showExisting(path, isDirectoryAt)) {
                if (name_to_select) |name| self.shownView().directory.selectName(name);
                return;
            }
            return self.addBuffer(.{ .directory = try Dired.open(self.allocator, path, name_to_select) });
        }
        if (self.showExisting(path, isFileAt)) return;
        try self.addBuffer(.{ .text = try FileBuffer.open(self.allocator, path) });
        if (self.mainTextView()) |text_view| text_view.visible_height_in_points = self.main_area_height;
    }

    fn isFileAt(path: []const u8, view: *const MainView) bool {
        return view.* == .text and std.mem.eql(u8, view.text.path(), path);
    }

    fn isDirectoryAt(path: []const u8, view: *const MainView) bool {
        return view.* == .directory and std.mem.eql(u8, view.directory.path, path);
    }

    /// q (or M-,): back to the buffer shown before this one, in this pane. This one goes
    /// to the back of the list (it stays open), except search results, which q closes: a
    /// new search replaces them anyway.
    pub fn goBack(self: *Editor) void {
        if (self.minibuffer != null or self.buffers.items.len < 2) return;
        const shown = self.selected.shows;
        const index = std.mem.indexOfScalar(*OpenBuffer, self.buffers.items, shown) orelse return;
        if (shown.view == .results) return self.closeBuffer(index);
        _ = self.buffers.orderedRemove(index);
        self.buffers.append(self.allocator, shown) catch unreachable; // it had room
        self.showBuffer(0);
    }

    // ---- Calls opened in a graph beside the file (see call_links.zig) ----

    /// The project's index for a Zig file being shown (asking for it to be built, if it
    /// isn't): null until it's ready.
    fn projectIndexFor(self: *Editor, text_view: *TextView) ?*code_index.Index {
        return self.projects.indexFor(text_view.path());
    }

    fn isInLayout(self: *const Editor, pane: *const Pane) bool {
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        for (list.items) |each| {
            if (each == pane) return true;
        }
        return false;
    }

    fn isOpenBuffer(self: *const Editor, open_buffer: *const OpenBuffer) bool {
        for (self.buffers.items) |each| {
            if (each == open_buffer) return true;
        }
        return false;
    }

    /// Drops the links whose file or graph has gone (a pane closed, or shows something
    /// else) or whose box was taken out of the graph. Checked before anything's looked at
    /// through them: their panes and buffers are pointers.
    fn pruneCallLinks(self: *Editor) void {
        if (self.call_links.items.len == 0) return;
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        var index = self.call_links.items.len;
        while (index > 0) {
            index -= 1;
            if (!self.isLive(self.call_links.items[index], list.items)) self.dropCallLink(index);
        }
    }

    fn isLive(self: *const Editor, link: CallLink, pane_list: []const *Pane) bool {
        if (std.mem.indexOfScalar(*Pane, pane_list, link.source) == null) return false;
        if (std.mem.indexOfScalar(*Pane, pane_list, link.graph) == null) return false;
        if (!self.isOpenBuffer(link.source_buffer) or !self.isOpenBuffer(link.graph_buffer)) return false;
        if (link.source.shows != link.source_buffer or link.source.text_view == null) return false;
        if (link.graph.shows != link.graph_buffer or link.graph_buffer.view != .graph) return false;
        return link.graph_buffer.view.graph.showsFunction(link.function);
    }

    fn dropCallLink(self: *Editor, index: usize) void {
        const link = self.call_links.orderedRemove(index);
        if (self.isOpenBuffer(link.source_buffer) and link.source_buffer.view == .text) link.source_buffer.view.text.buffer.removeMarker(link.anchor);
    }

    fn dropCallLinksTo(self: *Editor, graph_pane: *const Pane) void {
        var index = self.call_links.items.len;
        while (index > 0) {
            index -= 1;
            if (self.call_links.items[index].graph == graph_pane) self.dropCallLink(index);
        }
    }

    /// The lines from calls to their boxes: the quiet ones (grey) before the panes, so
    /// they're behind the text and the boxes; the active ones (a box selected, or a dot
    /// under the mouse) after, over everything.
    fn drawCallLinks(self: *Editor, renderer: *kit.Renderer, clip: kit.Rect, which: enum { quiet, active }) void {
        if (self.call_links.items.len == 0) return;
        renderer.setClip(clip);
        defer renderer.setClip(null);
        for (self.call_links.items) |link| {
            const text_view = if (link.source.text_view) |*view| view else continue;
            if (!text_view.hasBeenDrawn()) continue;
            const graph_view = &link.graph_buffer.view.graph;
            const position = text_view.file.buffer.markerPosition(link.anchor);
            const is_hovered = if (self.call_hover) |hover| hover.pane == link.source and hover.call.start == position else false;
            const is_active = is_hovered or graph_view.isFunctionSelected(link.function);
            if (is_active != (which == .active)) continue;
            const line = text_view.file.buffer.lineOf(position);
            const from = call_links_module.dotPoint(text_view, line, self.slotOfCall(text_view, line, position));
            const to = graph_view.linkPoint(link.function, self.code_font) orelse continue;
            call_links_module.drawLink(renderer, from.x, from.y, to.x, to.y, is_active, from.is_visible and to.is_inside);
        }
    }

    /// Which of its line's dots a call has (its place among the line's calls).
    fn slotOfCall(self: *Editor, text_view: *TextView, line: usize, position: usize) usize {
        const index = self.projectIndexFor(text_view) orelse return 0;
        const file = index.fileAt(text_view.path()) orelse return 0;
        var found: [call_links_module.max_calls_per_line]FoundCall = undefined;
        for (call_links_module.callsOnLine(index, index.callSitesIn(file), text_view, line, &found), 0..) |call, slot| {
            if (call.start == position) return slot;
        }
        return 0;
    }

    /// Resting the mouse on a call's dot for a moment shows the code of the function it
    /// calls, under the dot. It stays while the mouse is on the dot or the preview.
    fn updateCallPreview(self: *Editor, renderer: *kit.Renderer, panes_area: kit.Rect, mouse: kit.Mouse, seconds: f32) void {
        if (self.call_preview) |*shown| {
            const is_same = if (self.call_hover) |hover| hover.pane == shown.pane and hover.call.start == shown.call_start else false;
            const over_preview = shown.size != null and mouse.isOver(shown.rect);
            if (!is_same and !over_preview) self.closeCallPreview();
        }
        if (self.call_preview == null) if (self.call_hover) |hover| {
            const targets = hover.index.calls.items[hover.call.site.call].targets;
            if (targets.len > 0) if (GraphView.initLinked(self.allocator, hover.index)) |graph| {
                self.call_preview = .{
                    .pane = hover.pane,
                    .call_start = hover.call.start,
                    .graph = graph,
                    .function = targets[0],
                    .dot_x = hover.x,
                    .dot_y = hover.y,
                };
            } else |_| {};
        };
        const shown = &(self.call_preview orelse return);
        if (self.call_hover) |hover| {
            shown.dot_x = hover.x;
            shown.dot_y = hover.y;
        }
        shown.seconds += seconds;
        if (shown.seconds < call_links_module.preview_delay_seconds) return;
        if (shown.size == null) shown.size = shown.graph.cardSize(shown.function, self.code_font, self.title_font) catch return;
        // Under the dot's row (or above it, if there's no room below), starting a little
        // left of the dot; inside the panes.
        const width, const height = shown.size.?;
        const line_height = self.code_font.line_height_in_points;
        const gap = 4;
        const below = shown.dot_y + line_height / 2 + gap;
        const above = shown.dot_y - line_height / 2 - gap - height;
        const top = if (below + height <= panes_area.y + panes_area.height or above < panes_area.y) below else above;
        const left = std.math.clamp(shown.dot_x - 24, panes_area.x + 4, @max(panes_area.x + 4, panes_area.x + panes_area.width - width - 4));
        shown.rect = .{ .x = @round(left), .y = @round(top), .width = width, .height = height };
        shown.graph.drawCard(renderer, shown.function, shown.rect, panes_area, self.code_font, self.title_font);
    }

    fn closeCallPreview(self: *Editor) void {
        const shown = &(self.call_preview orelse return);
        shown.graph.deinit();
        self.call_preview = null;
    }

    /// The call into the project at `position` (on its name), if there is one.
    fn callAt(index: *code_index.Index, text_view: *TextView, position: usize) ?FoundCall {
        const file = index.fileAt(text_view.path()) orelse return null;
        var found: [call_links_module.max_calls_per_line]FoundCall = undefined;
        for (call_links_module.callsOnLine(index, index.callSitesIn(file), text_view, text_view.file.buffer.lineOf(position), &found)) |call| {
            if (position >= call.start and position <= call.end) return call;
        }
        return null;
    }

    /// Opens the calls a click was for in the graph beside the file (making one, to the
    /// right, if there isn't one): a box for each function called, joined to its call.
    fn openCalls(self: *Editor, request: CallOpen) !void {
        if (!self.isInLayout(request.pane)) return;
        const text_view = if (request.pane.text_view) |*view| view else return;
        const index = self.projectIndexFor(text_view) orelse return self.showMessage("Still reading the project's code", .{});
        const file = index.fileAt(text_view.path()) orelse return;
        var found_buffer: [call_links_module.max_calls_per_line]FoundCall = undefined;
        var chosen: [call_links_module.max_calls_per_line]FoundCall = undefined;
        var chosen_count: usize = 0;
        for (call_links_module.callsOnLine(index, index.callSitesIn(file), text_view, request.line, &found_buffer)) |call| {
            if (request.position) |position| if (position < call.start or position > call.end) continue;
            chosen[chosen_count] = call;
            chosen_count += 1;
        }
        if (chosen_count == 0) return self.showMessage("Nothing here the project's index can follow", .{});
        const graph = try self.linkedGraphBeside(request.pane, index);
        // A new pane narrows the file's, whose lines can wrap differently: the boxes go
        // in next frame, once it's been drawn at its new width.
        if (graph.is_new) {
            self.deferred_call_open = request;
            return;
        }
        for (chosen[0..chosen_count]) |call| _ = try self.linkCall(request.pane, text_view, index, call, graph, true);
    }

    /// The graph a file's calls open in: the one they already go to, a linked graph in
    /// the pane to the right, or a new one in a new pane to the right.
    fn linkedGraphBeside(self: *Editor, source: *Pane, index: *code_index.Index) !LinkedGraph {
        for (self.call_links.items) |link| {
            if (link.source == source) return .{ .pane = link.graph, .buffer = link.graph_buffer, .is_new = false };
        }
        if (panes.paneBeside(self.allocator, self.layout, source, .right)) |right| {
            if (right.shows.view == .graph and right.shows.view.graph.is_linked) return .{ .pane = right, .buffer = right.shows, .is_new = false };
        }
        const graph_buffer = try self.createBuffer(.{ .graph = try GraphView.initLinked(self.allocator, index) });
        self.selectPane(source);
        try self.splitSelectedPane(.side_by_side);
        const right = panes.paneBeside(self.allocator, self.layout, source, .right) orelse return error.NoRoomForTheGraph;
        try right.show(graph_buffer, self.code_font);
        // The file stays the selected pane, and its buffer the most recent.
        self.selectPane(right);
        self.selectPane(source);
        return .{ .pane = right, .buffer = graph_buffer, .is_new = true };
    }

    /// Brings the functions `call` leads to into `graph`, each with its top level with
    /// the call, and joins each to it. Returns how many.
    fn linkCall(self: *Editor, source: *Pane, text_view: *TextView, index: *code_index.Index, call: FoundCall, graph: LinkedGraph, is_open: bool) !usize {
        const graph_view = &graph.buffer.view.graph;
        const graph_index = graph_view.index orelse return 0;
        // A new pane hasn't been drawn yet, but it's beside the file: its top is the
        // file's.
        const area_top = if (graph.is_new) text_view.last_area.y else graph_view.last_area.y;
        const header_middle = self.code_font.line_height_in_points / 2 + 4;
        // Level with the call's dot, so the line from it leaves flat.
        const call_line = text_view.file.buffer.lineOf(call.start);
        const canvas_y = graph_view.canvasYAt(call_links_module.dotPoint(text_view, call_line, 0).y, area_top) - header_middle;
        var count: usize = 0;
        for (index.calls.items[call.site.call].targets) |target| {
            // The graph may be reading an older index than the editor's latest.
            const function = if (graph_index == index) target else sameFunctionIn(index, target, graph_index) orelse continue;
            _ = try graph_view.showLinked(function, canvas_y, is_open);
            count += 1;
            if (self.hasCallLink(source, call.start, function)) continue;
            const anchor = try text_view.file.buffer.addMarker(call.start);
            errdefer text_view.file.buffer.removeMarker(anchor);
            try self.call_links.append(self.allocator, .{
                .source = source,
                .source_buffer = source.shows,
                .graph = graph.pane,
                .graph_buffer = graph.buffer,
                .anchor = anchor,
                .function = function,
            });
        }
        return count;
    }

    fn hasCallLink(self: *const Editor, source: *const Pane, position: usize, function: usize) bool {
        for (self.call_links.items) |link| {
            if (link.source != source or link.function != function) continue;
            if (link.source_buffer.view.text.buffer.markerPosition(link.anchor) == position) return true;
        }
        return false;
    }

    fn sameFunctionIn(from: *const code_index.Index, function: usize, to: *const code_index.Index) ?usize {
        const found = from.functions.items[function];
        return to.findFunction(from.files.items[found.file].path, from.typeNameOf(function), found.name);
    }

    /// A box double-clicked in a graph beside a file: its function opens in the file's
    /// pane (M-, comes back), and the graph starts over with that function's calls.
    fn openFromGraph(self: *Editor, request: GraphOpen) !void {
        if (!self.isInLayout(request.graph_pane) or request.graph_pane.shows.view != .graph) return;
        const graph_buffer = request.graph_pane.shows;
        const graph_view = &graph_buffer.view.graph;
        const index = graph_view.index orelse return;
        const source = for (self.call_links.items) |link| {
            if (link.graph == request.graph_pane) break link.source;
        } else panes.paneBeside(self.allocator, self.layout, request.graph_pane, .left) orelse return self.showMessage("No pane on the left to open it in", .{});
        const function = index.functions.items[request.function];
        const path = try index.pathOf(self.allocator, request.function);
        defer self.allocator.free(path);
        const from_buffer = source.shows;
        const from_position = if (source.text_view) |*view| view.cursor() else 0;
        const visible_height = if (source.text_view) |*view| view.visible_height_in_points else self.main_area_height;
        self.selectPane(source);
        try self.openPath(path, null);
        const view = self.mainTextView() orelse return;
        if (view.visible_height_in_points == 0) view.visible_height_in_points = visible_height;
        const buffer = &view.file.buffer;
        const line = @min(function.first_line, buffer.lineCount() - 1);
        view.goToPosition(buffer.lineStart(line));
        view.flashLine(line);
        view.showLineNearTop(line);
        if (self.definition_jumps.items.len == max_definition_jumps) _ = self.definition_jumps.orderedRemove(0);
        try self.definition_jumps.append(self.allocator, .{ .from_pane = source, .from_buffer = from_buffer, .from_position = from_position, .to_pane = source, .to_buffer = source.shows });
        self.dropCallLinksTo(request.graph_pane);
        graph_view.clearLinked();
        self.pending_function_calls = .{
            .source = source,
            .source_buffer = source.shows,
            .graph_pane = request.graph_pane,
            .graph_buffer = graph_buffer,
            .first_line = function.first_line,
            .last_line = function.last_line,
        };
    }

    /// Links every call in a function (closed boxes, so more fit), once its file's view
    /// has been drawn where it now is. False until then.
    fn linkFunctionCalls(self: *Editor, request: FunctionCalls) !bool {
        if (!self.isInLayout(request.source) or !self.isInLayout(request.graph_pane)) return true;
        if (request.source.shows != request.source_buffer or request.graph_pane.shows != request.graph_buffer) return true;
        const text_view = if (request.source.text_view) |*view| view else return true;
        if (!text_view.hasBeenDrawn()) return false;
        // Again, now its rows are known (wrapping lines changes them on the first draw).
        text_view.showLineNearTop(request.first_line);
        const index = self.projectIndexFor(text_view) orelse return true;
        const file = index.fileAt(text_view.path()) orelse return true;
        const sites = index.callSitesIn(file);
        const graph: LinkedGraph = .{ .pane = request.graph_pane, .buffer = request.graph_buffer, .is_new = false };
        var found: [call_links_module.max_calls_per_line]FoundCall = undefined;
        var count: usize = 0;
        var line = request.first_line;
        while (line <= request.last_line and count < max_linked_calls) : (line += 1) {
            for (call_links_module.callsOnLine(index, sites, text_view, line, &found)) |call| count += try self.linkCall(request.source, text_view, index, call, graph, false);
        }
        return true;
    }

    // ---- Go to definition (see definitions.zig) ----

    /// M-.: where the name at the cursor is defined. In this file, the cursor goes there; in
    /// another, it opens in the pane to the right. If it could be a few places, they're
    /// listed to pick from.
    pub fn goToDefinition(self: *Editor) !void {
        if (self.minibuffer != null) return;
        const text_view = self.focusedTextView() orelse return;
        const file = text_view.file;
        const grammar = self.grammar_registry.forLanguage(file.language) orelse {
            const name = grammars.grammarNameFor(file.language) orelse return self.showMessage("Can't find definitions in this file", .{});
            return self.showMessage("No {s} grammar installed: M-x install-grammar", .{name});
        };
        if (grammar.definitions == null) return self.showMessage("Can't find definitions in {s} files", .{file.language.displayName() orelse "these"});

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const memory = arena.allocator();
        // Files with unsaved changes are read as they are here, this one included.
        var open_files: std.ArrayList(definitions.OpenFile) = .empty;
        for (self.buffers.items) |open_buffer| {
            if (open_buffer.view != .text) continue;
            const open_file = &open_buffer.view.text;
            if (open_file != file and !open_file.buffer.is_modified) continue;
            try open_files.append(memory, .{ .path = open_file.path(), .text = open_file.buffer.contiguousText() });
        }
        const project_root = files_under.suggestSearchDirectory(directory.parentPath(file.path()));
        const answer = try definitions.find(memory, .{
            .grammar = grammar,
            .language = file.language,
            .path = file.path(),
            .text = file.buffer.contiguousText(),
            .position = text_view.cursor(),
            .project_root = project_root,
            .open_files = open_files.items,
        });
        switch (answer) {
            .no_name => self.showMessage("No name at the cursor", .{}),
            .is_definition => |name| self.showMessage("This is where {s} is defined", .{name}),
            .not_found => |name| self.showMessage("Couldn't find where {s} is defined", .{name}),
            .found => |location| try self.jumpToDefinition(location.path, location.position),
            .several => |locations| try self.openMinibuffer(.{ .definition_list = try DefinitionList.init(self.allocator, nameAtCursor(text_view), locations, project_root) }),
        }
    }

    // ---- Projects (see project.zig) ----

    /// C-x p f, s or i: in the project you're in; outside any, asks which (the one used
    /// last first). With no projects yet, C-x p f and s fall back to a directory.
    pub fn workInProject(self: *Editor, then: project_list.Then) !void {
        if (self.minibuffer != null) return;
        if (self.projects.forPath(self.currentDirectory())) |project| return self.startInProject(project, then);
        if (self.projects.list.items.len > 0) {
            return self.openMinibuffer(.{ .project_list = try ProjectList.init(self.allocator, self.projects.list.items, self.home_path, then) });
        }
        switch (then) {
            .find_file => try self.openMinibuffer(.{ .file_browser = try FileBrowser.init(self.allocator, self.currentDirectory(), .pick_directory) }),
            .search => try self.openMinibuffer(.{ .prompt = try Prompt.initProjectSearch(self.allocator, self.currentDirectory(), self.home_path, null) }),
            .find_symbol => self.showMessage("Not in a project", .{}),
        }
    }

    /// Carries on in `project`: its files, a search of it, or its symbols. In the
    /// minibuffer if it's open (after picking the project), so it doesn't slide.
    pub fn startInProject(self: *Editor, project: *Project, then: project_list.Then) !void {
        self.projects.use(project);
        const source: minibuffer_module.Source = switch (then) {
            .find_file => .{ .file_list = try FileList.init(self.allocator, project.root) },
            .search => .{ .prompt = try Prompt.initProjectSearch(self.allocator, project.root, self.home_path, project.name()) },
            .find_symbol => source: {
                project.index.want();
                const index = project.index.current() orelse {
                    if (self.minibuffer != null) self.closeMinibuffer();
                    if (!project.index.isBuilding()) return self.showMessage("Can't read {s}'s code: only Zig projects, with the Zig grammar installed", .{project.name()});
                    self.pending_project_symbols = project;
                    return self.showMessage("Reading {s}'s code...", .{project.name()});
                };
                if (index.functions.items.len == 0) {
                    if (self.minibuffer != null) self.closeMinibuffer();
                    return self.showMessage("No Zig functions or types in {s}", .{project.name()});
                }
                break :source .{ .symbol_list = try SymbolList.init(self.allocator, index, .go_to) };
            },
        };
        if (self.minibuffer != null) try self.replaceMinibuffer(source) else try self.openMinibuffer(source);
    }

    /// Goes to a symbol picked from M-g i or C-x p i: its name on `line` (from 0), in
    /// this pane. M-, comes back.
    pub fn goToSymbol(self: *Editor, path: []const u8, line: usize, column: usize) !void {
        const from_view = self.focusedTextView();
        const from_buffer = self.selected.shows;
        const from_position = if (from_view) |view| view.cursor() else 0;
        if (from_view == null or !std.mem.eql(u8, path, from_view.?.path())) try self.openPath(path, null);
        const view = self.mainTextView() orelse return;
        const buffer = &view.file.buffer;
        const target_line = @min(line, buffer.lineCount() -| 1);
        view.goToPosition(@min(buffer.lineStart(target_line) + column, buffer.lineEnd(target_line)));
        view.flashLine(target_line);
        if (from_view == null) return;
        if (self.definition_jumps.items.len == max_definition_jumps) _ = self.definition_jumps.orderedRemove(0);
        try self.definition_jumps.append(self.allocator, .{
            .from_pane = self.selected,
            .from_buffer = from_buffer,
            .from_position = from_position,
            .to_pane = self.selected,
            .to_buffer = self.selected.shows,
        });
    }

    /// The word at the cursor, for the list's prompt.
    fn nameAtCursor(text_view: *TextView) []const u8 {
        const text = text_view.file.buffer.contiguousText();
        var start = @min(text_view.cursor(), text.len);
        var end = start;
        while (start > 0 and (std.ascii.isAlphanumeric(text[start - 1]) or text[start - 1] == '_')) start -= 1;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
        return text[start..end];
    }

    /// Goes to `position` in the file at `path`, from the selected pane: there, if it's
    /// this file; otherwise in the pane to the right. Without one, the pane splits, unless
    /// it's already on the right of another (so jumping on from there stays there, rather
    /// than splitting again). M-, comes back.
    pub fn jumpToDefinition(self: *Editor, path: []const u8, position: usize) !void {
        const from_view = self.focusedTextView() orelse return;
        const from_pane = self.selected;
        const from_buffer = self.selected.shows;
        const from_position = from_view.cursor();
        const visible_height = from_view.visible_height_in_points;
        if (!std.mem.eql(u8, path, from_view.path())) {
            const target = panes.paneBeside(self.allocator, self.layout, self.selected, .right) orelse if (panes.paneBeside(self.allocator, self.layout, self.selected, .left) != null)
                self.selected
            else split: {
                try self.splitSelectedPane(.side_by_side);
                break :split panes.paneBeside(self.allocator, self.layout, self.selected, .right) orelse self.selected;
            };
            self.selectPane(target);
            try self.openPath(path, null);
        }
        const view = self.mainTextView() orelse return;
        // A pane that's just been given this file hasn't been drawn yet: it's as tall as
        // the one it came from (they're side by side).
        if (view.visible_height_in_points == 0) view.visible_height_in_points = visible_height;
        const clamped = @min(position, view.file.buffer.length());
        view.goToPosition(clamped);
        view.flashLine(view.file.buffer.lineOf(clamped));
        if (self.definition_jumps.items.len == max_definition_jumps) _ = self.definition_jumps.orderedRemove(0);
        try self.definition_jumps.append(self.allocator, .{
            .from_pane = from_pane,
            .from_buffer = from_buffer,
            .from_position = from_position,
            .to_pane = self.selected,
            .to_buffer = self.selected.shows,
        });
    }

    /// M-, after M-.: back to where it jumped from, if this pane still shows what it jumped
    /// to. Returns whether it went back.
    fn goBackFromDefinition(self: *Editor) bool {
        if (self.minibuffer != null) return false;
        const jump = self.definition_jumps.getLastOrNull() orelse return false;
        if (jump.to_pane != self.selected or self.selected.shows != jump.to_buffer) return false;
        _ = self.definition_jumps.pop();
        // The pane it came from may have closed since, or its buffer.
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        if (std.mem.indexOfScalar(*Pane, list.items, jump.from_pane) == null) return false;
        if (std.mem.indexOfScalar(*OpenBuffer, self.buffers.items, jump.from_buffer) == null) return false;
        self.selectPane(jump.from_pane);
        if (jump.from_pane.shows != jump.from_buffer) {
            // Where it is now (selecting the pane reorders the list).
            if (std.mem.indexOfScalar(*OpenBuffer, self.buffers.items, jump.from_buffer)) |index| self.showBuffer(index);
        }
        const view = self.mainTextView() orelse return true;
        view.showSearchPosition(@min(jump.from_position, view.file.buffer.length()));
        return true;
    }

    /// Gives a file a syntax tree, if its language's grammar is installed. If it isn't,
    /// says how to install it (once per language).
    fn useInstalledGrammar(self: *Editor, file: *FileBuffer) void {
        if (self.grammar_registry.forLanguage(file.language)) |grammar| return file.useGrammar(grammar);
        const name = grammars.grammarNameFor(file.language) orelse return;
        const index = @intFromEnum(file.language);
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

    // ---- Sessions (see session.zig) ----

    /// Each frame, while M-x reload-editor is building: once it has, saves the session
    /// and quits, for main.zig to start the new build in its place.
    fn checkReloadBuild(self: *Editor, app: *const kit.App) void {
        const build = self.reload_build orelse return;
        if (!build.isDone()) return;
        defer {
            build.finish();
            self.reload_build = null;
        }
        if (!build.succeeded) return self.showMessage("Build failed: {s}", .{build.failure()});
        const path = session.defaultPath(self.allocator) catch |err| return self.showError(err);
        self.saveSession(path, app.windowFrame()) catch |err| {
            self.allocator.free(path);
            return self.showMessage("Couldn't save the session: {s}", .{@errorName(err)});
        };
        self.reload_session_path = path;
        self.should_quit = true;
    }

    /// Saves what's open to `path` (and unsaved text next to it).
    pub fn saveSession(self: *Editor, path: []const u8, window: ?kit.WindowFrame) !void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const saved = try self.snapshot(arena.allocator(), path, window);
        try session.save(self.allocator, saved, path);
    }

    /// What's open, as a session: the buffers, the panes and the modes. A file with unsaved
    /// changes has its text written next to `session_path`. The session's strings point
    /// into the editor (and `memory`), so save it before anything changes.
    pub fn snapshot(self: *Editor, memory: std.mem.Allocator, session_path: []const u8, window: ?kit.WindowFrame) !session.Session {
        var buffers: std.ArrayList(session.BufferSession) = .empty;
        // Each buffer's place in the session's list (null: not saved).
        const buffer_numbers = try memory.alloc(?usize, self.buffers.items.len);
        for (self.buffers.items, buffer_numbers) |open_buffer, *buffer_number| {
            buffer_number.* = null;
            const saved: session.BufferSession = switch (open_buffer.view) {
                .text => |*file| file: {
                    var unsaved_text_path: ?[]const u8 = null;
                    if (file.buffer.is_modified) {
                        unsaved_text_path = try session.unsavedTextPath(memory, session_path, buffers.items.len);
                        try session.writeFile(memory, unsaved_text_path.?, file.buffer.contiguousText());
                    }
                    break :file .{ .file = .{ .path = file.path(), .cursor = file.last_cursor, .scroll = file.last_scroll, .unsaved_text_path = unsaved_text_path } };
                },
                .directory => |*dired| .{ .directory = dired.path },
                .status => |*status| .{ .status = status.root() },
                .graph => |*graph| .{ .graph = (try graph.snapshot(memory)) orelse continue },
                // Made from git or a search: quick to make again, and rarely worth it.
                .diff, .commit, .results => continue,
            };
            buffer_number.* = buffers.items.len;
            try buffers.append(memory, saved);
        }
        var saved_panes: std.ArrayList(session.PaneSession) = .empty;
        try self.snapshotPanes(memory, self.layout, buffer_numbers, &saved_panes);
        var pane_list = self.allPanes();
        defer pane_list.deinit(self.allocator);
        var history: std.ArrayList([]const u8) = .empty;
        for (self.command_history.items) |used| try history.append(memory, used.name);
        return .{
            .window = window,
            .buffers = buffers.items,
            .panes = saved_panes.items,
            .selected_pane = std.mem.indexOfScalar(*Pane, pane_list.items, self.selected) orelse 0,
            .wrap_lines = self.wrap_lines,
            .show_line_numbers = self.show_line_numbers,
            .show_minimap = self.show_minimap,
            .highlight_folded_lines = self.highlight_folded_lines,
            .show_indent_guides = self.show_indent_guides,
            .show_whitespace = self.show_whitespace,
            .focus_mode = self.focus_mode,
            .show_profiler = self.show_profiler,
            .auto_hide_scroll_bars = scrollbar_module.auto_hide,
            .command_history = history.items,
        };
    }

    /// The pane tree, depth first (see `session.Session.panes`).
    fn snapshotPanes(self: *const Editor, memory: std.mem.Allocator, node: *const panes.Layout, buffer_numbers: []const ?usize, list: *std.ArrayList(session.PaneSession)) !void {
        switch (node.*) {
            .pane => |pane| {
                const index = std.mem.indexOfScalar(*OpenBuffer, self.buffers.items, pane.shows);
                try list.append(memory, .{ .pane = .{
                    .buffer = if (index) |found| buffer_numbers[found] else null,
                    .text_view = if (pane.text_view) |*text_view| text_view.snapshot() else null,
                } });
            },
            .split => |split_node| {
                try list.append(memory, .{ .split = .{ .direction = split_node.direction, .ratio = split_node.ratio } });
                try self.snapshotPanes(memory, split_node.first, buffer_numbers, list);
                try self.snapshotPanes(memory, split_node.second, buffer_numbers, list);
            },
        }
    }

    /// Opens what a session had open, in its panes, replacing what's shown now. Anything
    /// that can't be opened again (a file that's gone) is left out. Returns false if some
    /// unsaved text couldn't be put back (it's still in its file, next to the session).
    pub fn restoreSession(self: *Editor, saved: session.Session) bool {
        var kept_all_unsaved_text = true;
        const starting_buffer = self.buffers.items[0];
        const restored = self.allocator.alloc(?*OpenBuffer, saved.buffers.len) catch return false;
        defer self.allocator.free(restored);
        // Last to first: each new buffer goes to the front, so they end up in the saved order.
        var number = saved.buffers.len;
        while (number > 0) {
            number -= 1;
            restored[number] = self.restoreBuffer(saved.buffers[number]) catch |err| failed: {
                const buffer = saved.buffers[number];
                if (buffer == .file and buffer.file.unsaved_text_path != null) kept_all_unsaved_text = false;
                self.showMessage("Couldn't open {s} again: {s}", .{ switch (buffer) {
                    .file => |file| file.path,
                    .directory, .status => |path| path,
                    .graph => "the graph",
                }, @errorName(err) });
                break :failed null;
            };
        }
        const most_recent = for (restored) |buffer| {
            if (buffer) |found| break found;
        } else return kept_all_unsaved_text;

        var next_pane: usize = 0;
        if (self.restorePanes(saved.panes, &next_pane, restored, most_recent)) |layout| {
            panes.destroy(self.allocator, self.layout);
            self.layout = layout;
            var pane_list = self.allPanes();
            defer pane_list.deinit(self.allocator);
            self.selected = pane_list.items[@min(saved.selected_pane, pane_list.items.len - 1)];
        } else |_| {
            self.selected.show(most_recent, self.code_font) catch {};
        }
        // The directory it started in goes, unless it's on screen.
        if (!self.isShownInAPane(starting_buffer)) {
            if (std.mem.indexOfScalar(*OpenBuffer, self.buffers.items, starting_buffer)) |index| self.closeBuffer(index);
        }

        self.wrap_lines = saved.wrap_lines;
        self.show_line_numbers = saved.show_line_numbers;
        self.show_minimap = saved.show_minimap;
        self.highlight_folded_lines = saved.highlight_folded_lines;
        self.show_indent_guides = saved.show_indent_guides;
        self.show_whitespace = saved.show_whitespace;
        self.focus_mode = saved.focus_mode;
        self.show_profiler = saved.show_profiler and kit.profiler.enabled;
        scrollbar_module.auto_hide = saved.auto_hide_scroll_bars;
        self.command_history.clearRetainingCapacity();
        for (saved.command_history) |name| {
            const used = commandNamed(name) orelse continue;
            if (self.command_history.items.len < max_command_history) self.command_history.append(self.allocator, used) catch break;
        }
        return kept_all_unsaved_text;
    }

    /// Opens one of a session's buffers (at the front of the list).
    fn restoreBuffer(self: *Editor, saved: session.BufferSession) !*OpenBuffer {
        switch (saved) {
            .file => |file| {
                var view = FileBuffer.open(self.allocator, file.path) catch |err| missing: {
                    // Gone from disk, but with unsaved text: keep that, as a new file.
                    if (file.unsaved_text_path == null) return err;
                    break :missing try FileBuffer.initMissing(self.allocator, file.path);
                };
                view.last_scroll = file.scroll;
                const open_buffer = try self.createBuffer(.{ .text = view });
                const file_buffer = &open_buffer.view.text;
                if (file.unsaved_text_path) |unsaved_text_path| {
                    const text = try session.readFile(self.allocator, unsaved_text_path);
                    defer self.allocator.free(text);
                    // An edit like any other: it's marked modified, and undo goes back to what's on disk.
                    try file_buffer.buffer.replace(0, file_buffer.buffer.length(), text);
                    file_buffer.buffer.undo_log.finishCommand(.other);
                }
                file_buffer.last_cursor = @min(file.cursor, file_buffer.buffer.length());
                return open_buffer;
            },
            .directory => |path| return self.createBuffer(.{ .directory = try Dired.open(self.allocator, path, null) }),
            .status => |path| return self.createBuffer(.{ .status = try StatusView.open(self.allocator, self.io, path, self.code_font, self.code_bold_font) }),
            .graph => |graph| return self.createBuffer(.{ .graph = try GraphView.initFromSession(self.allocator, graph) }),
        }
    }

    /// Builds the pane tree from the session's list, from `next.*` on (see
    /// `session.Session.panes`). A pane whose buffer wasn't restored shows `fallback`.
    fn restorePanes(self: *Editor, saved: []const session.PaneSession, next: *usize, restored: []const ?*OpenBuffer, fallback: *OpenBuffer) !*panes.Layout {
        if (next.* >= saved.len) return error.SessionPanesIncomplete;
        const entry = saved[next.*];
        next.* += 1;
        switch (entry) {
            .pane => |saved_pane| {
                var shows = fallback;
                if (saved_pane.buffer) |number| {
                    if (number < restored.len) shows = restored[number] orelse fallback;
                }
                const pane = try Pane.create(self.allocator, shows, self.code_font);
                errdefer pane.destroy();
                if (pane.text_view) |*text_view| if (saved_pane.text_view) |saved_view| text_view.restore(saved_view);
                return panes.createLeaf(self.allocator, pane);
            },
            .split => |saved_split| {
                const first = try self.restorePanes(saved, next, restored, fallback);
                errdefer panes.destroy(self.allocator, first);
                const second = try self.restorePanes(saved, next, restored, fallback);
                errdefer panes.destroy(self.allocator, second);
                const node = try self.allocator.create(panes.Layout);
                node.* = .{ .split = .{
                    .direction = saved_split.direction,
                    .ratio = std.math.clamp(saved_split.ratio, 0.05, 0.95),
                    .first = first,
                    .second = second,
                } };
                return node;
            },
        }
    }

    /// The command called `name` (for M-x's history), from any view's list.
    fn commandNamed(name: []const u8) ?*const Command {
        for ([_][]const *const Command{ text_view_commands, dired_commands, diff_commands, status_commands, commit_commands, results_commands, graph_commands }) |list| {
            for (list) |candidate| {
                if (std.mem.eql(u8, candidate.name, name)) return candidate;
            }
        }
        return null;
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
            for (self.buffers.items) |open_buffer| {
                if (open_buffer == self.selected.shows) continue;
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
                    .graph => try memory.dupe(u8, "graph"),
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
        text_view.setCursor(@min(text_view.cursor() + column, text_view.file.buffer.lineEnd(line.number -| 1)));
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

    fn openMainView(allocator: std.mem.Allocator, path: []const u8, name_to_select: ?[]const u8) !MainView {
        if (directory.isDirectory(path)) return .{ .directory = try Dired.open(allocator, path, name_to_select) };
        return .{ .text = try FileBuffer.open(allocator, path) };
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
        scrollbar_module.seconds_since_last_frame = app.seconds_since_last_frame;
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
        const title_bar_height = app.title_bar_height_in_points;
        // The panes fill the space between the title bar and the minibuffer, each with
        // its modeline at its bottom.
        const panes_area: kit.Rect = .{ .x = 0, .y = title_bar_height, .width = window_width, .height = minibuffer.y - title_bar_height };
        var placed: std.ArrayList(panes.Placed) = .empty;
        defer placed.deinit(self.allocator);
        var dividers: std.ArrayList(panes.Divider) = .empty;
        defer dividers.deinit(self.allocator);
        panes.place(self.layout, panes_area, &placed, &dividers, self.allocator) catch {};
        const mouse = app.mouse;
        if (self.projects.poll()) |project| if (self.pending_project_symbols == project) {
            self.pending_project_symbols = null;
            if (self.minibuffer == null) self.startInProject(project, .find_symbol) catch |err| self.showError(err);
        };
        self.pruneCallLinks();
        // The quiet lines, behind the panes' text (with last frame's hover).
        self.drawCallLinks(renderer, panes_area, .quiet);
        self.minimap_area_count = 0;

        // The line between two panes can be dragged to resize them. While it's under the
        // mouse or being dragged, it has the mouse, not the panes.
        if (!mouse.left_button_is_down) self.dragged_divider = null;
        var active_divider: ?panes.Divider = null;
        for (dividers.items) |divider| {
            const is_dragged = self.dragged_divider == divider.split_node;
            if (is_dragged or (self.dragged_divider == null and self.pane_pressed == null and mouse.isOver(divider.grabRect()))) active_divider = divider;
        }
        if (active_divider) |divider| {
            // A double click evens out the two halves; a single click starts a drag.
            const evens_out = mouse.left_button_was_pressed and mouse.click_count == 2;
            if (evens_out) {
                divider.split_node.split.ratio = 0.5;
                self.dragged_divider = null;
            } else if (mouse.left_button_was_pressed) {
                self.dragged_divider = divider.split_node;
            }
            const is_side_by_side = divider.split_node.split.direction == .side_by_side;
            app.setPointer(if (is_side_by_side) .resize_left_right else .resize_up_down);
            if (evens_out or self.dragged_divider != null) {
                // Each half keeps room for a few columns, or a few lines and its modeline.
                const minimum = if (is_side_by_side) 12 * font.measureLineWidth("m") else 3 * line_height + modeline_height;
                if (!evens_out) divider.dragTo(if (is_side_by_side) mouse.x_in_points else mouse.y_in_points, minimum);
                placed.clearRetainingCapacity();
                dividers.clearRetainingCapacity();
                panes.place(self.layout, panes_area, &placed, &dividers, self.allocator) catch {};
            }
        }
        const panes_mouse: kit.Mouse = if (active_divider != null) .{} else mouse;

        // The mouse belongs to the pane it's over, or, while dragging, the pane the drag
        // started in. A click selects the pane it's in first, so it acts there.
        var pane_under_mouse: ?*Pane = null;
        for (placed.items) |item| {
            if (panes_mouse.isOver(item.rect)) pane_under_mouse = item.pane;
        }
        if (panes_mouse.left_button_was_pressed) {
            self.pane_pressed = pane_under_mouse;
            if (pane_under_mouse) |pane| self.selectPane(pane);
        } else if (!panes_mouse.left_button_is_down) {
            self.pane_pressed = null;
        }
        const pane_with_mouse = self.pane_pressed orelse pane_under_mouse;
        self.call_hover = null;
        // What's selected in the selected pane: its copies light up in every pane.
        self.selected_text = if (self.mainTextView()) |text_view| text_view.selectedText() else null;

        for (placed.items) |item| {
            const area: kit.Rect = .{ .x = item.rect.x, .y = item.rect.y, .width = item.rect.width, .height = item.rect.height - modeline_height };
            const has_mouse = item.pane == pane_with_mouse;
            if (item.pane == self.selected) self.main_area_height = area.height;
            self.drawPane(renderer, app, item.pane, area, if (has_mouse) panes_mouse else .{}, if (has_mouse) app.scroll_delta_y_in_points else 0, if (has_mouse) app.scroll_delta_x_in_points else 0, now_in_seconds);
            self.drawModeline(renderer, item.pane, .{ .x = area.x, .y = area.y + area.height, .width = area.width, .height = modeline_height });
        }
        // The divider under the mouse (or being dragged) lights up.
        for (dividers.items) |divider| {
            const is_active = if (active_divider) |active| active.split_node == divider.split_node else false;
            renderer.drawRect(divider.rect, .{ .fill_color = if (is_active) theme.pane_divider_active else theme.pane_divider });
        }
        if (pane_with_mouse == null and active_divider == null) app.setPointer(.arrow);
        // Over the panes and the line between them: from calls to their boxes, and the
        // code of the call the mouse is resting on.
        // The quiet lines again over each minimap, clipped to it: behind the text, but on
        // top of the minimap. The active ones go over everything.
        for (self.minimap_areas[0..self.minimap_area_count]) |minimap_area| self.drawCallLinks(renderer, minimap_area, .quiet);
        self.drawCallLinks(renderer, panes_area, .active);
        self.updateCallPreview(renderer, panes_area, mouse, app.seconds_since_last_frame);

        // Drawn after the main view, so they cover anything scrolled behind them.
        self.drawTitleBar(renderer, window_width, title_bar_height, app.title_bar_buttons_right_edge_in_points);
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
        if (self.pending_go_to_definition) {
            self.pending_go_to_definition = false;
            self.runCommand(&commands.go_to_definition, null);
        }
        if (self.deferred_call_open) |request| {
            self.deferred_call_open = null;
            self.openCalls(request) catch |err| self.showError(err);
        }
        if (self.pending_call_open) |request| {
            self.pending_call_open = null;
            self.openCalls(request) catch |err| self.showError(err);
        }
        if (self.pending_graph_open) |request| {
            self.pending_graph_open = null;
            self.afterClick();
            self.openFromGraph(request) catch |err| self.showError(err);
        }
        if (self.pending_function_calls) |*request| {
            const is_done = self.linkFunctionCalls(request.*) catch true;
            request.frames_waited += 1;
            if (is_done or request.frames_waited > 10) self.pending_function_calls = null;
        }
    }

    /// Draws what `pane` shows in `area`. `mouse` and `scroll_delta` are nothing unless the
    /// mouse is this pane's.
    fn drawPane(self: *Editor, renderer: *kit.Renderer, app: *kit.App, pane: *Pane, area: kit.Rect, mouse: kit.Mouse, scroll_delta: f32, scroll_delta_x: f32, now_in_seconds: i64) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        const seconds = app.seconds_since_last_frame;
        const is_selected = pane == self.selected;
        const owns_pointer = mouse.is_in_window;
        if (pane.text_view) |*text_view| {
            // With the tree panel open, it takes the right part of the pane.
            var text_area = area;
            var panel_area: ?kit.Rect = null;
            if (text_view.tree_panel != null and text_view.file.syntax_tree != null) {
                const panel_width = @round(area.width * 0.38);
                text_area.width -= panel_width;
                panel_area = .{ .x = text_area.x + text_area.width + 1, .y = area.y, .width = panel_width - 1, .height = area.height };
            }
            // The minimap lies over the text's right edge, in place of the scrollbar,
            // when there's room for it. It gets the mouse before the text.
            const shows_minimap = self.show_minimap and text_area.width > 6 * theme.minimap_width;
            const minimap_area: kit.Rect = .{ .x = text_area.x + text_area.width - theme.minimap_width, .y = text_area.y, .width = theme.minimap_width, .height = text_area.height };
            text_view.overlay_width = if (shows_minimap) theme.minimap_width else 0;
            text_view.wraps_lines = self.wrap_lines;
            text_view.shows_line_numbers = self.show_line_numbers;
            text_view.highlights_folded_lines = self.highlight_folded_lines;
            text_view.shows_indent_guides = self.show_indent_guides;
            text_view.shows_whitespace = self.show_whitespace;
            text_view.focus_mode = self.focus_mode;
            if (shows_minimap) {
                const column = text_view.minimapColumn(self.minimap_font);
                if (pane.minimap.handleMouse(minimap_area, &column, mouse)) |map_row| text_view.centerOnLine(column.fileLine(map_row));
            }
            // The wheel scrolls whichever side the mouse is over. Only the selected pane
            // shows a live cursor; the others show where theirs is with an outline.
            const over_panel = panel_area != null and mouse.isOver(panel_area.?);
            const text_scroll = if (over_panel) 0 else scroll_delta;
            const text_scroll_x = if (over_panel) 0 else scroll_delta_x;
            const look: CursorLook = if (!is_selected or self.minibuffer != null) .outline else self.cursorLook(app.window_is_focused);
            // In a Zig project, lines making calls into it have a circle at the right
            // edge: clicking one opens what they call in a graph beside the file (and
            // isn't a click in the text).
            const index = if (text_view.file.language == .zig) self.projectIndexFor(text_view) else null;
            var text_mouse = mouse;
            if (index) |code| if (mouse.left_button_was_pressed) {
                var dots_buffer: [call_links_module.max_dots]call_links_module.Dot = undefined;
                const dots = call_links_module.dotsFor(code, text_view, self.call_links.items, pane, &dots_buffer);
                if (call_links_module.dotAt(dots, mouse)) |hit| {
                    const call = dots[hit].call;
                    self.pending_call_open = .{ .pane = pane, .line = text_view.file.buffer.lineOf(call.start), .position = call.start };
                    text_mouse.left_button_was_pressed = false;
                    text_mouse.left_button_is_down = false;
                }
            };
            renderer.setClip(text_area);
            const clicked = text_view.draw(renderer, text_area, text_scroll, text_scroll_x, seconds, text_mouse, look, if (self.selected_text) |*selected| selected else null);
            renderer.setClip(null);
            if (index) |code| {
                var dots_buffer: [call_links_module.max_dots]call_links_module.Dot = undefined;
                const dots = call_links_module.dotsFor(code, text_view, self.call_links.items, pane, &dots_buffer);
                const hovered = call_links_module.dotAt(dots, mouse);
                // Resting on a dot shows its function's code (see `updateCallPreview`).
                if (hovered) |hit| self.call_hover = .{ .pane = pane, .index = code, .call = dots[hit].call, .x = dots[hit].x, .y = dots[hit].y };
                renderer.setClip(text_area);
                call_links_module.drawDots(renderer, dots, hovered);
                // Which call a dot is for: its name's underlined while the dot's hovered.
                if (hovered) |hit| call_links_module.drawUnderline(renderer, text_view, dots[hit].call);
                // Cmd over a call underlines it: Cmd-click opens it beside.
                if (mouse.command_held and text_view.wantsTextPointer(mouse, text_area)) {
                    if (callAt(code, text_view, text_view.positionUnderMouse(mouse, text_area))) |call| call_links_module.drawUnderline(renderer, text_view, call);
                }
                renderer.setClip(null);
            }
            if (clicked) self.afterClick();
            if (clicked and mouse.command_held and mouse.click_count <= 1) {
                // Cmd-click on a call into the project: it opens beside, joined to the
                // call. On anything else: go to the definition.
                const call = if (index) |code| callAt(code, text_view, text_view.cursor()) else null;
                if (call) |found| {
                    self.pending_call_open = .{ .pane = pane, .line = text_view.file.buffer.lineOf(found.start), .position = found.start };
                } else {
                    self.pending_go_to_definition = true;
                }
            }
            if (shows_minimap) {
                const column = text_view.minimapColumn(self.minimap_font);
                minimap.draw(renderer, minimap_area, &column, pane.minimap.isDragging());
                // The lines go over it (see `draw`).
                if (self.minimap_area_count < self.minimap_areas.len) {
                    self.minimap_areas[self.minimap_area_count] = minimap_area;
                    self.minimap_area_count += 1;
                }
            }
            if (panel_area) |panel| {
                renderer.drawRect(.{ .x = panel.x - 1, .y = panel.y, .width = 1, .height = panel.height }, .{ .fill_color = theme.diff_divider });
                if (text_view.tree_panel.?.draw(renderer, panel, self.code_font, &text_view.file.syntax_tree.?, &text_view.file.buffer, text_view.cursor(), scroll_delta, seconds, mouse)) |position| {
                    text_view.setCursor(position);
                }
            }
            if (owns_pointer) app.setPointer(if (text_view.wantsTextPointer(mouse, text_area)) .text else .arrow);
            return;
        }
        if (owns_pointer) app.setPointer(.arrow);
        // Clicks that open something are acted on after drawing, since opening replaces
        // what this pane shows.
        switch (pane.shows.view) {
            .text => {},
            .diff => |*diff_view| diff_view.draw(renderer, area, scroll_delta, seconds, mouse, self.home_path),
            .status => |*status_view| {
                if (status_view.draw(renderer, area, scroll_delta, seconds, mouse)) |request| self.pending_open_from_status = request;
            },
            .commit => |*commit_view| {
                if (commit_view.draw(renderer, area, scroll_delta, seconds, mouse)) |file_index| self.pending_open_from_commit = file_index;
            },
            .results => |*results_view| {
                if (results_view.draw(renderer, area, scroll_delta, seconds, mouse)) |id| self.pending_open_from_results = id;
            },
            .graph => |*graph_view| {
                const pointer = graph_view.draw(renderer, self.code_font, self.title_font, area, scroll_delta_x, scroll_delta, seconds, mouse);
                if (owns_pointer) app.setPointer(pointer);
                if (graph_view.takeOpenRequest()) |function| self.pending_graph_open = .{ .graph_pane = pane, .function = function };
            },
            .directory => |*dired| {
                const outcome = dired.draw(renderer, self.code_font, self.code_bold_font, area, self.home_path, scroll_delta, seconds, mouse, now_in_seconds);
                if (outcome.clicked) self.afterClick();
                if (outcome.open_selected) self.pending_open_from_dired = true;
            },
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
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        renderer.drawRect(.{ .x = 0, .y = 0, .width = window_width, .height = title_bar_height }, .{ .fill_color = theme.background });
        var path_buffer: [1024]u8 = undefined;
        const full_title = switch (self.shownView().*) {
            .text => |file| directory.formatPathForDisplay(&path_buffer, file.path(), self.home_path, false),
            .directory => |dired| directory.formatPathForDisplay(&path_buffer, dired.path, self.home_path, true),
            // "old.zig  vs  new.zig", or just the path for two versions of one file.
            .diff => |diff_view| if (std.mem.eql(u8, diff_view.leftPath(), diff_view.rightPath()))
                directory.formatPathForDisplay(&path_buffer, diff_view.rightPath(), self.home_path, false)
            else
                std.fmt.bufPrint(&path_buffer, "{s}  vs  {s}", .{ directory.lastPathComponent(diff_view.leftPath()), directory.lastPathComponent(diff_view.rightPath()) }) catch "",
            .status => |status_view| directory.formatPathForDisplay(&path_buffer, status_view.root(), self.home_path, true),
            .commit => |commit_view| directory.formatPathForDisplay(&path_buffer, commit_view.root, self.home_path, true),
            .results => |results_view| directory.formatPathForDisplay(&path_buffer, results_view.directory(), self.home_path, true),
            .graph => |graph_view| directory.formatPathForDisplay(&path_buffer, graph_view.directory_path, self.home_path, true),
        };
        var fitted_buffer: [1024]u8 = undefined;
        const side_margin = buttons_right_edge + 16;
        const title = kit.fitPath(&fitted_buffer, full_title, self.title_font, window_width - 2 * side_margin);
        const title_width = self.title_font.measureLineWidth(title);
        const title_left = @round((window_width - title_width) / 2);
        const title_top = @round((title_bar_height - self.title_font.line_height_in_points) / 2);
        renderer.drawText(self.title_font, title, title_left, title_top, theme.title_text);
    }

    /// "**  main.zig ..... L42  Zig" (unsaved changes), "--" (saved), or "%%  src/" for a
    /// directory (read-only), like Emacs's modeline; the selected pane's stands out. Laid
    /// out with kit.layout: when the pane's narrow, the line number gives way first, then
    /// the language, then the name is shortened in the middle.
    fn drawModeline(self: *const Editor, renderer: *kit.Renderer, pane: *const Pane, modeline: kit.Rect) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        const is_selected = pane == self.selected;
        renderer.drawRect(modeline, .{ .fill_color = if (is_selected) theme.modeline_background else theme.modeline_inactive_background });
        const text_color = if (is_selected) theme.text else theme.title_text;
        var name_buffer: [512]u8 = undefined;
        const status, const name = switch (pane.shows.view) {
            .text => |*file| .{ if (file.buffer.is_modified) "**" else "--", directory.lastPathComponent(file.path()) },
            .diff => |*diff_view| .{ "%%", directory.lastPathComponent(diff_view.rightPath()) },
            .status => |*status_view| .{ "%%", directory.lastPathComponent(status_view.root()) },
            .commit => |*commit_view| .{ "%%", commit_view.details.short_hash },
            .results => |*results_view| .{ "%%", results_view.query() },
            .graph => .{ "%%", "graph" },
            .directory => |*dired| .{ "%%", if (std.mem.eql(u8, dired.path, "/"))
                "/"
            else
                std.fmt.bufPrint(&name_buffer, "{s}/", .{directory.lastPathComponent(dired.path)}) catch "" },
        };
        // For a file: the cursor's line, and the language.
        var line_buffer: [24]u8 = undefined;
        const line = if (pane.text_view) |*text_view|
            std.fmt.bufPrint(&line_buffer, "L{d}", .{text_view.file.buffer.lineOf(text_view.cursor()) + 1}) catch ""
        else
            "";
        const language = if (pane.shows.view == .text) pane.shows.view.text.language.displayName() orelse "" else "";

        const font = self.code_font;
        const bold = self.code_bold_font;
        const space = font.measureLineWidth(" ");
        const name_width = bold.measureLineWidth(name);
        var items = [_]kit.layout.Item{
            .{ .size = font.measureLineWidth(status) },
            .{ .size = name_width, .minimum = @min(name_width, 8 * space), .shrink_order = 1 },
            .{ .size = 0, .grow = 1 },
            .{ .size = font.measureLineWidth(line), .shrink_order = 3 },
            .{ .size = font.measureLineWidth(language), .shrink_order = 2 },
        };
        kit.layout.line(&items, modeline.width - 2 * theme.side_padding, 2 * space);

        const left = modeline.x + theme.side_padding;
        const text_top = modeline.y + theme.modeline_vertical_padding;
        renderer.drawText(font, status, left + items[0].start, text_top, text_color);
        var fitted_buffer: [512]u8 = undefined;
        const fitted_name = kit.fitText(&fitted_buffer, name, bold, items[1].length + 0.5, .middle);
        renderer.drawText(bold, fitted_name, left + items[1].start, text_top, text_color);
        // The line and language go whole or not at all.
        for ([_]usize{ 3, 4 }, [_][]const u8{ line, language }) |item_number, text| {
            const item = items[item_number];
            if (item.length + 0.5 < item.size or !item.isShown()) continue;
            renderer.drawText(font, text, @round(left + item.start), text_top, theme.title_text);
        }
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

test "every Editor field is saved in a session, or deliberately left out" {
    session.expectEveryFieldDecided(Editor, &.{ "layout", "selected", "buffers", "command_history", "show_minimap", "wrap_lines", "show_line_numbers", "highlight_folded_lines", "show_indent_guides", "show_whitespace", "focus_mode", "show_profiler" }, &.{
        // Set up again when it starts.
        "allocator",
        "io",
        "code_font",
        "code_bold_font",
        "title_font",
        "minimap_font",
        "home_path",
        "grammar_registry",
        "suggested_grammar",
        "kill_ring",
        // Worked out again as it's drawn.
        "profiler_overlay",
        "minibuffer_height_in_points",
        "main_area_height",
        "seconds_since_last_key_press",
        // Only for the moment: a drag, a half-typed key sequence, the minibuffer, a
        // message, things waiting for the end of the frame, a reload under way.
        "pane_pressed",
        "dragged_divider",
        "grammar_installation",
        "pending_open_from_status",
        "pending_open_from_commit",
        "pending_open_from_results",
        "pending_open_from_dired",
        "pending_go_to_definition",
        "pending_call_open",
        "deferred_call_open",
        "pending_graph_open",
        "pending_function_calls",
        "call_hover",
        "call_preview",
        "minimap_areas",
        "minimap_area_count",
        // Built again in the background; links point at panes and buffers by address.
        "projects",
        "pending_project_symbols",
        "selected_text",
        "call_links",
        // Points at panes and buffers by address, which a new session doesn't have.
        "definition_jumps",
        "minibuffer",
        "pending_keys",
        "pending_key_count",
        "last_command",
        "last_line_search_buffer",
        "last_line_search_length",
        "message_buffer",
        "message_length",
        "should_quit",
        "reload_build",
        "reload_session_path",
    });
}
