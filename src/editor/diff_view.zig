//! A side-by-side diff: the old file on the left, the new one on the right, each shown
//! exactly as it is (no blank padding lines). Changed parts are highlighted, and a ribbon
//! in the gutter between them connects each change on one side to where it sits on the
//! other: a deletion narrows to the point where it used to be, an insertion widens out
//! from where it goes.
//!
//! Each side is a text view: move around, select, search and copy in either (click one,
//! or C-c o, to switch). The right side can be edited when it's a file on disk, and C-x
//! C-s saves it; the diff is worked out again as you type. The left side, and a right
//! side that's a version rather than the file (the staged copy, a commit), are
//! read-only: an edit there just says so.
//!
//! Scrolling is synced by default: scroll either side and the other follows so matching
//! lines stay level, sliding through changed parts in proportion. `s` (or C-c s) scrolls
//! the two sides independently instead; the ribbons stretch to keep connecting them.
//! Sideways, the two sides always scroll together, so their columns stay lined up.
//!
//! On a read-only side, single letters are the diff's keys (n, p, s, q, RET); on the
//! editable side they type, and the diff's keys are M-n, M-p, C-c s, C-c q, C-c C-o.

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const diff = @import("diff.zig");
const directory = @import("directory.zig");
const lane_scrollbar = @import("lane_scrollbar.zig");
const text_view_module = @import("text_view.zig");
const TextView = text_view_module.TextView;
const FileBuffer = @import("file_buffer.zig").FileBuffer;
const grammars = @import("grammars.zig");
const variables_module = @import("variables.zig");
const Variables = variables_module.Variables;
const CursorLook = @import("editor.zig").CursorLook;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

/// Which of the diff's two sides: the old version (left) or the new one (right).
pub const Side = enum { left, right };

/// The width of the gutter between the two sides, where the ribbons are drawn.
const gutter_width = 64;
/// Space above and below the file name in each side's header.
const header_padding = 4;
const divider_width = 1;
/// The thinnest a ribbon gets (a deletion's tip), so it stays visible.
const thinnest_ribbon = 2;
/// Jumping to a change puts it this far down the view (a third of the way).
const jump_position = 1.0 / 3.0;

/// One side of the diff: its text, in a buffer of its own, and a text view of it.
const DiffSide = struct {
    /// On the heap: the view points to it, and the diff gets moved.
    file: *FileBuffer,
    view: TextView,
    /// The file's absolute path. The left side of a git diff shows an older version of
    /// the same file, so both sides can have the same path. Owned.
    path: []u8,
    /// Shown above the side: the path, or for a git diff, which version it is. Owned.
    label: []u8,
    /// This side's lane in the scrollbar: its mouse state, and its changes as marks.
    lane_mouse: lane_scrollbar.LaneMouse = .{},
    lane_marks: []lane_scrollbar.Mark = &.{},

    fn init(allocator: std.mem.Allocator, version: Version, font: *const core.Font) !DiffSide {
        const file = try allocator.create(FileBuffer);
        errdefer allocator.destroy(file);
        file.* = if (version.text) |text| try FileBuffer.initVersion(allocator, text, version.path) else try FileBuffer.open(allocator, version.path);
        errdefer file.deinit();
        file.buffer.read_only = !version.editable;
        useGrammar(file);
        var view = try TextView.init(allocator, file, font);
        errdefer view.deinit();
        const owned_path = try allocator.dupe(u8, version.path);
        errdefer allocator.free(owned_path);
        return .{ .file = file, .view = view, .path = owned_path, .label = try allocator.dupe(u8, version.label) };
    }

    fn deinit(self: *DiffSide, allocator: std.mem.Allocator) void {
        self.view.deinit();
        self.file.deinit();
        allocator.destroy(self.file);
        allocator.free(self.path);
        allocator.free(self.label);
        allocator.free(self.lane_marks);
    }

    fn lineCount(self: *const DiffSide) usize {
        return self.file.buffer.lineCount();
    }
};

/// Colours a side's text, if its language's grammar is installed.
fn useGrammar(file: *FileBuffer) void {
    const registry = grammars.active orelse return;
    if (registry.forLanguage(file.language)) |grammar| file.useGrammar(grammar);
}

/// One side of a diff, as `DiffView.openTexts` takes it.
pub const Version = struct {
    /// Its text, or null for the file at `path` as it is on disk.
    text: ?[]const u8 = null,
    /// The file it's a version of (absolute).
    path: []const u8,
    /// What to call it above its side.
    label: []const u8,
    /// Whether it can be edited (and saved to `path`): only the file itself, on the right.
    editable: bool = false,
};

