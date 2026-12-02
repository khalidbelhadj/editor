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
const core = @import("core");
const c = core.c;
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
const CallLinks = call_links_module.CallLinks;
const code_index = @import("code_index.zig");
const variables_module = @import("variables.zig");
const Variables = variables_module.Variables;
const VariableList = @import("variable_list.zig").VariableList;
const features_module = @import("features.zig");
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
    pub const find_file = Command{ .name = "open-file", .description = "Open a file or directory", .run = findFile };
    pub const find_file_in_directory = Command{ .name = "open-file-in-directory", .description = "Pick a directory, then fuzzy-find any file under it", .run = findFileInDirectory };
    pub const project_find_file = Command{ .name = "project-find-file", .description = "Fuzzy-find any file in the project", .run = projectFindFile };
    pub const switch_project = Command{ .name = "switch-project", .description = "Pick a project, then find a file in it", .run = switchProject };
    pub const project_find_symbol = Command{ .name = "project-find-symbol", .description = "Go to a function or type anywhere in the project", .run = projectFindSymbol };
    pub const find_symbol = Command{ .name = "find-symbol", .description = "Go to a function or type in this file", .run = findSymbol };
    pub const keyboard_quit = Command{ .name = "cancel", .description = "Cancel what's in progress", .run = keyboardQuit };
    pub const quit = Command{ .name = "quit", .description = "Quit the editor", .run = quit_ };
    pub const install_grammar = Command{ .name = "install-grammar", .description = "Download and build a language's tree-sitter grammar", .run = installGrammar_ };
    pub const switch_to_buffer = Command{ .name = "switch-buffer", .description = "Show another open buffer", .run = switchToBuffer_ };
    pub const kill_buffer = Command{ .name = "close-buffer", .description = "Close this buffer", .run = killBuffer };
    pub const project_search = Command{ .name = "project-search", .description = "Search every file in the project for a regex", .run = projectSearch };
    pub const next_result = Command{ .name = "next-result", .description = "Open the next search result", .run = nextResult };
    pub const previous_result = Command{ .name = "previous-result", .description = "Open the previous search result", .run = previousResult };
    pub const go_back = Command{ .name = "go-back", .description = "Go back to where M-. jumped from, or the view you came from (like search results)", .run = goBack_ };
    pub const go_to_definition = Command{ .name = "go-to-definition", .description = "Jump to where the name at the cursor is defined", .run = goToDefinition_ };
    pub const graph_file = Command{ .name = "graph-file", .description = "Show every function in this file in the graph", .run = graphFile };
    pub const graph_view = Command{ .name = "graph-view", .description = "Show a graph of things connected by arrows (an experiment)", .run = openGraph };
    pub const profiler_mode = Command{ .name = "toggle-profiler", .description = "Show or hide the profiler: frame times, the slowest functions, CPU, GPU and memory", .run = toggleProfiler };
    pub const git_status = Command{ .name = "git-status", .description = "Show the repository's changed files", .run = gitStatus };
    pub const split_pane_right = Command{ .name = "split-pane-right", .description = "Split this pane in two, side by side", .run = splitPaneRight };
    pub const split_pane_below = Command{ .name = "split-pane-below", .description = "Split this pane in two, one above the other", .run = splitPaneBelow };
    pub const other_pane = Command{ .name = "other-pane", .description = "Select the next pane", .run = otherPane };
    pub const close_pane = Command{ .name = "close-pane", .description = "Close this pane", .run = closePane };
    pub const close_other_panes = Command{ .name = "close-other-panes", .description = "Close every pane but this one", .run = closeOtherPanes };
    pub const reload_config = Command{ .name = "reload-config", .description = "Read config.zon again, for variables changed in it", .run = reloadConfig };
    pub const set_variable = Command{ .name = "set-variable", .description = "Change a variable: pick it, then its value", .run = setVariable };
    pub const reload_editor = Command{ .name = "reload-editor", .description = "Build the editor again and restart it, keeping what's open", .run = reloadEditor };
    pub const execute_extended_command = Command{ .name = "run-command", .description = "Run any command by name", .run = executeExtendedCommand };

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

    /// M-x reload-config: config.zon's variables again, over what's set now.
    fn reloadConfig(context: *Context) !void {
        context.editor.loadConfig();
    }

    /// M-x set-variable: every variable with its value. RET on one turns a bool on or off,
    /// lists a choice's values, or asks for a number.
    fn setVariable(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        try editor.openMinibuffer(.{ .variable_list = try VariableList.init(editor.allocator, &editor.variables, .all) });
    }

    /// M-x reload-editor: builds the editor (in the background), then restarts it with
    /// the new code, keeping what's open (see session.zig). If the build fails, you get
    /// its first error and carry on as you were.
    fn reloadEditor(context: *Context) !void {
        const editor = context.editor;
        if (editor.reload_build != null) return editor.showMessage("Already building", .{});
        // A session keeps a file's unsaved text, not a diff's.
        for (editor.buffers.items) |open_buffer| if (open_buffer.view == .diff) if (open_buffer.view.diff.unsavedFile()) |file| {
            return editor.showMessage("{s} has unsaved changes in a diff: save them (C-x C-s) first", .{directory.lastPathComponent(file.path())});
        };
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
        // A file with unsaved changes, or a diff whose right side has them.
        const unsaved: ?*const FileBuffer = if (editor.focusedDiff()) |diff_view| diff_view.unsavedFile() else if (editor.mainTextView()) |text_view| (if (text_view.file.buffer.is_modified) text_view.file else null) else null;
        if (unsaved) |file| if (context.previous_command != &kill_buffer) {
            return editor.showMessage("{s} has unsaved changes: C-x k again to close it anyway", .{directory.lastPathComponent(file.path())});
        };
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
    /// C-c g: every function in this file, in the graph: the project's graph if one's
    /// open (they're added to it), otherwise a new one.
    fn graphFile(context: *Context) !void {
        const editor = context.editor;
        if (editor.minibuffer != null) return;
        const text_view = editor.mainTextView() orelse return editor.showMessage("Not a file", .{});
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = copyInto(&path_buffer, text_view.path());
        const line = text_view.file.buffer.lineOf(text_view.cursor());
        // A graph of this project that's open already (not one beside a file).
        const existing = for (editor.buffers.items, 0..) |open_buffer, index| {
            if (open_buffer.view != .graph) continue;
            const graph = &open_buffer.view.graph;
            if (graph.is_linked) continue;
            const graph_index = graph.index orelse continue;
            if (graph_index.fileAt(path) != null) break index;
        } else null;
        if (existing) |index| {
            editor.showBuffer(index);
        } else {
            try editor.addBuffer(.{ .graph = try GraphView.init(editor.allocator, directory.parentPath(path), .{ .path = path, .line = line }) });
        }
        const graph = editor.focusedGraph() orelse return;
        editor.useGraphVariables(graph, existing == null);
        const index = graph.index orelse return editor.showMessage("This file isn't in a project the graph can read", .{});
        const file = index.fileAt(path) orelse return editor.showMessage("This file isn't in the project's code", .{});
        const count = try graph.addFile(file);
        editor.showMessage("{d} function{s} from {s}", .{ count, if (count == 1) "" else "s", directory.lastPathComponent(path) });
    }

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
        if (editor.focusedGraph()) |shown| editor.useGraphVariables(shown, true);
        if (graph.stats()) |stats| {
            const resolved = stats.typed + stats.unique_name;
            const percent = if (stats.calls == 0) 100 else resolved * 100 / stats.calls;
            editor.showMessage("{d} functions in {d} files; {d}% of {d} calls worked out", .{ stats.functions, stats.files, percent, stats.calls });
        }
    }






    /// C-c p: show or hide the profiler's charts. Only Debug builds record timings.
    fn toggleProfiler(context: *Context) !void {
        if (!core.profiler.enabled) {
            context.editor.showMessage("This build has no profiler (zig build -Dprofiling=true)", .{});
            return;
        }
        const editor = context.editor;
        editor.variables.set(profiler_overlay.variable, !editor.variables.get(profiler_overlay.variable));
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
    bind("C-c g", &commands.graph_file),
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
const diff_commands = command.collect(&.{ diff_view_module.commands, text_view_module.commands, commands });
const diff_keymaps = [_][]const command.Binding{ &diff_view_module.keymap, &diff_view_module.edit_keymap, &text_view_module.keymap, &global_keymap };
/// A diff's keys go to one of its sides, a text view: on a read-only side single letters
/// are the diff's commands; on the editable side they type.
const diff_read_only_keymap = diff_view_module.keymap ++ diff_view_module.edit_keymap ++ text_view_module.keymap;
const diff_editable_keymap = diff_view_module.edit_keymap ++ text_view_module.keymap;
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
    code: *const core.Font,
    /// JetBrains Mono Bold: paths and names, which Emacs shows in bold.
    code_bold: *const core.Font,
    /// DM Sans: the title bar.
    title: *const core.Font,
    /// JetBrains Mono, tiny: the minimap's text.
    minimap: *const core.Font,
};

