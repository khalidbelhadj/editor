//! Syntax highlighting for whichever language a file is in: picks the right tokenizer
//! (zig_highlight.zig, metal_highlight.zig) by the file's extension. Everything that
//! draws highlighted text (the text view, the diff view, the minimap) goes through here.

const std = @import("std");
const zig_highlight = @import("zig_highlight.zig");
const metal_highlight = @import("metal_highlight.zig");

pub const TokenKind = zig_highlight.TokenKind;
pub const Token = zig_highlight.Token;

pub const Language = enum {
    /// No highlighting.
    plain,
    zig,
    metal,
    /// Shell scripts (bash, zsh, sh). Coloured only once the bash grammar is installed.
    shell,

    pub fn forPath(path: []const u8) Language {
        if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon")) return .zig;
        if (std.mem.endsWith(u8, path, ".metal")) return .metal;
        if (isShellScript(path)) return .shell;
        return .plain;
    }
};

/// Shell scripts by extension, and the shells' own startup files.
fn isShellScript(path: []const u8) bool {
    for ([_][]const u8{ ".sh", ".bash", ".zsh" }) |extension| {
        if (std.mem.endsWith(u8, path, extension)) return true;
    }
    const name = path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse return false) + 1 ..];
    for ([_][]const u8{ ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".profile" }) |startup_file| {
        if (std.mem.eql(u8, name, startup_file)) return true;
    }
    return false;
}

/// A line drawn all in one colour (no highlighter for its language).
const PlainLine = struct { line: []const u8, done: bool = false };

/// Walks one line in a language, handing out its tokens in order. Joining every token's
/// text gives back the whole line.
pub const LineTokenizer = union(Language) {
    plain: PlainLine,
    zig: zig_highlight.LineTokenizer,
    metal: metal_highlight.LineTokenizer,
    shell: PlainLine,

    pub fn init(language: Language, line: []const u8) LineTokenizer {
        return switch (language) {
            .plain => .{ .plain = .{ .line = line } },
            .shell => .{ .shell = .{ .line = line } },
            .zig => .{ .zig = .{ .line = line } },
            .metal => .{ .metal = .{ .line = line } },
        };
    }

    pub fn next(self: *LineTokenizer) ?Token {
        return switch (self.*) {
            // The whole line as one plain token.
            .plain, .shell => |*plain| {
                if (plain.done or plain.line.len == 0) return null;
                plain.done = true;
                return .{ .text = plain.line, .kind = .plain };
            },
            .zig => |*tokenizer| tokenizer.next(),
            .metal => |*tokenizer| tokenizer.next(),
        };
    }
};
