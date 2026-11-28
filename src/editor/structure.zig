//! Moving, selecting and folding by the syntax tree, rather than by characters and lines.
//! Everything here works on a file's tree-sitter tree and its text, by byte position.
//!
//!   C-=      select the next bigger thing: a name, then the call it's in, then what's
//!            inside the brackets, then the statement, the block, the loop, the
//!            function, the struct... C-- goes back down the same steps.
//!   C-M-f    over the next thing (a whole statement, call or function)
//!   C-M-b    back over the previous thing
//!   C-M-u    up to the start of what the cursor's in
//!   C-M-d    down into the thing at the cursor
//!   C-M-a/e  to the previous / next function
//!   C-M-h    select the function the cursor's in
//!   C-c C-f  fold what starts on this line (or what the cursor's in), or unfold it
//!
//! "A thing" is a named node: tree-sitter's punctuation (`;`, `(`) is skipped over.

const std = @import("std");
const kit = @import("kit");
const c = kit.c;
const grammars = @import("grammars.zig");
const definitions = @import("definitions.zig");

pub const Range = struct {
    start: usize,
    end: usize,

    fn contains(self: Range, other: Range) bool {
        return self.start <= other.start and other.end <= self.end;
    }

    fn isBiggerThan(self: Range, other: Range) bool {
        return self.contains(other) and (self.start < other.start or other.end < self.end);
    }
};

fn rangeOf(node: c.TSNode) Range {
    return .{ .start = c.ts_node_start_byte(node), .end = c.ts_node_end_byte(node) };
}

fn isRoot(node: c.TSNode) bool {
    return c.ts_node_is_null(c.ts_node_parent(node));
}

fn namedNodeAt(root: c.TSNode, start: usize, end: usize) c.TSNode {
    return c.ts_node_named_descendant_for_byte_range(root, @intCast(start), @intCast(end));
}

// ---- Selecting ----

/// The next bigger selection around `range` (empty for just the cursor): the smallest
/// node holding more than it. A bracketed node (a block, an argument list, a string)
/// first offers what's inside its brackets. Null when it's already the whole file.
pub fn expand(root: c.TSNode, range: Range) ?Range {
    var node = namedNodeAt(root, range.start, range.end);
    while (!c.ts_node_is_null(node)) : (node = c.ts_node_parent(node)) {
        if (!c.ts_node_is_named(node)) continue;
        if (insideBrackets(node)) |inside| {
            if (inside.isBiggerThan(range)) return inside;
        }
        const whole = rangeOf(node);
        if (whole.isBiggerThan(range) or (range.start == range.end and whole.contains(range) and whole.start < whole.end)) {
            if (whole.start != range.start or whole.end != range.end) return whole;
        }
    }
    return null;
}

/// What's inside a node's brackets, when it ends with one (`}`, `)`, `]`, a quote): from
/// the first named child after the matching opener to the last before the closer. A
/// block's statements, a call's arguments, a string's text.
fn insideBrackets(node: c.TSNode) ?Range {
    const child_count = c.ts_node_child_count(node);
    if (child_count < 3) return null;
    const last = c.ts_node_child(node, child_count - 1);
    if (c.ts_node_is_named(last)) return null;
    const closer = std.mem.span(c.ts_node_type(last));
    const pairs = [_][2][]const u8{ .{ "(", ")" }, .{ "{", "}" }, .{ "[", "]" }, .{ "\"", "\"" }, .{ "'", "'" } };
    const opener = for (pairs) |pair| {
        if (std.mem.eql(u8, pair[1], closer)) break pair[0];
    } else return null;
    var first_named: ?c.TSNode = null;
    var last_named: ?c.TSNode = null;
    var is_inside = false;
    for (0..child_count - 1) |index| {
        const child = c.ts_node_child(node, @intCast(index));
        if (!is_inside) {
            is_inside = !c.ts_node_is_named(child) and std.mem.eql(u8, std.mem.span(c.ts_node_type(child)), opener);
            continue;
        }
        if (!c.ts_node_is_named(child)) continue;
        if (first_named == null) first_named = child;
        last_named = child;
    }
    const first = first_named orelse return null;
    return .{ .start = c.ts_node_start_byte(first), .end = c.ts_node_end_byte(last_named.?) };
}

