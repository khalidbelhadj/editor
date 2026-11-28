//! A minibuffer source listing the project's functions and types (from the code index),
//! for adding one to the graph (+ in the graph view). Each row says what it is, then its
//! name and (for a function) the rest of its signature, in their syntax colours. Typing
//! fuzzy-filters by name.
//!
//!   method     Editor.goToDefinition(self: *Editor) !void          editor.zig:1043
//!   struct     TextView                                             text_view.zig:28
//!   function   suggestSearchDirectory(path: []const u8) []const u8  files_under.zig:25

const std = @import("std");
const kit = @import("kit");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const code_index = @import("code_index.zig");
const syntax = @import("syntax.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const theme = @import("theme.zig");
const colorFor = @import("text_view.zig").colorFor;

/// What a row adds to the graph.
pub const Target = union(enum) {
    function: usize,
    container: usize,
};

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
};

/// The widest kind ("function"), plus a gap: the names start after it.
pub const kind_columns = 11;

pub const SymbolList = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    pub fn init(allocator: std.mem.Allocator, index: *const code_index.Index) !SymbolList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        // Every signature's tail in one snippet, highlighted in one go: "fn f(...) T {}".
        var snippet: std.ArrayList(u8) = .empty;
        var tail_starts: std.ArrayList(usize) = .empty;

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
            });
            try tail_starts.append(memory, 0);
        }
        for (index.functions.items, 0..) |function, function_id| {
            const file = index.files.items[function.file];
            const type_name = index.typeNameOf(function_id);
            const qualified_name = if (type_name) |owner| try std.fmt.allocPrint(memory, "{s}.{s}", .{ owner, function.name }) else function.name;
            const name_kinds = try memory.alloc(syntax.TokenKind, qualified_name.len);
            const dot = if (type_name) |owner| owner.len else 0;
            for (name_kinds, 0..) |*kind, at| kind.* = if (at < dot) .type else if (at == dot and type_name != null) .plain else .function_name;
            // The declaration's line, from the name's "(" on, less the " {" at its end.
            const line = lineText(file, function.first_line);
            const tail = if (std.mem.indexOf(u8, line, function.name)) |at| tail: {
                const after = line[at + function.name.len ..];
                break :tail std.mem.trimEnd(u8, std.mem.trimEnd(u8, after, " \t\r"), "{ ");
            } else "";
            try tail_starts.append(memory, snippet.items.len + "fn f".len);
            try snippet.appendSlice(memory, "fn f");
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
            });
        }
        if (highlightText(memory, .zig, snippet.items)) |all| {
            for (entries.items, tail_starts.items) |*entry, start| {
                if (entry.tail.len > 0) entry.tail_kinds = all[start..][0..entry.tail.len];
            }
        }
        return .{ .arena = arena, .entries = entries.items };
    }

    pub fn deinit(self: *SymbolList) void {
        self.arena.deinit();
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
        return .{ .add_to_graph = self.entries[index].target };
    }

    /// One row: its kind (faint), its name in its colours with what's typed marked, the
    /// rest of its signature in its colours (cut off at `name_right`), then where it is.
    pub fn drawRow(self: *const SymbolList, renderer: *kit.Renderer, font: *const kit.Font, index: usize, input: []const u8, left: f32, y: f32, name_right: f32, details_x: f32, right: f32) void {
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
fn drawCode(renderer: *kit.Renderer, font: *const kit.Font, text: []const u8, kinds: ?[]const syntax.TokenKind, matched: []const bool, x: f32, y: f32, right: f32) void {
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

fn colorAt(kinds: ?[]const syntax.TokenKind, matched: []const bool, at: usize) kit.Color {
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

fn baseName(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
}
