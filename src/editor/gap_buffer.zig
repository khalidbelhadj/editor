//! A gap buffer: the text in one array with an empty "gap" where editing happens.
//!
//!   [ text before the gap | ...gap... | text after the gap ]
//!
//! Typing fills the gap from the left, deleting widens it, and editing somewhere else
//! first moves the gap there (one memmove of the text in between). Editing near the same
//! place, which is almost all editing, costs nothing extra. Emacs has stored text this way
//! for decades.

const std = @import("std");

/// The bytes of one buffer's text, stored with a gap (see above): one allocation, with
/// the gap between `gap_start` and `gap_end`. It knows nothing about lines, undo or
/// files; it lives inside a `Buffer` (one each), which does all of that on top.
pub const GapBuffer = struct {
    bytes: []u8 = &.{},
    gap_start: usize = 0,
    gap_end: usize = 0,

    /// The smallest gap to make when growing, so typing doesn't reallocate every few keys.
    const minimum_gap = 4096;

    pub fn initWithText(allocator: std.mem.Allocator, text: []const u8) !GapBuffer {
        var self: GapBuffer = .{};
        try self.insert(allocator, 0, text);
        return self;
    }

    pub fn deinit(self: *GapBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }

    pub fn length(self: *const GapBuffer) usize {
        return self.bytes.len - self.gapLength();
    }

    fn gapLength(self: *const GapBuffer) usize {
        return self.gap_end - self.gap_start;
    }

    pub fn byteAt(self: *const GapBuffer, position: usize) u8 {
        return if (position < self.gap_start) self.bytes[position] else self.bytes[position + self.gapLength()];
    }

    /// The text before and after the gap. Together they're the whole text, in order.
    pub fn halves(self: *const GapBuffer) [2][]const u8 {
        return .{ self.bytes[0..self.gap_start], self.bytes[self.gap_end..] };
    }

    /// Bytes [start, end). Points straight into the buffer when the range is on one side
    /// of the gap; otherwise copies into `scratch` (which must be big enough).
    pub fn readRange(self: *const GapBuffer, start: usize, end: usize, scratch: []u8) []const u8 {
        if (end <= self.gap_start) return self.bytes[start..end];
        if (start >= self.gap_start) return self.bytes[start + self.gapLength() .. end + self.gapLength()];
        const before_gap = self.bytes[start..self.gap_start];
        const after_gap = self.bytes[self.gap_end .. end + self.gapLength()];
        @memcpy(scratch[0..before_gap.len], before_gap);
        @memcpy(scratch[before_gap.len..][0..after_gap.len], after_gap);
        return scratch[0 .. end - start];
    }

    pub fn insert(self: *GapBuffer, allocator: std.mem.Allocator, position: usize, text: []const u8) !void {
        try self.ensureGap(allocator, text.len);
        self.moveGapTo(position);
        @memcpy(self.bytes[self.gap_start..][0..text.len], text);
        self.gap_start += text.len;
    }

    /// Removes bytes [start, end): they simply become part of the gap.
    pub fn delete(self: *GapBuffer, start: usize, end: usize) void {
        self.moveGapTo(end);
        self.gap_start = start;
    }

    /// Puts all the text in one piece at the start of the array (for searching).
    pub fn moveGapToEnd(self: *GapBuffer) void {
        self.moveGapTo(self.length());
    }

    fn moveGapTo(self: *GapBuffer, position: usize) void {
        if (position < self.gap_start) {
            // Shift the text between `position` and the gap to after the gap.
            const count = self.gap_start - position;
            @memmove(self.bytes[self.gap_end - count .. self.gap_end], self.bytes[position..self.gap_start]);
            self.gap_start = position;
            self.gap_end -= count;
        } else if (position > self.gap_start) {
            // Shift the text between the gap and `position` to before the gap.
            const count = position - self.gap_start;
            @memmove(self.bytes[self.gap_start .. self.gap_start + count], self.bytes[self.gap_end .. self.gap_end + count]);
            self.gap_start += count;
            self.gap_end += count;
        }
    }

    /// Grows the array (doubling, like ArrayList) if the gap can't fit `needed` more bytes.
    fn ensureGap(self: *GapBuffer, allocator: std.mem.Allocator, needed: usize) !void {
        if (self.gapLength() >= needed) return;
        const text_length = self.length();
        const new_size = @max(self.bytes.len * 2, text_length + needed + minimum_gap);
        const new_bytes = try allocator.alloc(u8, new_size);
        const after_gap = self.bytes[self.gap_end..];
        @memcpy(new_bytes[0..self.gap_start], self.bytes[0..self.gap_start]);
        @memcpy(new_bytes[new_size - after_gap.len ..], after_gap);
        allocator.free(self.bytes);
        self.gap_end = new_size - after_gap.len;
        self.bytes = new_bytes;
    }
};

test "insert and delete anywhere" {
    const allocator = std.testing.allocator;
    var gap_buffer = try GapBuffer.initWithText(allocator, "hello world");
    defer gap_buffer.deinit(allocator);

    try gap_buffer.insert(allocator, 5, ",");
    gap_buffer.delete(0, 1);
    try gap_buffer.insert(allocator, 0, "H");
    try gap_buffer.insert(allocator, gap_buffer.length(), "!");

    var scratch: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Hello, world!", gap_buffer.readRange(0, gap_buffer.length(), &scratch));
    try std.testing.expectEqual('w', gap_buffer.byteAt(7));
}

test "grows past the first allocation" {
    const allocator = std.testing.allocator;
    var gap_buffer: GapBuffer = .{};
    defer gap_buffer.deinit(allocator);
    for (0..10_000) |_| try gap_buffer.insert(allocator, gap_buffer.length() / 2, "ab");
    try std.testing.expectEqual(20_000, gap_buffer.length());
}
