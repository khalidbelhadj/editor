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
//!   C-c C-h  fold everything of one kind: functions, types, comments, imports...
//!
//! "A thing" is a named node: tree-sitter's punctuation (`;`, `(`) is skipped over.

const std = @import("std");
const core = @import("core");
const c = core.c;
const grammars = @import("grammars.zig");
const definitions = @import("definitions.zig");

/// A stretch of the file's text by byte position, end exclusive: a node's extent, or a
/// selection (start == end for just the cursor).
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
    const zone = core.profiler.zone(@src());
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
    // On any import of a block: the whole block (only its first line has the chevron).
    if (importBlockAt(root, text, line_start)) |block| return block.range;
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
    // An import: the block of imports it starts, if it's the first of one.
    if (importBlockAt(root, text, line_start)) |block| return if (block.starts_on_line) block.range else null;
    var node = namedNodeAt(root, first, first);
    var best: ?Range = null;
    while (!c.ts_node_is_null(node) and !isRoot(node)) : (node = c.ts_node_parent(node)) {
        // Annotations themselves (and Java's `modifiers`, holding them and `public`)
        // aren't folded: on past them, to what they're on.
        const node_type = std.mem.span(c.ts_node_type(node));
        const is_annotations = std.mem.eql(u8, node_type, "modifiers") or std.mem.indexOf(u8, node_type, "annotation") != null or std.mem.indexOf(u8, node_type, "decorator") != null;
        if (is_annotations) continue;
        // Where it starts, past any annotations on the lines above (see `startPastAnnotations`).
        const start = startPastAnnotations(node);
        if (start < line_start) break;
        const range: Range = .{ .start = start, .end = c.ts_node_end_byte(node) };
        if (start < line_end and range.end > line_end) best = range;
    }
    return best;
}

// ---- Blocks of imports ----

/// A block of imports, which the syntax tree has no node for: each import is a statement
/// of its own. They're one block while only blank lines come between them, the same as
/// C-c C-h's imports:
///
///   import org.jsoup.helper.Validate;      ← the block starts here (its chevron)
///   import org.jsoup.internal.StringUtil;
///
///   import java.util.List;                 ← still the same block
const ImportBlock = struct {
    range: Range,
    /// Whether the line asked about is the block's first (where its fold starts).
    starts_on_line: bool,
};

/// The block of imports the line at `line_start` is in, if it's an import and the block
/// has more than one line. An import is a statement at the top of the file whose node is
/// named like one: Java's `import_declaration`, Python's `import_statement` and
/// `import_from_statement`, JavaScript's and TypeScript's `import_statement`.
fn importBlockAt(root: c.TSNode, text: []const u8, line_start: usize) ?ImportBlock {
    const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
    var first = line_start;
    while (first < line_end and (text[first] == ' ' or text[first] == '\t')) first += 1;
    if (first >= line_end) return null;
    // The statement at the top of the file the line starts.
    var node = namedNodeAt(root, first, first);
    while (!c.ts_node_is_null(node) and !isRoot(node) and !isRoot(c.ts_node_parent(node))) node = c.ts_node_parent(node);
    if (c.ts_node_is_null(node) or isRoot(node) or !isImport(node)) return null;
    if (c.ts_node_start_byte(node) != first) return null;
    // Back to the block's first import, and on to its last.
    var block_first = node;
    while (true) {
        const before = c.ts_node_prev_named_sibling(block_first);
        if (c.ts_node_is_null(before) or !isImport(before) or !onlyBlankBetween(text, before, block_first)) break;
        block_first = before;
    }
    var block_last = node;
    while (true) {
        const after = c.ts_node_next_named_sibling(block_last);
        if (c.ts_node_is_null(after) or !isImport(after) or !onlyBlankBetween(text, block_last, after)) break;
        block_last = after;
    }
    const range: Range = .{ .start = c.ts_node_start_byte(block_first), .end = c.ts_node_end_byte(block_last) };
    // One import on its own isn't a block to fold.
    if (std.mem.indexOfScalar(u8, text[range.start..range.end], '\n') == null) return null;
    return .{ .range = range, .starts_on_line = c.ts_node_start_byte(block_first) == first };
}

fn isImport(node: c.TSNode) bool {
    return std.mem.indexOf(u8, std.mem.span(c.ts_node_type(node)), "import") != null;
}

/// Whether only spaces, tabs and line breaks come between two nodes (a comment between
/// two imports ends the block).
fn onlyBlankBetween(text: []const u8, before: c.TSNode, after: c.TSNode) bool {
    for (text[c.ts_node_end_byte(before)..c.ts_node_start_byte(after)]) |character| {
        if (character != ' ' and character != '\t' and character != '\n' and character != '\r') return false;
    }
    return true;
}

