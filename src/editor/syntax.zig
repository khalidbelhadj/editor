//! The languages the editor knows, by file name, and the kinds of token it colours.
//! Colouring itself comes from tree-sitter: each language's grammar (grammars.zig) and
//! the file's syntax tree (syntax_tree.zig). Without a grammar, text is uncoloured.

const std = @import("std");

/// What a piece of code is, which decides its colour (see `colorFor` in text_view.zig).
pub const TokenKind = enum {
    plain,
    keyword,
    /// Built-in types: u8, i32, bool, void, ...
    type,
    /// @import, @intCast, macros, attributes, ...
    builtin,
    string,
    number,
    /// true, false, null, undefined
    constant,
    comment,
    /// The name of a function being declared (or called, in some languages).
    function_name,
    /// The name being declared after `const` or `var`, like `std` in `const std = ...`.
    variable_name,
};

/// Which language a file is written in, worked out from its name (`forPath`). Each open
/// file has one (`FileBuffer.language`); it picks the grammar that colours the file and
/// the name the modeline shows.
pub const Language = enum {
    /// No grammar: uncoloured.
    plain,
    zig,
    /// Shell scripts (bash, zsh, sh), with the bash grammar.
    shell,
    c,
    cpp,
    /// Metal shaders, with the C++ grammar and a few Metal words on top.
    metal,
    json,
    python,
    markdown,
    /// JavaScript, JSX too (.js, .jsx, .mjs, .cjs).
    javascript,
    typescript,
    /// TypeScript with JSX.
    tsx,
    html,
    css,
    java,

    /// The name shown for it (in the modeline), or null for plain text.
    pub fn displayName(self: Language) ?[]const u8 {
        return switch (self) {
            .plain => null,
            .zig => "Zig",
            .shell => "Shell",
            .c => "C",
            .cpp => "C++",
            .metal => "Metal",
            .json => "JSON",
            .python => "Python",
            .markdown => "Markdown",
            .javascript => "JavaScript",
            .typescript => "TypeScript",
            .tsx => "TSX",
            .html => "HTML",
            .css => "CSS",
            .java => "Java",
        };
    }

    pub fn forPath(path: []const u8) Language {
        const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
        const Rule = struct { language: Language, extensions: []const []const u8 = &.{}, names: []const []const u8 = &.{} };
        const rules = [_]Rule{
            .{ .language = .zig, .extensions = &.{ ".zig", ".zon" } },
            .{ .language = .metal, .extensions = &.{".metal"} },
            .{ .language = .shell, .extensions = &.{ ".sh", ".bash", ".zsh" }, .names = &.{ ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".profile" } },
            .{ .language = .c, .extensions = &.{ ".c", ".h" } },
            .{ .language = .cpp, .extensions = &.{ ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx", ".mm" } },
            .{ .language = .json, .extensions = &.{".json"} },
            .{ .language = .python, .extensions = &.{".py"} },
            .{ .language = .markdown, .extensions = &.{ ".md", ".markdown" } },
            .{ .language = .javascript, .extensions = &.{ ".js", ".jsx", ".mjs", ".cjs" } },
            .{ .language = .typescript, .extensions = &.{ ".ts", ".mts", ".cts" } },
            .{ .language = .tsx, .extensions = &.{".tsx"} },
            .{ .language = .html, .extensions = &.{ ".html", ".htm" } },
            .{ .language = .css, .extensions = &.{".css"} },
            .{ .language = .java, .extensions = &.{".java"} },
        };
        for (rules) |rule| {
            for (rule.extensions) |extension| {
                if (std.mem.endsWith(u8, name, extension)) return rule.language;
            }
            for (rule.names) |exact_name| {
                if (std.mem.eql(u8, name, exact_name)) return rule.language;
            }
        }
        return .plain;
    }
};

test "languages by file name" {
    try std.testing.expectEqual(Language.zig, Language.forPath("/a/b/main.zig"));
    try std.testing.expectEqual(Language.metal, Language.forPath("rect.metal"));
    try std.testing.expectEqual(Language.shell, Language.forPath("/Users/me/.zshrc"));
    try std.testing.expectEqual(Language.cpp, Language.forPath("x.hpp"));
    try std.testing.expectEqual(Language.c, Language.forPath("x.h"));
    try std.testing.expectEqual(Language.markdown, Language.forPath("README.md"));
    try std.testing.expectEqual(Language.plain, Language.forPath("notes.txt"));
    try std.testing.expectEqual(Language.javascript, Language.forPath("app.jsx"));
    try std.testing.expectEqual(Language.typescript, Language.forPath("types.d.ts"));
    try std.testing.expectEqual(Language.tsx, Language.forPath("App.tsx"));
    try std.testing.expectEqual(Language.java, Language.forPath("src/main/java/org/jsoup/Jsoup.java"));
    try std.testing.expectEqual(Language.html, Language.forPath("index.html"));
    try std.testing.expectEqual(Language.css, Language.forPath("site.css"));
}
