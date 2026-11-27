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

    pub fn forPath(path: []const u8) Language {
        if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon")) return .zig;
        if (std.mem.endsWith(u8, path, ".metal")) return .metal;
        return .plain;
    }
};

/// Walks one line in a language, handing out its tokens in order. Joining every token's
/// text gives back the whole line.
pub const LineTokenizer = union(Language) {
    plain: struct { line: []const u8, done: bool = false },
    zig: zig_highlight.LineTokenizer,
    metal: metal_highlight.LineTokenizer,

    pub fn init(language: Language, line: []const u8) LineTokenizer {
        return switch (language) {
            .plain => .{ .plain = .{ .line = line } },
            .zig => .{ .zig = .{ .line = line } },
            .metal => .{ .metal = .{ .line = line } },
        };
    }

    pub fn next(self: *LineTokenizer) ?Token {
        return switch (self.*) {
            // The whole line as one plain token.
            .plain => |*plain| {
                if (plain.done or plain.line.len == 0) return null;
                plain.done = true;
                return .{ .text = plain.line, .kind = .plain };
            },
            .zig => |*tokenizer| tokenizer.next(),
            .metal => |*tokenizer| tokenizer.next(),
        };
    }
};