/// Where a node starts, not counting the annotations or decorators it begins with: a
/// Java method's `@Override` on the line above, a Python function's `@property`. They're
/// part of the method in the tree, but the fold belongs on the line with its signature,
/// leaving them showing above it:
///
///   @Override                                    @Override
///   public Element traverse(Visitor visitor) {   public Element traverse(Visitor visitor) { 3 }
///       return super.traverse(visitor);
///   }
///
/// Java keeps them in a `modifiers` node with `public` and the rest, so that's looked into.
fn startPastAnnotations(node: c.TSNode) usize {
    var child_index: u32 = 0;
    var parent = node;
    while (child_index < c.ts_node_named_child_count(parent)) {
        const child = c.ts_node_named_child(parent, child_index);
        const child_type = std.mem.span(c.ts_node_type(child));
        if (std.mem.indexOf(u8, child_type, "annotation") != null or std.mem.indexOf(u8, child_type, "decorator") != null) {
            child_index += 1;
        } else if (std.mem.eql(u8, child_type, "modifiers") and child_index == 0) {
            parent = child;
            child_index = 0;
        } else {
            // Only past annotations it starts with: one in the middle isn't skipped to.
            if (child_index == 0 and parent.id == node.id) return c.ts_node_start_byte(node);
            return c.ts_node_start_byte(child);
        }
    }
    // Nothing but annotations (or a `modifiers` holding only them): what follows it.
    if (parent.id != node.id) {
        const after = c.ts_node_next_named_sibling(parent);
        if (!c.ts_node_is_null(after)) return c.ts_node_start_byte(after);
    }
    return c.ts_node_start_byte(node);
}

// ---- Folding by kind (C-c C-h) ----

/// What C-c C-h can fold all of at once. Each fold keeps its first line showing (a
/// function's signature, a comment's first line, the first import) and hides the rest.
pub const FoldKind = enum {
    /// All of the kinds below.
    everything,
    functions,
    /// Classes, structs, interfaces, enums: anything defining a type.
    types,
    /// Each comment over more than one line, or run of comments on the lines one after
    /// another (Zig's `///` lines, Java's `//` lines), as one fold.
    comments,
    /// Each block of imports, as one fold (blank lines between groups don't end it).
    imports,
    /// Markdown's sections, each under its heading.
    headings,

    /// What it's called in C-c C-h's list.
    pub fn label(self: FoldKind) []const u8 {
        return @tagName(self);
    }

    /// Whether folding this kind folds `other` too (everything folds every kind).
    pub fn includes(self: FoldKind, other: FoldKind) bool {
        return self == .everything or self == other;
    }
};

/// Everything of `kind` in the file that can be folded: each spans more than one line,
/// and starts on the line its fold keeps showing. Sorted by where they start, with at
/// most one starting on any line (the biggest). They can sit inside each other (a class,
/// and its methods). Allocated in `memory`.
pub fn foldsOfKind(memory: std.mem.Allocator, grammar: *const grammars.Grammar, text: []const u8, root: c.TSNode, kind: FoldKind) ![]Range {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    var found: std.ArrayList(Range) = .empty;
    if (kind != .comments) {
        const all = try definitions.collect(memory, grammar, text, root);
        var imports: std.ArrayList(Range) = .empty;
        for (all) |definition| {
            // From the line with its name: a Java method's annotations (`@Override`, on the
            // line above) are part of its declaration, but its name is what to keep showing.
            const range: Range = .{ .start = definition.name_start, .end = definition.end };
            const is_import = definition.kind == .import or definition.import != null;
            const fold_kind: ?FoldKind = if (is_import)
                .imports
            else switch (definition.kind) {
                .function => .functions,
                .type => .types,
                .heading => .headings,
                // Zig's `const Editor = struct { ... }` is a variable holding a type.
                .variable => if (!definition.is_local and holdsContainer(root, definition)) .types else null,
                else => null,
            };
            const this = fold_kind orelse continue;
            if (!kind.includes(this)) continue;
            if (this == .imports) {
                // The whole declaration: blocks are found by what's between them.
                try imports.append(memory, .{ .start = definition.start, .end = definition.end });
            } else {
                try found.append(memory, range);
            }
        }
        try appendBlocks(memory, &found, text, imports.items, .allow_blank_lines);
    }
    if (kind.includes(.comments)) {
        var comments: std.ArrayList(Range) = .empty;
        try collectComments(memory, root, &comments);
        try appendBlocks(memory, &found, text, comments.items, .lines_one_after_another);
    }
    return onePerLine(found.items, text);
}

/// How many of each kind `foldsOfKind` finds, for C-c C-h's list.
pub fn foldCounts(memory: std.mem.Allocator, grammar: *const grammars.Grammar, text: []const u8, root: c.TSNode) !std.EnumArray(FoldKind, usize) {
    var counts: std.EnumArray(FoldKind, usize) = .initFill(0);
    for (std.enums.values(FoldKind)) |kind| {
        counts.set(kind, (try foldsOfKind(memory, grammar, text, root, kind)).len);
    }
    return counts;
}

