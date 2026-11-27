//! The editor app. Run it with a file or directory to open, or none for the current
//! directory:  zig build run -- src/main.zig

const std = @import("std");
const kit = @import("kit");
const Editor = @import("editor/editor.zig").Editor;
const theme = @import("editor/theme.zig");
const keys = @import("editor/keys.zig");

pub fn main(init: std.process.Init) !void {
    var arguments = init.minimal.args.iterate();
    _ = arguments.next(); // the program's own path
    // Either a file or directory to open, or "--diff old new" to compare two files.
    const first_argument = arguments.next();
    const is_diff = if (first_argument) |argument| std.mem.eql(u8, argument, "--diff") else false;

    var app = try kit.App.init(.{
        .title = "kit",
        .width_in_points = 1000,
        .height_in_points = 900,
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
        break :diff try Editor.initDiff(init.gpa, init.io, fonts, left_path, right_path);
    } else try Editor.init(init.gpa, init.io, fonts, first_argument);
    defer editor.deinit();

    try app.run(&editor, Editor.frame);
}
