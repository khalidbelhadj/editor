//! A minibuffer source listing functions and types, to go to one or add it to a graph.
//! The project's come from its code index: C-x p i goes to one, + in the graph view adds
//! one. A file's come from its syntax tree (any language with a definitions query): M-g i
//! goes to one. Each row says what it is, then its name and (for a function) the rest of
//! its signature, in their syntax colours. Typing fuzzy-filters by name.
//!
//!   method     Editor.goToDefinition(self: *Editor) !void          editor.zig:1043
//!   struct     TextView                                             text_view.zig:28
//!   function   suggestSearchDirectory(path: []const u8) []const u8  files_under.zig:25

const std = @import("std");
const core = @import("core");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const code_index = @import("code_index.zig");
const syntax = @import("syntax.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const SyntaxTree = @import("syntax_tree.zig").SyntaxTree;
const Buffer = @import("buffer.zig").Buffer;
const theme = @import("theme.zig");
const colorFor = @import("text_view.zig").colorFor;
const definitions = @import("definitions.zig");

/// What a row adds to the graph.
pub const Target = union(enum) {
    function: usize,
    container: usize,
    /// Every function in this file (an index into the index's files).
    file: usize,
};

/// Where a symbol is: its file, line (from 0), and where its name starts on the line.
pub const Location = struct {
    path: []const u8,
    line: usize,
    column: usize,
};

/// What Return does with the symbol picked.
pub const Purpose = enum { go_to, add_to_graph };

/// One row of the list: one function, type or file, with its text and colours ready to
/// draw, what it adds to a graph, and where to go.
pub const Entry = struct {
    /// What it is: "function", "method", "struct", "enum", ...
    kind: []const u8,
    /// "Type.name" (or "name"), and each byte's colour.
    name: []const u8,
    name_kinds: []const syntax.TokenKind,
    /// The rest of a function's signature, "(self: *Editor) !void", and its colours.
    tail: []const u8,
    tail_kinds: ?[]const syntax.TokenKind,
    /// Where it is: "editor.zig:1043".
    detail: []const u8,
    target: Target,
    location: Location,
};

/// The widest kind ("function"), plus a gap: the names start after it.
pub const kind_columns = 11;

/// The list of functions and types open in the minibuffer: one of the minibuffer's
/// sources (`Minibuffer.Source.symbol_list`), made fresh each time it opens (C-x p i,
/// M-g i, or + in the graph view) and gone when it closes.
///
/// It holds one `Entry` per symbol (or per file, to add a whole file to a graph), all in
/// its own arena, and what picking one does (`purpose`). A list made from a project's
/// code index holds that index while it's open, since the entries point into it.
pub const SymbolList = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,
    purpose: Purpose = .add_to_graph,
    /// The index the names point into, held while the list is open.
    index: ?*code_index.Index = null,
    /// The prompt: "Find symbol in editor: ".
    label: []const u8 = "Add to graph: ",
    /// The entry to start on (the one the cursor's in), if any.
    preferred: ?usize = null,

    /// The project's functions and types.
    pub fn init(allocator: std.mem.Allocator, index: *code_index.Index, purpose: Purpose) !SymbolList {
        var self = try initFromIndex(allocator, index);
        self.index = index.hold();
        self.purpose = purpose;
        if (purpose == .go_to) {
            self.label = try std.fmt.allocPrint(self.arena.allocator(), "Find symbol in {s}: ", .{baseName(index.root)});
        }
        return self;
    }

    /// The project's files that have functions, to add one whole to the graph.
    pub fn initFiles(allocator: std.mem.Allocator, index: *code_index.Index) !SymbolList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        const counts = try memory.alloc(usize, index.files.items.len);
        @memset(counts, 0);
        for (index.functions.items) |function| counts[function.file] += 1;
        var entries: std.ArrayList(Entry) = .empty;
        for (index.files.items, counts, 0..) |file, function_count, file_index| {
            if (function_count == 0) continue;
            try entries.append(memory, .{
                .kind = "file",
                .name = file.path,
                .name_kinds = try uniformKinds(memory, file.path.len, .plain),
                .tail = "",
                .tail_kinds = null,
                .detail = try std.fmt.allocPrint(memory, "{d} function{s}", .{ function_count, if (function_count == 1) "" else "s" }),
                .target = .{ .file = file_index },
                .location = .{ .path = file.path, .line = 0, .column = 0 },
            });
        }
        return .{ .arena = arena, .entries = entries.items, .index = index.hold(), .label = "Add file to graph: " };
    }

    fn initFromIndex(allocator: std.mem.Allocator, index: *const code_index.Index) !SymbolList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        // Every signature's tail in one snippet per language, highlighted in one go:
        // Zig's "fn f(...) T {}", Java's "void f(...) {}" in a class.
        var snippets: std.EnumArray(syntax.Language, std.ArrayList(u8)) = .initFill(.empty);
        var tail_starts: std.ArrayList(usize) = .empty;
        var tail_languages: std.ArrayList(syntax.Language) = .empty;

        for (index.containers.items, 0..) |container, container_id| {
            if (container.parent == null) continue;
            const file = index.files.items[container.file];
            try entries.append(memory, .{
                .kind = @tagName(container.kind),
                .name = container.name,
                .name_kinds = try uniformKinds(memory, container.name.len, .type),
                .tail = "",
                .tail_kinds = null,
                .detail = try std.fmt.allocPrint(memory, "{s}:{d}", .{ baseName(file.path), container.line + 1 }),
                .target = .{ .container = container_id },
                .location = try locationIn(memory, index, file, container.line, container.name),
            });
            try tail_starts.append(memory, 0);
            try tail_languages.append(memory, .plain);
        }
        for (index.functions.items, 0..) |function, function_id| {
            const file = index.files.items[function.file];
            const type_name = index.typeNameOf(function_id);
            const qualified_name = if (type_name) |owner| try std.fmt.allocPrint(memory, "{s}.{s}", .{ owner, function.name }) else function.name;
            const name_kinds = try memory.alloc(syntax.TokenKind, qualified_name.len);
            const dot = if (type_name) |owner| owner.len else 0;
            for (name_kinds, 0..) |*kind, at| kind.* = if (at < dot) .type else if (at == dot and type_name != null) .plain else .function_name;
            // The line with its name (a Java method's annotations can come first), from
            // the name's "(" on, less the " {" at its end.
            const name_line = for (function.first_line..@min(function.first_line + 4, function.last_line + 1)) |line_number| {
                if (std.mem.indexOf(u8, lineText(file, line_number), function.name) != null) break line_number;
            } else function.first_line;
            const line = lineText(file, name_line);
            const tail = if (std.mem.indexOf(u8, line, function.name)) |at| tail: {
                const after = line[at + function.name.len ..];
                break :tail std.mem.trimEnd(u8, std.mem.trimEnd(u8, after, " \t\r"), "{ ");
            } else "";
            const language = syntax.Language.forPath(file.path);
            const snippet = snippets.getPtr(language);
            const before_tail = if (language == .java) "void f" else "fn f";
            if (language == .java and snippet.items.len == 0) try snippet.appendSlice(memory, "class _ {\n");
            try tail_starts.append(memory, snippet.items.len + before_tail.len);
            try tail_languages.append(memory, language);
            try snippet.appendSlice(memory, before_tail);
            try snippet.appendSlice(memory, tail);
            try snippet.appendSlice(memory, " {}\n");
            try entries.append(memory, .{
                .kind = if (index.containers.items[function.container].parent != null) "method" else "function",
                .name = qualified_name,
                .name_kinds = name_kinds,
                .tail = tail,
                .tail_kinds = null,
                .detail = try std.fmt.allocPrint(memory, "{s}:{d}", .{ baseName(file.path), function.first_line + 1 }),
                .target = .{ .function = function_id },
                .location = try locationIn(memory, index, file, name_line, function.name),
            });
        }
        if (snippets.getPtr(.java).items.len > 0) try snippets.getPtr(.java).appendSlice(memory, "}\n");
        for (std.enums.values(syntax.Language)) |language| {
            const snippet = snippets.get(language);
            if (snippet.items.len == 0) continue;
            const all = highlightText(memory, language, snippet.items) orelse continue;
            for (entries.items, tail_starts.items, tail_languages.items) |*entry, start, tail_language| {
                if (tail_language == language and entry.tail.len > 0) entry.tail_kinds = all[start..][0..entry.tail.len];
            }
        }
        return .{ .arena = arena, .entries = entries.items };
    }

    /// The definitions in a file shown in `text_view`: its functions, types and
    /// constants (not its locals, fields or imports), in the file's order, starting on
    /// the one the cursor's in. Empty without a grammar that can find them.
    pub fn initForFile(allocator: std.mem.Allocator, tree: *SyntaxTree, buffer: *Buffer, path: []const u8, cursor: usize) !SymbolList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        tree.update(buffer);
        const root = tree.root() orelse return .{ .arena = arena, .entries = &.{}, .purpose = .go_to, .label = "Find symbol: " };
        const text = buffer.contiguousText();
        const found = try definitions.collect(memory, tree.grammar, text, root);
        var entries: std.ArrayList(Entry) = .empty;
        var preferred: ?usize = null;
        var preferred_size: usize = std.math.maxInt(usize);
        const owned_path = try memory.dupe(u8, path);
        for (found) |definition| {
            if (definition.is_local or definition.import != null) continue;
            const kind: []const u8 = switch (definition.kind) {
                .function => if (definition.container != null) "method" else "function",
                .type => "type",
                .variable, .constant => if (isTypeValue(text[@min(definition.name_start + definition.name.len, text.len)..definition.end])) "type" else "constant",
                .macro => "macro",
                .namespace => "namespace",
                .heading => "heading",
                .key => "key",
                else => continue,
            };
            const line = buffer.lineOf(definition.name_start);
            const line_start = buffer.lineStart(line);
            const line_end = buffer.lineEnd(line);
            // The line's colours (none if they couldn't be worked out).
            const highlighted = tree.highlight(buffer, line_start, line_end);
            const line_kinds: ?[]const syntax.TokenKind = if (highlighted.len == line_end - line_start) try memory.dupe(syntax.TokenKind, highlighted) else null;
            const name_offset = definition.name_start - line_start;
            // "Editor.draw" for a method: its type's name, then its own.
            // (Not for a heading: a section's under its parent's heading, but it's not named by it.)
            const owner = if (definition.kind == .heading) null else if (definition.container) |container| if (std.mem.eql(u8, container, definition.name)) null else container else null;
            const qualified_name = if (owner) |name_of_owner| try std.fmt.allocPrint(memory, "{s}.{s}", .{ name_of_owner, definition.name }) else try memory.dupe(u8, definition.name);
            const own_name_start = if (owner) |name_of_owner| name_of_owner.len + 1 else 0;
            const name_kinds = try memory.alloc(syntax.TokenKind, qualified_name.len);
            const plain_kind: syntax.TokenKind = switch (definition.kind) {
                .function => .function_name,
                .type => .type,
                else => .plain,
            };
            for (name_kinds, 0..) |*each, at| {
                if (at + 1 < own_name_start) {
                    each.* = .type;
                } else if (at + 1 == own_name_start) {
                    each.* = .plain;
                } else {
                    const in_line = name_offset + at - own_name_start;
                    each.* = if (line_kinds) |all| (if (in_line < all.len) all[in_line] else plain_kind) else plain_kind;
                }
            }
            // A function's signature: the rest of its line, less what opens its body.
            const line_text = text[line_start..line_end];
            const tail_start = @min(name_offset + definition.name.len, line_text.len);
            const tail = if (definition.kind == .function) std.mem.trimEnd(u8, line_text[tail_start..], " \t\r{:") else "";
            try entries.append(memory, .{
                .kind = kind,
                .name = qualified_name,
                .name_kinds = name_kinds,
                .tail = try memory.dupe(u8, tail),
                .tail_kinds = if (line_kinds) |all| all[tail_start..][0..tail.len] else null,
                .detail = try std.fmt.allocPrint(memory, "{d}", .{line + 1}),
                .target = .{ .function = 0 },
                .location = .{ .path = owned_path, .line = line, .column = name_offset },
            });
            // The innermost one around the cursor.
            if (definition.start <= cursor and cursor <= definition.end and definition.end - definition.start < preferred_size) {
                preferred = entries.items.len - 1;
                preferred_size = definition.end - definition.start;
            }
        }
        return .{ .arena = arena, .entries = entries.items, .purpose = .go_to, .label = "Find symbol: ", .preferred = preferred };
    }

    pub fn deinit(self: *SymbolList) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        if (self.index) |index| index.release(allocator);
    }

    pub fn count(self: *const SymbolList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const SymbolList, index: usize) []const u8 {
        return self.entries[index].name;
    }

    pub fn score(self: *const SymbolList, index: usize, input: []const u8) ?u32 {
        return fuzzy.score(self.entries[index].name, input);
    }

    /// How wide a row's name and signature are, in characters (for the name column).
    pub fn columns(self: *const SymbolList, index: usize) usize {
        const entry = self.entries[index];
        return kind_columns + entry.name.len + entry.tail.len;
    }

    pub fn accept(self: *const SymbolList, list: *const Minibuffer) minibuffer.Action {
        const index = list.selectedIndex() orelse return .no_match;
        return switch (self.purpose) {
            .add_to_graph => .{ .add_to_graph = self.entries[index].target },
            .go_to => .{ .go_to_symbol = self.entries[index].location },
        };
    }

    /// One row: its kind (faint), its name in its colours with what's typed marked, the
    /// rest of its signature in its colours (cut off at `name_right`), then where it is.
    pub fn drawRow(self: *const SymbolList, renderer: *core.Renderer, font: *const core.Font, index: usize, input: []const u8, left: f32, y: f32, name_right: f32, details_x: f32, right: f32) void {
        const entry = self.entries[index];
        const character_width = font.measureLineWidth("m");
        renderer.drawText(font, entry.kind, left, y, theme.annotation);
        const name_x = left + kind_columns * character_width;
        var matched = [_]bool{false} ** 256;
        fuzzy.markMatches(entry.name, input, &matched);
        drawCode(renderer, font, entry.name, entry.name_kinds, &matched, name_x, y, name_right);
        const tail_x = name_x + @as(f32, @floatFromInt(entry.name.len)) * character_width;
        drawCode(renderer, font, entry.tail, entry.tail_kinds, &.{}, tail_x, y, name_right);
        if (details_x < right) renderer.drawText(font, entry.detail, details_x, y, theme.annotation);
    }
};

