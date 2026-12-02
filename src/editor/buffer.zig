//! A buffer: some text (usually a file's), plus everything that has to stay in step with
//! it. `replace` is the only way text changes, so the line index and undo history can
//! never be forgotten, whoever does the editing (a command or anything else).

const std = @import("std");
const core = @import("core");
const c = core.c;
const GapBuffer = @import("gap_buffer.zig").GapBuffer;
const diff = @import("diff.zig");

/// A position that moves along with edits, like Emacs's markers: the cursor, the mark.
/// It's a number naming a slot in the buffer (not a pointer), so it stays valid however
/// the things holding it move around in memory.
pub const Marker = enum(u32) { _ };

/// Where a position ends up after bytes [start, end) are replaced by `inserted_length` bytes:
/// before the edit it stays put, after it it shifts, inside it it moves to the new text's end.
pub fn adjustForEdit(position: usize, start: usize, end: usize, inserted_length: usize) usize {
    if (position <= start) return position;
    if (position >= end) return position - (end - start) + inserted_length;
    return start + inserted_length;
}

/// A position as a row and a column, both counting from 0 (the column in bytes): how the
/// syntax tree wants positions. A plain value, made by `pointOf` when it's needed.
pub const Point = struct { row: usize, column: usize };

/// One edit, as a syntax tree needs to hear about it: bytes [start, old_end) became
/// [start, new_end), with each position's row and column.
pub const SyntaxEdit = struct {
    start_byte: usize,
    old_end_byte: usize,
    new_end_byte: usize,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,
};