// ---- Moving ----

fn isSpace(character: u8) bool {
    return character == ' ' or character == '\t' or character == '\n' or character == '\r';
}

/// The biggest node that starts at `position` (a whole statement, rather than its first
/// word), or the smallest one around it if none starts there.
fn biggestStartingAt(root: c.TSNode, position: usize) c.TSNode {
    var node = namedNodeAt(root, position, position);
    if (c.ts_node_start_byte(node) != position) return node;
    while (true) {
        const parent = c.ts_node_parent(node);
        if (c.ts_node_is_null(parent) or isRoot(parent) or c.ts_node_start_byte(parent) != position) return node;
        node = parent;
    }
}

/// C-M-f: past the end of the next thing after the cursor (or of the one it's in).
pub fn forward(root: c.TSNode, text: []const u8, position: usize) ?usize {
    var start = position;
    while (start < text.len and isSpace(text[start])) start += 1;
    if (start >= text.len) return null;
    const node = biggestStartingAt(root, start);
    if (isRoot(node)) return null;
    const end = c.ts_node_end_byte(node);
    return if (end > position) end else null;
}

/// C-M-b: to the start of the thing before the cursor (or of the one it's in).
pub fn backward(root: c.TSNode, text: []const u8, position: usize) ?usize {
    var end = @min(position, text.len);
    while (end > 0 and isSpace(text[end - 1])) end -= 1;
    if (end == 0) return null;
    var node = namedNodeAt(root, end - 1, end - 1);
    // The biggest thing ending right there.
    while (true) {
        const parent = c.ts_node_parent(node);
        if (c.ts_node_is_null(parent) or isRoot(parent) or c.ts_node_end_byte(parent) != end) break;
        node = parent;
    }
    if (isRoot(node)) return null;
    const start = c.ts_node_start_byte(node);
    return if (start < position) start else null;
}

/// C-M-u: to the start of what the cursor's in (each time, one level further out).
pub fn up(root: c.TSNode, position: usize) ?usize {
    var node = namedNodeAt(root, position, position);
    while (!c.ts_node_is_null(node) and c.ts_node_start_byte(node) >= position) node = c.ts_node_parent(node);
    if (c.ts_node_is_null(node) or isRoot(node)) return null;
    return c.ts_node_start_byte(node);
}

/// C-M-d: into the thing at the cursor: the start of its first part after the cursor.
pub fn down(root: c.TSNode, text: []const u8, position: usize) ?usize {
    var start = position;
    while (start < text.len and isSpace(text[start])) start += 1;
    if (start >= text.len) return null;
    const node = biggestStartingAt(root, start);
    for (0..c.ts_node_named_child_count(node)) |index| {
        const child_start = c.ts_node_start_byte(c.ts_node_named_child(node, @intCast(index)));
        if (child_start > position) return child_start;
    }
    return null;
}

// ---- Functions ----

/// Every function in the file (from the language's definitions query), in order.
pub fn functions(memory: std.mem.Allocator, grammar: *const grammars.Grammar, text: []const u8, root: c.TSNode) ![]Range {
    const zone = kit.profiler.zone(@src());
    defer zone.end();
    const all = try definitions.collect(memory, grammar, text, root);
    var list: std.ArrayList(Range) = .empty;
    for (all) |definition| {
        if (definition.kind == .function) try list.append(memory, .{ .start = definition.start, .end = definition.end });
    }
    std.mem.sort(Range, list.items, {}, struct {
        fn before(_: void, left: Range, right: Range) bool {
            return left.start < right.start;
        }
    }.before);
    return list.items;
}

/// C-M-e: the start of the first function after the cursor.
pub fn nextFunction(all: []const Range, position: usize) ?usize {
    for (all) |function| {
        if (function.start > position) return function.start;
    }
    return null;
}

/// C-M-a: the start of the function the cursor's in, or of the one before.
pub fn previousFunction(all: []const Range, position: usize) ?usize {
    var found: ?usize = null;
    for (all) |function| {
        if (function.start < position) found = function.start;
    }
    return found;
}