/// Monospaced code in its syntax colours (plain without `kinds`), with `matched`
/// characters in the match colour, stopping at `right`.
pub fn drawCode(renderer: *core.Renderer, font: *const core.Font, text: []const u8, kinds: ?[]const syntax.TokenKind, matched: []const bool, x: f32, y: f32, right: f32) void {
    const character_width = font.measureLineWidth("m");
    const fits: usize = @intFromFloat(@max(0, (right - x) / character_width));
    const shown = text[0..@min(text.len, fits)];
    var run_start: usize = 0;
    while (run_start < shown.len) {
        const color = colorAt(kinds, matched, run_start);
        var run_end = run_start + 1;
        while (run_end < shown.len and std.meta.eql(colorAt(kinds, matched, run_end), color)) run_end += 1;
        renderer.drawText(font, shown[run_start..run_end], x + @as(f32, @floatFromInt(run_start)) * character_width, y, color);
        run_start = run_end;
    }
}

fn colorAt(kinds: ?[]const syntax.TokenKind, matched: []const bool, at: usize) core.Color {
    if (at < matched.len and matched[at]) return theme.match;
    const all = kinds orelse return theme.text;
    return colorFor(all[at]);
}

fn uniformKinds(memory: std.mem.Allocator, length: usize, kind: syntax.TokenKind) ![]syntax.TokenKind {
    const kinds = try memory.alloc(syntax.TokenKind, length);
    @memset(kinds, kind);
    return kinds;
}

