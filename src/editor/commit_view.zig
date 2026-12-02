//! One commit, opened from the git status's "Recent commits": its message, who made it
//! and when, and the files it changed. RET (or a double click) on a file opens its
//! side-by-side diff, before and after the commit; q goes back.
//!
//!   Hover rows in dired and git status
//!   dd184c0  Khalid  2 hours ago
//!
//!   The rest of the message, if there is any.
//!
//!   src/editor/dired.zig  +5 -2
//!   src/editor/minibuffer.zig  +80 -20

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const git = @import("git.zig");
const status_view = @import("status_view.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// One commit open as a buffer: a buffer in the buffer list (C-x b) showing a single
/// commit, opened with RET on a commit under the git status's "Recent commits". Each
/// commit opened makes another `CommitView`; opening the same commit again finds the
/// existing one.
///
/// It holds the repository's top directory, the commit's details as read from git once
/// when it's opened (`details`: message, author, date and changed files), which file is
/// selected, and how far it's scrolled. The keys shared by every commit buffer are
/// `commands` and `keymap` below.
pub const CommitView = struct {
    allocator: std.mem.Allocator,
    font: *const core.Font,
    bold_font: *const core.Font,
    /// The repository's top directory (owned).
    root: []u8,
    details: git.CommitDetails,
    /// Which file is selected (an index into `details.files`).
    selected: ?usize = null,
    /// Set when the selection moves, so the next draw scrolls it into view.
    selection_moved: bool = false,
    scroll: core.Scroll = .{},
    scrollbar: Scrollbar = .{},

    pub fn open(allocator: std.mem.Allocator, io: std.Io, root: []const u8, hash: []const u8, font: *const core.Font, bold_font: *const core.Font) !CommitView {
        const owned_root = try allocator.dupe(u8, root);
        errdefer allocator.free(owned_root);
        const details = try git.CommitDetails.read(allocator, io, root, hash);
        return .{
            .allocator = allocator,
            .font = font,
            .bold_font = bold_font,
            .root = owned_root,
            .details = details,
            .selected = if (details.files.len > 0) 0 else null,
        };
    }

    pub fn deinit(self: *CommitView) void {
        self.details.deinit();
        self.allocator.free(self.root);
    }

    pub fn file(self: *const CommitView, index: usize) git.ChangedFile {
        return self.details.files[index];
    }

    pub fn selectNeighbour(self: *CommitView, direction: enum { next, previous }) void {
        const current = self.selected orelse return;
        switch (direction) {
            .next => if (current + 1 < self.details.files.len) {
                self.selected = current + 1;
            },
            .previous => if (current > 0) {
                self.selected = current - 1;
            },
        }
        self.selection_moved = true;
    }

    // ---- Layout ----
    // Every row is one line tall: the subject, the hash, author and date, a blank line,
    // the rest of the message and a blank line after it (if there is any), then the files.

    fn lineHeight(self: *const CommitView) f32 {
        return self.font.line_height_in_points;
    }

    fn subject(self: *const CommitView) []const u8 {
        const message = self.details.message;
        return message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len];
    }

    /// The message after the subject line (and the blank line that usually follows it).
    fn body(self: *const CommitView) []const u8 {
        const message = self.details.message;
        const first_line_end = std.mem.indexOfScalar(u8, message, '\n') orelse return "";
        return std.mem.trim(u8, message[first_line_end..], "\n");
    }

    fn bodyLineCount(self: *const CommitView) usize {
        const text = self.body();
        if (text.len == 0) return 0;
        return std.mem.count(u8, text, "\n") + 1;
    }

    /// Lines before the first file.
    fn headerLineCount(self: *const CommitView) usize {
        const body_lines = self.bodyLineCount();
        return 3 + if (body_lines > 0) body_lines + 1 else 0;
    }

    fn fileRowTop(self: *const CommitView, index: usize) f32 {
        return theme.top_padding + @as(f32, @floatFromInt(self.headerLineCount() + index)) * self.lineHeight();
    }

    fn contentHeight(self: *const CommitView) f32 {
        return self.fileRowTop(self.details.files.len) + theme.top_padding;
    }

    // ---- Drawing ----

    /// Returns a file to open the diff of (from a double click).
    pub fn draw(self: *CommitView, renderer: *core.Renderer, area: core.Rect, scroll_delta: f32, seconds: f32, mouse: core.Mouse) ?usize {
        const height = self.lineHeight();
        const content_height = self.contentHeight();
        if (self.selection_moved) {
            if (self.selected) |index| self.scroll.keepInView(self.fileRowTop(index) - height, 3 * height, area.height);
            self.selection_moved = false;
        }
        self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        const request = if (self.scrollbar.isDragging()) null else self.handleClick(mouse, area);
        self.scroll.update(scroll_delta, @max(0, content_height - area.height), seconds);
        const offset = self.scroll.offset_in_points;

        const left = area.x + theme.side_padding;
        const right_edge = area.x + area.width - theme.side_padding - theme.scrollbar_width;
        const top = area.y + theme.top_padding - offset;
        var fitted_buffer: [1024]u8 = undefined;

        renderer.setClip(area);

        // The subject, then "dd184c0  Khalid  2 hours ago", dimmed.
        renderer.drawText(self.bold_font, core.fitText(&fitted_buffer, self.subject(), self.bold_font, right_edge - left, .end), left, top, theme.text);
        var x = left;
        const gap = 2 * self.font.measureLineWidth(" ");
        for ([_][]const u8{ self.details.short_hash, self.details.author, self.details.relative_date }) |part| {
            renderer.drawText(self.font, part, x, top + height, theme.title_text);
            x += self.font.measureLineWidth(part) + gap;
        }

        // The rest of the message.
        var body_lines = std.mem.splitScalar(u8, self.body(), '\n');
        var line_index: usize = 0;
        while (body_lines.next()) |line| : (line_index += 1) {
            if (self.body().len == 0) break;
            const y = top + @as(f32, @floatFromInt(3 + line_index)) * height;
            if (y + height < area.y or y > area.y + area.height) continue;
            renderer.drawText(self.font, core.fitText(&fitted_buffer, line, self.font, right_edge - left, .end), left, y, theme.text);
        }

        // The files: selected, hovered, or plain.
        for (self.details.files, 0..) |changed_file, index| {
            const y = area.y + self.fileRowTop(index) - offset;
            if (y + height < area.y or y > area.y + area.height) continue;
            const row_rect: core.Rect = .{ .x = area.x, .y = y, .width = area.width, .height = height };
            if (self.selected == index) {
                renderer.drawRect(row_rect, .{ .fill_color = theme.selection_background });
            } else if (mouse.isOver(row_rect) and mouse.isOver(area) and !self.scrollbar.isDragging()) {
                renderer.drawRect(row_rect, .{ .fill_color = theme.hover_background });
            }
            status_view.drawChangedFile(renderer, self.font, changed_file, left, right_edge, y);
        }
        renderer.setClip(null);
        self.scrollbar.draw(renderer, area, content_height, offset);
        return request;
    }

    /// A click selects the file it's on; a double click asks to open its diff.
    fn handleClick(self: *CommitView, mouse: core.Mouse, area: core.Rect) ?usize {
        if (!mouse.left_button_was_pressed or !mouse.isOver(area)) return null;
        const content_y = mouse.y_in_points - area.y + self.scroll.offset_in_points;
        for (0..self.details.files.len) |index| {
            const row_top = self.fileRowTop(index);
            if (content_y < row_top or content_y >= row_top + self.lineHeight()) continue;
            self.selected = index;
            return if (mouse.click_count >= 2) index else null;
        }
        return null;
    }
};