/// C-M-h: the innermost function around the cursor.
pub fn functionAround(all: []const Range, position: usize) ?Range {
    var found: ?Range = null;
    for (all) |function| {
        if (function.start <= position and position <= function.end) {
            if (found == null or function.contains(found.?) == false) found = function;
        }
    }
    return found;
}

// ---- Folding ----

/// What C-c C-f folds at `position`: the biggest thing that starts on its line and
/// carries on below it (a function, a loop, a struct); otherwise the smallest thing
/// around the cursor that does (the block the cursor's in). Null if nothing spans lines.
pub fn foldAt(root: c.TSNode, text: []const u8, position: usize) ?Range {
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..@min(position, text.len)], '\n')) |newline| newline + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
    if (foldStartingOnLine(root, text, line_start)) |range| return range;
    var node = namedNodeAt(root, position, position);
    while (!c.ts_node_is_null(node) and !isRoot(node)) : (node = c.ts_node_parent(node)) {
        const range = rangeOf(node);
        if (range.start < line_start or range.end > line_end) {
            if (std.mem.indexOfScalar(u8, text[range.start..range.end], '\n') != null) return range;
        }
    }
    return null;
}

/// The biggest thing that starts on the line at `line_start` and carries on below it,
/// if there is one: what folding that line folds (and whether it gets a fold chevron).
pub fn foldStartingOnLine(root: c.TSNode, text: []const u8, line_start: usize) ?Range {
    const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
    var first = line_start;
    while (first < line_end and (text[first] == ' ' or text[first] == '\t')) first += 1;
    if (first >= line_end) return null;
    var node = namedNodeAt(root, first, first);
    var best: ?Range = null;
    while (!c.ts_node_is_null(node) and !isRoot(node) and c.ts_node_start_byte(node) >= line_start) : (node = c.ts_node_parent(node)) {
        const range = rangeOf(node);
        if (range.end > line_end) best = range;
    }
    return best;
}

// ---- Tests ----

const testing = std.testing;

const TestTree = struct {
    registry: grammars.Registry,
    parser: *c.TSParser,
    tree: *c.TSTree,
    text: []const u8,

    fn init(text: []const u8) !?TestTree {
        const home = std.mem.span(c.getenv("HOME") orelse return null);
        var registry = try grammars.Registry.init(testing.allocator, home);
        const grammar = registry.forLanguage(.zig) orelse {
            registry.deinit();
            return null;
        };
        const parser = c.ts_parser_new().?;
        _ = c.ts_parser_set_language(parser, grammar.language);
        const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)).?;
        return .{ .registry = registry, .parser = parser, .tree = tree, .text = text };
    }

    fn deinit(self: *TestTree) void {
        c.ts_tree_delete(self.tree);
        c.ts_parser_delete(self.parser);
        self.registry.deinit();
    }

    fn root(self: *const TestTree) c.TSNode {
        return c.ts_tree_root_node(self.tree);
    }

    fn at(self: *const TestTree, needle: []const u8) usize {
        return std.mem.indexOf(u8, self.text, needle).?;
    }

    fn slice(self: *const TestTree, range: Range) []const u8 {
        return self.text[range.start..range.end];
    }
};

const sample =
    \\const Editor = struct {
    \\    count: usize,
    \\    pub fn frame(self: *Editor, items: []const u8) void {
    \\        for (items) |item| {
    \\            self.count += item;
    \\        }
    \\        self.draw(1, 2);
    \\    }
    \\    fn draw(self: *Editor, a: u8, b: u8) void {}
    \\};
    \\
;

test "C-= grows the selection one thing at a time, out to the whole struct" {
    var tree = try TestTree.init(sample) orelse return error.SkipZigTest;
    defer tree.deinit();
    var range: Range = .{ .start = tree.at("item;"), .end = tree.at("item;") };
    const expected = [_][]const u8{
        "item",
        "self.count += item;",
        "{\n            self.count += item;\n        }",
        "for (items) |item| {\n            self.count += item;\n        }",
    };
    for (expected) |text| {
        range = expand(tree.root(), range).?;
        try testing.expectEqualStrings(text, tree.slice(range));
    }
    // Then the function's body (inside its braces), the body with them, the function.
    range = expand(tree.root(), range).?;
    try testing.expect(std.mem.startsWith(u8, tree.slice(range), "for (items)"));
    try testing.expect(std.mem.endsWith(u8, tree.slice(range), "self.draw(1, 2);"));
    range = expand(tree.root(), range).?;
    try testing.expect(std.mem.startsWith(u8, tree.slice(range), "{"));
    range = expand(tree.root(), range).?;
    try testing.expect(std.mem.startsWith(u8, tree.slice(range), "pub fn frame"));
}

