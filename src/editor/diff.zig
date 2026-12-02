//! Comparing two files line by line, with the Myers algorithm (what git uses by default).
//! The result is a list of blocks covering both files from top to bottom: lines that are
//! the same on both sides, and lines that were deleted, inserted or changed.

const std = @import("std");

/// What a `Block` of lines is: the same on both sides, or deleted, inserted or changed.
pub const BlockKind = enum {
    /// The same lines on both sides.
    equal,
    /// Lines only on the left (the right side's range is empty: where they used to be).
    deleted,
    /// Lines only on the right (the left side's range is empty: where they go).
    inserted,
    /// Lines on the left replaced by different lines on the right.
    changed,
};

/// A run of lines: [left_start, left_end) on the left and [right_start, right_end) on the
/// right. One side can be empty (start == end), marking a position between two lines.
pub const Block = struct {
    kind: BlockKind,
    left_start: usize,
    left_end: usize,
    right_start: usize,
    right_end: usize,
};

/// Splits text into lines (without their line breaks). Text ending in a line break has
/// an empty last line, the same way the editor's buffers count lines.
pub fn splitLines(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, '\n');
    while (parts.next()) |line| try lines.append(allocator, std.mem.trimEnd(u8, line, "\r"));
    return lines.toOwnedSlice(allocator);
}

/// Compares the lines and returns the blocks, in order. The caller frees the slice.
pub fn diffLines(allocator: std.mem.Allocator, left: []const []const u8, right: []const []const u8) ![]Block {
    // Lines the same at the start and end are matched straight away; only the middle
    // needs the real search, which keeps it fast for the usual small change in a big file.
    var prefix: usize = 0;
    while (prefix < left.len and prefix < right.len and std.mem.eql(u8, left[prefix], right[prefix])) prefix += 1;
    var suffix: usize = 0;
    while (suffix < left.len - prefix and suffix < right.len - prefix and
        std.mem.eql(u8, left[left.len - 1 - suffix], right[right.len - 1 - suffix])) suffix += 1;

    const operations = try shortestEditScript(allocator, left[prefix .. left.len - suffix], right[prefix .. right.len - suffix]);
    defer allocator.free(operations);

    var blocks: std.ArrayList(Block) = .empty;
    errdefer blocks.deinit(allocator);
    if (prefix > 0) try blocks.append(allocator, .{ .kind = .equal, .left_start = 0, .left_end = prefix, .right_start = 0, .right_end = prefix });

    // Walk the operations, grouping runs: matching lines make an equal block, and the
    // deletions and insertions between two matches make one deleted, inserted or changed block.
    var left_line = prefix;
    var right_line = prefix;
    var index: usize = 0;
    while (index < operations.len) {
        const block_left_start = left_line;
        const block_right_start = right_line;
        if (operations[index] == .keep) {
            while (index < operations.len and operations[index] == .keep) : (index += 1) {
                left_line += 1;
                right_line += 1;
            }
            try blocks.append(allocator, .{ .kind = .equal, .left_start = block_left_start, .left_end = left_line, .right_start = block_right_start, .right_end = right_line });
        } else {
            while (index < operations.len and operations[index] != .keep) : (index += 1) {
                switch (operations[index]) {
                    .delete => left_line += 1,
                    .insert => right_line += 1,
                    .keep => unreachable,
                }
            }
            const deleted_any = left_line > block_left_start;
            const inserted_any = right_line > block_right_start;
            const kind: BlockKind = if (deleted_any and inserted_any) .changed else if (deleted_any) .deleted else .inserted;
            try blocks.append(allocator, .{ .kind = kind, .left_start = block_left_start, .left_end = left_line, .right_start = block_right_start, .right_end = right_line });
        }
    }

    if (suffix > 0) try blocks.append(allocator, .{ .kind = .equal, .left_start = left_line, .left_end = left.len, .right_start = right_line, .right_end = right.len });
    return blocks.toOwnedSlice(allocator);
}

/// One step of the edit script `shortestEditScript` returns: keep a line that matches on
/// both sides, delete a left line, or insert a right line. Grouped into `Block`s above.
const Operation = enum { keep, delete, insert };

