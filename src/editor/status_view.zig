//! Git status, like Magit's: the repository's changed files, grouped into untracked,
//! unstaged and staged, then the recent commits. RET (or a double click) on a file opens
//! its side-by-side diff; on a commit, what that commit changed (commit_view.zig).
//!
//!   main
//!
//!   Unstaged
//!   src/editor/diff_view.zig  +12 -3
//!   src/core/input.zig  +5
//!
//!   Recent commits
//!   dd184c0  Hover rows in dired and git status

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const git = @import("git.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// The four groups the status lists, top to bottom: three of files, then the commits.
pub const Section = enum {
    untracked,
    unstaged,
    staged,
    commits,

    fn heading(self: Section) []const u8 {
        return switch (self) {
            .untracked => "Untracked",
            .unstaged => "Unstaged",
            .staged => "Staged",
            .commits => "Recent commits",
        };
    }
};

/// A row you can select: a file in one of the file sections (the same file can be in
/// two, part staged and part not), or a commit.
pub const ItemId = struct {
    section: Section,
    index: usize,
};

/// What the status view asks the editor to do after drawing (opening replaces it): open
/// a file's diff, or a commit.
pub const OpenRequest = struct {
    item: ItemId,
    /// For a file: the line to show, on the new (right) side.
    line: usize,
};

/// One row as laid out on screen: the branch line, a section's heading, or an item (a
/// file or commit, by its index in its section), with where it sits (top and height, in
/// points). Laid out again whenever what's shown changes.
const Row = struct {
    kind: enum { branch, heading, item },
    top: f32,
    height: f32,
    section: Section = .unstaged,
    file_index: usize = 0,
};

/// One repository's git status open as a buffer: a buffer in the buffer list (C-x b),
/// opened with C-x g. There's one per repository: C-x g in the same repository again
/// finds the existing one.
///
/// It holds what git reported (`status`: the branch, the changed files in each section,
/// the recent commits), read again with g, the rows they're laid out in, which file or
/// commit is selected, and how far it's scrolled. The keys shared by every status buffer
/// are `commands` and `keymap` below.
pub const StatusView = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    font: *const core.Font,
    bold_font: *const core.Font,
    status: git.Status,
    selected: ?ItemId = null,
    /// Set when the selection moves, so the next draw scrolls it into view.
    selection_moved: bool = false,
    /// Rebuilt whenever what's shown changes.
    rows: std.ArrayList(Row) = .empty,
    rows_are_stale: bool = true,
    scroll: core.Scroll = .{},
    scrollbar: Scrollbar = .{},

    pub fn open(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8, font: *const core.Font, bold_font: *const core.Font) !StatusView {
        var self: StatusView = .{
            .allocator = allocator,
            .io = io,
            .font = font,
            .bold_font = bold_font,
            .status = try git.Status.read(allocator, io, directory_path),
        };
        self.selected = self.firstItem();
        self.selection_moved = true;
        return self;
    }

    pub fn deinit(self: *StatusView) void {
        self.rows.deinit(self.allocator);
        self.status.deinit();
    }

    /// Reads the repository again (g), keeping the same file or commit selected if it's
    /// still there.
    pub fn refresh(self: *StatusView) !void {
        var new_status = try git.Status.read(self.allocator, self.io, self.status.root);
        var selected_name_buffer: [1024]u8 = undefined;
        const selected_section = if (self.selected) |selected| selected.section else null;
        const selected_name = if (self.selected) |selected| copyInto(&selected_name_buffer, self.itemName(selected)) else "";
        self.status.deinit();
        self.status = new_status;
        new_status = undefined;
        self.selected = null;
        if (selected_section) |section| {
            for (0..self.itemCount(section)) |index| {
                const id: ItemId = .{ .section = section, .index = index };
                if (std.mem.eql(u8, self.itemName(id), selected_name)) self.selected = id;
            }
        }
        if (self.selected == null) self.selected = self.firstItem();
        self.rows_are_stale = true;
    }

    pub fn root(self: *const StatusView) []const u8 {
        return self.status.root;
    }

    /// The files in a section (none for the commits).
    pub fn files(self: *const StatusView, section: Section) []const git.ChangedFile {
        return switch (section) {
            .untracked => self.status.untracked,
            .unstaged => self.status.unstaged,
            .staged => self.status.staged,
            .commits => &.{},
        };
    }

    pub fn file(self: *const StatusView, id: ItemId) git.ChangedFile {
        return self.files(id.section)[id.index];
    }

    pub fn commit(self: *const StatusView, index: usize) git.Commit {
        return self.status.recent_commits[index];
    }

    fn itemCount(self: *const StatusView, section: Section) usize {
        return if (section == .commits) self.status.recent_commits.len else self.files(section).len;
    }

    /// What identifies an item across refreshes: a file's path, a commit's hash.
    fn itemName(self: *const StatusView, id: ItemId) []const u8 {
        return if (id.section == .commits) self.commit(id.index).hash else self.file(id).path;
    }

    fn firstItem(self: *const StatusView) ?ItemId {
        for (std.enums.values(Section)) |section| {
            if (self.itemCount(section) > 0) return .{ .section = section, .index = 0 };
        }
        return null;
    }

    // ---- Moving between items ----

    /// The file or commit after (or before) the selected one, across sections.
    pub fn selectNeighbour(self: *StatusView, direction: enum { next, previous }) void {
        const current = self.selected orelse return;
        const sections = std.enums.values(Section);
        var section_index = std.mem.indexOfScalar(Section, sections, current.section).?;
        var index = current.index;
        while (true) {
            switch (direction) {
                .next => {
                    if (index + 1 < self.itemCount(sections[section_index])) {
                        index += 1;
                    } else {
                        // The first item of the next section that has any.
                        var next_section = section_index + 1;
                        while (next_section < sections.len and self.itemCount(sections[next_section]) == 0) next_section += 1;
                        if (next_section == sections.len) return;
                        section_index = next_section;
                        index = 0;
                    }
                },
                .previous => {
                    if (index > 0) {
                        index -= 1;
                    } else {
                        if (section_index == 0) return;
                        var previous_section = section_index - 1;
                        while (self.itemCount(sections[previous_section]) == 0) {
                            if (previous_section == 0) return;
                            previous_section -= 1;
                        }
                        section_index = previous_section;
                        index = self.itemCount(sections[section_index]) - 1;
                    }
                },
            }
            self.selected = .{ .section = sections[section_index], .index = index };
            self.selection_moved = true;
            return;
        }
    }

    /// Where RET on a file goes: its first change, or the top for a new file.
    pub fn firstChangeLine(self: *const StatusView, id: ItemId) usize {
        if (id.section == .commits) return 0;
        const changes = self.file(id).changes;
        if (changes.len == 0) return 0;
        return firstChangedLine(changes[0]);
    }

    // ---- Layout ----

    fn lineHeight(self: *const StatusView) f32 {
        return self.font.line_height_in_points;
    }

    /// Lays out every row from top to bottom (in content coordinates: 0 is the top).
    fn layoutRows(self: *StatusView) !void {
        self.rows.clearRetainingCapacity();
        const height = self.lineHeight();
        var y: f32 = theme.top_padding;
        try self.rows.append(self.allocator, .{ .kind = .branch, .top = y, .height = height });
        y += height;

        for (std.enums.values(Section)) |section| {
            const count = self.itemCount(section);
            if (count == 0) continue;
            y += height; // a blank line before each section
            try self.rows.append(self.allocator, .{ .kind = .heading, .top = y, .height = height, .section = section });
            y += height;
            for (0..count) |index| {
                try self.rows.append(self.allocator, .{ .kind = .item, .top = y, .height = height, .section = section, .file_index = index });
                y += height;
            }
        }
        self.rows_are_stale = false;
    }

    fn contentHeight(self: *const StatusView) f32 {
        if (self.rows.items.len == 0) return 0;
        const last = self.rows.items[self.rows.items.len - 1];
        return last.top + last.height + theme.top_padding;
    }

    fn selectedRow(self: *const StatusView) ?Row {
        const selected = self.selected orelse return null;
        for (self.rows.items) |row| {
            if (row.kind == .item and row.section == selected.section and row.file_index == selected.index) return row;
        }
        return null;
    }

    // ---- Drawing ----

    pub fn draw(self: *StatusView, renderer: *core.Renderer, area: core.Rect, scroll_delta: f32, seconds: f32, mouse: core.Mouse) ?OpenRequest {
        if (self.rows_are_stale) self.layoutRows() catch {};
        const height = self.lineHeight();
        const content_height = self.contentHeight();

        if (self.selection_moved) {
            // Keep a line of context above and below the selected file.
            if (self.selectedRow()) |row| self.scroll.keepInView(row.top - height, 3 * height, area.height);
            self.selection_moved = false;
        }
        self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        const request = if (self.scrollbar.isDragging()) null else self.handleClick(mouse, area, content_height);
        self.scroll.update(scroll_delta, @max(0, content_height - area.height), seconds);
        const offset = self.scroll.offset_in_points;

        const left = area.x + theme.side_padding;
        const right_edge = area.x + area.width - theme.side_padding - theme.scrollbar_width;
        const selected = self.selected;

        renderer.setClip(area);
        for (self.rows.items) |row| {
            const y = area.y + row.top - offset;
            if (y + row.height < area.y or y > area.y + area.height) continue;
            switch (row.kind) {
                .branch => renderer.drawText(self.bold_font, if (self.status.branch.len > 0) self.status.branch else "HEAD", left, y, theme.blue),
                .heading => renderer.drawText(self.bold_font, row.section.heading(), left, y, theme.text),
                .item => {
                    const id: ItemId = .{ .section = row.section, .index = row.file_index };
                    const is_selected = if (selected) |current| current.section == id.section and current.index == id.index else false;
                    const row_rect: core.Rect = .{ .x = area.x, .y = y, .width = area.width, .height = row.height };
                    if (is_selected) {
                        renderer.drawRect(row_rect, .{ .fill_color = theme.selection_background });
                    } else if (mouse.isOver(row_rect) and mouse.isOver(area) and !self.scrollbar.isDragging()) {
                        renderer.drawRect(row_rect, .{ .fill_color = theme.hover_background });
                    }
                    if (id.section == .commits) {
                        drawCommitRow(renderer, self.font, self.commit(id.index), left, right_edge, y);
                    } else {
                        drawChangedFile(renderer, self.font, self.file(id), left, right_edge, y);
                    }
                },
            }
        }
        renderer.setClip(null);
        self.scrollbar.draw(renderer, area, content_height, offset);
        return request;
    }

    /// A click selects the file or commit it's on; a double click opens it.
    fn handleClick(self: *StatusView, mouse: core.Mouse, area: core.Rect, content_height: f32) ?OpenRequest {
        if (!mouse.left_button_was_pressed) return null;
        const scrollbar_width: f32 = if (content_height > area.height) theme.scrollbar_width else 0;
        const inside = mouse.x_in_points >= area.x and mouse.x_in_points < area.x + area.width - scrollbar_width and
            mouse.y_in_points >= area.y and mouse.y_in_points < area.y + area.height;
        if (!inside) return null;
        const content_y = mouse.y_in_points - area.y + self.scroll.offset_in_points;
        for (self.rows.items) |row| {
            if (content_y < row.top or content_y >= row.top + row.height) continue;
            if (row.kind != .item) continue;
            const id: ItemId = .{ .section = row.section, .index = row.file_index };
            self.selected = id;
            if (mouse.click_count >= 2) return .{ .item = id, .line = self.firstChangeLine(id) };
            return null;
        }
        return null;
    }
};