/// One side-by-side diff open as a buffer: a buffer in the buffer list (C-x b) comparing
/// two versions of a file. It's opened with RET on a file in the git status or in a
/// commit, or from the command line with --diff. Each diff opened makes another
/// `DiffView`; opening the same two versions of the same file again replaces the old one.
///
/// It holds the two sides (each its own file buffer and text view, see `DiffSide`), the
/// blocks of lines that differ between them (worked out again after an edit), which side
/// the keys go to, how the two sides scroll, and the change last jumped to. The keys
/// shared by every diff buffer are `commands`, `keymap` and `edit_keymap` below.
pub const DiffView = struct {
    allocator: std.mem.Allocator,
    font: *const core.Font,
    left: DiffSide,
    right: DiffSide,
    blocks: []diff.Block,
    /// Each side's `edit_count` when `blocks` were worked out: an edit since means again.
    left_edits: u64 = 0,
    right_edits: u64 = 0,
    /// The side keys go to.
    focus: Side = .right,
    /// Scroll both sides together (the default), or each on its own.
    synced: bool = true,
    /// The side being scrolled; when synced, the other one follows it.
    leader: Side = .left,
    /// The change last jumped to with n / p (an index into `blocks`).
    current_change: ?usize = null,
    /// From the last draw: how tall each side is, for jumping to changes.
    visible_height: f32 = 0,
    /// The editor's variables, with what a side of a diff can't have turned off (wrapping,
    /// line numbers, pinned lines, focus mode): the text views read these.
    side_variables: Variables = .{},

    /// Compares two files: the right one can be edited.
    pub fn open(allocator: std.mem.Allocator, left_path: []const u8, right_path: []const u8, font: *const core.Font) !DiffView {
        return openTexts(allocator, .{ .path = left_path, .label = left_path }, .{ .path = right_path, .label = right_path, .editable = true }, font);
    }

    /// Compares two versions, like a file's last commit and its current state.
    pub fn openTexts(allocator: std.mem.Allocator, left_version: Version, right_version: Version, font: *const core.Font) !DiffView {
        var left = try DiffSide.init(allocator, left_version, font);
        errdefer left.deinit(allocator);
        var right = try DiffSide.init(allocator, right_version, font);
        errdefer right.deinit(allocator);
        var self: DiffView = .{ .allocator = allocator, .font = font, .left = left, .right = right, .blocks = &.{} };
        try self.compare();
        // Keys go to the side that can be edited, else the new side.
        self.focus = .right;
        if (self.onlySide()) |side| self.focus = side;
        return self;
    }

    /// Works the changes out again, from both sides as they are now.
    fn compare(self: *DiffView) !void {
        const left_lines = try diff.splitLines(self.allocator, self.left.file.buffer.contiguousText());
        defer self.allocator.free(left_lines);
        const right_lines = try diff.splitLines(self.allocator, self.right.file.buffer.contiguousText());
        defer self.allocator.free(right_lines);
        const blocks = try diff.diffLines(self.allocator, left_lines, right_lines);
        errdefer self.allocator.free(blocks);
        const left_marks = try laneMarks(self.allocator, blocks, .left);
        errdefer self.allocator.free(left_marks);
        const right_marks = try laneMarks(self.allocator, blocks, .right);
        self.allocator.free(self.blocks);
        self.allocator.free(self.left.lane_marks);
        self.allocator.free(self.right.lane_marks);
        self.blocks = blocks;
        self.left.lane_marks = left_marks;
        self.right.lane_marks = right_marks;
        self.left_edits = self.left.file.buffer.edit_count;
        self.right_edits = self.right.file.buffer.edit_count;
        if (self.current_change) |index| if (index >= blocks.len) {
            self.current_change = null;
        };
    }

    /// Each change as a mark in one side's scrollbar lane: on the left, the lines that
    /// were removed (red); on the right, the lines that were added (green). A changed
    /// block is both. A change with no lines on a side has no mark there.
    fn laneMarks(allocator: std.mem.Allocator, blocks: []const diff.Block, side: Side) ![]lane_scrollbar.Mark {
        var marks: std.ArrayList(lane_scrollbar.Mark) = .empty;
        errdefer marks.deinit(allocator);
        for (blocks) |block| {
            if (!isChange(block)) continue;
            const range = blockRange(block, side);
            if (range.end == range.start) continue;
            const color = if (side == .left) theme.lane_removed else theme.lane_added;
            try marks.append(allocator, .{ .start_line = range.start, .end_line = range.end, .color = color });
        }
        return marks.toOwnedSlice(allocator);
    }

    /// Colours each side that isn't coloured yet: for a diff opened before the grammars
    /// were ready (the --diff command line).
    pub fn colourSides(self: *DiffView) void {
        useGrammar(self.left.file);
        useGrammar(self.right.file);
    }

    pub fn deinit(self: *DiffView) void {
        self.allocator.free(self.blocks);
        self.left.deinit(self.allocator);
        self.right.deinit(self.allocator);
    }

    pub fn leftPath(self: *const DiffView) []const u8 {
        return self.left.path;
    }

    pub fn rightPath(self: *const DiffView) []const u8 {
        return self.right.path;
    }

    /// What each side is called, like "fuzzy.zig (HEAD)" and "fuzzy.zig".
    pub fn leftLabel(self: *const DiffView) []const u8 {
        return self.left.label;
    }

    pub fn rightLabel(self: *const DiffView) []const u8 {
        return self.right.label;
    }

    /// The text view keys go to.
    pub fn focusedView(self: *DiffView) *TextView {
        return &self.sideOf(self.focus).view;
    }

    /// Whether the side keys go to can't be edited (so single letters are the diff's keys).
    pub fn focusIsReadOnly(self: *const DiffView) bool {
        const side = if (self.focus == .left) &self.left else &self.right;
        return side.file.buffer.read_only;
    }

    /// The right side, if it's been edited and not saved: the editor asks before closing it.
    pub fn unsavedFile(self: *const DiffView) ?*const FileBuffer {
        return if (self.right.file.buffer.is_modified) self.right.file else null;
    }

    /// The line (0-based) on the new side that RET opens the file at.
    pub fn lineToVisit(self: *const DiffView) usize {
        if (self.current_change) |index| return self.blocks[index].right_start;
        const side: Side = if (self.onlySide()) |only| only else .right;
        const the_side = if (side == .left) &self.left else &self.right;
        const looking_at = the_side.view.scroll.offset_in_points + self.visible_height * jump_position - theme.top_padding;
        const line: usize = @intFromFloat(@max(0, looking_at / self.lineHeight()));
        return @min(line, the_side.lineCount() -| 1);
    }

    /// Scrolls to the first change (the top if there's none).
    pub fn showFirstChange(self: *DiffView) void {
        for (self.blocks) |block| {
            if (isChange(block)) return self.showRightLine(block.right_start);
        }
    }

    /// Scrolls so the right side's `line` (0-based) sits a third of the way down, and the
    /// left side's matching line level with it. The right side's cursor goes there too.
    pub fn showRightLine(self: *DiffView, line: usize) void {
        self.leader = .right;
        // The first draw hasn't measured the view yet; assume a screenful of lines.
        const view_height = if (self.visible_height > 0) self.visible_height else 40 * self.lineHeight();
        const offset = @max(0, self.lineTop(@floatFromInt(line)) - view_height * jump_position);
        const scroll = &self.right.view.scroll;
        scroll.target_offset_in_points = offset;
        scroll.offset_in_points = offset;
        const buffer = &self.right.file.buffer;
        self.right.view.setCursor(buffer.lineStart(@min(line, buffer.lineCount() - 1)));
        self.right.view.cursor_moved = false; // already in view
        // The change it's in (or the one after it), so n and p carry on from there.
        for (self.blocks, 0..) |block, index| {
            if (isChange(block) and block.right_end >= line) {
                self.current_change = index;
                break;
            }
        }
    }

    fn sideOf(self: *DiffView, side: Side) *DiffSide {
        return switch (side) {
            .left => &self.left,
            .right => &self.right,
        };
    }

    pub fn other(side: Side) Side {
        return if (side == .left) .right else .left;
    }

    // ---- Rows ----
    // Lines are all one row of the font's line height, as in the text view (its sides
    // don't wrap).

    fn lineHeight(self: *const DiffView) f32 {
        return self.font.line_height_in_points;
    }

    /// Where a line starts, in content coordinates (0 is the top, before scrolling).
    /// Works for fractional lines and for the line just past the end.
    fn lineTop(self: *const DiffView, line: f32) f32 {
        return theme.top_padding + line * self.lineHeight();
    }

    fn contentHeight(self: *const DiffView, side: Side) f32 {
        const lines = if (side == .left) self.left.lineCount() else self.right.lineCount();
        return self.lineTop(@floatFromInt(lines)) + theme.top_padding;
    }

    // ---- Synced scrolling ----

    /// Where a (fractional) line on one side corresponds to on the other. Lines in an
    /// unchanged block map one to one; inside a change, proportionally, so a 1-line change
    /// that became 10 lines spreads across all 10. A deletion's lines all map to the point
    /// where they used to be, which is what makes the other side pause while you scroll
    /// past it.
    fn mapLine(self: *const DiffView, line: f32, from: Side) f32 {
        var last_from_end: f32 = 0;
        var last_to_end: f32 = 0;
        for (self.blocks) |block| {
            const from_start: f32 = @floatFromInt(if (from == .left) block.left_start else block.right_start);
            const from_end: f32 = @floatFromInt(if (from == .left) block.left_end else block.right_end);
            const to_start: f32 = @floatFromInt(if (from == .left) block.right_start else block.left_start);
            const to_end: f32 = @floatFromInt(if (from == .left) block.right_end else block.left_end);
            last_from_end = from_end;
            last_to_end = to_end;
            if (from_end > from_start and line < from_end) {
                const fraction = (line - from_start) / (from_end - from_start);
                return to_start + fraction * (to_end - to_start);
            }
        }
        // Past the last line: carry on one to one.
        return last_to_end + (line - last_from_end);
    }

    /// The follower's scroll position that puts the line matching the leader's middle line
    /// level with it.
    fn followerOffset(self: *const DiffView, leader_offset: f32) f32 {
        const height = self.lineHeight();
        const middle = leader_offset + self.visible_height / 2;
        const leader_line = (middle - theme.top_padding) / height;
        const follower_line = self.mapLine(leader_line, self.leader);
        return self.lineTop(follower_line) - self.visible_height / 2;
    }

    /// Moves both sides for this frame, before anything's drawn (so the highlights behind
    /// the text and the text agree). The wheel scrolls the side under the mouse; moving a
    /// side's cursor makes it lead. When synced the other side is placed to match.
    /// Sideways they always move as one.
    fn updateScrolling(self: *DiffView, left_area: core.Rect, right_area: core.Rect, scroll_delta: f32, scroll_delta_x: f32, seconds: f32, mouse: core.Mouse) void {
        if (scroll_delta != 0 or scroll_delta_x != 0) {
            self.leader = if (mouse.x_in_points >= right_area.x) .right else .left;
        } else if (self.sideOf(self.focus).view.cursor_moved) {
            self.leader = self.focus;
        }
        const leader = self.sideOf(self.leader);
        const follower_side = other(self.leader);
        const follower = self.sideOf(follower_side);
        const leader_area = if (self.leader == .left) left_area else right_area;
        const follower_area = if (self.leader == .left) right_area else left_area;
        leader.view.scroll.update(scroll_delta, @max(0, self.contentHeight(self.leader) - leader_area.height), seconds);
        const follower_max = @max(0, self.contentHeight(follower_side) - follower_area.height);
        if (self.synced) {
            // Follows exactly, every frame, so the two sides glide together.
            const offset = std.math.clamp(self.followerOffset(leader.view.scroll.offset_in_points), 0, follower_max);
            follower.view.scroll.offset_in_points = offset;
            follower.view.scroll.target_offset_in_points = offset;
        } else {
            follower.view.scroll.update(0, follower_max, seconds);
        }
        // Sideways: as far as the widest line on either side needs, both the same.
        const widest = @max(self.left.view.widest_row, self.right.view.widest_row);
        const character_width = self.font.measureLineWidth("m");
        const text_width = @min(left_area.width, right_area.width - 2 * theme.lane_width) - 2 * theme.side_padding;
        leader.view.horizontal_scroll.update(scroll_delta_x, @max(0, widest + 2 * character_width - text_width), seconds);
        follower.view.horizontal_scroll = leader.view.horizontal_scroll;
        // Both measure their width from the same widest line, so neither holds the other back.
        self.left.view.widest_row = widest;
        self.right.view.widest_row = widest;
    }

    // ---- Moving between changes ----

    fn isChange(block: diff.Block) bool {
        return block.kind != .equal;
    }

    /// n / p: the next or previous change, placed a third of the way down. Both sides go
    /// there (when synced, the right side follows the left).
    fn jumpToChange(self: *DiffView, direction: enum { next, previous }) bool {
        const count = self.blocks.len;
        var index: ?usize = null;
        switch (direction) {
            .next => {
                var candidate = if (self.current_change) |current| current + 1 else 0;
                while (candidate < count) : (candidate += 1) if (isChange(self.blocks[candidate])) {
                    index = candidate;
                    break;
                };
            },
            .previous => {
                var candidate = self.current_change orelse count;
                while (candidate > 0) {
                    candidate -= 1;
                    if (isChange(self.blocks[candidate])) {
                        index = candidate;
                        break;
                    }
                }
            },
        }
        const found = index orelse return false;
        self.current_change = found;
        const block = self.blocks[found];
        const placement = self.visible_height * jump_position;
        self.leader = .left;
        self.left.view.scroll.target_offset_in_points = @max(0, self.lineTop(@floatFromInt(block.left_start)) - placement);
        self.right.view.scroll.target_offset_in_points = @max(0, self.lineTop(@floatFromInt(block.right_start)) - placement);
        // The side with the keys goes to the change, so editing carries on from there.
        const focused = self.sideOf(self.focus);
        const line = if (self.focus == .left) block.left_start else block.right_start;
        focused.view.setCursor(focused.file.buffer.lineStart(@min(line, focused.lineCount() - 1)));
        focused.view.cursor_moved = false; // placed by the jump, not by keeping it in view
        return true;
    }

    // ---- Drawing ----

    /// A new file has nothing on the left, a deleted one nothing on the right: then only
    /// the other side is worth showing.
    pub fn onlySide(self: *const DiffView) ?Side {
        if (self.left.file.buffer.length() == 0 and self.right.file.buffer.length() > 0) return .right;
        if (self.right.file.buffer.length() == 0 and self.left.file.buffer.length() > 0) return .left;
        return null;
    }

    /// Before drawing: the diff again if either side was edited, and the variables the
    /// sides are drawn with.
    fn prepare(self: *DiffView, variables: *const Variables) void {
        if (self.left.file.buffer.edit_count != self.left_edits or self.right.file.buffer.edit_count != self.right_edits) {
            self.compare() catch {};
        }
        self.side_variables = variables.*;
        self.side_variables.set(text_view_module.wrap_lines, false);
        self.side_variables.set(text_view_module.line_numbers, false);
        self.side_variables.set(text_view_module.sticky_lines, false);
        self.side_variables.set(text_view_module.focus_mode, false);
        self.side_variables.set(text_view_module.git_gutter, false);
        self.left.view.variables = &self.side_variables;
        self.right.view.variables = &self.side_variables;
    }

    /// A side's text view, drawn over its highlights. Its scrolling's already been done
    /// (`updateScrolling`), so it's given none; its cursor keeps the look it's given.
    fn drawSide(self: *DiffView, renderer: *core.Renderer, side: Side, area: core.Rect, mouse: core.Mouse, look: CursorLook, overlay_width: f32) void {
        const the_side = self.sideOf(side);
        the_side.view.overlay_width = overlay_width;
        if (mouse.left_button_was_pressed and mouse.isOver(area)) self.focus = side;
        const side_look: CursorLook = if (side == self.focus) look else .outline;
        _ = the_side.view.draw(renderer, area, 0, 0, 0, mouse, side_look, null);
    }

    fn drawOneSide(self: *DiffView, renderer: *core.Renderer, area: core.Rect, side: Side, scroll_delta: f32, scroll_delta_x: f32, seconds: f32, mouse: core.Mouse, home_path: []const u8, look: CursorLook) void {
        const header_height = self.lineHeight() + 2 * header_padding;
        const bar_width = 3;
        const content: core.Rect = .{ .x = area.x + bar_width, .y = area.y + header_height, .width = area.width - bar_width, .height = area.height - header_height };
        self.visible_height = content.height;
        self.focus = side;
        self.leader = side;
        const the_side = self.sideOf(side);
        the_side.view.scroll.update(scroll_delta, @max(0, self.contentHeight(side) - content.height), seconds);
        const character_width = self.font.measureLineWidth("m");
        the_side.view.horizontal_scroll.update(scroll_delta_x, @max(0, the_side.view.widest_row + 2 * character_width - (content.width - 2 * theme.side_padding)), seconds);

        renderer.setClip(content);
        self.drawSide(renderer, side, content, mouse, look, 0);
        renderer.setClip(null);
        const bar_color = if (side == .right) theme.diff_inserted_marker else theme.diff_deleted_marker;
        renderer.drawRect(.{ .x = area.x, .y = content.y, .width = bar_width, .height = content.height }, .{ .fill_color = bar_color });
        renderer.drawRect(.{ .x = area.x, .y = area.y, .width = area.width, .height = header_height }, .{ .fill_color = theme.diff_header });
        self.drawHeader(renderer, the_side.label, .{ .x = area.x, .y = area.y, .width = area.width, .height = header_height }, home_path, the_side.file);
    }

    /// Lays out the area: left side, gutter, right side, each side with a header naming
    /// its file, and the scrollbar over the right edge: two lanes, one per side. Each
    /// part is clipped to itself, so a long line stops at its side's edge.
    pub fn draw(self: *DiffView, renderer: *core.Renderer, area: core.Rect, scroll_delta: f32, scroll_delta_x: f32, seconds: f32, mouse: core.Mouse, home_path: []const u8, variables: *const Variables, look: CursorLook) void {
        const zone = core.profiler.zone(@src());
        defer zone.end();
        self.prepare(variables);
        if (self.onlySide()) |side| return self.drawOneSide(renderer, area, side, scroll_delta, scroll_delta_x, seconds, mouse, home_path, look);
        const header_height = self.lineHeight() + 2 * header_padding;
        const content_top = area.y + header_height;
        const content_height = area.height - header_height;
        const pane_width = @round((area.width - gutter_width) / 2);
        const gutter_x = area.x + pane_width;
        const right_x = gutter_x + gutter_width;
        const left_area: core.Rect = .{ .x = area.x, .y = content_top, .width = pane_width, .height = content_height };
        const gutter: core.Rect = .{ .x = gutter_x, .y = content_top, .width = gutter_width, .height = content_height };
        const right_area: core.Rect = .{ .x = right_x, .y = content_top, .width = area.x + area.width - right_x, .height = content_height };
        // The scrollbar's lanes, side by side: the left file's, then the right file's.
        const lanes_x = area.x + area.width - 2 * theme.lane_width;
        const lane_areas = [_]core.Rect{
            .{ .x = lanes_x, .y = content_top, .width = theme.lane_width, .height = content_height },
            .{ .x = lanes_x + theme.lane_width, .y = content_top, .width = theme.lane_width, .height = content_height },
        };
        self.visible_height = content_height;

        // A click or drag in a lane scrolls that side (and the other follows when synced).
        var lane_has_mouse = false;
        for ([_]Side{ .left, .right }, lane_areas) |side, lane_area| {
            const lane = self.laneOf(side);
            if (self.sideOf(side).lane_mouse.handleMouse(lane_area, &lane, mouse)) |line| self.centerOnLine(side, line);
            lane_has_mouse = lane_has_mouse or mouse.isOver(lane_area) or self.sideOf(side).lane_mouse.is_dragging;
        }
        self.updateScrolling(left_area, right_area, scroll_delta, scroll_delta_x, seconds, mouse);

        renderer.drawRect(gutter, .{ .fill_color = theme.diff_gutter });
        // The lanes get the mouse before the right side's text.
        const text_mouse: core.Mouse = if (lane_has_mouse) .{} else mouse;
        renderer.setClip(left_area);
        self.drawHighlights(renderer, .left, left_area);
        self.drawSide(renderer, .left, left_area, text_mouse, look, 1);
        renderer.setClip(right_area);
        self.drawHighlights(renderer, .right, right_area);
        self.drawSide(renderer, .right, right_area, text_mouse, look, 2 * theme.lane_width);
        renderer.setClip(gutter);
        self.drawRibbons(renderer, gutter);
        renderer.setClip(null);
        renderer.drawRect(.{ .x = lanes_x, .y = content_top, .width = 2 * theme.lane_width, .height = content_height }, .{ .fill_color = theme.lane_track });
        for ([_]Side{ .left, .right }, lane_areas) |side, lane_area| {
            const lane = self.laneOf(side);
            lane_scrollbar.drawLane(renderer, lane_area, &lane, self.sideOf(side).lane_mouse.is_dragging);
        }

        // The headers, and the dividers along the gutter's edges.
        renderer.drawRect(.{ .x = area.x, .y = area.y, .width = area.width, .height = header_height }, .{ .fill_color = theme.diff_header });
        self.drawHeader(renderer, self.left.label, .{ .x = area.x, .y = area.y, .width = pane_width, .height = header_height }, home_path, self.left.file);
        self.drawHeader(renderer, self.right.label, .{ .x = right_x, .y = area.y, .width = right_area.width, .height = header_height }, home_path, self.right.file);
        for ([_]f32{ gutter_x, right_x - divider_width }) |x| {
            renderer.drawRect(.{ .x = x, .y = area.y, .width = divider_width, .height = area.height }, .{ .fill_color = theme.diff_divider });
        }
    }

    /// What one side's scrollbar lane shows.
    fn laneOf(self: *DiffView, side: Side) lane_scrollbar.Lane {
        const the_side = self.sideOf(side);
        const height = self.lineHeight();
        return .{
            .line_count = the_side.lineCount(),
            .marks = the_side.lane_marks,
            .view_first_line = (the_side.view.scroll.offset_in_points - theme.top_padding) / height,
            .view_line_count = self.visible_height / height,
        };
    }

    /// Scrolls one side (gliding) so `line` is in its middle; when synced, the other follows.
    fn centerOnLine(self: *DiffView, side: Side, line: f32) void {
        self.leader = side;
        self.sideOf(side).view.scroll.target_offset_in_points = self.lineTop(line) - self.visible_height / 2;
    }

    /// The side's name above it, shortened to fit (folders abbreviated first), with "**"
    /// after it once it's been edited and not saved.
    fn drawHeader(self: *const DiffView, renderer: *core.Renderer, file_path: []const u8, header: core.Rect, home_path: []const u8, file: *const FileBuffer) void {
        var path_buffer: [1024]u8 = undefined;
        const full = directory.formatPathForDisplay(&path_buffer, file_path, home_path, false);
        var fitted_buffer: [1024]u8 = undefined;
        const fitted = core.fitPath(&fitted_buffer, full, self.font, header.width - 2 * theme.side_padding - 4 * self.font.measureLineWidth("m"));
        renderer.drawText(self.font, fitted, header.x + theme.side_padding, header.y + header_padding, theme.title_text);
        if (file.buffer.is_modified) {
            renderer.drawText(self.font, "**", header.x + theme.side_padding + self.font.measureLineWidth(fitted) + self.font.measureLineWidth(" "), header.y + header_padding, theme.text);
        }
    }

    fn blockRange(block: diff.Block, side: Side) struct { start: usize, end: usize } {
        return switch (side) {
            .left => .{ .start = block.left_start, .end = block.left_end },
            .right => .{ .start = block.right_start, .end = block.right_end },
        };
    }

    fn blockColor(kind: diff.BlockKind) core.Color {
        return switch (kind) {
            .equal => theme.background,
            .deleted => theme.diff_deleted,
            .inserted => theme.diff_inserted,
            .changed => theme.diff_changed,
        };
    }

    /// Highlights behind changed lines; a thin line where the other side's lines are
    /// missing from this one (where they used to be, or where they'll go). Drawn before
    /// the side's text view, which paints no background of its own.
    fn drawHighlights(self: *DiffView, renderer: *core.Renderer, side: Side, area: core.Rect) void {
        const offset = self.sideOf(side).view.scroll.offset_in_points;
        const height = self.lineHeight();
        const top_of_view = offset;
        const bottom_of_view = offset + area.height;
        for (self.blocks) |block| {
            if (!isChange(block)) continue;
            const range = blockRange(block, side);
            const block_top = self.lineTop(@floatFromInt(range.start));
            const block_bottom = self.lineTop(@floatFromInt(range.end));
            if (block_bottom < top_of_view - height or block_top > bottom_of_view + height) continue;
            const y = area.y + block_top - offset;
            if (range.end > range.start) {
                renderer.drawRect(.{ .x = area.x, .y = y, .width = area.width, .height = block_bottom - block_top }, .{ .fill_color = blockColor(block.kind) });
            } else {
                // A thin line in the ribbon's own colour, so it carries straight on into
                // the ribbon. It sits just below the gap, at whole pixels: its top edge is the
                // same height as the ribbon's and the other side's lines, so they make one
                // straight line.
                const line: core.Rect = .{ .x = area.x, .y = snapToPixel(renderer, y), .width = area.width, .height = thinnest_ribbon };
                renderer.drawRect(line, .{ .fill_color = blockColor(block.kind) });
            }
        }
    }

    fn drawRibbons(self: *DiffView, renderer: *core.Renderer, gutter: core.Rect) void {
        for (self.blocks) |block| {
            if (!isChange(block)) continue;
            // Each end at whole pixels, like the highlights and lines it joins. A side with
            // no lines (a deletion or insertion) ends in exactly the thin line's span, just
            // below the gap, so the ribbon's top edge carries straight on from the line's.
            const left_top = snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.left_start)) - self.left.view.scroll.offset_in_points);
            const right_top = snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.right_start)) - self.right.view.scroll.offset_in_points);
            const edges: core.Renderer.RibbonEdges = .{
                .left_top = left_top,
                .left_bottom = if (block.left_end > block.left_start)
                    snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.left_end)) - self.left.view.scroll.offset_in_points)
                else
                    left_top + thinnest_ribbon,
                .right_top = right_top,
                .right_bottom = if (block.right_end > block.right_start)
                    snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.right_end)) - self.right.view.scroll.offset_in_points)
                else
                    right_top + thinnest_ribbon,
            };
            renderer.drawRibbon(gutter.x, gutter.width, edges, thinnest_ribbon, blockColor(block.kind), blockColor(block.kind));
        }
    }
};

