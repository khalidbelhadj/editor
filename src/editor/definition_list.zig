//! A minibuffer source listing where a name might be defined, when M-. can't tell which
//! of a few it is: each one's line, in its syntax colours, and where it is. Typing
//! fuzzy-filters them (by the line or the file). The most likely is first.
//!
//!   pub fn draw(self: *Widget) void {        src/widget.zig:12
//!   pub fn draw(self: *Panel) void {         src/panel.zig:40

const std = @import("std");
const core = @import("core");
const fuzzy = @import("fuzzy.zig");
const syntax = @import("syntax.zig");
const theme = @import("theme.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const drawCode = @import("symbol_list.zig").drawCode;
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const definitions = @import("definitions.zig");

/// One row of the list: one place the name might be defined, with its line ready to
/// draw in colour and where to jump to if it's picked.
pub const Entry = struct {
    /// The definition's line, trimmed, and each byte's colour (null without a grammar).
    name: []const u8,
    name_kinds: ?[]const syntax.TokenKind,
    /// Where it is, from the project's top: "src/widget.zig:12".
    detail: []const u8,
    /// Where to go.
    path: []const u8,
    position: usize,
};

/// The list M-. opens in the minibuffer when it finds several places a name might be
/// defined: one of the minibuffer's sources (`Minibuffer.Source.definition_list`), made
/// fresh by the editor each time and gone when the minibuffer closes.
///
/// It holds the name being looked for and one `Entry` per place, all copied into its own
/// arena. Picking one jumps there.
pub const DefinitionList = struct {
    arena: std.heap.ArenaAllocator,
    /// The name being looked for, for the prompt.
    symbol: []const u8,
    entries: []const Entry,

    /// Copies what it needs from `locations`, which can go once this returns.
    pub fn init(allocator: std.mem.Allocator, symbol: []const u8, locations: []const definitions.Location, project_root: []const u8) !DefinitionList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        const entries = try memory.alloc(Entry, locations.len);
        for (locations, entries) |location, *entry| {
            const relative = if (std.mem.startsWith(u8, location.path, project_root) and location.path.len > project_root.len)
                std.mem.trimStart(u8, location.path[project_root.len..], "/")
            else
                location.path;
            const line_text = try memory.dupe(u8, location.line_text);
            entry.* = .{
                .name = line_text,
                // Coloured as its file's language, from its line alone (a line cut short,
                // like "pub fn run(", still colours as far as it goes).
                .name_kinds = highlightText(memory, syntax.Language.forPath(location.path), line_text),
                .detail = try std.fmt.allocPrint(memory, "{s}:{d}", .{ relative, location.line + 1 }),
                .path = try memory.dupe(u8, location.path),
                .position = location.position,
            };
        }
        return .{ .arena = arena, .symbol = try memory.dupe(u8, symbol), .entries = entries };
    }

    pub fn deinit(self: *DefinitionList) void {
        self.arena.deinit();
    }

    pub fn count(self: *const DefinitionList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const DefinitionList, index: usize) []const u8 {
        return self.entries[index].name;
    }

    /// The line or the file, whichever matches better. With nothing typed, they keep
    /// their order (the most likely first).
    pub fn score(self: *const DefinitionList, index: usize, input: []const u8) ?u32 {
        const entry = self.entries[index];
        const by_line = fuzzy.score(entry.name, input);
        const by_file = fuzzy.score(entry.detail, input);
        if (by_line == null and by_file == null) return null;
        return @max(by_line orelse 0, by_file orelse 0);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn promptLabel(self: *const DefinitionList, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "Where {s} is defined: ", .{self.symbol}) catch "Definition: ";
    }

    /// One row: the line in its colours, with what's typed marked (cut off at
    /// `name_right`), then where it is, shortened to fit.
    pub fn drawRow(self: *const DefinitionList, renderer: *core.Renderer, font: *const core.Font, index: usize, input: []const u8, left: f32, y: f32, name_right: f32, details_x: f32, right: f32) void {
        const entry = self.entries[index];
        var matched = [_]bool{false} ** 512;
        fuzzy.markMatches(entry.name[0..@min(entry.name.len, matched.len)], input, &matched);
        drawCode(renderer, font, entry.name, entry.name_kinds, &matched, left, y, name_right);
        var detail_buffer: [1024]u8 = undefined;
        renderer.drawText(font, core.fitPath(&detail_buffer, entry.detail, font, @max(0, right - details_x)), details_x, y, theme.annotation);
    }

    pub fn accept(self: *const DefinitionList, list: *const Minibuffer) minibuffer.Action {
        const index = list.selectedIndex() orelse return .no_match;
        return .{ .go_to_definition = .{ .path = self.entries[index].path, .position = self.entries[index].position } };
    }
};
