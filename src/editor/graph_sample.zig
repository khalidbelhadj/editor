//! The made-up graph shown where there's no Zig project to read: twelve functions shaped
//! like the editor's own code, following a typed character from the key press down to the
//! gap buffer, and the calls between them.
//!
//!   Editor.handleInput ─> Editor.runCommand ─> TextView.insertAtCursor
//!     ─> Buffer.replace ─> GapBuffer.replace ─> GapBuffer.moveGapTo, ensureGap
//!
//! Each function carries a few lines of made-up code around it, as a real one carries the
//! lines around it from its file.

const graph_view = @import("graph_view.zig");
const Function = graph_view.Function;
const Edge = graph_view.Edge;

/// The functions, in the order the graph adds them (a call refers to one by its place here).
pub const functions = [_]Function{
    .{ .type_name = "Editor", .name = "handleInput", .file = "editor.zig", .first_line_number = 598, .first_line = 2, .last_line = 12, .source =
    \\    }
    \\
    \\    pub fn handleInput(self: *Editor, events: []const core.InputEvent) void {
    \\        for (events) |event| switch (event) {
    \\            .typed_character => |character| {
    \\                self.runCommand(&text_view.commands.self_insert, character);
    \\            },
    \\            .key_press => |key| {
    \\                const binding = self.lookUpKey(key) orelse continue;
    \\                self.runCommand(binding.command, null);
    \\            },
    \\        };
    \\    }
    \\
    \\    /// Runs one command, then tidies up after it.
    },
    .{ .type_name = "Editor", .name = "lookUpKey", .file = "editor.zig", .first_line_number = 640, .first_line = 1, .last_line = 7, .source =
    \\
    \\    fn lookUpKey(self: *Editor, key: core.Key) ?command.Binding {
    \\        const focus = self.focus();
    \\        for (focus.keymap) |binding| {
    \\            if (binding.matches(key)) return binding;
    \\        }
    \\        return null;
    \\    }
    \\
    },
    .{ .type_name = "Editor", .name = "runCommand", .file = "editor.zig", .first_line_number = 613, .first_line = 2, .last_line = 10, .source =
    \\    /// Runs one command, then tidies up after it.
    \\    /// Every key press and click that does something ends up here.
    \\    pub fn runCommand(self: *Editor, to_run: *const Command, character: ?u8) void {
    \\        var context: Context = .{ .editor = self, .character = character };
    \\        to_run.run(&context) catch |err| self.showError(err);
    \\        if (self.focusedTextView()) |view| {
    \\            const kind = undoKindOf(to_run);
    \\            view.file.buffer.undo_log.finishCommand(kind);
    \\        }
    \\        self.last_command = to_run;
    \\    }
    \\
    \\    fn undoKindOf(to_run: *const Command) UndoKind {
    \\        return if (to_run == &self_insert) .typing else .other;
    },
    .{ .type_name = "TextView", .name = "insertAtCursor", .file = "text_view.zig", .first_line_number = 134, .first_line = 3, .last_line = 6, .source =
    \\    }
    \\
    \\    /// Types `text` at the cursor, leaving the cursor after it.
    \\    pub fn insertAtCursor(self: *TextView, text: []const u8) !void {
    \\        try self.file.buffer.replace(self.cursor(), self.cursor(), text);
    \\        self.setCursor(self.cursor() + text.len);
    \\    }
    \\
    \\    /// Replaces all the text, leaving the cursor at the end.
    },
    .{ .type_name = "UndoLog", .name = "finishCommand", .file = "undo.zig", .first_line_number = 88, .first_line = 2, .last_line = 8, .source =
    \\
    \\    /// Groups a command's edits, so one undo takes them all back.
    \\    pub fn finishCommand(self: *UndoLog, kind: UndoKind) void {
    \\        if (kind == .typing and self.last_kind == .typing and self.run_length < 20) {
    \\            self.mergeWithPrevious();
    \\            self.run_length += 1;
    \\        } else self.run_length = 0;
    \\        self.last_kind = kind;
    \\    }
    \\
    },
    .{ .type_name = "TextView", .name = "setCursor", .file = "text_view.zig", .first_line_number = 128, .first_line = 1, .last_line = 4, .source =
    \\
    \\    pub fn setCursor(self: *TextView, position: usize) void {
    \\        self.file.buffer.setMarker(self.cursor_marker, position);
    \\        self.cursor_moved = true;
    \\    }
    \\
    },
    .{ .type_name = "Buffer", .name = "replace", .file = "buffer.zig", .first_line_number = 160, .first_line = 2, .last_line = 12, .source =
    \\    // ---- Editing ----
    \\
    \\    pub fn replace(self: *Buffer, start: usize, end: usize, new_text: []const u8) !void {
    \\        const old_text = try self.read(start, end);
    \\        try self.undo_log.record(start, old_text, new_text);
    \\        try self.text.replace(self.allocator, start, end, new_text);
    \\        for (self.marker_positions.items) |*position| {
    \\            position.* = adjustForEdit(position.*, start, end, new_text.len);
    \\        }
    \\        try self.updateLineStarts(start, end, new_text);
    \\        self.is_modified = true;
    \\        self.edit_count += 1;
    \\    }
    \\
    \\    pub fn setMarker(self: *Buffer, marker: Marker, position: usize) void {
    },
    .{ .type_name = "Buffer", .name = "setMarker", .file = "buffer.zig", .first_line_number = 174, .first_line = 0, .last_line = 2, .source =
    \\    pub fn setMarker(self: *Buffer, marker: Marker, position: usize) void {
    \\        self.marker_positions.items[@intFromEnum(marker)] = @min(position, self.length());
    \\    }
    \\
    },
    .{ .type_name = null, .name = "adjustForEdit", .file = "buffer.zig", .first_line_number = 301, .first_line = 1, .last_line = 7, .source =
    \\/// Where a position ends up after [start, end) is replaced by `new_length` bytes.
    \\fn adjustForEdit(position: usize, start: usize, end: usize, new_length: usize) usize {
    \\    if (position <= start) return position;
    \\    // Inside the replaced text: to the end of the new text.
    \\    if (position < end) return start + new_length;
    \\    // After it: moved by the change in length.
    \\    return position - (end - start) + new_length;
    \\}
    \\
    },
    .{ .type_name = "GapBuffer", .name = "replace", .file = "gap_buffer.zig", .first_line_number = 52, .first_line = 1, .last_line = 7, .source =
    \\
    \\    pub fn replace(self: *GapBuffer, allocator: Allocator, start: usize, end: usize, text: []const u8) !void {
    \\        self.moveGapTo(end);
    \\        self.gap_start = start; // the replaced text joins the gap
    \\        try self.ensureGap(allocator, text.len);
    \\        @memcpy(self.bytes[self.gap_start..][0..text.len], text);
    \\        self.gap_start += text.len;
    \\    }
    \\
    },
    .{ .type_name = "GapBuffer", .name = "moveGapTo", .file = "gap_buffer.zig", .first_line_number = 70, .first_line = 2, .last_line = 13, .source =
    \\
    \\    /// Moves the gap so it starts at `position`, sliding the text between across it.
    \\    fn moveGapTo(self: *GapBuffer, position: usize) void {
    \\        const gap_length = self.gap_end - self.gap_start;
    \\        if (position < self.gap_start) {
    \\            const moving = self.gap_start - position;
    \\            std.mem.copyBackwards(u8, self.bytes[self.gap_end - moving ..][0..moving], self.bytes[position..][0..moving]);
    \\        } else {
    \\            const moving = position - self.gap_start;
    \\            std.mem.copyForwards(u8, self.bytes[self.gap_start..][0..moving], self.bytes[self.gap_end..][0..moving]);
    \\        }
    \\        self.gap_start = position;
    \\        self.gap_end = position + gap_length;
    \\    }
    },
    .{ .type_name = "GapBuffer", .name = "ensureGap", .file = "gap_buffer.zig", .first_line_number = 85, .first_line = 2, .last_line = 8, .source =
    \\
    \\    /// Grows the buffer if the gap is shorter than `length`.
    \\    fn ensureGap(self: *GapBuffer, allocator: Allocator, length: usize) !void {
    \\        if (self.gap_end - self.gap_start >= length) return;
    \\        const new_capacity = @max(self.bytes.len * 2, self.bytes.len + length);
    \\        const after_gap = self.bytes.len - self.gap_end;
    \\        self.bytes = try allocator.realloc(self.bytes, new_capacity);
    \\        self.gap_end = new_capacity - after_gap;
    \\    }
    \\
    },
};

/// Which function calls which (by their place in `functions`), and the text of the call,
/// which finds the line making it.
pub const calls = [_]Edge{
    .{ .from = 0, .to = 2, .call = "self.runCommand(&text_view" },
    .{ .from = 0, .to = 1, .call = "self.lookUpKey(key)" },
    .{ .from = 0, .to = 2, .call = "self.runCommand(binding" },
    .{ .from = 2, .to = 3, .call = "to_run.run(" },
    .{ .from = 2, .to = 4, .call = "finishCommand(kind)" },
    .{ .from = 3, .to = 6, .call = "buffer.replace(" },
    .{ .from = 3, .to = 5, .call = "self.setCursor(" },
    .{ .from = 5, .to = 7, .call = "setMarker(" },
    .{ .from = 6, .to = 9, .call = "self.text.replace(" },
    .{ .from = 6, .to = 8, .call = "adjustForEdit(" },
    .{ .from = 9, .to = 10, .call = "self.moveGapTo(" },
    .{ .from = 9, .to = 11, .call = "self.ensureGap(" },
};
