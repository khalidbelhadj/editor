//! Very basic Metal Shading Language highlighting (Metal is C++ with GPU extras), the
//! same way as zig_highlight.zig: one line at a time, a few pattern rules, no parsing.
//! It doesn't know about comments spanning lines (/* ... */ over several lines).

const std = @import("std");
const zig_highlight = @import("zig_highlight.zig");
pub const TokenKind = zig_highlight.TokenKind;
pub const Token = zig_highlight.Token;

/// Walks one line, handing out its tokens in order. Joining every token's text gives
/// back the whole line.
pub const LineTokenizer = struct {
    line: []const u8,
    position: usize = 0,
    /// After `#include`: the rest of the line is the file name.
    after_include: bool = false,
    /// After `struct`: the next name is the one being declared.
    after_struct: bool = false,

    pub fn next(self: *LineTokenizer) ?Token {
        const line = self.line;
        const start = self.position;
        if (start >= line.len) return null;
        const character = line[start];
        const rest = line[start..];

        const kind: TokenKind = kind: {
            if (std.mem.startsWith(u8, rest, "//")) {
                self.position = line.len;
                break :kind .comment;
            }
            // /* ... */ on one line (or to the end of the line if it doesn't close).
            if (std.mem.startsWith(u8, rest, "/*")) {
                self.position = if (std.mem.indexOf(u8, line[start + 2 ..], "*/")) |end| start + 2 + end + 2 else line.len;
                break :kind .comment;
            }
            // #include, #define, ...: a preprocessor directive.
            if (character == '#' and std.mem.trim(u8, line[0..start], " \t").len == 0) {
                self.position = endOfIdentifier(line, start + 1);
                self.after_include = std.mem.eql(u8, line[start..self.position], "#include");
                break :kind .keyword;
            }
            if (self.after_include and (character == '<' or character == '"')) {
                const close: u8 = if (character == '<') '>' else '"';
                self.position = if (std.mem.indexOfScalarPos(u8, line, start + 1, close)) |end| end + 1 else line.len;
                break :kind .string;
            }
            if (character == '"' or character == '\'') {
                self.position = endOfQuoted(line, start, character);
                break :kind .string;
            }
            // [[vertex_id]], [[buffer(0)]]: attributes, coloured like Zig's @builtins.
            if (std.mem.startsWith(u8, rest, "[[")) {
                self.position = if (std.mem.indexOf(u8, line[start + 2 ..], "]]")) |end| start + 2 + end + 2 else line.len;
                break :kind .builtin;
            }
            if (std.ascii.isDigit(character) or (character == '.' and start + 1 < line.len and std.ascii.isDigit(line[start + 1]))) {
                self.position = endOfNumber(line, start);
                break :kind .number;
            }
            if (isIdentifierStart(character)) {
                self.position = endOfIdentifier(line, start);
                const name = line[start..self.position];
                const is_struct_name = self.after_struct;
                self.after_struct = std.mem.eql(u8, name, "struct");
                if (is_struct_name) break :kind .variable_name;
                break :kind classifyIdentifier(name, isCall(line, self.position));
            }
            // Anything else (spaces, punctuation) is plain, up to the next interesting character.
            self.position = start + 1;
            while (self.position < line.len and !startsToken(line, self.position)) self.position += 1;
            break :kind .plain;
        };
        return .{ .text = line[start..self.position], .kind = kind };
    }
};

fn classifyIdentifier(name: []const u8, is_call: bool) TokenKind {
    if (isInList(name, &keywords)) return .keyword;
    if (isInList(name, &constants)) return .constant;
    if (isType(name)) return .type;
    // A name followed by "(": a function, being declared or called.
    if (is_call) return .function_name;
    return .plain;
}

const keywords = [_][]const u8{
    // C++
    "struct",  "class",    "enum",     "union",    "typedef",  "using",     "namespace",
    "return",  "if",       "else",     "for",      "while",    "do",        "switch",
    "case",    "default",  "break",    "continue", "const",    "constexpr", "static",
    "inline",  "template", "typename", "sizeof",   "auto",
    // Metal: what a function is, and which memory a pointer points into.
    "vertex",  "fragment", "kernel",   "device",   "constant", "thread",    "threadgroup",
};

const constants = [_][]const u8{ "true", "false", "nullptr", "NULL" };

/// Scalar types: each also comes as vectors (float2, float3, float4) and, for the
/// floating point ones, matrices (float4x4).
const scalar_types = [_][]const u8{
    "float", "half", "double", "int", "uint", "short", "ushort", "char", "uchar", "bool", "long", "ulong",
};

const other_types = [_][]const u8{
    "void",       "size_t",     "sampler",      "texture1d",    "texture2d",       "texture3d",
    "texturecube", "texture2d_array", "depth2d", "depthcube",   "atomic_int",      "atomic_uint",
    "packed_float2", "packed_float3", "packed_float4",
};