/// The Myers algorithm: the fewest deletions and insertions that turn `left` into `right`.
///
/// Picture a grid with the left lines across and the right lines down. Moving right deletes
/// a left line, moving down inserts a right line, and where two lines match you can move
/// diagonally for free. The algorithm finds the path from the top-left to the bottom-right
/// corner with the fewest non-diagonal steps: for d = 0, 1, 2, ... it records how far along
/// each diagonal a path with d edits can get, until one reaches the corner. Then it walks
/// back through those records to read off the path.
fn shortestEditScript(allocator: std.mem.Allocator, left: []const []const u8, right: []const []const u8) ![]Operation {
    const n: isize = @intCast(left.len);
    const m: isize = @intCast(right.len);
    const max = n + m;
    if (max == 0) return allocator.alloc(Operation, 0);

    // furthest[k + max]: the furthest x reached on diagonal k (k = x - y).
    const width: usize = @intCast(2 * max + 2);
    const furthest = try allocator.alloc(isize, width);
    defer allocator.free(furthest);
    @memset(furthest, 0);

    // A copy of `furthest` before each round d, for walking back.
    var history: std.ArrayList([]isize) = .empty;
    defer {
        for (history.items) |saved| allocator.free(saved);
        history.deinit(allocator);
    }

    var found_at: isize = -1;
    var d: isize = 0;
    search: while (d <= max) : (d += 1) {
        try history.append(allocator, try allocator.dupe(isize, furthest));
        var k: isize = -d;
        while (k <= d) : (k += 2) {
            const index: usize = @intCast(k + max);
            // Come from the diagonal above (an insertion) or the left (a deletion),
            // whichever got further.
            var x: isize = if (k == -d or (k != d and furthest[index - 1] < furthest[index + 1]))
                furthest[index + 1]
            else
                furthest[index - 1] + 1;
            var y = x - k;
            // Then slide down the diagonal over matching lines.
            while (x < n and y < m and std.mem.eql(u8, left[@intCast(x)], right[@intCast(y)])) {
                x += 1;
                y += 1;
            }
            furthest[index] = x;
            if (x >= n and y >= m) {
                found_at = d;
                break :search;
            }
        }
    }

    // Walk back from the corner, collecting operations in reverse.
    var reversed: std.ArrayList(Operation) = .empty;
    defer reversed.deinit(allocator);
    var x = n;
    var y = m;
    d = found_at;
    while (d > 0) : (d -= 1) {
        const saved = history.items[@intCast(d)];
        const k = x - y;
        const index: usize = @intCast(k + max);
        const came_from_above = k == -d or (k != d and saved[index - 1] < saved[index + 1]);
        const previous_k = if (came_from_above) k + 1 else k - 1;
        const previous_x = saved[@intCast(previous_k + max)];
        const previous_y = previous_x - previous_k;
        // The matching lines slid over after the edit (back to just after the edit itself).
        while (x > previous_x and y > previous_y) {
            try reversed.append(allocator, .keep);
            x -= 1;
            y -= 1;
        }
        try reversed.append(allocator, if (came_from_above) .insert else .delete);
        x = previous_x;
        y = previous_y;
    }
    // Whatever's left at the start matched from the beginning.
    while (x > 0 and y > 0) {
        try reversed.append(allocator, .keep);
        x -= 1;
        y -= 1;
    }

    const operations = try reversed.toOwnedSlice(allocator);
    std.mem.reverse(Operation, operations);
    return operations;
}

// ---- Tests ----

fn expectBlocks(left_text: []const u8, right_text: []const u8, expected: []const Block) !void {
    const allocator = std.testing.allocator;
    const left = try splitLines(allocator, left_text);
    defer allocator.free(left);
    const right = try splitLines(allocator, right_text);
    defer allocator.free(right);
    const blocks = try diffLines(allocator, left, right);
    defer allocator.free(blocks);
    try std.testing.expectEqualSlices(Block, expected, blocks);
}

test "identical files are one equal block" {
    try expectBlocks("a\nb\nc", "a\nb\nc", &.{.{ .kind = .equal, .left_start = 0, .left_end = 3, .right_start = 0, .right_end = 3 }});
}

test "a deleted line" {
    try expectBlocks("a\nb\nc", "a\nc", &.{
        .{ .kind = .equal, .left_start = 0, .left_end = 1, .right_start = 0, .right_end = 1 },
        .{ .kind = .deleted, .left_start = 1, .left_end = 2, .right_start = 1, .right_end = 1 },
        .{ .kind = .equal, .left_start = 2, .left_end = 3, .right_start = 1, .right_end = 2 },
    });
}

test "an inserted line" {
    try expectBlocks("a\nc", "a\nb\nc", &.{
        .{ .kind = .equal, .left_start = 0, .left_end = 1, .right_start = 0, .right_end = 1 },
        .{ .kind = .inserted, .left_start = 1, .left_end = 1, .right_start = 1, .right_end = 2 },
        .{ .kind = .equal, .left_start = 1, .left_end = 2, .right_start = 2, .right_end = 3 },
    });
}

test "a changed line, and changes in the middle of a longer file" {
    try expectBlocks("a\nb\nc\nd\ne", "a\nB\nc\nd\nE\nf", &.{
        .{ .kind = .equal, .left_start = 0, .left_end = 1, .right_start = 0, .right_end = 1 },
        .{ .kind = .changed, .left_start = 1, .left_end = 2, .right_start = 1, .right_end = 2 },
        .{ .kind = .equal, .left_start = 2, .left_end = 4, .right_start = 2, .right_end = 4 },
        .{ .kind = .changed, .left_start = 4, .left_end = 5, .right_start = 4, .right_end = 6 },
    });
}

test "blocks cover both files completely" {
    const allocator = std.testing.allocator;
    const left = try splitLines(allocator, "x\na\nb\ny\nc\nd\nz");
    defer allocator.free(left);
    const right = try splitLines(allocator, "a\nq\nb\nc\nr\ns\nd");
    defer allocator.free(right);
    const blocks = try diffLines(allocator, left, right);
    defer allocator.free(blocks);
    var left_line: usize = 0;
    var right_line: usize = 0;
    for (blocks) |block| {
        try std.testing.expectEqual(left_line, block.left_start);
        try std.testing.expectEqual(right_line, block.right_start);
        if (block.kind == .equal) {
            for (left[block.left_start..block.left_end], right[block.right_start..block.right_end]) |a, b| try std.testing.expectEqualStrings(a, b);
        }
        left_line = block.left_end;
        right_line = block.right_end;
    }
    try std.testing.expectEqual(left.len, left_line);
    try std.testing.expectEqual(right.len, right_line);
}