/// Rounds a height to the nearest whole screen pixel, so edges are crisp and things that
/// should line up land on exactly the same pixel row.
fn snapToPixel(renderer: *const core.Renderer, value: f32) f32 {
    return @round(value * renderer.pixels_per_point) / renderer.pixels_per_point;
}

// ---- Commands ----

/// The commands for a diff buffer (bound in `keymap` and `edit_keymap` below, and in
/// M-x).
pub const commands = struct {
    pub const next_change = Command{ .name = "diff-next-change", .description = "Jump to the next change", .run = nextChange };
    pub const previous_change = Command{ .name = "diff-previous-change", .description = "Jump to the previous change", .run = previousChange };
    pub const visit_file = Command{ .name = "diff-visit-file", .description = "Open the file at the line you're looking at", .run = visitFile };
    pub const back_to_status = Command{ .name = "diff-back", .description = "Go back to the git status or commit this was opened from", .run = backToStatus };
    pub const other_side = Command{ .name = "diff-other-side", .description = "Move the keys to the other side", .run = otherSide };
    pub const toggle_synced_scrolling = Command{ .name = "diff-toggle-synced-scrolling", .description = "Scroll both sides together, or each on its own", .run = toggleSyncedScrolling };

    fn diffView(context: *Context) ?*DiffView {
        return context.editor.focusedDiff();
    }

    fn nextChange(context: *Context) !void {
        const view = diffView(context) orelse return;
        if (!view.jumpToChange(.next)) context.editor.showMessage("No more changes", .{});
    }

    fn previousChange(context: *Context) !void {
        const view = diffView(context) orelse return;
        if (!view.jumpToChange(.previous)) context.editor.showMessage("No earlier changes", .{});
    }

    /// RET: the file itself, in its buffer, at the line being looked at: the change
    /// last jumped to, or else the line a third of the way down the new side.
    fn visitFile(context: *Context) !void {
        const view = diffView(context) orelse return;
        const line = view.lineToVisit();
        try context.editor.openFileAtLine(view.rightPath(), line + 1);
    }

    fn backToStatus(context: *Context) !void {
        context.editor.goBack();
    }

    /// C-c o: the keys go to the other side (as clicking it does).
    fn otherSide(context: *Context) !void {
        const view = diffView(context) orelse return;
        if (view.onlySide() != null) return;
        view.focus = DiffView.other(view.focus);
    }

    fn toggleSyncedScrolling(context: *Context) !void {
        const view = diffView(context) orelse return;
        view.synced = !view.synced;
        context.editor.showMessage("{s}", .{if (view.synced) "Scrolling both sides together" else "Scrolling each side on its own"});
    }
};

