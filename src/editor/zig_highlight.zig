//! Very basic Zig syntax highlighting: splits one line into pieces (tokens) and says
//! what kind each one is. No real parsing, just a few rules, so it can be wrong in odd
//! cases (it doesn't know about multi-line constructs). Tree-sitter will replace this.

const std = @import("std");

pub const TokenKind = enum {
    plain,
    keyword,
    /// Built-in types: u8, i32, bool, void, ...
    type,
    /// @import, @intCast, ...
    builtin,
    string,
    number,
    /// true, false, null, undefined
    constant,
    comment,
    /// The name being declared after `fn`, like `main` in `fn main()`.
    function_name,
    /// The name being declared after `const` or `var`, like `std` in `const std = ...`.
    variable_name,
};

pub const Token = struct {
    text: []const u8,
    kind: TokenKind,
};

/// Walks one line, handing out its tokens in order. Joining every token's text gives
/// back the whole line.
pub const LineTokenizer = struct {
    line: []const u8,
    position: usize = 0,
    /// The keyword just before this point (skipping spaces), so the name after
    /// `const`, `var` or `fn` can be coloured as a declaration.
    previous_keyword: ?[]const u8 = null,

    pub fn next(self: *LineTokenizer) ?Token {
        const line = self.line;
        const start = self.position;
        if (start >= line.len) return null;
        const character = line[start];

        const kind: TokenKind = kind: {
            // Comments and multi-line string lines run to the end of the line.
            if (std.mem.startsWith(u8, line[start..], "//")) {
                self.position = line.len;
                break :kind .comment;
            }
            if (std.mem.startsWith(u8, line[start..], "\\\\")) {
                self.position = line.len;
                break :kind .string;
            }
            // "string" and 'c' literals, skipping escaped quotes like \"
            if (character == '"' or character == '\'') {
                self.position = endOfQuoted(line, start, character);
                break :kind .string;
            }
            if (std.ascii.isDigit(character)) {
                self.position = endOfNumber(line, start);
                break :kind .number;
            }
            if (character == '@' and start + 1 < line.len and isIdentifierStart(line[start + 1])) {
                self.position = endOfIdentifier(line, start + 1);
                break :kind .builtin;
            }
            if (isIdentifierStart(character)) {
                self.position = endOfIdentifier(line, start);
                break :kind classifyIdentifier(line[start..self.position], self.previous_keyword);
            }
            // Anything else (spaces, punctuation) is plain, up to the next interesting character.
            self.position = start + 1;
            while (self.position < line.len and !startsToken(line, self.position)) self.position += 1;
            break :kind .plain;
        };
        const text = line[start..self.position];
        const is_only_spaces = kind == .plain and std.mem.trim(u8, text, " \t").len == 0;
        if (!is_only_spaces) self.previous_keyword = if (kind == .keyword) text else null;
        return .{ .text = text, .kind = kind };
    }
};

fn classifyIdentifier(name: []const u8, previous_keyword: ?[]const u8) TokenKind {
    if (isInList(name, &keywords)) return .keyword;
    if (isInList(name, &constants)) return .constant;
    if (isPrimitiveType(name)) return .type;
    if (previous_keyword) |keyword| {
        if (std.mem.eql(u8, keyword, "fn")) return .function_name;
        if (std.mem.eql(u8, keyword, "const") or std.mem.eql(u8, keyword, "var")) return .variable_name;
    }
    return .plain;
}

const keywords = [_][]const u8{
    "addrspace", "align",     "allowzero",   "and",         "anyframe", "anytype",
    "asm",       "break",     "callconv",    "catch",       "comptime", "const",
    "continue",  "defer",     "else",        "enum",        "errdefer", "error",
    "export",    "extern",    "fn",          "for",         "if",       "inline",
    "linksection", "noalias", "noinline",    "nosuspend",   "opaque",   "or",
    "orelse",    "packed",    "pub",         "resume",      "return",   "struct",
    "suspend",   "switch",    "test",        "threadlocal", "try",      "union",
    "unreachable", "var",     "volatile",    "while",
};

const constants = [_][]const u8{ "true", "false", "null", "undefined" };

const primitive_types = [_][]const u8{
    "bool",          "void",           "type",       "anyerror",   "anyopaque", "noreturn",
    "usize",         "isize",          "comptime_int", "comptime_float",
    "c_char",        "c_short",        "c_ushort",   "c_int",      "c_uint",    "c_long",
    "c_ulong",       "c_longlong",     "c_ulonglong", "c_longdouble",
    "f16",           "f32",            "f64",        "f80",        "f128",
};

