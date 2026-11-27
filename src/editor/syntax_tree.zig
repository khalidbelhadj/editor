//! A file's syntax tree, from tree-sitter: parsed when the file opens, then updated as
//! it's edited (tree-sitter reuses everything an edit didn't touch, so it stays fast in
//! big files). Highlighting asks it which colour each byte on screen is.

const std = @import("std");
const kit = @import("kit");
const c = kit.c;
const buffer_module = @import("buffer.zig");
const Buffer = buffer_module.Buffer;
const grammars = @import("grammars.zig");
const TokenKind = @import("syntax.zig").TokenKind;

pub const SyntaxTree = struct {
    allocator: std.mem.Allocator,
    grammar: *const grammars.Grammar,
    parser: *c.TSParser,
    tree: ?*c.TSTree = null,
    query_cursor: *c.TSQueryCursor,
    /// The buffer's edit count when the tree last caught up with it.
    parsed_edit_count: ?u64 = null,
    /// Room for highlighting: each byte's colour, and which pattern gave it (later
    /// patterns override earlier ones, so a specific rule beats a general one).
    kinds: std.ArrayList(TokenKind) = .empty,
    pattern_ranks: std.ArrayList(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator, grammar: *const grammars.Grammar) !SyntaxTree {
        const parser = c.ts_parser_new() orelse return error.OutOfMemory;
        errdefer c.ts_parser_delete(parser);
        if (!c.ts_parser_set_language(parser, grammar.language)) return error.IncompatibleGrammar;
        return .{
            .allocator = allocator,
            .grammar = grammar,
            .parser = parser,
            .query_cursor = c.ts_query_cursor_new() orelse return error.OutOfMemory,
        };
    }

    pub fn deinit(self: *SyntaxTree) void {
        if (self.tree) |tree| c.ts_tree_delete(tree);
        c.ts_query_cursor_delete(self.query_cursor);
        c.ts_parser_delete(self.parser);
        self.kinds.deinit(self.allocator);
        self.pattern_ranks.deinit(self.allocator);
    }

    /// Brings the tree up to date with the buffer: tells it about each edit since last
    /// time, then reparses, reusing the parts the edits didn't touch.
    pub fn update(self: *SyntaxTree, buffer: *Buffer) void {
        if (self.parsed_edit_count == buffer.edit_count and self.tree != null) return;
        if (self.tree) |tree| {
            for (buffer.syntax_edits.items) |edit| {
                c.ts_tree_edit(tree, &.{
                    .start_byte = @intCast(edit.start_byte),
                    .old_end_byte = @intCast(edit.old_end_byte),
                    .new_end_byte = @intCast(edit.new_end_byte),
                    .start_point = toPoint(edit.start_point),
                    .old_end_point = toPoint(edit.old_end_point),
                    .new_end_point = toPoint(edit.new_end_point),
                });
            }
        }
        buffer.syntax_edits.clearRetainingCapacity();
        const input: c.TSInput = .{
            .payload = buffer,
            .read = readBuffer,
            .encoding = c.TSInputEncodingUTF8,
            .decode = null,
        };
        const new_tree = c.ts_parser_parse(self.parser, self.tree, input) orelse return;
        if (self.tree) |old_tree| c.ts_tree_delete(old_tree);
        self.tree = new_tree;
        self.parsed_edit_count = buffer.edit_count;
    }

    /// Each byte's colour in [start, end), by running the grammar's highlighting query
    /// over just that range. Valid until the next call.
    pub fn highlight(self: *SyntaxTree, buffer: *const Buffer, start: usize, end: usize) []const TokenKind {
        const length = end - start;
        self.kinds.resize(self.allocator, length) catch return &.{};
        self.pattern_ranks.resize(self.allocator, length) catch return &.{};
        @memset(self.kinds.items, .plain);
        @memset(self.pattern_ranks.items, 0);
        const tree = self.tree orelse return self.kinds.items;

        const grammar = self.grammar;
        _ = c.ts_query_cursor_set_byte_range(self.query_cursor, @intCast(start), @intCast(end));
        c.ts_query_cursor_exec(self.query_cursor, grammar.query, c.ts_tree_root_node(tree));
        var match: c.TSQueryMatch = undefined;
        var scratch: [256]u8 = undefined;
        const reader: TextReader = .{ .buffer = buffer, .scratch = &scratch };
        while (c.ts_query_cursor_next_match(self.query_cursor, &match)) {
            if (!grammar.passes(&match, reader, TextReader.textOf)) continue;
            // Later patterns rank higher (+1, so 0 means "nothing yet").
            const rank = @as(u32, match.pattern_index) + 1;
            for (match.captures[0..match.capture_count]) |capture| {
                const kind = grammar.capture_kinds[capture.index] orelse continue;
                const node_start = @max(c.ts_node_start_byte(capture.node), start);
                const node_end = @min(c.ts_node_end_byte(capture.node), end);
                var position = node_start;
                while (position < node_end) : (position += 1) {
                    const index = position - start;
                    if (rank < self.pattern_ranks.items[index]) continue;
                    self.pattern_ranks.items[index] = rank;
                    self.kinds.items[index] = kind;
                }
            }
        }
        return self.kinds.items;
    }

    /// The tree's top node (for showing the tree), or null before the first parse.
    pub fn root(self: *const SyntaxTree) ?c.TSNode {
        const tree = self.tree orelse return null;
        return c.ts_tree_root_node(tree);
    }
};

fn toPoint(point: buffer_module.Point) c.TSPoint {
    return .{ .row = @intCast(point.row), .column = @intCast(point.column) };
}

/// tree-sitter reads the text in chunks through this, so it can read straight out of the
/// gap buffer: the text before the gap, then the text after it, with nothing copied.
fn readBuffer(payload: ?*anyopaque, byte_index: u32, position: c.TSPoint, bytes_read: [*c]u32) callconv(.c) [*c]const u8 {
    _ = position;
    const buffer: *const Buffer = @ptrCast(@alignCast(payload));
    const halves = buffer.text.halves();
    var index: usize = byte_index;
    for (halves) |half| {
        if (index < half.len) {
            bytes_read.* = @intCast(half.len - index);
            return half.ptr + index;
        }
        index -= half.len;
    }
    bytes_read.* = 0;
    return "";
}

/// Reads a node's text out of the buffer, for the grammar's text checks.
const TextReader = struct {
    buffer: *const Buffer,
    scratch: *[256]u8,

    fn textOf(self: TextReader, node: c.TSNode) []const u8 {
        const start = c.ts_node_start_byte(node);
        const end = @min(c.ts_node_end_byte(node), start + self.scratch.len);
        return self.buffer.text.readRange(start, end, self.scratch);
    }
};