// ---- Commands ----

/// The commands for a commit buffer (bound in `keymap` below, and in M-x).
pub const commands = struct {
    pub const next_file = Command{ .name = "commit-next-file", .description = "Move to the next file", .run = nextFile };
    pub const previous_file = Command{ .name = "commit-previous-file", .description = "Move to the previous file", .run = previousFile };
    pub const visit = Command{ .name = "commit-visit", .description = "Show how the commit changed the file, side by side", .run = visitFile };
    pub const back = Command{ .name = "commit-back", .description = "Go back to the git status", .run = goBack };

    fn commitView(context: *Context) ?*CommitView {
        return context.editor.focusedCommit();
    }

    fn nextFile(context: *Context) !void {
        const view = commitView(context) orelse return;
        for (0..context.repeatCount()) |_| view.selectNeighbour(.next);
    }

    fn previousFile(context: *Context) !void {
        const view = commitView(context) orelse return;
        for (0..context.repeatCount()) |_| view.selectNeighbour(.previous);
    }

    fn visitFile(context: *Context) !void {
        const view = commitView(context) orelse return;
        try context.editor.openDiffFromCommit(view.selected orelse return);
    }

    fn goBack(context: *Context) !void {
        context.editor.goBack();
    }
};

pub const keymap = [_]command.Binding{
    bind("n", &commands.next_file),
    bind("C-n", &commands.next_file),
    bind("<down>", &commands.next_file),
    bind("p", &commands.previous_file),
    bind("C-p", &commands.previous_file),
    bind("<up>", &commands.previous_file),
    bind("RET", &commands.visit),
    bind("q", &commands.back),
};