fn lineText(file: code_index.File, line: usize) []const u8 {
    const start = file.line_starts[line];
    const end = if (line + 1 < file.line_starts.len) file.line_starts[line + 1] - 1 else file.text.len;
    return file.text[start..@max(start, end)];
}

/// Whether what a constant is set to is a type: Zig's `= struct {`, `= enum(u8) {`, ...
fn isTypeValue(after_name: []const u8) bool {
    var rest = std.mem.trimStart(u8, after_name, " \t");
    if (!std.mem.startsWith(u8, rest, "=")) return false;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    for ([_][]const u8{ "packed ", "extern " }) |prefix| {
        if (std.mem.startsWith(u8, rest, prefix)) rest = rest[prefix.len..];
    }
    for ([_][]const u8{ "struct", "enum", "union", "opaque", "error{", "error {" }) |keyword| {
        if (std.mem.startsWith(u8, rest, keyword)) return true;
    }
    return false;
}

test "a constant set to a struct, enum or union is a type" {
    try std.testing.expect(isTypeValue(" = struct {"));
    try std.testing.expect(isTypeValue(" = packed struct(u8) {"));
    try std.testing.expect(isTypeValue(" = union(enum) {"));
    try std.testing.expect(!isTypeValue(" = 11;"));
    try std.testing.expect(!isTypeValue(": usize = 0;"));
}

/// Where a symbol of the index is: its file's full path, its line, and its name's place
/// on the line (or the line's start, if the name isn't on it).
fn locationIn(memory: std.mem.Allocator, index: *const code_index.Index, file: code_index.File, line: usize, name_text: []const u8) !Location {
    return .{
        .path = try std.fmt.allocPrint(memory, "{s}/{s}", .{ index.root, file.path }),
        .line = line,
        .column = std.mem.indexOf(u8, lineText(file, line), name_text) orelse 0,
    };
}

fn baseName(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
}