/// The text of one buffer, and everything that has to stay in step with it: the bytes
/// themselves (in a `GapBuffer`), where each line starts, the undo history, the markers
/// (each pane's cursor and mark) and the edits the syntax tree hasn't caught up with yet.
/// `replace` is the one way the text changes, so none of these can fall behind.
///
/// It's only the text. What the text is (its language, syntax tree, git changes) lives in
/// the `FileBuffer` that holds it, and cursors and scrolling live in each pane's
/// `TextView`. There's one inside every `FileBuffer`: one per open file, plus one for each
/// piece of text that isn't a file (the minibuffer's input, the old side of a diff).
pub const Buffer = struct {
    allocator: std.mem.Allocator,
    text: GapBuffer,
    /// Where each line starts, as byte positions. Line 0 always starts at 0.
    line_starts: std.ArrayList(usize) = .empty,
    undo_log: UndoLog = .{},
    /// The file this buffer is saved to, if any.
    file_path: ?[]u8 = null,
    /// Changed since it was opened or last saved.
    is_modified: bool = false,
    /// Can be looked at (moved around in, selected, searched, copied), not changed: every
    /// edit fails with error.ReadOnly. C-x C-q turns it on and off.
    read_only: bool = false,
    /// Goes up with every edit, so caches (like highlighting) can tell when to refresh.
    edit_count: u64 = 0,
    /// Room for reading text that straddles the gap (see `read`).
    scratch: std.ArrayList(u8) = .empty,
    /// Every marker's position, indexed by the Marker's number. `replace` keeps them all
    /// in step with the text.
    marker_positions: std.ArrayList(usize) = .empty,
    /// Markers given back (`removeMarker`), for `addMarker` to reuse.
    free_markers: std.ArrayList(Marker) = .empty,
    /// Edits since the syntax tree last caught up, recorded while `records_syntax_edits`
    /// is set (a file with a syntax tree). The tree applies and clears them.
    syntax_edits: std.ArrayList(SyntaxEdit) = .empty,
    records_syntax_edits: bool = false,

    pub fn initWithText(allocator: std.mem.Allocator, text: []const u8) !Buffer {
        var self: Buffer = .{ .allocator = allocator, .text = try GapBuffer.initWithText(allocator, text) };
        errdefer self.deinit();
        try self.line_starts.append(allocator, 0);
        for (text, 0..) |character, index| {
            if (character == '\n') try self.line_starts.append(allocator, index + 1);
        }
        return self;
    }

    pub fn initFromFile(allocator: std.mem.Allocator, path: []const u8) !Buffer {
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        var file_length: usize = 0;
        const data = c.SDL_LoadFile(path_z, &file_length) orelse return error.CannotReadFile;
        defer c.SDL_free(data);
        var self = try initWithText(allocator, @as([*]const u8, @ptrCast(data))[0..file_length]);
        errdefer self.deinit();
        self.file_path = try allocator.dupe(u8, path);
        return self;
    }

    pub fn deinit(self: *Buffer) void {
        self.text.deinit(self.allocator);
        self.line_starts.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.marker_positions.deinit(self.allocator);
        self.free_markers.deinit(self.allocator);
        self.syntax_edits.deinit(self.allocator);
        if (self.file_path) |path| self.allocator.free(path);
    }

    // ---- Reading ----

    pub fn length(self: *const Buffer) usize {
        return self.text.length();
    }

    pub fn byteAt(self: *const Buffer, position: usize) u8 {
        return self.text.byteAt(position);
    }

    /// Bytes [start, end). Valid until the next `read` or edit.
    pub fn read(self: *Buffer, start: usize, end: usize) ![]const u8 {
        try self.scratch.resize(self.allocator, end - start);
        return self.text.readRange(start, end, self.scratch.items);
    }

    pub fn lineCount(self: *const Buffer) usize {
        return self.line_starts.items.len;
    }

    pub fn lineStart(self: *const Buffer, line: usize) usize {
        return self.line_starts.items[line];
    }

    /// Where the line ends, before its line break.
    pub fn lineEnd(self: *const Buffer, line: usize) usize {
        if (line + 1 < self.lineCount()) return self.line_starts.items[line + 1] - 1;
        return self.length();
    }

    /// Which line a position is on (a binary search of the line starts).
    pub fn lineOf(self: *const Buffer, position: usize) usize {
        const starts = self.line_starts.items;
        var low: usize = 0;
        var high: usize = starts.len;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (starts[middle] <= position) low = middle else high = middle;
        }
        return low;
    }

    /// The whole text as one slice, for searching. Moves the gap to the end to do it, which
    /// is one memmove; the next edit moves it back.
    pub fn contiguousText(self: *Buffer) []const u8 {
        self.text.moveGapToEnd();
        return self.text.bytes[0..self.length()];
    }

    // ---- Markers ----

    pub fn addMarker(self: *Buffer, position: usize) !Marker {
        if (self.free_markers.pop()) |marker| {
            self.setMarker(marker, position);
            return marker;
        }
        try self.marker_positions.append(self.allocator, position);
        return @enumFromInt(self.marker_positions.items.len - 1);
    }

    /// Gives a marker back when whatever used it (a pane's view of the file) goes away.
    pub fn removeMarker(self: *Buffer, marker: Marker) void {
        self.free_markers.append(self.allocator, marker) catch {}; // it's just not reused
    }

    pub fn markerPosition(self: *const Buffer, marker: Marker) usize {
        return self.marker_positions.items[@intFromEnum(marker)];
    }

    pub fn setMarker(self: *Buffer, marker: Marker, position: usize) void {
        self.marker_positions.items[@intFromEnum(marker)] = @min(position, self.length());
    }

    // ---- Editing ----

    /// Replaces bytes [start, end) with `new_text`. Inserting is start == end; deleting is
    /// new_text == "". Records undo, updates the line index, and marks the buffer modified.
    pub fn replace(self: *Buffer, start: usize, end: usize, new_text: []const u8) !void {
        if (self.read_only) return error.ReadOnly;
        std.debug.assert(start <= end and end <= self.length());
        const removed = try self.read(start, end);
        try self.undo_log.record(self.allocator, start, removed, new_text);
        // Where the edit was, in the rows and columns the syntax tree wants, before the
        // line index changes (the old end's position is gone after).
        const start_point = self.pointOf(start);
        const old_end_point = self.pointOf(end);
        try self.updateLineStarts(start, end, new_text);
        if (self.records_syntax_edits) try self.syntax_edits.append(self.allocator, .{
            .start_byte = start,
            .old_end_byte = end,
            .new_end_byte = start + new_text.len,
            .start_point = start_point,
            .old_end_point = old_end_point,
            .new_end_point = self.pointOf(start + new_text.len),
        });
        self.text.delete(start, end);
        try self.text.insert(self.allocator, start, new_text);
        for (self.marker_positions.items) |*position| position.* = adjustForEdit(position.*, start, end, new_text.len);
        self.is_modified = true;
        self.edit_count += 1;
    }

    /// A position as a row and a column (both counting from 0, the column in bytes).
    pub fn pointOf(self: *const Buffer, position: usize) Point {
        const row = self.lineOf(position);
        return .{ .row = row, .column = position - self.lineStart(row) };
    }

    /// Removes the line starts inside the replaced range, adds one after each line break in
    /// the new text, and shifts every later line start by the change in length.
    fn updateLineStarts(self: *Buffer, start: usize, end: usize, new_text: []const u8) !void {
        const starts = &self.line_starts;
        // Lines starting inside (start, end] began after a line break that's being removed.
        const first_removed = self.lineOf(start) + 1;
        var after_removed = first_removed;
        while (after_removed < starts.items.len and starts.items[after_removed] <= end) after_removed += 1;

        var added: std.ArrayList(usize) = .empty;
        defer added.deinit(self.allocator);
        for (new_text, 0..) |character, index| {
            if (character == '\n') try added.append(self.allocator, start + index + 1);
        }
        try starts.replaceRange(self.allocator, first_removed, after_removed - first_removed, added.items);

        const old_length = end - start;
        for (starts.items[first_removed + added.items.len ..]) |*line_start| {
            line_start.* = line_start.* + new_text.len - old_length;
        }
    }

    /// Undoes the most recent group of edits, or with `continuing` (the last command was
    /// also undo), the group before the last one undone. The undo's own edits are recorded
    /// too, so after doing anything else, undo undoes the undo (that's redo, Emacs-style).
    /// Returns where the cursor should go.
    pub fn undo(self: *Buffer, continuing: bool) !usize {
        const log = &self.undo_log;
        const end = if (continuing) log.next_undo_end orelse log.edits.items.len else log.edits.items.len;
        if (end == 0) return error.NoFurtherUndoInformation;
        const group = log.edits.items[end - 1].group;
        var start = end;
        while (start > 0 and log.edits.items[start - 1].group == group) start -= 1;

        log.closeGroup();
        var cursor: usize = 0;
        var index = end;
        while (index > start) {
            index -= 1;
            const edit = log.edits.items[index];
            // Copied, because `replace` adds to the same storage the slices point into.
            const removed = try self.allocator.dupe(u8, log.textOf(edit.removed_start, edit.removed_length));
            defer self.allocator.free(removed);
            try self.replace(edit.position, edit.position + edit.inserted_length, removed);
            cursor = edit.position + removed.len;
        }
        log.closeGroup();
        log.next_undo_end = start;
        return cursor;
    }

    /// Makes the text `new_text` (the file as it is on disk now, say) by changing only
    /// the lines that differ, found with a line diff. So everything pointing into the
    /// text (each pane's cursor and mark, folds) stays on its line wherever the lines
    /// around it are the same; only a position inside a changed run of lines moves, to
    /// the end of what replaced it. The changes are one step for undo, so undo takes the
    /// text back to what it was. Works on a read-only buffer too: the text isn't being
    /// edited, it's being made what the file is.
    pub fn replaceAllByLines(self: *Buffer, new_text: []const u8) !void {
        // A copy of the old text: replacing changes the buffer the lines would point into.
        const old_text = try self.allocator.dupe(u8, self.contiguousText());
        defer self.allocator.free(old_text);
        const old_lines = try splitKeepingLineBreaks(self.allocator, old_text);
        defer self.allocator.free(old_lines.lines);
        defer self.allocator.free(old_lines.starts);
        const new_lines = try splitKeepingLineBreaks(self.allocator, new_text);
        defer self.allocator.free(new_lines.lines);
        defer self.allocator.free(new_lines.starts);
        const blocks = try diff.diffLines(self.allocator, old_lines.lines, new_lines.lines);
        defer self.allocator.free(blocks);

        const was_read_only = self.read_only;
        self.read_only = false;
        defer self.read_only = was_read_only;
        // Its own undo group, apart from whatever was typed before or after.
        self.undo_log.finishCommand(.other);
        // From the bottom up, so each block's byte positions are still right when it's
        // reached (only text after them has changed).
        var index = blocks.len;
        while (index > 0) {
            index -= 1;
            const block = blocks[index];
            if (block.kind == .equal) continue;
            const replacement = new_text[new_lines.starts[block.right_start]..new_lines.starts[block.right_end]];
            try self.replace(old_lines.starts[block.left_start], old_lines.starts[block.left_end], replacement);
        }
        self.undo_log.finishCommand(.other);
    }

    // ---- Saving ----

    pub fn save(self: *Buffer) !void {
        const path = self.file_path orelse return error.BufferHasNoFile;
        const path_z = try self.allocator.dupeZ(u8, path);
        defer self.allocator.free(path_z);
        // Written in place, so the file keeps its permissions.
        const file = c.SDL_IOFromFile(path_z, "wb") orelse return error.CannotWriteFile;
        for (self.text.halves()) |half| {
            if (half.len > 0 and c.SDL_WriteIO(file, half.ptr, half.len) != half.len) {
                _ = c.SDL_CloseIO(file);
                return error.CannotWriteFile;
            }
        }
        if (!c.SDL_CloseIO(file)) return error.CannotWriteFile;
        self.is_modified = false;
    }
};

