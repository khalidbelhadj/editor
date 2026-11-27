//! Small drawing pieces shared by the minibuffer and dired.

const kit = @import("kit");
const directory = @import("directory.zig");
const theme = @import("theme.zig");

/// The width of one character. Our code font is monospaced, so every character
/// is this wide, and columns line up by counting characters.
pub fn characterWidth(font: *const kit.Font) f32 {
    return font.measureLineWidth("m");
}

/// "drwxr-xr-x" with each letter in its own colour: d blue, r yellow, w red, x green.
pub fn drawPermissions(renderer: *kit.Renderer, font: *const kit.Font, x: f32, y: f32, entry: directory.Entry) void {
    var permissions_buffer: [10]u8 = undefined;
    const permissions = directory.formatPermissions(&permissions_buffer, entry);
    const character_width = characterWidth(font);
    for (permissions, 0..) |letter, index| {
        const color = switch (letter) {
            'd' => theme.permission_directory,
            'r' => theme.permission_read,
            'w' => theme.permission_write,
            'x' => theme.permission_execute,
            else => theme.dim_text,
        };
        const letter_x = x + @as(f32, @floatFromInt(index)) * character_width;
        renderer.drawText(font, permissions[index .. index + 1], letter_x, y, color);
    }
}

/// Text with some characters in another colour: those where `highlighted[i]` is true
/// (positions past the end of `highlighted` aren't). Draws runs of same-coloured
/// characters, one column per character, since the font is monospaced.
pub fn drawTextWithHighlights(
    renderer: *kit.Renderer,
    font: *const kit.Font,
    text: []const u8,
    x: f32,
    y: f32,
    color: kit.Color,
    highlight_color: kit.Color,
    highlighted: []const bool,
) void {
    const character_width = characterWidth(font);
    var run_start: usize = 0;
    while (run_start < text.len) {
        const run_is_highlighted = run_start < highlighted.len and highlighted[run_start];
        var run_end = run_start + 1;
        while (run_end < text.len) : (run_end += 1) {
            const is_highlighted = run_end < highlighted.len and highlighted[run_end];
            if (is_highlighted != run_is_highlighted) break;
        }
        const run_x = x + @as(f32, @floatFromInt(run_start)) * character_width;
        renderer.drawText(font, text[run_start..run_end], run_x, y, if (run_is_highlighted) highlight_color else color);
        run_start = run_end;
    }
}

/// Text right-aligned so it ends at column `x + column_count` characters.
pub fn drawRightAligned(renderer: *kit.Renderer, font: *const kit.Font, text: []const u8, x: f32, column_count: usize, y: f32, color: kit.Color) void {
    const padding_columns: f32 = @floatFromInt(column_count -| text.len);
    renderer.drawText(font, text, x + padding_columns * characterWidth(font), y, color);
}