/// float, float4, float4x4, uint2, ...
fn isType(name: []const u8) bool {
    if (isInList(name, &other_types)) return true;
    for (scalar_types) |scalar| {
        if (!std.mem.startsWith(u8, name, scalar)) continue;
        const suffix = name[scalar.len..];
        if (suffix.len == 0) return true;
        // A vector: one size digit, 2 to 4.
        if (suffix.len == 1 and suffix[0] >= '2' and suffix[0] <= '4') return true;
        // A matrix: columns x rows.
        if (suffix.len == 3 and suffix[1] == 'x' and isSizeDigit(suffix[0]) and isSizeDigit(suffix[2])) return true;
    }
    return false;
}

fn isSizeDigit(character: u8) bool {
    return character >= '2' and character <= '4';
}

/// Whether the name ending at `end` is followed (after any spaces) by "(".
fn isCall(line: []const u8, end: usize) bool {
    var position = end;
    while (position < line.len and line[position] == ' ') position += 1;
    return position < line.len and line[position] == '(';
}

fn isInList(name: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, name, item)) return true;
    }
    return false;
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
    const rest = line[position..];
    return isIdentifierStart(character) or std.ascii.isDigit(character) or
        character == '"' or character == '\'' or character == '#' or character == '<' or
        std.mem.startsWith(u8, rest, "//") or std.mem.startsWith(u8, rest, "/*") or
        std.mem.startsWith(u8, rest, "[[") or
        (character == '.' and position + 1 < line.len and std.ascii.isDigit(line[position + 1]));
}

fn endOfIdentifier(line: []const u8, start: usize) usize {
    var end = start;
    while (end < line.len and isIdentifierCharacter(line[end])) end += 1;
    return end;
}

/// Numbers like 42, 0xff, 3.14, .5, 1e-6, 1.0f, 2u.
fn endOfNumber(line: []const u8, start: usize) usize {
    var end = start;
    while (end < line.len) : (end += 1) {
        const character = line[end];
        if (character == '.' or isIdentifierCharacter(character)) continue;
        // The sign in an exponent, like 1e-6.
        const after_exponent = end > start and (line[end - 1] == 'e' or line[end - 1] == 'E');
        if ((character == '-' or character == '+') and after_exponent) continue;
        break;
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

// ---- Tests ----

const Expected = struct { text: []const u8, kind: TokenKind };

fn expectTokens(line: []const u8, expected: []const Expected) !void {
    var tokenizer: LineTokenizer = .{ .line = line };
    for (expected) |want| {
        const token = tokenizer.next().?;
        try std.testing.expectEqualStrings(want.text, token.text);
        try std.testing.expectEqual(want.kind, token.kind);
    }
    try std.testing.expectEqual(null, tokenizer.next());
}

test "a Metal function signature" {
    try expectTokens("vertex VertexOutput rect_vertex(uint index [[vertex_id]], constant float4& size) {", &.{
        .{ .text = "vertex", .kind = .keyword },       .{ .text = " ", .kind = .plain },
        .{ .text = "VertexOutput", .kind = .plain },   .{ .text = " ", .kind = .plain },
        .{ .text = "rect_vertex", .kind = .function_name }, .{ .text = "(", .kind = .plain },
        .{ .text = "uint", .kind = .type },            .{ .text = " ", .kind = .plain },
        .{ .text = "index", .kind = .plain },          .{ .text = " ", .kind = .plain },
        .{ .text = "[[vertex_id]]", .kind = .builtin }, .{ .text = ", ", .kind = .plain },
        .{ .text = "constant", .kind = .keyword },     .{ .text = " ", .kind = .plain },
        .{ .text = "float4", .kind = .type },          .{ .text = "& ", .kind = .plain },
        .{ .text = "size", .kind = .plain },           .{ .text = ") {", .kind = .plain },
    });
}

test "includes, numbers and comments" {
    try expectTokens("#include <metal_stdlib>", &.{
        .{ .text = "#include", .kind = .keyword }, .{ .text = " ", .kind = .plain },
        .{ .text = "<metal_stdlib>", .kind = .string },
    });
    try expectTokens("x = 1.0f + .5 * 1e-6; // done", &.{
        .{ .text = "x", .kind = .plain },       .{ .text = " = ", .kind = .plain },
        .{ .text = "1.0f", .kind = .number },   .{ .text = " + ", .kind = .plain },
        .{ .text = ".5", .kind = .number },     .{ .text = " * ", .kind = .plain },
        .{ .text = "1e-6", .kind = .number },   .{ .text = "; ", .kind = .plain },
        .{ .text = "// done", .kind = .comment },
    });
}

test "types and struct names" {
    try expectTokens("struct GpuRect { float4x4 m; half3 h; };", &.{
        .{ .text = "struct", .kind = .keyword },      .{ .text = " ", .kind = .plain },
        .{ .text = "GpuRect", .kind = .variable_name }, .{ .text = " { ", .kind = .plain },
        .{ .text = "float4x4", .kind = .type },       .{ .text = " ", .kind = .plain },
        .{ .text = "m", .kind = .plain },             .{ .text = "; ", .kind = .plain },
        .{ .text = "half3", .kind = .type },          .{ .text = " ", .kind = .plain },
        .{ .text = "h", .kind = .plain },             .{ .text = "; };", .kind = .plain },
    });
}
