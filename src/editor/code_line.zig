//! Drawing one line of code outside the text view: syntax-coloured, with some spans
//! (search matches) highlighted behind it. Used by the search results view, and anywhere
//! else a line of a file is shown on its own.

const kit = @import("kit");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const text_view = @import("text_view.zig");

pub const Span = @import("project_search.zig").Span;

/// Draws `text` with its top-left at (x, y). Positions are measured with the font, so
/// this works for proportional fonts too.
pub fn draw(renderer: *kit.Renderer, font: *const kit.Font, language: syntax.Language, text: []const u8, x: f32, y: f32, highlights: []const Span, highlight_color: kit.Color) void {
    for (highlights) |span| {
        if (span.end <= span.start or span.end > text.len) continue;
        const start_x = x + font.measureLineWidth(text[0..span.start]);
        const width = font.measureLineWidth(text[span.start..span.end]);
        renderer.drawRect(.{ .x = start_x, .y = y, .width = width, .height = font.line_height_in_points }, .{ .fill_color = highlight_color });
    }
    var tokenizer: syntax.LineTokenizer = .init(language, text);
    var offset: usize = 0;
    while (tokenizer.next()) |token| : (offset += token.text.len) {
        renderer.drawText(font, token.text, x + font.measureLineWidth(text[0..offset]), y, text_view.colorFor(token.kind));
    }
}