/// Text cut into lines that keep their line breaks ("a\nb" is "a\n" and "b"), so the
/// lines joined back up are exactly the text, and `starts` (one more than there are
/// lines, ending with the text's length) says where each begins. The caller frees both.
fn splitKeepingLineBreaks(allocator: std.mem.Allocator, text: []const u8) !struct { lines: []const []const u8, starts: []usize } {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    var starts: std.ArrayList(usize) = .empty;
    errdefer starts.deinit(allocator);
    var line_start: usize = 0;
    for (text, 0..) |character, position| {
        if (character != '\n') continue;
        try starts.append(allocator, line_start);
        try lines.append(allocator, text[line_start .. position + 1]);
        line_start = position + 1;
    }
    if (line_start < text.len) {
        try starts.append(allocator, line_start);
        try lines.append(allocator, text[line_start..]);
    }
    try starts.append(allocator, text.len);
    return .{ .lines = try lines.toOwnedSlice(allocator), .starts = try starts.toOwnedSlice(allocator) };
}

/// Every edit, in order, so it can be undone. Edits made by one command share a group,
/// and undo takes back a whole group at a time.
pub const UndoLog = struct {
    edits: std.ArrayList(Edit) = .empty,
    /// The removed bytes of every edit, one after another (edits point into here).
    removed_text: std.ArrayList(u8) = .empty,
    /// The group new edits join.
    group: u32 = 0,
    /// How many self-inserts the current group holds: typing is undone a word or so at a time.
    self_inserts_in_group: u32 = 0,
    /// While undoing again and again: where the next undo continues from.
    next_undo_end: ?usize = null,

    /// One recorded edit: at `position`, `removed_length` bytes (kept in `removed_text`,
    /// from `removed_start`) were replaced by `inserted_length` bytes. Edits that share a
    /// `group` are undone together.
    pub const Edit = struct {
        position: usize,
        removed_start: usize,
        removed_length: usize,
        inserted_length: usize,
        group: u32,
    };

    /// Emacs undoes typing about 20 characters at a time.
    const max_self_inserts_per_group = 20;

    fn deinit(self: *UndoLog, allocator: std.mem.Allocator) void {
        self.edits.deinit(allocator);
        self.removed_text.deinit(allocator);
    }

    fn record(self: *UndoLog, allocator: std.mem.Allocator, position: usize, removed: []const u8, inserted: []const u8) !void {
        const removed_start = self.removed_text.items.len;
        try self.removed_text.appendSlice(allocator, removed);
        try self.edits.append(allocator, .{
            .position = position,
            .removed_start = removed_start,
            .removed_length = removed.len,
            .inserted_length = inserted.len,
            .group = self.group,
        });
    }

    fn textOf(self: *const UndoLog, start: usize, len: usize) []const u8 {
        return self.removed_text.items[start..][0..len];
    }

    fn closeGroup(self: *UndoLog) void {
        self.group += 1;
        self.self_inserts_in_group = 0;
    }

    /// What kind of command just ran, which decides how its edits are grouped for undo:
    /// typing joins the current group, undo carries on undoing, anything else closes it.
    pub const CommandKind = enum { self_insert, undo, other };

    /// Called after every command: ends the undo group, except that runs of typing are
    /// grouped together. Anything but another undo starts the next undo from the end again.
    pub fn finishCommand(self: *UndoLog, kind: CommandKind) void {
        if (kind != .undo) self.next_undo_end = null;
        if (kind == .self_insert and self.self_inserts_in_group < max_self_inserts_per_group) {
            self.self_inserts_in_group += 1;
            return;
        }
        if (kind != .undo) self.closeGroup();
    }
};

