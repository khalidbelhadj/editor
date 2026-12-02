//! A regular expression to search with, like Swiper's: `bonus_\w+`, `fn (draw|open)`.
//! Uses the C library's regex engine (regcomp / regexec), in macOS's enhanced mode,
//! which adds \d, \w, \s, \b and friends to POSIX extended regexes. Everything goes
//! through this file, so another engine could replace it later.
//!
//! Smart case, like Emacs: all lowercase ignores case; any capital letter makes it
//! case-sensitive ("foo" finds "Foo", "Foo" doesn't find "foo").

const std = @import("std");
const core = @import("core");
const c = core.c;

/// Where a pattern matched in a text: byte offsets, end exclusive.
pub const Match = struct { start: usize, end: usize };

/// One compiled regex, ready to search texts with (`find`, `findAll`); free it with
/// `deinit`. Whoever compiles it owns it: the line search keeps one for what's typed, and
/// a loaded grammar keeps one per (#match? ...) check in its queries.
pub const Pattern = struct {
    regex: c.regex_t,

    /// Fails with `error.InvalidPattern` for a malformed regex (like an unclosed "(").
    pub fn compile(allocator: std.mem.Allocator, source: []const u8) !Pattern {
        return compileWithCase(allocator, source, !hasUppercase(source));
    }

    /// Always case-sensitive (no smart case), for patterns written by programs rather
    /// than typed, like a grammar's (#match? ...) checks.
    pub fn compileExact(allocator: std.mem.Allocator, source: []const u8) !Pattern {
        return compileWithCase(allocator, source, false);
    }

    fn compileWithCase(allocator: std.mem.Allocator, source: []const u8, ignore_case: bool) !Pattern {
        const source_z = try allocator.dupeZ(u8, source);
        defer allocator.free(source_z);
        var flags: c_int = c.REG_EXTENDED | c.REG_ENHANCED;
        if (ignore_case) flags |= c.REG_ICASE;
        var self: Pattern = undefined;
        if (c.regcomp(&self.regex, source_z.ptr, flags) != 0) return error.InvalidPattern;
        return self;
    }

    pub fn deinit(self: *Pattern) void {
        c.regfree(&self.regex);
    }

    /// The first match in `text` starting at or after `from`, or null. `text` needn't
    /// end in a zero byte: its start and end are passed to the engine directly.
    pub fn find(self: *const Pattern, text: []const u8, from: usize) ?Match {
        if (from > text.len) return null;
        var matches: [1]c.regmatch_t = undefined;
        matches[0].rm_so = @intCast(from);
        matches[0].rm_eo = @intCast(text.len);
        // Searching from partway along: "^" mustn't match there.
        var flags: c_int = c.REG_STARTEND;
        if (from > 0) flags |= c.REG_NOTBOL;
        // A zero-length slice can point anywhere; the engine still wants a real address.
        const pointer: [*c]const u8 = if (text.len > 0) text.ptr else "";
        if (c.regexec(&self.regex, pointer, 1, &matches, flags) != 0) return null;
        return .{ .start = @intCast(matches[0].rm_so), .end = @intCast(matches[0].rm_eo) };
    }

    /// Every match in `text`, in order, calling `onMatch(context, match)` for each.
    /// Empty matches (like "x*" between letters) are skipped, so it always moves on.
    pub fn findAll(self: *const Pattern, text: []const u8, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) void) void {
        var from: usize = 0;
        while (self.find(text, from)) |match| {
            if (match.end > match.start) onMatch(context, match);
            from = if (match.end > match.start) match.end else match.end + 1;
            if (from > text.len) break;
        }
    }
};

/// Turns literal text (say, a selected region) into a pattern that matches exactly it,
/// by putting a backslash before every character a regex treats specially.
pub fn escape(buffer: []u8, text: []const u8) []const u8 {
    var length: usize = 0;
    for (text) |character| {
        const is_special = std.mem.indexOfScalar(u8, "\\^$.|?*+()[]{}", character) != null;
        const needed: usize = if (is_special) 2 else 1;
        if (length + needed > buffer.len) break;
        if (is_special) {
            buffer[length] = '\\';
            length += 1;
        }
        buffer[length] = character;
        length += 1;
    }
    return buffer[0..length];
}

fn hasUppercase(text: []const u8) bool {
    var previous_was_backslash = false;
    for (text) |character| {
        // "\W", "\S", "\D" are classes, not capital letters.
        if (std.ascii.isUpper(character) and !previous_was_backslash) return true;
        previous_was_backslash = character == '\\' and !previous_was_backslash;
    }
    return false;
}

// ---- Tests ----

fn expectFind(pattern_source: []const u8, text: []const u8, expected: ?Match) !void {
    var pattern = try Pattern.compile(std.testing.allocator, pattern_source);
    defer pattern.deinit();
    try std.testing.expectEqual(expected, pattern.find(text, 0));
}

test "finds matches with regex features and smart case" {
    try expectFind("bonus_\\w+", "const bonus_word_start = 12;", .{ .start = 6, .end = 22 });
    try expectFind("fn (draw|open)", "pub fn open(a)", .{ .start = 4, .end = 11 });
    try expectFind("\\d+", "line 42", .{ .start = 5, .end = 7 });
    try expectFind("foo", "a Foo", .{ .start = 2, .end = 5 }); // lowercase: any case
    try expectFind("Foo", "a foo", null); // a capital: exact case
    try expectFind("\\W", "ab-c", .{ .start = 2, .end = 3 }); // \W isn't a capital
    try expectFind("\\bword\\b", "words word", .{ .start = 6, .end = 10 }); // whole words
}

test "searches from partway along, and ^ only at the start" {
    var pattern = try Pattern.compile(std.testing.allocator, "ab");
    defer pattern.deinit();
    try std.testing.expectEqual(Match{ .start = 3, .end = 5 }, pattern.find("ab ab", 1).?);
    var anchored = try Pattern.compile(std.testing.allocator, "^ab");
    defer anchored.deinit();
    try std.testing.expectEqual(null, anchored.find("ab ab", 1));
}

test "invalid patterns, and escaping literal text" {
    try std.testing.expectError(error.InvalidPattern, Pattern.compile(std.testing.allocator, "(unclosed"));
    var buffer: [64]u8 = undefined;
    const escaped = escape(&buffer, "a.b(c)");
    try std.testing.expectEqualStrings("a\\.b\\(c\\)", escaped);
    try expectFind(escaped, "xa.b(c)", .{ .start = 1, .end = 7 });
}
