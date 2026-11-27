//! Fuzzy matching: does "sast" match "src/ast.rs"? Each typed character must appear in
//! the text in the same order (ignoring case), with anything in between. Matches get a
//! score so the best ones can be listed first.

const std = @import("std");

/// Score bonuses. Higher totals are listed first.
const bonus_per_matched_character = 1;
/// The character right after the previous match: "ast" in "ast.rs" beats "a_s_t".
const bonus_consecutive = 8;
/// The start of a word: after "/", "_", "-", "." or a space, or at the very start.
const bonus_word_start = 12;
/// In the file's own name rather than its folders: "main" prefers "src/main.zig"
/// over "main_stuff/other.zig".
const bonus_in_file_name = 4;

/// The query's score against `text`, or null if it doesn't match. An empty query matches
/// everything with a score of 0.
pub fn score(text: []const u8, query: []const u8) ?u32 {
    var total: u32 = 0;
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| total += scoreWord(text, word, null) orelse return null;
    return total;
}

/// Whether the query matches at all, without working out a score.
pub fn matches(text: []const u8, query: []const u8) bool {
    return score(text, query) != null;
}

/// Marks which characters of `text` the query matched (for highlighting them):
/// `matched[i]` becomes true for each matched position i below `matched.len`.
pub fn markMatches(text: []const u8, query: []const u8, matched: []bool) void {
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| _ = scoreWord(text, word, matched);
}

/// Scores one word. If `matched` is given, marks the positions it used.
fn scoreWord(text: []const u8, word: []const u8, matched: ?[]bool) ?u32 {
    var positions_buffer: [256]usize = undefined;
    if (word.len > positions_buffer.len) return null;
    const positions = positions_buffer[0..word.len];
    if (!findPositions(text, word, positions)) return null;

    const file_name_start = if (std.mem.lastIndexOfScalar(u8, text, '/')) |slash| slash + 1 else 0;
    var total: u32 = 0;
    for (positions, 0..) |position, index| {
        total += bonus_per_matched_character;
        if (index > 0 and positions[index - 1] + 1 == position) total += bonus_consecutive;
        if (isWordStart(text, position)) total += bonus_word_start;
        if (position >= file_name_start) total += bonus_in_file_name;
        if (matched) |marks| {
            if (position < marks.len) marks[position] = true;
        }
    }
    return total;
}

/// Where each of the word's characters matches in `text`. Prefers the word appearing
/// whole ("re" in "directory"), at the start of a word if it does somewhere; otherwise
/// takes each character at its first possible place. Returns false if it doesn't match.
fn findPositions(text: []const u8, word: []const u8, positions: []usize) bool {
    if (wholeWordStart(text, word)) |start| {
        for (positions, 0..) |*position, index| position.* = start + index;
        return true;
    }
    var text_index: usize = 0;
    for (word, positions) |query_character, *position| {
        while (text_index < text.len and std.ascii.toLower(text[text_index]) != std.ascii.toLower(query_character)) {
            text_index += 1;
        }
        if (text_index == text.len) return false; // ran out of text: no match
        position.* = text_index;
        text_index += 1;
    }
    return true;
}

/// Where `word` appears whole in `text` (ignoring case): the first place it starts a word,
/// or else the first place at all. Null if it doesn't appear whole.
fn wholeWordStart(text: []const u8, word: []const u8) ?usize {
    if (word.len == 0 or word.len > text.len) return null;
    var first_start: ?usize = null;
    for (0..text.len - word.len + 1) |start| {
        if (!std.ascii.startsWithIgnoreCase(text[start..], word)) continue;
        if (isWordStart(text, start)) return start;
        if (first_start == null) first_start = start;
    }
    return first_start;
}

fn isWordStart(text: []const u8, index: usize) bool {
    if (index == 0) return true;
    const before = text[index - 1];
    // A separator before it...
    if (before == '/' or before == '_' or before == '-' or before == '.' or before == ' ') return true;
    // ...or a capital letter after a small one, as in camelCase.
    const is_capital = std.ascii.isUpper(text[index]);
    const after_small = std.ascii.isLower(before);
    return is_capital and after_small;
}

test "matches characters in order, ignoring case" {
    try std.testing.expect(score("src/ast.rs", "sast") != null);
    try std.testing.expect(score("src/ast.rs", "SAST") != null);
    try std.testing.expect(score("src/ast.rs", "tsa") == null);
    try std.testing.expectEqual(@as(?u32, 0), score("anything", ""));
}

test "words in any order" {
    try std.testing.expect(score("src/ast.rs", "ast src") != null);
    try std.testing.expect(score("src/ast.rs", "ast lib") == null);
}

test "marks the matched characters" {
    var matched = [_]bool{false} ** 10;
    markMatches("src/ast.rs", "sast", &matched);
    // s(0) a(4) s(5) t(6)
    const expected = [_]bool{ true, false, false, false, true, true, true, false, false, false };
    try std.testing.expectEqualSlices(bool, &expected, &matched);
}

test "prefers the word appearing whole" {
    var matched = [_]bool{false} ** 24;
    markMatches("src/editor/directory.zig", "re", &matched);
    // "re" in "directory" (positions 13 and 14), not the r of "src" and the e of "editor".
    try std.testing.expect(matched[13] and matched[14]);
    try std.testing.expect(!matched[1] and !matched[4]);
}

test "better matches score higher" {
    // Consecutive, at a word start, in the file name.
    try std.testing.expect(score("src/ast.rs", "ast").? > score("src/fast_parser.rs", "ast").?);
    try std.testing.expect(score("src/main.zig", "main").? > score("main_stuff/other.zig", "main").?);
}

test "camelCase counts as a word start" {
    try std.testing.expect(isWordStart("drawText", 4));
    try std.testing.expect(!isWordStart("drawtext", 4));
}