test "line index follows edits" {
    var buffer = try Buffer.initWithText(std.testing.allocator, "one\ntwo\nthree");
    defer buffer.deinit();
    try std.testing.expectEqual(3, buffer.lineCount());

    try buffer.replace(3, 4, ""); // join lines 1 and 2: "onetwo\nthree"
    try std.testing.expectEqual(2, buffer.lineCount());
    try std.testing.expectEqual(7, buffer.lineStart(1));

    try buffer.replace(0, 0, "zero\n"); // "zero\nonetwo\nthree"
    try std.testing.expectEqualSlices(usize, &.{ 0, 5, 12 }, buffer.line_starts.items);
    try std.testing.expectEqual(1, buffer.lineOf(7));
    try std.testing.expectEqualStrings("onetwo", try buffer.read(buffer.lineStart(1), buffer.lineEnd(1)));
}

test "markers follow edits" {
    var buffer = try Buffer.initWithText(std.testing.allocator, "hello world");
    defer buffer.deinit();
    const before = try buffer.addMarker(2); // in "hello"
    const after = try buffer.addMarker(8); // in "world"
    try buffer.replace(5, 5, ","); // "hello, world"
    try std.testing.expectEqual(2, buffer.markerPosition(before));
    try std.testing.expectEqual(9, buffer.markerPosition(after));
    try buffer.replace(7, 12, "you"); // "hello, you": the marker inside moves to the end of "you"
    try std.testing.expectEqual(10, buffer.markerPosition(after));
}