/// The listed types, plus integer types of any size: u8, i32, u64, u7, ...
fn isPrimitiveType(name: []const u8) bool {
    if (isInList(name, &primitive_types)) return true;
    const is_integer_type = name.len >= 2 and (name[0] == 'u' or name[0] == 'i') and allDigits(name[1..]);
    return is_integer_type;
}

fn isInList(name: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, name, item)) return true;
    }
    return false;
}

fn allDigits(text: []const u8) bool {
    for (text) |character| {
        if (!std.ascii.isDigit(character)) return false;
    }
    return true;
}

fn isIdentifierStart(character: u8) bool {
    return std.ascii.isAlphabetic(character) or character == '_';
}

fn isIdentifierCharacter(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_';
}

/// Whether a non-plain token could start here.
fn startsToken(line: []const u8, position: usize) bool {
    const character = line[position];
    return isIdentifierStart(character) or std.ascii.isDigit(character) or
        character == '"' or character == '\'' or character == '@' or
        std.mem.startsWith(u8, line[position..], "//") or
        std.mem.startsWith(u8, line[position..], "\\\\");
}

fn endOfIdentifier(line: []const u8, start: usize) usize {
    var end = start;
    while (end < line.len and isIdentifierCharacter(line[end])) end += 1;
    return end;
}

/// Numbers like 42, 0xff, 1_000, 3.14. Stops before ".." so `0..10` stays three tokens.
fn endOfNumber(line: []const u8, start: usize) usize {
    var end = start;
    while (end < line.len) : (end += 1) {
        const character = line[end];
        if (character == '.') {
            const next_is_digit = end + 1 < line.len and std.ascii.isDigit(line[end + 1]);
            if (!next_is_digit) break;
            continue;
        }
        if (!isIdentifierCharacter(character)) break;
    }
    return end;
}

/// Finds the closing quote, skipping escaped characters. An unclosed string runs to the end.
fn endOfQuoted(line: []const u8, start: usize, quote: u8) usize {
    var end = start + 1;
    while (end < line.len) : (end += 1) {
        if (line[end] == '\\') {
            end += 1;
            continue;
        }
        if (line[end] == quote) return end + 1;
    }
    return line.len;
}

test "tokenizes a line of Zig" {
    var tokenizer: LineTokenizer = .{ .line = "    const x: u8 = @intCast(foo(1)); // done" };
    const Expected = struct { text: []const u8, kind: TokenKind };
    const expected = [_]Expected{
        .{ .text = "    ", .kind = .plain },     .{ .text = "const", .kind = .keyword },
        .{ .text = " ", .kind = .plain },        .{ .text = "x", .kind = .variable_name },
        .{ .text = ": ", .kind = .plain },       .{ .text = "u8", .kind = .type },
        .{ .text = " = ", .kind = .plain },      .{ .text = "@intCast", .kind = .builtin },
        .{ .text = "(", .kind = .plain },        .{ .text = "foo", .kind = .plain },
        .{ .text = "(", .kind = .plain },        .{ .text = "1", .kind = .number },
        .{ .text = ")); ", .kind = .plain },     .{ .text = "// done", .kind = .comment },
    };
    for (expected) |want| {
        const token = tokenizer.next().?;
        try std.testing.expectEqualStrings(want.text, token.text);
        try std.testing.expectEqual(want.kind, token.kind);
    }
    try std.testing.expectEqual(null, tokenizer.next());
}

test "strings, escapes and ranges" {
    var tokenizer: LineTokenizer = .{ .line = "\"a\\\"b\" 0..10 'x' \\\\ raw" };
    try std.testing.expectEqualStrings("\"a\\\"b\"", tokenizer.next().?.text);
    _ = tokenizer.next(); // space
    try std.testing.expectEqualStrings("0", tokenizer.next().?.text);
    try std.testing.expectEqualStrings("..", tokenizer.next().?.text);
    try std.testing.expectEqualStrings("10", tokenizer.next().?.text);
    _ = tokenizer.next(); // space
    try std.testing.expectEqual(TokenKind.string, tokenizer.next().?.kind);
    _ = tokenizer.next(); // space
    const raw = tokenizer.next().?;
    try std.testing.expectEqual(TokenKind.string, raw.kind);
    try std.testing.expectEqualStrings("\\\\ raw", raw.text);
}

test "declarations" {
    var tokenizer: LineTokenizer = .{ .line = "pub fn main() void {" };
    const kinds = [_]TokenKind{ .keyword, .plain, .keyword, .plain, .function_name, .plain, .type, .plain };
    for (kinds) |kind| try std.testing.expectEqual(kind, tokenizer.next().?.kind);
}