/// "src/editor/diff_view.zig  +12 -3": the folder dimmed, the name bright, then the
/// lines added and removed. Shared with the commit view's file list.
pub fn drawChangedFile(renderer: *core.Renderer, font: *const core.Font, changed_file: git.ChangedFile, name_x: f32, right_edge: f32, y: f32) void {
    // The counts go right after the name; the name is shortened to leave room for them.
    var counts_buffer: [2][24]u8 = undefined;
    const added_text = if (changed_file.added_count > 0) std.fmt.bufPrint(&counts_buffer[0], "+{d}", .{changed_file.added_count}) catch "" else "";
    const removed_text = if (changed_file.removed_count > 0) std.fmt.bufPrint(&counts_buffer[1], "-{d}", .{changed_file.removed_count}) catch "" else "";
    const space = font.measureLineWidth(" ");
    const counts_width = font.measureLineWidth(added_text) + font.measureLineWidth(removed_text) + 3 * space;

    var fitted_buffer: [1024]u8 = undefined;
    const path = core.fitPath(&fitted_buffer, changed_file.path, font, @max(0, right_edge - name_x - counts_width));
    const name_start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
    renderer.drawText(font, path[0..name_start], name_x, y, theme.title_text);
    const base_x = name_x + font.measureLineWidth(path[0..name_start]);
    renderer.drawText(font, path[name_start..], base_x, y, theme.text);

    var x = base_x + font.measureLineWidth(path[name_start..]) + 2 * space;
    if (added_text.len > 0) {
        renderer.drawText(font, added_text, x, y, theme.git_added);
        x += font.measureLineWidth(added_text) + space;
    }
    if (removed_text.len > 0) renderer.drawText(font, removed_text, x, y, theme.git_removed);
}

