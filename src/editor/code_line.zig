//! Drawing one line of code outside the text view: syntax-coloured, with some spans
//! (search matches) highlighted behind it. Used by the search results view, and anywhere
//! else a line of a file is shown on its own.

const core = @import("core");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const text_view = @import("text_view.zig");

pub const Span = @import("project_search.zig").Span;

/// Draws `text` with its top-left at (x, y), each byte in the colour `kinds` gives it (all
/// plain without). Positions are measured with the font, so this works for proportional
/// fonts too.
pub fn draw(renderer: *core.Renderer, font: *const core.Font, kinds: ?[]const syntax.TokenKind, text: []const u8, x: f32, y: f32, highlights: []const Span, highlight_color: core.Color) void {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    for (highlights) |span| {
        if (span.end <= span.start or span.end > text.len) continue;
        const start_x = x + font.measureLineWidth(text[0..span.start]);
        const width = font.measureLineWidth(text[span.start..span.end]);
        renderer.drawRect(.{ .x = start_x, .y = y, .width = width, .height = font.line_height_in_points }, .{ .fill_color = highlight_color });
    }
    const colours = kinds orelse return renderer.drawText(font, text, x, y, theme.text);
    // One piece of text per run of bytes with the same colour.
    var run_start: usize = 0;
    while (run_start < text.len) {
        var run_end = run_start + 1;
        while (run_end < text.len and colours[run_end] == colours[run_start]) run_end += 1;
        renderer.drawText(font, text[run_start..run_end], x + font.measureLineWidth(text[0..run_start]), y, text_view.colorFor(colours[run_start]));
        run_start = run_end;
    }
}

/// The colours of `line`, a slice of `text`, out of `kinds` (one per byte of `text`).
pub fn kindsForLine(kinds: ?[]const syntax.TokenKind, text: []const u8, line: []const u8) ?[]const syntax.TokenKind {
    const all = kinds orelse return null;
    const offset = @intFromPtr(line.ptr) - @intFromPtr(text.ptr);
    if (offset + line.len > all.len) return null;
    return all[offset..][0..line.len];
}