/// How fast the minibuffer slides open and closed. See `core.glideTowards`.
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
pub const max_definition_jumps = 50;

/// The whole editor: everything in the window hangs off it. There's one, made in main.zig
/// when the program starts and kept until the window closes; every command reaches it
/// through its `Context`, and `frame` draws it and handles input each frame.
///
/// It holds the fonts, every open buffer (`buffers`, most recently shown first) and the
/// panes showing them (`layout`, with `selected` the one keys go to), the minibuffer while
/// it's open, the key sequence being typed, the kill ring, the projects and their indexes,
/// and the variables. The rest is state that carries over from one command or frame to the
/// next: the echo area's message, the M-x history, where M-. jumped from, and requests
/// (like a double click's "open this") waiting for the end of the frame.
pub const Editor = struct {
    allocator: std.mem.Allocator,
    /// For running programs (git).
    io: std.Io,
    code_font: *const core.Font,
    code_bold_font: *const core.Font,
    title_font: *const core.Font,
    minimap_font: *const core.Font,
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
    /// Calls linked to their boxes in a graph beside the file (see call_links.zig).
    call_links: CallLinks = .{},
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

    /// Every variable's value (see variables.zig): wrapping, line numbers, the minimap,
    /// indent guides, whitespace marks, focus mode, the profiler, ...
    variables: Variables = .{},
    /// Which features were on last frame, to set one up or tidy it away as it's turned on
    /// or off (see features.zig).
    features: features_module.Features = .{},
    /// The config file (see `loadConfig`): `-c` on the command line, or `config.zon` where
    /// the editor was started. Not owned: it's one of the program's arguments.
    config_path: []const u8 = "config.zon",
    /// Whether the window was in front last frame, to notice it coming back (see
    /// `refetchStagedCopies`).
    window_was_focused: bool = true,
    /// Time since open files were last checked against the disk (see `checkFilesOnDisk`).
    seconds_since_disk_check: f32 = 0,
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

    /// Takes the variables the config file sets (`config_path`), if there is one. A problem
    /// in it (too big, a name that isn't a variable, a value of the wrong type) is shown,
    /// and whatever can still be read is taken. No file: the variables stay as they are.
    pub fn loadConfig(self: *Editor) void {
        const source = variables_module.readConfig(self.config_path) catch |err| switch (err) {
            error.CannotRead => return,
            error.TooBig => return self.showMessage("{s} is over {d} KB: not read", .{ self.config_path, variables_module.max_config_bytes / 1024 }),
        };
        var message: [256]u8 = undefined;
        var problem: std.Io.Writer = .fixed(&message);
        if (variables_module.parseConfig(source, &problem)) |config| self.variables.apply(config);
        if (problem.buffered().len > 0) {
            const first_line = std.mem.sliceTo(problem.buffered(), '\n');
            self.showMessage("{s}: {s}", .{ self.config_path, first_line });
        }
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
        self.call_links.deinit(self);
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
    /// The core calls this every frame, including while the window is being resized.
    pub fn frame(self: *Editor, renderer: *core.Renderer, app: *core.App) bool {
        // Typing shows the cursor straight away and restarts the blinking.
        self.seconds_since_last_key_press += app.seconds_since_last_frame;
        scrollbar_module.auto_hide = self.variables.get(scrollbar_module.auto_hide_variable);
        // A feature just turned on or off sets itself up or tidies away (call links close
        // their graphs), before anything's laid out.
        self.features.follow(self);
        // Back to the front: files may have been staged (or committed) meanwhile.
        if (app.window_is_focused and !self.window_was_focused) self.refetchStagedCopies();
        // Files written by something else: once a second, and straight away on coming
        // back to the window (that's usually when it happened).
        self.seconds_since_disk_check += app.seconds_since_last_frame;
        if (self.seconds_since_disk_check >= disk_check_interval_in_seconds or (app.window_is_focused and !self.window_was_focused)) {
            self.seconds_since_disk_check = 0;
            self.checkFilesOnDisk();
        }
        self.window_was_focused = app.window_is_focused;
        if (app.inputEvents().len > 0) self.seconds_since_last_key_press = 0;
        {
            const input = core.profiler.section("input");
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
        const overlay_has_mouse = self.variables.get(profiler_overlay.variable) and self.profiler_overlay.hasMouse(overlay_area, overlay_fonts, mouse);
        if (overlay_has_mouse) {
            app.mouse = .{ .command_held = mouse.command_held };
            app.scroll_delta_y_in_points = 0;
            app.scroll_delta_x_in_points = 0;
        }
        {
            const drawing = core.profiler.section("drawing");
            defer drawing.end();
            self.draw(renderer, app);
        }
        app.mouse = mouse;
        app.scroll_delta_y_in_points = scroll_y;
        app.scroll_delta_x_in_points = scroll_x;
        if (self.variables.get(profiler_overlay.variable)) {
            const overlay = core.profiler.section("overlay");
            defer overlay.end();
            self.profiler_overlay.draw(renderer, overlay_fonts, overlay_area, mouse, app.display_refresh_rate);
            if (overlay_has_mouse) app.setPointer(.arrow);
        }
        return !self.should_quit;
    }

    /// Where the profiler's cards go: between the title bar and the minibuffer.
    fn profilerArea(self: *const Editor, app: *const core.App) core.Rect {
        const top = app.title_bar_height_in_points;
        return .{ .x = 0, .y = top, .width = app.window_width_in_points, .height = @max(0, app.window_height_in_points - top - self.minibuffer_height_in_points) };
    }

    // ---- Key presses ----

    pub fn handleInput(self: *Editor, events: []const core.InputEvent) void {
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

    /// The extras `runCommandWithOptions` puts in a command's `Context`: the typed
    /// character (for self-insert) and whether shift is selecting. Made fresh for each run.
    const RunOptions = struct { typed_character: ?u8 = null, shift_selected: bool = false };

    fn runCommandWithOptions(self: *Editor, to_run: *const Command, options: RunOptions) void {
        const zone = core.profiler.zone(@src());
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
            error.ReadOnly => self.showMessage("Read-only", .{}),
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
            .diff => |*diff_view| .{
                .keymap = if (diff_view.focusIsReadOnly()) &diff_read_only_keymap else &diff_editable_keymap,
                .self_insert = &text_view_module.commands.self_insert,
            },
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

    /// Gives a graph the graph variables now (its draw keeps them up to date after). A graph
    /// just made opens the boxes it started with, if boxes come in open.
    pub fn useGraphVariables(self: *Editor, graph: *GraphView, is_new: bool) void {
        graph.fits_boxes = self.variables.get(graph_view_module.fit_boxes);
        graph.opens_boxes = self.variables.get(graph_view_module.open_boxes);
        if (is_new and graph.opens_boxes) for (graph.nodes.items) |*node| {
            if (node.is_visible) node.is_open = true;
        };
        graph.is_laid_out = false;
    }

    /// Closes every graph call links opened: its pane (unless it's the only one), then its
    /// buffer.
    pub fn closeLinkedGraphs(self: *Editor) void {
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        for (list.items) |pane| {
            if (pane.shows.view != .graph or !pane.shows.view.graph.is_linked) continue;
            if (self.layout.* == .pane) break;
            if (pane == self.selected) {
                // Keys go to another pane: the first that isn't one of these graphs. With
                // none, this pane stays (its buffer's closed below, so it shows another).
                const moved = for (list.items) |other| {
                    if (other != pane and !(other.shows.view == .graph and other.shows.view.graph.is_linked)) {
                        self.selectPane(other);
                        break true;
                    }
                } else false;
                if (!moved) continue;
            }
            _ = panes.remove(self.allocator, self.layout, pane);
        }
        var index = self.buffers.items.len;
        while (index > 0) {
            index -= 1;
            const open_buffer = self.buffers.items[index];
            if (open_buffer.view == .graph and open_buffer.view.graph.is_linked) self.closeBuffer(index);
        }
    }

    /// The file in the main view, if it's showing one (even while the minibuffer is open).
    pub fn mainTextView(self: *Editor) ?*TextView {
        if (self.selected.text_view) |*text_view| return text_view;
        // A diff: the side keys go to.
        if (self.focusedDiff()) |diff_view| return diff_view.focusedView();
        return null;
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
    pub fn createBuffer(self: *Editor, view: MainView) !*OpenBuffer {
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
    pub fn splitSelectedPane(self: *Editor, direction: panes.Direction) !void {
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
    pub fn allPanes(self: *const Editor) std.ArrayList(*Pane) {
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
    pub fn projectIndexFor(self: *Editor, text_view: *TextView) ?*code_index.Index {
        return self.projects.indexFor(text_view.path());
    }

    pub fn isInLayout(self: *const Editor, pane: *const Pane) bool {
        var list = self.allPanes();
        defer list.deinit(self.allocator);
        for (list.items) |each| {
            if (each == pane) return true;
        }
        return false;
    }

    pub fn isOpenBuffer(self: *const Editor, open_buffer: *const OpenBuffer) bool {
        for (self.buffers.items) |each| {
            if (each == open_buffer) return true;
        }
        return false;
    }

    /// M-.: where the name at the cursor is defined. In this file, the cursor goes there; in
    /// another, it opens in the pane to the right. If it could be a few places, they're
    /// listed to pick from.
    pub fn goToDefinition(self: *Editor) !void {
        if (self.minibuffer != null) return;
        const text_view = self.focusedTextView() orelse return;
        // With call links on, a call into the project opens in the graph beside instead.
        if (self.variables.get(call_links_module.variable) and code_index.readerFor(text_view.file.language) != null) {
            if (self.selected.text_view) |*pane_view| if (pane_view == text_view) if (self.projectIndexFor(text_view)) |index| {
                if (CallLinks.callAt(index, text_view, text_view.cursor())) |call| {
                    self.call_links.pending_open = .{ .pane = self.selected, .line = text_view.file.buffer.lineOf(call.start), .position = call.start };
                    return;
                }
            };
        }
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
                    if (!project.index.isBuilding()) return self.showMessage("Can't read {s}'s code: only Zig and Java, with their grammars installed", .{project.name()});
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
    fn checkReloadBuild(self: *Editor, app: *const core.App) void {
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
    pub fn saveSession(self: *Editor, path: []const u8, window: ?core.WindowFrame) !void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const saved = try self.snapshot(arena.allocator(), path, window);
        try session.save(self.allocator, saved, path);
    }

    /// What's open, as a session: the buffers, the panes and the modes. A file with unsaved
    /// changes has its text written next to `session_path`. The session's strings point
    /// into the editor (and `memory`), so save it before anything changes.
    pub fn snapshot(self: *Editor, memory: std.mem.Allocator, session_path: []const u8, window: ?core.WindowFrame) !session.Session {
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
            .variables = try self.savedVariables(memory),
            .command_history = history.items,
        };
    }

    /// The variables that differ from their defaults, by name, for the session.
    fn savedVariables(self: *const Editor, memory: std.mem.Allocator) ![]const session.VariableSession {
        var list: std.ArrayList(session.VariableSession) = .empty;
        for (0..variables_module.all.len) |index| {
            if (self.variables.isDefault(index)) continue;
            var buffer: [32]u8 = undefined;
            try list.append(memory, .{ .name = variables_module.nameAt(index), .value = try memory.dupe(u8, self.variables.text(index, &buffer)) });
        }
        return list.items;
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

        // Variables by name: one this build doesn't have, or a value it can't take, is skipped.
        for (saved.variables) |saved_variable| {
            const index = variables_module.indexOf(saved_variable.name) orelse continue;
            self.variables.setText(index, saved_variable.value) catch {};
        }
        if (!core.profiler.enabled) self.variables.set(profiler_overlay.variable, false);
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

    /// The buffers for C-x b, apart from the one on screen, most recently shown first,
    /// files and the rest mixed.
    fn listBuffers(self: *Editor) !buffer_list.BufferList {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var entries: std.ArrayList(buffer_list.Entry) = .empty;
        for (self.buffers.items) |open_buffer| {
            if (open_buffer == self.selected.shows) continue;
            const view = &open_buffer.view;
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
            try entries.append(memory, .{ .buffer = open_buffer, .name = name, .detail = detail, .is_file = view.* == .text });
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
            // A file, or the edited side of a diff.
            const file: *const FileBuffer = switch (open_buffer.view) {
                .text => |*text| text,
                .diff => |*diff_view| diff_view.unsavedFile() orelse continue,
                else => continue,
            };
            if (!file.buffer.is_modified) continue;
            if (count == 0) first = directory.lastPathComponent(file.path());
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
        // The right side of an unstaged change is the file itself (read from disk, and
        // editable); of a staged one, the staged copy (read-only).
        const left_text = switch (request.item.section) {
            .untracked => try allocator.dupe(u8, ""),
            .unstaged => try self.gitShow(root, staged_spec),
            .staged => try self.gitShow(root, head_spec),
            .commits => unreachable, // commits open with openCommit
        };
        defer allocator.free(left_text);
        const right_text: ?[]u8 = if (request.item.section == .staged) try self.gitShow(root, staged_spec) else null;
        defer if (right_text) |text| allocator.free(text);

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
            .{ .text = right_text, .path = absolute_path, .label = right_label, .editable = right_text == null },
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

    /// The git gutter's staged copy of a file (git show :./name, run where the file is).
    /// None if it isn't in a repository or isn't tracked.
    fn fetchStagedCopy(self: *Editor, file: *FileBuffer) void {
        const path = file.path();
        if (path.len == 0) return file.git_gutter.setBase(file.allocator, null);
        var spec_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const spec = std.fmt.bufPrint(&spec_buffer, ":./{s}", .{directory.lastPathComponent(path)}) catch return file.git_gutter.setBase(file.allocator, null);
        const staged = git.runGit(file.allocator, self.io, directory.parentPath(path), &.{ "show", spec }) catch null;
        file.git_gutter.setBase(file.allocator, staged);
    }

    // ---- Files changed on disk ----

    /// How often open files are checked against the disk: a stat each, so it's cheap.
    const disk_check_interval_in_seconds = 1.0;

    /// Checks every open file against the disk (`FileBuffer.checkDisk`): one written by
    /// something else (a formatter, git checkout, another editor) is reloaded if it has
    /// no unsaved edits, and otherwise marked in its modeline. Says what happened in the
    /// echo area, once per change.
    fn checkFilesOnDisk(self: *Editor) void {
        for (self.buffers.items) |open_buffer| {
            if (open_buffer.view != .text) continue;
            const file = &open_buffer.view.text;
            const name = directory.lastPathComponent(file.path());
            switch (file.checkDisk()) {
                .unchanged => {},
                .reloaded => {
                    // Its git changes are worked out again against the new text, and the
                    // staged copy may have changed too (a checkout, say).
                    file.git_gutter.invalidate();
                    self.showMessage("Reloaded {s}: it changed on disk", .{name});
                },
                .changed_under_edits => self.showMessage("{s} changed on disk; you have unsaved edits (M-x reload-file takes the disk's)", .{name}),
                .deleted => self.showMessage("{s} was deleted on disk", .{name}),
            }
        }
    }

    /// Every open file's staged copy is fetched again before it's next drawn.
    fn refetchStagedCopies(self: *Editor) void {
        for (self.buffers.items) |open_buffer| {
            if (open_buffer.view == .text) open_buffer.view.text.git_gutter.invalidate();
        }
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

    /// Draws the whole window, once a frame, top to bottom of what's on screen:
    ///
    ///   1. lays out the window: the minibuffer at the bottom (gliding open or shut), the
    ///      panes above it, each with its modeline;
    ///   2. takes in background work that's finished (a project's code read);
    ///   3. the dividers between panes, which have the mouse while it's over one;
    ///   4. each pane (the mouse and wheel go only to the one under the mouse), its
    ///      modeline, then the dividers;
    ///   5. over the panes: the lines from calls to their boxes, and the preview of a
    ///      call's code;
    ///   6. the title bar, then the minibuffer or the echo area;
    ///   7. what this frame's clicks asked for (`actOnFrameRequests`).
    pub fn draw(self: *Editor, renderer: *core.Renderer, app: *core.App) void {
        scrollbar_module.seconds_since_last_frame = app.seconds_since_last_frame;
        const font = self.code_font;
        const line_height = font.line_height_in_points;
        const window_width = app.window_width_in_points;
        const window_height = app.window_height_in_points;
        const now_in_seconds = directory.currentTimeInSeconds();

        // ---- 1. The window's layout ----

        // From the bottom up. The minibuffer's height glides towards its target, pushing
        // the modeline up as it slides open.
        const shows_list = if (self.minibuffer) |*open| open.showsCandidates() else false;
        const minibuffer_line_count: f32 = if (shows_list) 1 + visible_candidate_rows else 1;
        self.minibuffer_height_in_points = core.glideTowards(self.minibuffer_height_in_points, minibuffer_line_count * line_height, minibuffer_slide_speed, app.seconds_since_last_frame);
        const minibuffer: core.Rect = .{ .x = 0, .y = window_height - self.minibuffer_height_in_points, .width = window_width, .height = self.minibuffer_height_in_points };
        const modeline_height = line_height + 2 * theme.modeline_vertical_padding;
        const title_bar_height = app.title_bar_height_in_points;
        // The panes fill the space between the title bar and the minibuffer, each with
        // its modeline at its bottom.
        const panes_area: core.Rect = .{ .x = 0, .y = title_bar_height, .width = window_width, .height = minibuffer.y - title_bar_height };
        var placed: std.ArrayList(panes.Placed) = .empty;
        defer placed.deinit(self.allocator);
        var dividers: std.ArrayList(panes.Divider) = .empty;
        defer dividers.deinit(self.allocator);
        panes.place(self.layout, panes_area, &placed, &dividers, self.allocator) catch {};
        const mouse = app.mouse;

        // ---- 2. Background work that's finished ----

        if (self.projects.poll()) |project| if (self.pending_project_symbols == project) {
            self.pending_project_symbols = null;
            if (self.minibuffer == null) self.startInProject(project, .find_symbol) catch |err| self.showError(err);
        };
        self.call_links.pruneCallLinks(self);
        // The quiet lines, behind the panes' text (with last frame's hover).
        self.call_links.drawCallLinks(self, renderer, panes_area, .quiet);
        self.call_links.minimap_area_count = 0;

        // ---- 3. The dividers between panes ----

        const active_divider = self.dragDividers(app, panes_area, modeline_height, &placed, &dividers);
        const panes_mouse: core.Mouse = if (active_divider != null) .{} else mouse;

        // ---- 4. The panes ----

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
        self.call_links.hover = null;
        // What's selected in the selected pane: its copies light up in every pane.
        self.selected_text = if (self.mainTextView()) |text_view| text_view.selectedText() else null;

        for (placed.items) |item| {
            const area: core.Rect = .{ .x = item.rect.x, .y = item.rect.y, .width = item.rect.width, .height = item.rect.height - modeline_height };
            const has_mouse = item.pane == pane_with_mouse;
            if (item.pane == self.selected) self.main_area_height = area.height;
            const input: PaneInput = if (has_mouse) .{
                .mouse = panes_mouse,
                .scroll_delta = app.scroll_delta_y_in_points,
                .scroll_delta_x = app.scroll_delta_x_in_points,
                .now_in_seconds = now_in_seconds,
            } else .{ .now_in_seconds = now_in_seconds };
            self.drawPane(renderer, app, item.pane, area, input);
            self.drawModeline(renderer, item.pane, .{ .x = area.x, .y = area.y + area.height, .width = area.width, .height = modeline_height });
        }
        // The divider under the mouse (or being dragged) lights up.
        for (dividers.items) |divider| {
            const is_active = if (active_divider) |active| active.split_node == divider.split_node else false;
            renderer.drawRect(divider.rect, .{ .fill_color = if (is_active) theme.pane_divider_active else theme.pane_divider });
        }
        if (pane_with_mouse == null and active_divider == null) app.setPointer(.arrow);

        // ---- 5. Over the panes: call links ----

        // The quiet lines again over each minimap, clipped to it: behind the text, but on
        // top of the minimap. The active ones go over everything, then the preview of the
        // call the mouse is resting on.
        const links = &self.call_links;
        for (links.minimap_areas[0..links.minimap_area_count]) |minimap_area| links.drawCallLinks(self, renderer, minimap_area, .quiet);
        links.drawCallLinks(self, renderer, panes_area, .active);
        links.updateCallPreview(self, renderer, panes_area, mouse, app.seconds_since_last_frame);

        // ---- 6. The title bar and the minibuffer ----

        // Drawn after the panes, so they cover anything scrolled behind them.
        self.drawTitleBar(renderer, window_width, title_bar_height, app.title_bar_buttons_right_edge_in_points);
        renderer.drawRect(minibuffer, .{ .fill_color = theme.background });
        if (self.minibuffer) |*open_minibuffer| {
            open_minibuffer.draw(renderer, font, self.code_bold_font, minibuffer, self.home_path, now_in_seconds, self.cursorLook(app.window_is_focused), self.message_buffer[0..self.message_length]);
        } else {
            self.drawEchoArea(renderer, minibuffer);
        }

        // ---- 7. What this frame's clicks asked for ----

        self.actOnFrameRequests();
    }

    /// The line between two panes can be dragged to resize them; a double click evens
    /// the two halves out. While it's under the mouse (or being dragged), it has the mouse
    /// and not the panes, and the pointer shows which way it moves. Returns the divider
    /// that has the mouse, if one does; `placed` and `dividers` are worked out again when
    /// a drag moves them.
    fn dragDividers(self: *Editor, app: *core.App, panes_area: core.Rect, modeline_height: f32, placed: *std.ArrayList(panes.Placed), dividers: *std.ArrayList(panes.Divider)) ?panes.Divider {
        const mouse = app.mouse;
        const line_height = self.code_font.line_height_in_points;
        if (!mouse.left_button_is_down) self.dragged_divider = null;
        var active_divider: ?panes.Divider = null;
        for (dividers.items) |divider| {
            const is_dragged = self.dragged_divider == divider.split_node;
            if (is_dragged or (self.dragged_divider == null and self.pane_pressed == null and mouse.isOver(divider.grabRect()))) active_divider = divider;
        }
        const divider = active_divider orelse return null;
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
            const minimum = if (is_side_by_side) 12 * self.code_font.measureLineWidth("m") else 3 * line_height + modeline_height;
            if (!evens_out) divider.dragTo(if (is_side_by_side) mouse.x_in_points else mouse.y_in_points, minimum);
            placed.clearRetainingCapacity();
            dividers.clearRetainingCapacity();
            panes.place(self.layout, panes_area, placed, dividers, self.allocator) catch {};
        }
        return divider;
    }

    /// At the end of a frame: what its clicks asked for. Opening something replaces what
    /// a pane shows, so it waits until the frame's drawn: a file from the git status,
    /// search results or a commit, a directory entry, a definition (Cmd-click), and the
    /// calls and boxes of call links.
    fn actOnFrameRequests(self: *Editor) void {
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
        if (self.call_links.deferred_open) |request| {
            self.call_links.deferred_open = null;
            self.call_links.openCalls(self, request) catch |err| self.showError(err);
        }
        if (self.call_links.pending_open) |request| {
            self.call_links.pending_open = null;
            self.call_links.openCalls(self, request) catch |err| self.showError(err);
        }
        if (self.call_links.pending_graph_open) |request| {
            self.call_links.pending_graph_open = null;
            self.afterClick();
            self.call_links.openFromGraph(self, request) catch |err| self.showError(err);
        }
        if (self.call_links.pending_function_calls) |*request| {
            const is_done = self.call_links.linkFunctionCalls(self, request.*) catch true;
            request.frames_waited += 1;
            if (is_done or request.frames_waited > 10) self.call_links.pending_function_calls = null;
        }
    }

    // ---- Drawing a pane ----

    /// What a pane gets from this frame's input. Only the pane under the mouse gets the
    /// mouse and the wheel; the others get nothing (a mouse that's nowhere, no scrolling).
    const PaneInput = struct {
        mouse: core.Mouse = .{},
        scroll_delta: f32 = 0,
        scroll_delta_x: f32 = 0,
        now_in_seconds: i64,
    };

    /// Draws what `pane` shows in `area` (above its modeline). A file has its own, longer
    /// drawing (`drawTextPane`); everything else is one view's own `draw`. Clicks that
    /// open something are kept for the end of the frame (`actOnFrameRequests`), since
    /// opening replaces what this pane shows.
    fn drawPane(self: *Editor, renderer: *core.Renderer, app: *core.App, pane: *Pane, area: core.Rect, input: PaneInput) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        if (pane.text_view) |*text_view| return self.drawTextPane(renderer, app, pane, text_view, area, input);
        const seconds = app.seconds_since_last_frame;
        const mouse = input.mouse;
        if (mouse.is_in_window) app.setPointer(.arrow);
        // Whatever the view draws stays in its pane (a row wider than the pane, or one
        // scrolled up past its top, is cut off there rather than drawn over its neighbours).
        renderer.setClip(area);
        defer renderer.setClip(null);
        switch (pane.shows.view) {
            .text => {},
            .diff => |*diff_view| {
                diff_view.draw(renderer, area, input.scroll_delta, input.scroll_delta_x, seconds, mouse, self.home_path, &self.variables, self.cursorLookFor(pane, app));
            },
            .status => |*status_view| {
                if (status_view.draw(renderer, area, input.scroll_delta, seconds, mouse)) |request| self.pending_open_from_status = request;
            },
            .commit => |*commit_view| {
                if (commit_view.draw(renderer, area, input.scroll_delta, seconds, mouse)) |file_index| self.pending_open_from_commit = file_index;
            },
            .results => |*results_view| {
                if (results_view.draw(renderer, area, input.scroll_delta, seconds, mouse)) |id| self.pending_open_from_results = id;
            },
            .graph => |*graph_view| {
                // The graph variables; when fitting boxes changes, every box is sized again.
                const fits = self.variables.get(graph_view_module.fit_boxes);
                graph_view.opens_boxes = self.variables.get(graph_view_module.open_boxes);
                if (graph_view.fits_boxes != fits) {
                    graph_view.fits_boxes = fits;
                    graph_view.is_laid_out = false;
                }
                const pointer = graph_view.draw(renderer, self.code_font, self.title_font, area, input.scroll_delta_x, input.scroll_delta, seconds, mouse);
                if (mouse.is_in_window) app.setPointer(pointer);
                if (graph_view.takeOpenRequest()) |function| self.call_links.pending_graph_open = .{ .graph_pane = pane, .function = function };
            },
            .directory => |*dired| {
                const outcome = dired.draw(renderer, self.code_font, self.code_bold_font, area, self.home_path, input.scroll_delta, seconds, mouse, input.now_in_seconds);
                if (outcome.clicked) self.afterClick();
                if (outcome.open_selected) self.pending_open_from_dired = true;
            },
        }
    }

    /// How a pane's cursor looks: only the selected pane has a live, blinking cursor (and
    /// not while the minibuffer has the keys); the others show where theirs is with an
    /// outline.
    fn cursorLookFor(self: *const Editor, pane: *const Pane, app: *const core.App) CursorLook {
        if (pane != self.selected or self.minibuffer != null) return .outline;
        return self.cursorLook(app.window_is_focused);
    }

    /// A pane showing a file. Besides the text itself: the syntax tree panel on its right
    /// (when it's open), the minimap over its right edge (when there's room; it gets the
    /// mouse before the text), and with call links on, the dots beside calls (a click on
    /// one opens the call in a graph beside, rather than clicking the text).
    fn drawTextPane(self: *Editor, renderer: *core.Renderer, app: *core.App, pane: *Pane, text_view: *TextView, area: core.Rect, input: PaneInput) void {
        const seconds = app.seconds_since_last_frame;
        const mouse = input.mouse;

        // ---- Where everything goes ----

        // With the tree panel open, it takes the right part of the pane.
        var text_area = area;
        var panel_area: ?core.Rect = null;
        if (text_view.tree_panel != null and text_view.file.syntax_tree != null) {
            const panel_width = @round(area.width * 0.38);
            text_area.width -= panel_width;
            panel_area = .{ .x = text_area.x + text_area.width + 1, .y = area.y, .width = panel_width - 1, .height = area.height };
        }
        // The minimap lies over the text's right edge, in place of the scrollbar,
        // when there's room for it. It gets the mouse before the text.
        const shows_minimap = self.variables.get(minimap.variable) and text_area.width > 6 * theme.minimap_width;
        const minimap_area: core.Rect = .{ .x = text_area.x + text_area.width - theme.minimap_width, .y = text_area.y, .width = theme.minimap_width, .height = text_area.height };
        text_view.overlay_width = if (shows_minimap) theme.minimap_width else 0;
        text_view.variables = &self.variables;
        if (self.variables.get(text_view_module.git_gutter) and text_view.file.git_gutter.state == .unknown) self.fetchStagedCopy(text_view.file);
        if (shows_minimap) {
            const column = text_view.minimapColumn(self.minimap_font);
            if (pane.minimap.handleMouse(minimap_area, &column, mouse)) |map_row| text_view.centerOnLine(column.fileLine(map_row));
        }
        // The wheel scrolls whichever side the mouse is over.
        const over_panel = panel_area != null and mouse.isOver(panel_area.?);
        const text_scroll = if (over_panel) 0 else input.scroll_delta;
        const text_scroll_x = if (over_panel) 0 else input.scroll_delta_x;

        // ---- Call links: a click on a call's dot ----

        // Only with call links on (and only then is the project indexed for them).
        const index = if (self.variables.get(call_links_module.variable) and code_index.readerFor(text_view.file.language) != null) self.projectIndexFor(text_view) else null;
        var text_mouse = mouse;
        if (index) |code| if (mouse.left_button_was_pressed) {
            var dots_buffer: [call_links_module.max_dots]call_links_module.Dot = undefined;
            const dots = call_links_module.dotsFor(code, text_view, self.call_links.links.items, pane, &dots_buffer);
            if (call_links_module.dotAt(dots, mouse)) |hit| {
                const call = dots[hit].call;
                self.call_links.pending_open = .{ .pane = pane, .line = text_view.file.buffer.lineOf(call.start), .position = call.start };
                // It's the dot's click, not the text's.
                text_mouse.left_button_was_pressed = false;
                text_mouse.left_button_is_down = false;
            }
        };

        // ---- The text ----

        renderer.setClip(text_area);
        const clicked = text_view.draw(renderer, text_area, text_scroll, text_scroll_x, seconds, text_mouse, self.cursorLookFor(pane, app), if (self.selected_text) |*selected| selected else null);
        renderer.setClip(null);

        // ---- Call links: the dots, over the text ----

        if (index) |code| {
            var dots_buffer: [call_links_module.max_dots]call_links_module.Dot = undefined;
            const dots = call_links_module.dotsFor(code, text_view, self.call_links.links.items, pane, &dots_buffer);
            const hovered = call_links_module.dotAt(dots, mouse);
            // Resting on a dot shows its function's code (see `updateCallPreview`).
            if (hovered) |hit| self.call_links.hover = .{ .pane = pane, .index = code, .call = dots[hit].call, .x = dots[hit].x, .y = dots[hit].y };
            renderer.setClip(text_area);
            call_links_module.drawDots(renderer, dots, hovered);
            // Which call a dot is for: its name's underlined while the dot's hovered.
            if (hovered) |hit| call_links_module.drawUnderline(renderer, text_view, dots[hit].call);
            // Cmd over a call underlines it: Cmd-click opens it beside.
            if (mouse.command_held and text_view.wantsTextPointer(mouse, text_area)) {
                if (CallLinks.callAt(code, text_view, text_view.positionUnderMouse(mouse, text_area))) |call| call_links_module.drawUnderline(renderer, text_view, call);
            }
            renderer.setClip(null);
        }

        // ---- A click in the text ----

        if (clicked) self.afterClick();
        if (clicked and mouse.command_held and mouse.click_count <= 1) {
            // Cmd-click on a call into the project: it opens beside, joined to the
            // call. On anything else: go to the definition.
            const call = if (index) |code| CallLinks.callAt(code, text_view, text_view.cursor()) else null;
            if (call) |found| {
                self.call_links.pending_open = .{ .pane = pane, .line = text_view.file.buffer.lineOf(found.start), .position = found.start };
            } else {
                self.pending_go_to_definition = true;
            }
        }

        // ---- The minimap and the tree panel ----

        if (shows_minimap) {
            const column = text_view.minimapColumn(self.minimap_font);
            minimap.draw(renderer, minimap_area, &column, pane.minimap.isDragging());
            // The lines go over it (see `draw`).
            const links = &self.call_links;
            if (links.minimap_area_count < links.minimap_areas.len) {
                links.minimap_areas[links.minimap_area_count] = minimap_area;
                links.minimap_area_count += 1;
            }
        }
        if (panel_area) |panel| {
            renderer.drawRect(.{ .x = panel.x - 1, .y = panel.y, .width = 1, .height = panel.height }, .{ .fill_color = theme.diff_divider });
            if (text_view.tree_panel.?.draw(renderer, panel, self.code_font, &text_view.file.syntax_tree.?, &text_view.file.buffer, text_view.cursor(), input.scroll_delta, seconds, mouse)) |position| {
                text_view.setCursor(position);
            }
        }
        if (mouse.is_in_window) app.setPointer(if (text_view.wantsTextPointer(mouse, text_area)) .text else .arrow);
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
    fn drawTitleBar(self: *const Editor, renderer: *core.Renderer, window_width: f32, title_bar_height: f32, buttons_right_edge: f32) void {
        const zone = core.profiler.zone(@src());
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
        const title = core.fitPath(&fitted_buffer, full_title, self.title_font, window_width - 2 * side_margin);
        const title_width = self.title_font.measureLineWidth(title);
        const title_left = @round((window_width - title_width) / 2);
        const title_top = @round((title_bar_height - self.title_font.line_height_in_points) / 2);
        renderer.drawText(self.title_font, title, title_left, title_top, theme.title_text);
    }

    /// "**  main.zig ..... L42  Zig" (unsaved changes), "--" (saved), or "%%  src/" for a
    /// directory (read-only), like Emacs's modeline; the selected pane's stands out. Laid
    /// out with core.layout: when the pane's narrow, the line number gives way first, then
    /// the language, then the name is shortened in the middle.
    fn drawModeline(self: *const Editor, renderer: *core.Renderer, pane: *const Pane, modeline: core.Rect) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        const is_selected = pane == self.selected;
        renderer.drawRect(modeline, .{ .fill_color = if (is_selected) theme.modeline_background else theme.modeline_inactive_background });
        const text_color = if (is_selected) theme.text else theme.title_text;
        var name_buffer: [512]u8 = undefined;
        const status, const name = switch (pane.shows.view) {
            .text => |*file| .{ if (file.buffer.read_only) "%%" else if (file.buffer.is_modified) "**" else "--", directory.lastPathComponent(file.path()) },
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
        // A file that's out of step with the disk says so, after its name.
        const disk_note: []const u8 = if (pane.shows.view == .text) switch (pane.shows.view.text.disk_status) {
            .in_step => "",
            .changed => "changed on disk",
            .deleted => "deleted on disk",
        } else "";

        const font = self.code_font;
        const bold = self.code_bold_font;
        const space = font.measureLineWidth(" ");
        const name_width = bold.measureLineWidth(name);
        var items = [_]core.layout.Item{
            .{ .size = font.measureLineWidth(status) },
            .{ .size = name_width, .minimum = @min(name_width, 8 * space), .shrink_order = 1 },
            .{ .size = font.measureLineWidth(disk_note), .shrink_order = 4 },
            .{ .size = 0, .grow = 1 },
            .{ .size = font.measureLineWidth(line), .shrink_order = 3 },
            .{ .size = font.measureLineWidth(language), .shrink_order = 2 },
        };
        core.layout.line(&items, modeline.width - 2 * theme.side_padding, 2 * space);

        const left = modeline.x + theme.side_padding;
        const text_top = modeline.y + theme.modeline_vertical_padding;
        renderer.drawText(font, status, left + items[0].start, text_top, text_color);
        var fitted_buffer: [512]u8 = undefined;
        const fitted_name = core.fitText(&fitted_buffer, name, bold, items[1].length + 0.5, .middle);
        renderer.drawText(bold, fitted_name, left + items[1].start, text_top, text_color);
        // The disk note, line and language go whole or not at all.
        if (disk_note.len > 0 and items[2].isShown() and items[2].length + 0.5 >= items[2].size) {
            renderer.drawText(font, disk_note, @round(left + items[2].start), text_top, theme.warning);
        }
        for ([_]usize{ 4, 5 }, [_][]const u8{ line, language }) |item_number, text| {
            const item = items[item_number];
            if (item.length + 0.5 < item.size or !item.isShown()) continue;
            renderer.drawText(font, text, @round(left + item.start), text_top, theme.title_text);
        }
    }

    /// The minibuffer's one line while closed: a half-typed key sequence ("C-x-"), the
    /// search being typed ("Search: foo"), or the last message.
    fn drawEchoArea(self: *Editor, renderer: *core.Renderer, area: core.Rect) void {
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
        const message = core.fitText(&fitted_buffer, self.message_buffer[0..self.message_length], self.code_font, area.width - 2 * theme.side_padding, .end);
        renderer.drawText(self.code_font, message, theme.side_padding, area.y, theme.text);
    }
};

test "every Editor field is saved in a session, or deliberately left out" {
    session.expectEveryFieldDecided(Editor, &.{ "layout", "selected", "buffers", "command_history", "variables" }, &.{
        // Set up again when it starts.
        "allocator",
        "io",
        // Worked out again from the variables on the first frame.
        "features",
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
        // Built again in the background; links point at panes and buffers by address.
        "projects",
        "config_path",
        "window_was_focused", "seconds_since_disk_check",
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
