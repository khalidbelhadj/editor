//! Dired: a directory shown as a list you can move through and open things from,
//! laid out like `ls -l`.
//!
//!   ~/Developer/editor:
//!   drwxr-xr-x     96  Nov 22 10:15  ..
//!   drwxr-xr-x    224  Nov 26 21:40  src
//!   -rw-r--r--   2.1k  Nov 26 21:02  build.zig

const std = @import("std");
const core = @import("core");
const directory = @import("directory.zig");
const theme = @import("theme.zig");
const draw_helpers = @import("draw_helpers.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// One directory open as a buffer: a buffer in the buffer list (C-x b) whose contents
/// are a directory rather than a file, like Emacs's dired buffers. Opening another
/// directory makes another `Dired`; opening the same one again finds the existing one.
///
/// It holds the directory's path, the entries read from it (`listing`, read again with
/// g), which entry is selected, and how far it's scrolled. It's one buffer, not dired
/// in general: the commands and keys shared by every directory buffer are `commands`
/// and `keymap` below.
pub const Dired = struct {
    allocator: std.mem.Allocator,
    /// Absolute, no trailing slash (except "/").
    path: []u8,
    listing: directory.Listing,
    selected_index: usize = 0,
    scroll: core.Scroll = .{},
    scrollbar: Scrollbar = .{},
    /// Set when the selection moves, so the next draw scrolls it into view.
    selection_moved: bool = false,

    /// Opens a directory, optionally with the entry called `name_to_select` selected.
    pub fn open(allocator: std.mem.Allocator, path: []const u8, name_to_select: ?[]const u8) !Dired {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        var self: Dired = .{
            .allocator = allocator,
            .path = owned_path,
            .listing = try directory.Listing.read(allocator, path, .{ .include_parent_entry = true }),
        };
        // Start on the first real entry rather than "..".
        self.selected_index = @min(1, self.listing.entries.len -| 1);
        if (name_to_select) |name| {
            if (self.listing.indexOfName(name)) |index| self.selected_index = index;
        }
        self.selection_moved = true;
        return self;
    }

    pub fn deinit(self: *Dired) void {
        self.listing.deinit();
        self.allocator.free(self.path);
    }

    /// Reads the directory again (g), keeping the same entry selected if it still exists.
    pub fn refresh(self: *Dired) !void {
        var new_listing = try directory.Listing.read(self.allocator, self.path, .{ .include_parent_entry = true });
        const selected_name = if (self.selectedEntry()) |entry| entry.name else "";
        const new_selected_index = new_listing.indexOfName(selected_name) orelse @min(self.selected_index, new_listing.entries.len -| 1);
        self.listing.deinit();
        self.listing = new_listing;
        self.selected_index = new_selected_index;
    }

    /// Selects the entry called `name`, if there is one.
    pub fn selectName(self: *Dired, name: []const u8) void {
        if (self.listing.indexOfName(name)) |index| {
            self.selected_index = index;
            self.selection_moved = true;
        }
    }

    pub fn selectedEntry(self: *const Dired) ?directory.Entry {
        if (self.listing.entries.len == 0) return null;
        return self.listing.entries[self.selected_index];
    }

    pub fn selectNext(self: *Dired) void {
        if (self.selected_index + 1 < self.listing.entries.len) self.selected_index += 1;
        self.selection_moved = true;
    }

    pub fn selectPrevious(self: *Dired) void {
        if (self.selected_index > 0) self.selected_index -= 1;
        self.selection_moved = true;
    }

    /// Lines before the first entry: just the header, like Emacs.
    const header_line_count = 1;

    pub fn draw(
        self: *Dired,
        renderer: *core.Renderer,
        font: *const core.Font,
        bold_font: *const core.Font,
        area: core.Rect,
        home_path: []const u8,
        scroll_delta_in_points: f32,
        seconds_since_last_frame: f32,
        mouse: core.Mouse,
        now_in_seconds: i64,
    ) MouseOutcome {
        const line_height = font.line_height_in_points;
        const character_width = draw_helpers.characterWidth(font);
        // From the pane's left edge (the pane can be anywhere in the window).
        const left = area.x + theme.side_padding;
        const entry_count: f32 = @floatFromInt(self.listing.entries.len);
        const content_height = 2 * theme.top_padding + (header_line_count + entry_count) * line_height;

        // Content coordinates: 0 is the top of the content, before scrolling.
        const first_row_top = theme.top_padding + header_line_count * line_height;
        if (self.selection_moved) {
            // Keep a line of context above and below the selection.
            const selected_row_top = first_row_top + @as(f32, @floatFromInt(self.selected_index)) * line_height;
            self.scroll.keepInView(selected_row_top - line_height, 3 * line_height, area.height);
            self.selection_moved = false;
        }
        self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        const outcome = if (self.scrollbar.isDragging()) MouseOutcome{} else self.handleClick(mouse, area, content_height, first_row_top, line_height);
        self.scroll.update(scroll_delta_in_points, @max(0, content_height - area.height), seconds_since_last_frame);
        const content_top = area.y - self.scroll.offset_in_points;

        // Header: the directory's path, like "~/Developer/editor:"
        var path_buffer: [1024]u8 = undefined;
        const full_path_text = directory.formatPathForDisplay(&path_buffer, self.path, home_path, false);
        // Shortened to fit (folders abbreviated first), leaving room for the ":".
        var fitted_buffer: [1024]u8 = undefined;
        const colon_width = bold_font.measureLineWidth(":");
        const path_text = core.fitPath(&fitted_buffer, full_path_text, bold_font, area.width - 2 * theme.side_padding - colon_width);
        renderer.drawText(bold_font, path_text, left, content_top + theme.top_padding, theme.directory_name);
        renderer.drawText(bold_font, ":", left + bold_font.measureLineWidth(path_text), content_top + theme.top_padding, theme.directory_name);

        // Only format and draw the rows that can be on screen.
        const first_visible_row = rowIndexAt(self.scroll.offset_in_points - first_row_top, line_height);
        const last_visible_row = rowIndexAt(self.scroll.offset_in_points + area.height - first_row_top, line_height) + 1;
        var row_index = first_visible_row;
        while (row_index < @min(last_visible_row, self.listing.entries.len)) : (row_index += 1) {
            const entry = self.listing.entries[row_index];
            const row_y = content_top + first_row_top + @as(f32, @floatFromInt(row_index)) * line_height;

            const row_rect: core.Rect = .{ .x = area.x, .y = row_y, .width = area.width, .height = line_height };
            if (row_index == self.selected_index) {
                renderer.drawRect(row_rect, .{ .fill_color = theme.selection_background });
            } else if (mouse.isOver(row_rect) and mouse.isOver(area) and !self.scrollbar.isDragging()) {
                renderer.drawRect(row_rect, .{ .fill_color = theme.hover_background });
            }

            draw_helpers.drawPermissions(renderer, font, left, row_y, entry);
            var size_buffer: [16]u8 = undefined;
            const size_x = left + 11 * character_width;
            draw_helpers.drawRightAligned(renderer, font, directory.formatSize(&size_buffer, entry.size_in_bytes), size_x, 6, row_y, theme.size);
            var date_buffer: [32]u8 = undefined;
            const date_x = size_x + 8 * character_width;
            renderer.drawText(font, directory.formatDate(&date_buffer, entry.modified_time_in_seconds, now_in_seconds), date_x, row_y, theme.time);
            const name_x = date_x + 14 * character_width;
            const name_color = if (entry.is_directory) theme.directory_name else theme.text;
            // Long names are shortened in the middle, keeping their ends (and extensions).
            var name_buffer: [512]u8 = undefined;
            const room = area.x + area.width - name_x - theme.side_padding - theme.scrollbar_width;
            renderer.drawText(font, core.fitText(&name_buffer, entry.name, font, room, .middle), name_x, row_y, name_color);
        }

        self.scrollbar.draw(renderer, area, content_height, self.scroll.offset_in_points);
        return outcome;
    }

    /// A click selects the entry under the mouse; a double click on it opens it (like RET).
    fn handleClick(self: *Dired, mouse: core.Mouse, area: core.Rect, content_height: f32, first_row_top: f32, line_height: f32) MouseOutcome {
        if (!mouse.left_button_was_pressed) return .{};
        const scrollbar_width: f32 = if (content_height > area.height) theme.scrollbar_width else 0;
        const inside = mouse.x_in_points >= area.x and mouse.x_in_points < area.x + area.width - scrollbar_width and
            mouse.y_in_points >= area.y and mouse.y_in_points < area.y + area.height;
        if (!inside) return .{};
        // Rows are evenly spaced, so which one is under the mouse is a division.
        const row_float = (mouse.y_in_points - area.y + self.scroll.offset_in_points - first_row_top) / line_height;
        if (row_float < 0) return .{ .clicked = true };
        const row: usize = @intFromFloat(row_float);
        if (row >= self.listing.entries.len) return .{ .clicked = true };
        self.selected_index = row;
        return .{ .clicked = true, .open_selected = mouse.click_count >= 2 };
    }
};

/// What a click in dired asks the editor to do.
pub const MouseOutcome = struct {
    clicked: bool = false,
    /// A double click: open the selected entry.
    open_selected: bool = false,
};

/// Which row a content position falls in (0 if above the first row).
fn rowIndexAt(position_from_first_row: f32, line_height: f32) usize {
    if (position_from_first_row <= 0) return 0;
    return @intFromFloat(position_from_first_row / line_height);
}

// ---- Commands ----

/// The commands for a directory buffer (bound in `keymap` below, and in M-x).
pub const commands = struct {
    pub const next_line = Command{ .name = "directory-next", .description = "Move to the next entry", .run = nextLine };
    pub const previous_line = Command{ .name = "directory-previous", .description = "Move to the previous entry", .run = previousLine };
    pub const find_file = Command{ .name = "directory-open", .description = "Open the selected file or directory", .run = findFile };
    pub const back = Command{ .name = "directory-back", .description = "Go back to what was shown before", .run = back_ };
    pub const up_directory = Command{ .name = "directory-up", .description = "Show the parent directory", .run = upDirectory };
    pub const revert = Command{ .name = "reload-file", .description = "Read the directory again", .run = revertDirectory };


    fn back_(context: *Context) !void {
        context.editor.goBack();
    }
    fn dired(context: *Context) ?*Dired {
        return context.editor.focusedDired();
    }

    fn nextLine(context: *Context) !void {
        const view = dired(context) orelse return;
        for (0..context.repeatCount()) |_| view.selectNext();
    }

    fn previousLine(context: *Context) !void {
        const view = dired(context) orelse return;
        for (0..context.repeatCount()) |_| view.selectPrevious();
    }

    fn findFile(context: *Context) !void {
        const view = dired(context) orelse return;
        const entry = view.selectedEntry() orelse return;
        if (std.mem.eql(u8, entry.name, "..")) return upDirectory(context);
        const path = try directory.joinPath(context.editor.allocator, view.path, entry.name);
        defer context.editor.allocator.free(path);
        try context.editor.openPath(path, null);
    }

    fn upDirectory(context: *Context) !void {
        const view = dired(context) orelse return;
        if (std.mem.eql(u8, view.path, "/")) return;
        // Select the directory we came out of, like Emacs does. (openPath opens the new
        // view before closing this one, so these slices of our path stay valid.)
        try context.editor.openPath(directory.parentPath(view.path), directory.lastPathComponent(view.path));
    }

    fn revertDirectory(context: *Context) !void {
        const view = dired(context) orelse return;
        try view.refresh();
    }
};

pub const keymap = [_]command.Binding{
    bind("n", &commands.next_line),
    bind("C-n", &commands.next_line),
    bind("<down>", &commands.next_line),
    bind("p", &commands.previous_line),
    bind("C-p", &commands.previous_line),
    bind("<up>", &commands.previous_line),
    bind("RET", &commands.find_file),
    bind("^", &commands.up_directory),
    bind("-", &commands.up_directory),
    bind("q", &commands.back),
    bind("g", &commands.revert),
};