/// "dd184c0  Hover rows in dired and git status": the hash dimmed, then the subject.
fn drawCommitRow(renderer: *core.Renderer, font: *const core.Font, the_commit: git.Commit, x: f32, right_edge: f32, y: f32) void {
    renderer.drawText(font, the_commit.short_hash, x, y, theme.title_text);
    const subject_x = x + font.measureLineWidth(the_commit.short_hash) + 2 * font.measureLineWidth(" ");
    var fitted_buffer: [1024]u8 = undefined;
    renderer.drawText(font, core.fitText(&fitted_buffer, the_commit.subject, font, @max(0, right_edge - subject_x), .end), subject_x, y, theme.text);
}

/// The first line a change actually changes, on the new side (skipping its context).
fn firstChangedLine(change: git.Change) usize {
    for (change.lines, 0..) |line, index| {
        if (line.kind != .context) return newSideLine(change, index);
    }
    return change.new_start;
}

/// Which line of the new file a change's line is at (a removed line: where it was).
fn newSideLine(change: git.Change, line_index: usize) usize {
    var line = change.new_start;
    for (change.lines[0..line_index]) |earlier| {
        if (earlier.kind != .removed) line += 1;
    }
    return line;
}

fn copyInto(buffer: []u8, text: []const u8) []const u8 {
    const length = @min(buffer.len, text.len);
    @memcpy(buffer[0..length], text[0..length]);
    return buffer[0..length];
}

