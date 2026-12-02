//! A file's git changes, for marks at the left edge, before the line numbers: what's added (green),
//! changed (blue), and where lines were removed (a red tick between two lines). They
//! compare the text as it is now, saved or not, with the file's staged copy (git's
//! index), so they show what `git diff` would: the same as "Unstaged" in git status.
//! Staged changes don't show; once a change is staged (git add), its marks go.
//!
//! The editor fetches the staged copy (git show :./file) the first time the file's drawn,
//! and again when its window comes back to the front (after a git add in a terminal).
//! The marks are worked out again after each edit, from the copy it has.

const std = @import("std");
const diff = @import("diff.zig");
const Buffer = @import("buffer.zig").Buffer;

/// Files past these are left without marks, so a huge file can't make every edit slow
/// (each one compares the whole file) or hold a huge copy.
pub const max_base_bytes = 8 * 1024 * 1024;
pub const max_lines = 50_000;

/// The mark a line gets: added (green) or changed (blue). Removals aren't a line's mark:
/// they sit between two lines (see `isDeletedAbove`).
pub const Mark = enum { added, changed };

/// One open file's git changes, for the marks in its gutter. There's one per `FileBuffer`
/// (its `git_gutter` field), shared by every pane showing that file.
///
/// It holds the file's staged copy (fetched by the editor, see the header) split into
/// lines, and the diff blocks from that copy to the text as it is now, worked out again
/// after each edit. Shown only while the git-gutter variable is on.
pub const GitGutter = struct {
    state: State = .unknown,
    /// The staged copy (owned), and its lines (pointing into it).
    base: []u8 = &.{},
    base_lines: []const []const u8 = &.{},
    /// The changes from `base` to the text, as of `edit_count`. Owned.
    blocks: []diff.Block = &.{},
    edit_count: u64 = std.math.maxInt(u64),

    /// Whether the staged copy has been fetched, and whether there is one.
    pub const State = enum {
        /// Not fetched yet (or asked for again): the editor fetches it before the next draw.
        unknown,
        /// No staged copy: not in a repository, not tracked yet, or too big.
        none,
        loaded,
    };

    pub fn deinit(self: *GitGutter, allocator: std.mem.Allocator) void {
        allocator.free(self.base);
        allocator.free(self.base_lines);
        allocator.free(self.blocks);
    }

    /// Takes the staged copy (owning it), or null when there's none.
    pub fn setBase(self: *GitGutter, allocator: std.mem.Allocator, base: ?[]u8) void {
        self.deinit(allocator);
        self.* = .{ .state = .none };
        const text = base orelse return;
        const lines = diff.splitLines(allocator, text) catch {
            allocator.free(text);
            return;
        };
        if (text.len > max_base_bytes or lines.len > max_lines) {
            allocator.free(lines);
            allocator.free(text);
            return;
        }
        self.* = .{ .state = .loaded, .base = text, .base_lines = lines };
    }

    /// Asks for the staged copy to be fetched again (it may have changed). Until it is,
    /// the marks stay as they were, so nothing flickers.
    pub fn invalidate(self: *GitGutter) void {
        if (self.state != .unknown) {
            self.state = .unknown;
            self.edit_count = std.math.maxInt(u64);
        }
    }

    /// Works the changes out again if the text's changed since.
    pub fn update(self: *GitGutter, allocator: std.mem.Allocator, buffer: *Buffer) void {
        if (self.base_lines.len == 0 and self.state != .loaded) return;
        if (buffer.edit_count == self.edit_count) return;
        self.edit_count = buffer.edit_count;
        allocator.free(self.blocks);
        self.blocks = &.{};
        if (buffer.lineCount() > max_lines) return;
        const lines = diff.splitLines(allocator, buffer.contiguousText()) catch return;
        defer allocator.free(lines);
        self.blocks = diff.diffLines(allocator, self.base_lines, lines) catch &.{};
    }

    /// How a line of the text has changed, if it has.
    pub fn markFor(self: *const GitGutter, line: usize) ?Mark {
        const block = self.blockAt(line) orelse return null;
        return switch (block.kind) {
            .inserted => .added,
            .changed => .changed,
            .equal, .deleted => null,
        };
    }

    /// Whether lines were removed just above `line` (or, for the line past the last,
    /// at the end).
    pub fn isDeletedAbove(self: *const GitGutter, line: usize) bool {
        for (self.blocks) |block| {
            if (block.right_start > line) break;
            if (block.kind == .deleted and block.right_start == line) return true;
        }
        return false;
    }

    /// The block holding `line` on the text's side (blocks are in order, so a binary
    /// search). A deletion holds no lines, so it's never the one.
    fn blockAt(self: *const GitGutter, line: usize) ?diff.Block {
        var low: usize = 0;
        var high: usize = self.blocks.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const block = self.blocks[middle];
            if (line < block.right_start) {
                high = middle;
            } else if (line >= block.right_end) {
                low = middle + 1;
            } else {
                return block;
            }
        }
        return null;
    }
};

test "lines are marked added and changed, and a removal between two lines" {
    const allocator = std.testing.allocator;
    var buffer = try Buffer.initWithText(allocator, "one\nTWO\nthree\nnew\nfive\n");
    defer buffer.deinit();
    var gutter: GitGutter = .{};
    defer gutter.deinit(allocator);
    gutter.setBase(allocator, try allocator.dupe(u8, "one\ntwo\nthree\nfour\nfive\nsix\n"));
    gutter.update(allocator, &buffer);
    try std.testing.expectEqual(null, gutter.markFor(0));
    try std.testing.expectEqual(Mark.changed, gutter.markFor(1));
    try std.testing.expectEqual(null, gutter.markFor(2));
    try std.testing.expectEqual(Mark.changed, gutter.markFor(3)); // four became new
    try std.testing.expect(gutter.isDeletedAbove(5)); // six, at the end
    // Editing works it out again.
    try buffer.replace(0, 0, "zero\n");
    gutter.update(allocator, &buffer);
    try std.testing.expectEqual(Mark.added, gutter.markFor(0));
}