/// Whether a definition is a name for a struct, enum, union or opaque type (Zig's
/// `const Editor = struct { ... };`).
fn holdsContainer(root: c.TSNode, definition: definitions.Definition) bool {
    const node = c.ts_node_named_descendant_for_byte_range(root, @intCast(definition.start), @intCast(definition.end));
    var index: u32 = 0;
    while (index < c.ts_node_named_child_count(node)) : (index += 1) {
        const child_type = std.mem.span(c.ts_node_type(c.ts_node_named_child(node, index)));
        for ([_][]const u8{ "struct_declaration", "enum_declaration", "union_declaration", "opaque_declaration" }) |container| {
            if (std.mem.eql(u8, child_type, container)) return true;
        }
    }
    return false;
}

/// Every comment in the tree, in order. Grammars call them "comment", "line_comment",
/// "block_comment" and so on: anything named like that.
fn collectComments(memory: std.mem.Allocator, root: c.TSNode, comments: *std.ArrayList(Range)) !void {
    var cursor = c.ts_tree_cursor_new(root);
    defer c.ts_tree_cursor_delete(&cursor);
    while (true) {
        const node = c.ts_tree_cursor_current_node(&cursor);
        const is_comment = std.mem.indexOf(u8, std.mem.span(c.ts_node_type(node)), "comment") != null;
        if (is_comment) try comments.append(memory, rangeOf(node));
        // Into its children (a comment has none worth looking at), else on to the next
        // node, climbing back up as far as needed.
        if (!is_comment and c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!c.ts_tree_cursor_goto_parent(&cursor)) return;
        }
    }
}

/// When two things (imports, comments) are close enough to fold together as one block.
const Closeness = enum {
    /// On the lines one after another: a run of `//` comments.
    lines_one_after_another,
    /// With only blank lines between: Java's groups of imports.
    allow_blank_lines,
};

/// Joins `pieces` (in order) into blocks of ones close together, and adds each block
/// that spans more than one line to `found`.
fn appendBlocks(memory: std.mem.Allocator, found: *std.ArrayList(Range), text: []const u8, pieces: []const Range, closeness: Closeness) !void {
    var block: ?Range = null;
    for (pieces) |piece| {
        if (block) |*current| {
            const between = text[@min(current.end, piece.start)..piece.start];
            const is_blank = std.mem.trim(u8, between, " \t\r\n").len == 0;
            const line_breaks = std.mem.count(u8, between, "\n");
            const is_close = is_blank and switch (closeness) {
                .lines_one_after_another => line_breaks <= 1,
                .allow_blank_lines => true,
            };
            if (is_close) {
                current.end = @max(current.end, piece.end);
                continue;
            }
            try found.append(memory, current.*);
        }
        block = piece;
    }
    if (block) |last| try found.append(memory, last);
}

/// Sorts `ranges` by where they start, drops those on one line, and keeps only the
/// biggest of any that start on the same line (only one fold can start on a line).
/// Works in place; returns what's kept.
fn onePerLine(ranges: []Range, text: []const u8) []Range {
    std.mem.sort(Range, ranges, {}, struct {
        fn before(_: void, left: Range, right: Range) bool {
            return if (left.start != right.start) left.start < right.start else left.end > right.end;
        }
    }.before);
    var kept: usize = 0;
    var last_line_start: ?usize = null;
    for (ranges) |range| {
        // Spans a line break, not counting one it ends on.
        const inside = std.mem.trimEnd(u8, text[range.start..range.end], "\n");
        if (std.mem.indexOfScalar(u8, inside, '\n') == null) continue;
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..range.start], '\n')) |newline| newline + 1 else 0;
        if (last_line_start == line_start) continue;
        last_line_start = line_start;
        ranges[kept] = range;
        kept += 1;
    }
    return ranges[0..kept];
}

// ---- Tests ----

const testing = std.testing;