// ---- Commands ----

/// The commands for a git status buffer (bound in `keymap` below, and in M-x).
pub const commands = struct {
    pub const next_file = Command{ .name = "git-status-next", .description = "Move to the next file or commit", .run = nextFile };
    pub const previous_file = Command{ .name = "git-status-previous", .description = "Move to the previous file or commit", .run = previousFile };
    pub const refresh = Command{ .name = "git-status-refresh", .description = "Read the repository again", .run = refreshStatus };
    pub const open_diff = Command{ .name = "git-status-visit", .description = "Open the file's diff, or what the commit changed", .run = openDiff };

    fn statusView(context: *Context) ?*StatusView {
        return context.editor.focusedStatus();
    }

    fn nextFile(context: *Context) !void {
        const view = statusView(context) orelse return;
        for (0..context.repeatCount()) |_| view.selectNeighbour(.next);
    }

    fn previousFile(context: *Context) !void {
        const view = statusView(context) orelse return;
        for (0..context.repeatCount()) |_| view.selectNeighbour(.previous);
    }

    fn openDiff(context: *Context) !void {
        const view = statusView(context) orelse return;
        const selected = view.selected orelse return;
        try context.editor.openFromStatus(.{ .item = selected, .line = view.firstChangeLine(selected) });
    }

    fn refreshStatus(context: *Context) !void {
        const view = statusView(context) orelse return;
        try view.refresh();
    }
};

pub const keymap = [_]command.Binding{
    bind("n", &commands.next_file),
    bind("C-n", &commands.next_file),
    bind("<down>", &commands.next_file),
    bind("p", &commands.previous_file),
    bind("C-p", &commands.previous_file),
    bind("<up>", &commands.previous_file),
    bind("g", &commands.refresh),
    bind("RET", &commands.open_diff),
};

// ---- Tests ----

test "finds where a change's lines are in the new file" {
    const lines = [_]git.Line{
        .{ .kind = .context, .text = "x" },
        .{ .kind = .removed, .text = "a" },
        .{ .kind = .added, .text = "A" },
        .{ .kind = .context, .text = "y" },
    };
    const change: git.Change = .{ .old_start = 10, .new_start = 10, .lines = &lines };
    // The new file reads x, A, y from line 10: y is line 12, and the first change is A, line 11.
    try std.testing.expectEqual(12, newSideLine(change, 3));
    try std.testing.expectEqual(11, firstChangedLine(change));
}