test "undo, and undoing the undo" {
    var buffer = try Buffer.initWithText(std.testing.allocator, "hello");
    defer buffer.deinit();

    try buffer.replace(5, 5, " world");
    buffer.undo_log.finishCommand(.other);
    try buffer.replace(0, 1, "J");
    buffer.undo_log.finishCommand(.other);

    _ = try buffer.undo(false); // takes back "J"
    _ = try buffer.undo(true); // and " world"
    try std.testing.expectEqualStrings("hello", try buffer.read(0, buffer.length()));

    buffer.undo_log.finishCommand(.other); // anything else in between...
    _ = try buffer.undo(false); // ...and undo now redoes
    try std.testing.expectEqualStrings("hello world", try buffer.read(0, buffer.length()));
}

test "replacing all the text by lines keeps markers on unchanged lines" {
    var buffer = try Buffer.initWithText(std.testing.allocator, "one\ntwo\nthree\nfour");
    defer buffer.deinit();
    const on_three = try buffer.addMarker(9); // the "h" in "three"
    try buffer.replaceAllByLines("zero\none\nTWO\nthree\nfour\nfive");
    try std.testing.expectEqualStrings("zero\none\nTWO\nthree\nfour\nfive", buffer.contiguousText());
    try std.testing.expectEqualStrings("h", try buffer.read(buffer.markerPosition(on_three), buffer.markerPosition(on_three) + 1));
    // One undo takes it all back.
    _ = try buffer.undo(false);
    try std.testing.expectEqualStrings("one\ntwo\nthree\nfour", buffer.contiguousText());
}
