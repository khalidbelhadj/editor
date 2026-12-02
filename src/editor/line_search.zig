//! A minibuffer source for searching the open file, like Emacs's Swiper: every line that
//! matches what you type (a regex, see pattern.zig) is listed, and the file shows the
//! selected one. C-s / C-r (or C-n / C-p) move between matches, RET stays at the match,
//! C-g goes back to where the search started.
//!
//!   3/14   Search: bonus_
//!     19   const bonus_per_matched_character = 1;
//!     21   const bonus_consecutive = 8;

const std = @import("std");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const pattern_module = @import("pattern.zig");
const Pattern = pattern_module.Pattern;
const Match = pattern_module.Match;
const syntax = @import("syntax.zig");

/// One search through the open file's lines, open in the minibuffer (C-s, or M-s . for
/// the word under the cursor): one of the minibuffer's sources
/// (`Minibuffer.Source.line_search`), made fresh each time and gone when it closes.
///
/// It holds its own copy of the file's text split into lines (with their colours), the
/// compiled regex for what's typed, and where the cursor and scroll were when it began,
/// so C-g can put the file back. The editor shows the selected match in the file as you go.
pub const LineSearch = struct {
    allocator: std.mem.Allocator,
    /// A copy of the file's text when the search started (the file can't change while
    /// the minibuffer has the focus), split into lines.
    text: []u8,
    lines: []const []const u8,
    /// Where each line starts in the text, to turn a match into a position in the file.
    line_starts: []usize,
    /// The cursor's position when the search started, and its line: C-g goes back there,
    /// and the first match shown is the first one from there on.
    start_position: usize,
    start_line: usize,
    /// Where the view was scrolled to when the search started, for C-g to go back to.
    start_scroll: f32 = 0,
    /// The file being searched, to put back as it was afterwards.
    text_view: ?*@import("text_view.zig").TextView = null,
    /// Each byte's colour, so the listed lines are syntax-coloured like the file (null
    /// without a grammar). Owned.
    kinds: ?[]syntax.TokenKind = null,
    /// The search, compiled; null while the input is empty (every line matches) or isn't
    /// a valid regex yet (like "(" while typing "(foo)").
    pattern: ?Pattern = null,
    is_invalid: bool = false,

    pub fn init(allocator: std.mem.Allocator, text: []const u8, cursor: usize) !LineSearch {
        const owned_text = try allocator.dupe(u8, text);
        errdefer allocator.free(owned_text);
        var lines: std.ArrayList([]const u8) = .empty;
        errdefer lines.deinit(allocator);
        var line_starts: std.ArrayList(usize) = .empty;
        errdefer line_starts.deinit(allocator);
        var start: usize = 0;
        var start_line: usize = 0;
        while (true) {
            const end = std.mem.indexOfScalarPos(u8, owned_text, start, '\n') orelse owned_text.len;
            if (cursor >= start) start_line = lines.items.len;
            try lines.append(allocator, owned_text[start..end]);
            try line_starts.append(allocator, start);
            if (end == owned_text.len) break;
            start = end + 1;
        }
        return .{
            .allocator = allocator,
            .text = owned_text,
            .lines = try lines.toOwnedSlice(allocator),
            .line_starts = try line_starts.toOwnedSlice(allocator),
            .start_position = cursor,
            .start_line = start_line,
        };
    }

    pub fn deinit(self: *LineSearch) void {
        if (self.pattern) |*pattern| pattern.deinit();
        if (self.kinds) |kinds| self.allocator.free(kinds);
        self.allocator.free(self.lines);
        self.allocator.free(self.line_starts);
        self.allocator.free(self.text);
    }

    pub fn label(_: *const LineSearch) []const u8 {
        return "Search: ";
    }

    /// Compiles what's typed, before the list is filtered with it.
    pub fn prepare(self: *LineSearch, query: []const u8) void {
        if (self.pattern) |*pattern| pattern.deinit();
        self.pattern = null;
        self.is_invalid = false;
        if (query.len == 0) return;
        self.pattern = Pattern.compile(self.allocator, query) catch {
            self.is_invalid = true;
            return;
        };
    }

    /// Whether a line is in the list: it matches, or nothing is typed (every line is).
    /// An invalid regex lists nothing until it's fixed.
    pub fn lineMatches(self: *const LineSearch, line_index: usize) bool {
        if (self.is_invalid) return false;
        const pattern = self.pattern orelse return true;
        return pattern.find(self.lines[line_index], 0) != null;
    }

    /// The first match on a line (null when nothing is typed).
    pub fn firstMatch(self: *const LineSearch, line_index: usize) ?Match {
        const pattern = self.pattern orelse return null;
        return pattern.find(self.lines[line_index], 0);
    }

    /// Where line `line_index` starts in the file.
    pub fn lineStart(self: *const LineSearch, line_index: usize) usize {
        return self.line_starts[line_index];
    }

    /// RET: go to the match on the selected line (its end, like Emacs's isearch), or to
    /// the line's start when nothing is typed.
    pub fn accept(self: *const LineSearch, list: *const Minibuffer) minibuffer.Action {
        const line_index = list.selectedIndex() orelse return .no_match;
        const start = self.lineStart(line_index);
        const match = self.firstMatch(line_index) orelse return .{ .go_to_position = start };
        return .{ .go_to_position = start + match.end };
    }
};

test "splits lines, finds the cursor's line, and filters by regex" {
    var search = try LineSearch.init(std.testing.allocator, "one\ntwo 2\nthree 3", 6);
    defer search.deinit();
    try std.testing.expectEqual(3, search.lines.len);
    try std.testing.expectEqual(1, search.start_line);
    try std.testing.expectEqual(4, search.lineStart(1));

    search.prepare("\\d");
    try std.testing.expect(!search.lineMatches(0));
    try std.testing.expect(search.lineMatches(1));
    try std.testing.expectEqual(pattern_module.Match{ .start = 4, .end = 5 }, search.firstMatch(1).?);

    search.prepare("(");
    try std.testing.expect(search.is_invalid);
    try std.testing.expect(!search.lineMatches(1));
}