/// On the editable side, where single letters type: the diff's keys with a modifier.
/// They work on either side.
pub const edit_keymap = [_]command.Binding{
    bind("M-n", &commands.next_change),
    bind("M-p", &commands.previous_change),
    bind("C-c s", &commands.toggle_synced_scrolling),
    bind("C-c q", &commands.back_to_status),
    bind("C-c C-o", &commands.visit_file),
    bind("C-c o", &commands.other_side),
};

/// On a read-only side, as well: single letters, which can't type there anyway.
pub const keymap = [_]command.Binding{
    bind("n", &commands.next_change),
    bind("p", &commands.previous_change),
    bind("s", &commands.toggle_synced_scrolling),
    bind("q", &commands.back_to_status),
    bind("RET", &commands.visit_file),
};

test "the left side is read-only, and an edit on the right works the diff out again" {
    const allocator = std.testing.allocator;
    var view = try DiffView.openTexts(
        allocator,
        .{ .text = "one\ntwo\nthree\n", .path = "/a/b.txt", .label = "b.txt (HEAD)" },
        .{ .text = "one\nthree\n", .path = "/a/b.txt", .label = "b.txt" },
        undefined,
    );
    defer view.deinit();
    // The right side was given as text, so it's read-only too; open it up, as a file is.
    view.right.file.buffer.read_only = false;
    try std.testing.expectError(error.ReadOnly, view.left.file.buffer.replace(0, 0, "x"));
    const deleted = for (view.blocks) |block| {
        if (block.kind == .deleted) break block;
    } else return error.TestExpectedDeletion;
    try std.testing.expectEqual(1, deleted.left_start);
    // Putting "two" back on the right: no changes left.
    try view.right.file.buffer.replace(4, 4, "two\n");
    view.prepare(&variables_module.defaults);
    for (view.blocks) |block| try std.testing.expectEqual(diff.BlockKind.equal, block.kind);
    try std.testing.expect(view.unsavedFile() != null);
}
