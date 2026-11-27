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
    const start_path = arguments.next();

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

    var editor = try Editor.init(init.gpa, .{
        .code = &code_font,
        .code_bold = &code_bold_font,
        .title = &title_font,
    }, start_path);
    defer editor.deinit();

    try app.run(&editor, Editor.frame);
}