/// For the tests below: a Zig text parsed with the installed Zig grammar, made by each
/// test and freed at its end. `init` gives null when the grammar isn't installed.
const TestTree = struct {
    registry: grammars.Registry,
    parser: *c.TSParser,
    tree: *c.TSTree,
    text: []const u8,

    fn init(text: []const u8) !?TestTree {
        return initFor(.zig, text);
    }

    /// The same, in another language (null when its grammar isn't installed).
    fn initFor(language: @import("syntax.zig").Language, text: []const u8) !?TestTree {
        const home = std.mem.span(c.getenv("HOME") orelse return null);
        var registry = try grammars.Registry.init(testing.allocator, home);
        const grammar = registry.forLanguage(language) orelse {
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

    /// The grammar it was parsed with.
    fn grammarFor(self: *TestTree, language: @import("syntax.zig").Language) *const grammars.Grammar {
        return self.registry.forLanguage(language).?;
    }

    /// The line `position` is on, counting from 0.
    fn lineOf(self: *const TestTree, position: usize) usize {
        return std.mem.count(u8, self.text[0..position], "\n");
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

test "C-c C-h folds by kind: functions, types, comments and imports, one fold per line" {
    const text =
        \\const std = @import("std");
        \\
        \\const core = @import("core");
        \\/// What it is,
        \\/// over two lines.
        \\const Editor = struct {
        \\    count: usize,
        \\    fn frame(self: *Editor) void {
        \\        self.count += 1;
        \\    }
        \\};
        \\
    ;
    var tree = try TestTree.init(text) orelse return error.SkipZigTest;
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const grammar = tree.grammarFor(.zig);

    const functions_found = try foldsOfKind(memory, grammar, text, tree.root(), .functions);
    try testing.expectEqual(1, functions_found.len);
    try testing.expectEqual(tree.lineOf(tree.at("fn frame")), tree.lineOf(functions_found[0].start));

    const types = try foldsOfKind(memory, grammar, text, tree.root(), .types);
    try testing.expectEqual(1, types.len);
    try testing.expectEqual(tree.lineOf(tree.at("const Editor")), tree.lineOf(types[0].start));

    // The two `///` lines are one fold.
    const comments = try foldsOfKind(memory, grammar, text, tree.root(), .comments);
    try testing.expectEqual(1, comments.len);
    try testing.expectEqual(tree.lineOf(tree.at("/// What")), tree.lineOf(comments[0].start));

    // Both imports, with the blank line between, are one block.
    const imports = try foldsOfKind(memory, grammar, text, tree.root(), .imports);
    try testing.expectEqual(1, imports.len);
    try testing.expectEqual(0, tree.lineOf(imports[0].start));
    try testing.expectEqual(2, tree.lineOf(imports[0].end));

    try testing.expectEqual(4, (try foldsOfKind(memory, grammar, text, tree.root(), .everything)).len);
}

test "a Java method's fold starts on its signature, below its annotations" {
    const text =
        \\import java.util.List;
        \\
        \\import java.util.Map;
        \\
        \\class Element {
        \\    /**
        \\     * Visits each node.
        \\     */
        \\    @Override
        \\    public Element traverse(NodeVisitor visitor) {
        \\        return this;
        \\    }
        \\}
        \\
    ;
    var tree = try TestTree.initFor(.java, text) orelse return error.SkipZigTest;
    defer tree.deinit();
    const annotation_line = tree.at("    @Override");
    const signature_line = tree.at("    public Element traverse");
    // Nothing to fold on the annotation's line; on the signature's, the method.
    try testing.expectEqual(null, foldStartingOnLine(tree.root(), text, annotation_line));
    const method = foldStartingOnLine(tree.root(), text, signature_line).?;
    try testing.expectEqual(tree.lineOf(signature_line), tree.lineOf(method.start));
    try testing.expect(std.mem.endsWith(u8, tree.slice(method), "return this;\n    }"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const grammar = tree.grammarFor(.java);
    const functions_found = try foldsOfKind(memory, grammar, text, tree.root(), .functions);
    try testing.expectEqual(1, functions_found.len);
    try testing.expectEqual(tree.lineOf(signature_line), tree.lineOf(functions_found[0].start));
    const imports = try foldsOfKind(memory, grammar, text, tree.root(), .imports);
    try testing.expectEqual(1, imports.len);
    const comments = try foldsOfKind(memory, grammar, text, tree.root(), .comments);
    try testing.expectEqual(1, comments.len);
    try testing.expectEqual(tree.lineOf(tree.at("    /**")), tree.lineOf(comments[0].start));
}

test "a block of imports folds from its first line, as one" {
    const text =
        \\import java.util.List;
        \\import java.util.Map;
        \\
        \\import org.jsoup.nodes.Element;
        \\
        \\class Element {}
        \\
    ;
    var tree = try TestTree.initFor(.java, text) orelse return error.SkipZigTest;
    defer tree.deinit();
    const first = tree.at("import java.util.List");
    const block = foldStartingOnLine(tree.root(), text, first).?;
    try testing.expectEqual(first, block.start);
    try testing.expect(std.mem.endsWith(u8, tree.slice(block), "import org.jsoup.nodes.Element;"));
    // The others have no chevron of their own, but folding from one folds the block.
    const third = tree.at("import org.jsoup");
    try testing.expectEqual(null, foldStartingOnLine(tree.root(), text, third));
    try testing.expectEqual(block, foldAt(tree.root(), text, third + 3).?);
}