test "C-= on an argument: the argument, then what's in the brackets, then the call" {
    var tree = try TestTree.init(sample) orelse return error.SkipZigTest;
    defer tree.deinit();
    var range: Range = .{ .start = tree.at("1, 2"), .end = tree.at("1, 2") };
    range = expand(tree.root(), range).?;
    try testing.expectEqualStrings("1", tree.slice(range));
    range = expand(tree.root(), range).?;
    try testing.expectEqualStrings("1, 2", tree.slice(range));
    // Zig's calls hold their brackets themselves (no node of their own): the call next.
    range = expand(tree.root(), range).?;
    try testing.expectEqualStrings("self.draw(1, 2)", tree.slice(range));
}

test "C-M-f and C-M-b move over whole statements and functions" {
    var tree = try TestTree.init(sample) orelse return error.SkipZigTest;
    defer tree.deinit();
    // From the indentation before `for`: over the whole loop.
    const loop_line = tree.at("        for (items)");
    const after_loop = forward(tree.root(), tree.text, loop_line).?;
    try testing.expect(std.mem.startsWith(u8, tree.text[after_loop - 1 ..], "}\n        self.draw"));
    // And back over it.
    try testing.expectEqual(tree.at("for (items)"), backward(tree.root(), tree.text, after_loop).?);
    // Over a function.
    const after_frame = forward(tree.root(), tree.text, tree.at("pub fn frame")).?;
    try testing.expectEqual(tree.at("    fn draw") - 1, after_frame);
}

test "C-M-u goes up a level at a time" {
    var tree = try TestTree.init(sample) orelse return error.SkipZigTest;
    defer tree.deinit();
    var position = tree.at("count += item");
    position = up(tree.root(), position).?; // the statement
    try testing.expectEqual(tree.at("self.count +="), position);
    position = up(tree.root(), position).?; // its block
    try testing.expectEqual(tree.at("{\n            self.count"), position);
}

test "functions, and moving between them" {
    var tree = try TestTree.init(sample) orelse return error.SkipZigTest;
    defer tree.deinit();
    var registry = try grammars.Registry.init(testing.allocator, std.mem.span(c.getenv("HOME").?));
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const all = try functions(arena.allocator(), registry.forLanguage(.zig).?, tree.text, tree.root());
    try testing.expectEqual(2, all.len);
    try testing.expectEqual(tree.at("fn draw"), nextFunction(all, tree.at("count += item")).?);
    try testing.expectEqual(tree.at("pub fn frame"), previousFunction(all, tree.at("count += item")).?);
    try testing.expectEqual(null, nextFunction(all, tree.at("fn draw")));
    try testing.expectEqual(tree.at("pub fn frame"), functionAround(all, tree.at("item;")).?.start);
}

test "C-c C-f folds what starts on the line, else the block the cursor's in" {
    var tree = try TestTree.init(sample) orelse return error.SkipZigTest;
    defer tree.deinit();
    const on_loop = foldAt(tree.root(), tree.text, tree.at("for (items)")).?;
    try testing.expect(std.mem.startsWith(u8, tree.slice(on_loop), "for (items)"));
    // From the indentation too.
    try testing.expectEqual(on_loop, foldAt(tree.root(), tree.text, tree.at("        for (items)")).?);
    // Inside the loop's body: the loop's block.
    const inside = foldAt(tree.root(), tree.text, tree.at("count += item")).?;
    try testing.expect(std.mem.startsWith(u8, tree.slice(inside), "{\n            self.count"));
    // A one-line function folds nothing of its own: what it's in.
    const one_line = foldAt(tree.root(), tree.text, tree.at("fn draw")).?;
    try testing.expect(std.mem.startsWith(u8, tree.slice(one_line), "struct {"));
}
