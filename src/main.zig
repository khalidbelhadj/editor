//! The editor app. Run it with a file or directory to open, or none for the current
//! directory:  zig build run -- src/main.zig
//!
//! Variables start from `config.zon` in the directory it's started in, or from the file
//! named with `-c path` (or `--config path`), anywhere among the arguments.
//!
//! M-x reload-editor builds it again, saves what's open, and has this process start the
//! new build in its place (`--restore <session>`), which opens it all again. See
//! editor/session.zig.

const std = @import("std");
const core = @import("core");
const Editor = @import("editor/editor.zig").Editor;
const theme = @import("editor/theme.zig");
const keys = @import("editor/keys.zig");
const session = @import("editor/session.zig");

pub fn main(init: std.process.Init) !void {
    var arguments = try Arguments.read(init);
    const reload_session_path = try run(init, &arguments) orelse return;
    // M-x reload-editor: this process becomes the new build (it never comes back here),
    // with the same config file.
    const executable_path = try std.process.executablePathAlloc(init.io, init.gpa);
    const failure = std.process.replace(init.io, .{ .argv = &.{ executable_path, "--config", arguments.config_path, "--restore", reload_session_path } });
    std.debug.print("Couldn't restart the editor ({s}). What was open is saved in {s}\n", .{ @errorName(failure), reload_session_path });
    return failure;
}

/// The command line: the config file (taken out wherever it is), then the rest in order.
const Arguments = struct {
    config_path: []const u8 = "config.zon",
    /// Everything else, without the program's own path. More than this many is an error.
    rest: [max_arguments][]const u8 = undefined,
    rest_count: usize = 0,
    next_index: usize = 0,

    const max_arguments = 8;

    fn read(init: std.process.Init) !Arguments {
        var self: Arguments = .{};
        var iterator = init.minimal.args.iterate();
        _ = iterator.next(); // the program's own path
        while (iterator.next()) |argument| {
            if (std.mem.eql(u8, argument, "-c") or std.mem.eql(u8, argument, "--config")) {
                self.config_path = iterator.next() orelse return error.ConfigNeedsAPath;
                continue;
            }
            if (self.rest_count == max_arguments) return error.TooManyArguments;
            self.rest[self.rest_count] = argument;
            self.rest_count += 1;
        }
        return self;
    }

    fn next(self: *Arguments) ?[]const u8 {
        if (self.next_index == self.rest_count) return null;
        defer self.next_index += 1;
        return self.rest[self.next_index];
    }
};

/// Runs the editor until its window closes. Returns the session it saved, if it's
/// closing to reload (the caller owns the path).
fn run(init: std.process.Init, arguments: *Arguments) !?[]u8 {
    const allocator = init.gpa;
    // A file or directory to open, "--diff old new" to compare two files, or
    // "--restore session" to open what a session had open.
    const first_argument = arguments.next();
    const is_diff = if (first_argument) |argument| std.mem.eql(u8, argument, "--diff") else false;
    const is_restore = if (first_argument) |argument| std.mem.eql(u8, argument, "--restore") else false;

    const restore_path = if (is_restore) arguments.next() orelse return error.RestoreNeedsASessionFile else null;
    var restoring: ?session.Loaded = if (restore_path) |path| session.load(allocator, path) catch |err| loaded: {
        std.debug.print("Couldn't read the session {s} ({s}): starting afresh\n", .{ path, @errorName(err) });
        break :loaded null;
    } else null;
    defer if (restoring) |*loaded| loaded.deinit();
    const window: ?core.WindowFrame = if (restoring) |loaded| loaded.session.window else null;

    var app = try core.App.init(.{
        .title = "editor",
        .width_in_points = if (window) |frame| frame.width else 1000,
        .height_in_points = if (window) |frame| frame.height else 900,
        .x_in_points = if (window) |frame| frame.x else null,
        .y_in_points = if (window) |frame| frame.y else null,
        .background_color = theme.background,
        .custom_title_bar = true,
        // Cmd is Meta (see keys.zig), so it needs every Cmd key, including Cmd+W and Cmd+Q.
        .remove_menu_shortcuts = keys.command_key_is_meta,
    });
    defer app.deinit();

    var code_font = try app.loadFont("assets/fonts/jetbrains-mono/JetBrainsMono-Regular.ttf", 13.5);
    defer app.freeFont(&code_font);
    var code_bold_font = try app.loadFont("assets/fonts/jetbrains-mono/JetBrainsMono-Bold.ttf", 13.5);
    defer app.freeFont(&code_bold_font);
    var title_font = try app.loadFont("assets/fonts/dm-sans/DMSans-Medium.ttf", 13);
    defer app.freeFont(&title_font);
    var minimap_font = try app.loadFont("assets/fonts/jetbrains-mono/JetBrainsMono-Regular.ttf", 2);
    defer app.freeFont(&minimap_font);

    const fonts: @import("editor/editor.zig").Fonts = .{
        .code = &code_font,
        .code_bold = &code_bold_font,
        .title = &title_font,
        .minimap = &minimap_font,
    };
    var editor = if (is_diff) diff: {
        const left_path = arguments.next() orelse return error.DiffNeedsTwoFiles;
        const right_path = arguments.next() orelse return error.DiffNeedsTwoFiles;
        break :diff try Editor.initDiff(allocator, init.io, fonts, left_path, right_path);
    } else try Editor.init(allocator, init.io, fonts, if (is_restore) null else first_argument);
    defer editor.deinit();
    // The config first, then a restored session's variables over it.
    editor.config_path = arguments.config_path;
    editor.loadConfig();

    if (restoring) |*loaded| {
        // Done with once it's open again, unless some unsaved text couldn't be put back.
        if (editor.restoreSession(loaded.session)) {
            session.delete(allocator, loaded, restore_path.?);
        } else {
            editor.showMessage("Some unsaved changes couldn't be opened again: they're saved next to {s}", .{restore_path.?});
        }
    }

    try app.run(&editor, Editor.frame);
    const reload_session_path = editor.reload_session_path;
    editor.reload_session_path = null;
    return reload_session_path;
}

/// Overrides for std.debug, found here because this is the root source file.
pub const debug = struct {
    /// What std.debug's stack unwinder keeps its scratch lists in. By default that's a
    /// global arena that never frees, yet the unwinder frees its lists after every stack
    /// trace. In Debug builds the general-purpose allocator records a stack trace on
    /// every allocation and free, so that arena grew by ~600 bytes a frame, forever
    /// (525 MB after a day). malloc really frees them. (Still so in Zig 0.17.1.)
    pub fn getDebugInfoAllocator() std.mem.Allocator {
        return std.heap.c_allocator;
    }
};
