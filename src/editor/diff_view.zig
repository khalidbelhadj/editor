//! A side-by-side diff: the old file on the left, the new one on the right, each shown
//! exactly as it is (no blank padding lines). Changed parts are highlighted, and a ribbon
//! in the gutter between them connects each change on one side to where it sits on the
//! other: a deletion narrows to the point where it used to be, an insertion widens out
//! from where it goes.
//!
//! Scrolling is synced by default: scroll either side and the other follows so matching
//! lines stay level, sliding through changed parts in proportion. Press `s` to scroll
//! the two sides independently instead; the ribbons stretch to keep connecting them.
//! Sideways, the two sides always scroll together, so their columns stay lined up.

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");
const diff = @import("diff.zig");
const directory = @import("directory.zig");
const Buffer = @import("buffer.zig").Buffer;
const lane_scrollbar = @import("lane_scrollbar.zig");
const Scrollbar = @import("scrollbar.zig").Scrollbar;
const text_view = @import("text_view.zig");
const code_line = @import("code_line.zig");
const syntax = @import("syntax.zig");
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const bind = command.bind;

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

/// One side of the diff: a file's text, shown read-only, with its own scrolling.
const DiffSide = struct {
    /// The whole text (owned).
    text: []u8,
    /// The file's absolute path. The left side of a git diff shows an older version of
    /// the same file, so both sides can have the same path.
    path: []u8,
    /// Shown above the side: the path, or for a git diff, which version it is.
    label: []u8,
    /// The text's lines (pointing into `text`).
    lines: []const []const u8,
    /// Each byte's colour, from the language's grammar (null without one). Owned.
    kinds: ?[]syntax.TokenKind,
    scroll: kit.Scroll = .{},
    /// Room for laying out one line with the font.
    layout_x_offsets: std.ArrayList(f32) = .empty,
    /// This side's lane in the scrollbar: its mouse state, and its changes as marks.
    lane_mouse: lane_scrollbar.LaneMouse = .{},
    lane_marks: []lane_scrollbar.Mark = &.{},

    /// Copies `text`, `path` and `label`.
    fn init(allocator: std.mem.Allocator, text: []const u8, path: []const u8, label: []const u8) !DiffSide {
        const owned_text = try allocator.dupe(u8, text);
        errdefer allocator.free(owned_text);
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        const owned_label = try allocator.dupe(u8, label);
        errdefer allocator.free(owned_label);
        return .{
            .text = owned_text,
            .path = owned_path,
            .label = owned_label,
            .lines = try diff.splitLines(allocator, owned_text),
            .kinds = @import("syntax_tree.zig").highlightText(allocator, syntax.Language.forPath(path), owned_text),
        };
    }

    fn fromFile(allocator: std.mem.Allocator, file_path: []const u8) !DiffSide {
        var buffer = try Buffer.initFromFile(allocator, file_path);
        defer buffer.deinit();
        return init(allocator, buffer.contiguousText(), file_path, file_path);
    }

    fn deinit(self: *DiffSide, allocator: std.mem.Allocator) void {
        allocator.free(self.lines);
        if (self.kinds) |kinds| allocator.free(kinds);
        allocator.free(self.text);
        allocator.free(self.path);
        allocator.free(self.label);
        allocator.free(self.lane_marks);
        self.layout_x_offsets.deinit(allocator);
    }
};

/// One side of a diff opened from text rather than a file (see `DiffView.openTexts`).
pub const Version = struct {
    text: []const u8,
    /// The file it's a version of (absolute).
    path: []const u8,
    /// What to call it above its side.
    label: []const u8,
};

pub const DiffView = struct {
    allocator: std.mem.Allocator,
    font: *const kit.Font,
    left: DiffSide,
    right: DiffSide,
    blocks: []diff.Block,
    /// Scroll both sides together (the default), or each on its own.
    synced: bool = true,
    /// The side being scrolled; when synced, the other one follows it.
    leader: Side = .left,
    /// The change last jumped to with n / p (an index into `blocks`).
    current_change: ?usize = null,
    /// From the last draw: how tall each side is, for jumping to changes.
    visible_height: f32 = 0,
    /// The scrollbar for a new or deleted file, which shows only one side.
    single_scrollbar: Scrollbar = .{},
    /// Sideways, one scroll for both sides, so their columns line up.
    horizontal: kit.Scroll = .{},
    /// The widest line drawn last frame, on either side, for how far sideways it scrolls.
    widest_line: f32 = 0,

    pub fn open(allocator: std.mem.Allocator, left_path: []const u8, right_path: []const u8, font: *const kit.Font) !DiffView {
        var left = try DiffSide.fromFile(allocator, left_path);
        errdefer left.deinit(allocator);
        var right = try DiffSide.fromFile(allocator, right_path);
        errdefer right.deinit(allocator);
        return fromPanes(allocator, left, right, font);
    }

    /// Compares two versions given as text, like a file's last commit and its current state.
    pub fn openTexts(allocator: std.mem.Allocator, left_version: Version, right_version: Version, font: *const kit.Font) !DiffView {
        var left = try DiffSide.init(allocator, left_version.text, left_version.path, left_version.label);
        errdefer left.deinit(allocator);
        var right = try DiffSide.init(allocator, right_version.text, right_version.path, right_version.label);
        errdefer right.deinit(allocator);
        return fromPanes(allocator, left, right, font);
    }

    fn fromPanes(allocator: std.mem.Allocator, left_pane: DiffSide, right_pane: DiffSide, font: *const kit.Font) !DiffView {
        var left = left_pane;
        var right = right_pane;
        const blocks = try diff.diffLines(allocator, left.lines, right.lines);
        errdefer allocator.free(blocks);
        left.lane_marks = try laneMarks(allocator, blocks, .left);
        errdefer allocator.free(left.lane_marks);
        right.lane_marks = try laneMarks(allocator, blocks, .right);
        return .{
            .allocator = allocator,
            .font = font,
            .left = left,
            .right = right,
            .blocks = blocks,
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
        for ([_]*DiffSide{ &self.left, &self.right }) |side| {
            if (side.kinds == null) side.kinds = @import("syntax_tree.zig").highlightText(self.allocator, syntax.Language.forPath(side.path), side.text);
        }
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

    /// The line (0-based) on the new side that RET opens the file at.
    pub fn lineToVisit(self: *const DiffView) usize {
        if (self.current_change) |index| return self.blocks[index].right_start;
        const side: Side = if (self.onlySide()) |only| only else .right;
        const the_side = switch (side) {
            .left => &self.left,
            .right => &self.right,
        };
        const looking_at = the_side.scroll.offset_in_points + self.visible_height * jump_position - theme.top_padding;
        const line: usize = @intFromFloat(@max(0, looking_at / self.lineHeight()));
        return @min(line, the_side.lines.len -| 1);
    }

    /// Scrolls to the first change (the top if there's none).
    pub fn showFirstChange(self: *DiffView) void {
        for (self.blocks) |block| {
            if (isChange(block)) return self.showRightLine(block.right_start);
        }
    }

    /// Scrolls so the right side's `line` (0-based) sits a third of the way down, and the
    /// left side's matching line level with it.
    pub fn showRightLine(self: *DiffView, line: usize) void {
        self.leader = .right;
        // The first draw hasn't measured the view yet; assume a screenful of lines.
        const view_height = if (self.visible_height > 0) self.visible_height else 40 * self.lineHeight();
        const offset = @max(0, self.lineTop(@floatFromInt(line)) - view_height * jump_position);
        self.right.scroll.target_offset_in_points = offset;
        self.right.scroll.offset_in_points = offset;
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

    // ---- Rows ----
    // Lines are all one row of the font's line height, as in the text view.

    fn lineHeight(self: *const DiffView) f32 {
        return self.font.line_height_in_points;
    }

    /// Where a line starts, in content coordinates (0 is the top, before scrolling).
    /// Works for fractional lines and for the line just past the end.
    fn lineTop(self: *const DiffView, line: f32) f32 {
        return theme.top_padding + line * self.lineHeight();
    }

    fn contentHeight(self: *const DiffView, side: Side) f32 {
        const lines = switch (side) {
            .left => self.left.lines.len,
            .right => self.right.lines.len,
        };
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

    /// Moves both sides for this frame: the wheel scrolls the side under the mouse, and
    /// when synced the other side is placed to match it.
    fn updateScrolling(self: *DiffView, left_area: kit.Rect, right_area: kit.Rect, scroll_delta: f32, seconds: f32, mouse: kit.Mouse) void {
        const left_max = @max(0, self.contentHeight(.left) - left_area.height);
        const right_max = @max(0, self.contentHeight(.right) - right_area.height);

        // The wheel scrolls whichever side the mouse is over (the gutter counts as the left).
        if (scroll_delta != 0) self.leader = if (mouse.x_in_points >= right_area.x) .right else .left;

        const leader_side = self.leader;
        const follower_side: Side = if (leader_side == .left) .right else .left;
        const leader = self.sideOf(leader_side);
        const follower = self.sideOf(follower_side);
        leader.scroll.update(scroll_delta, if (leader_side == .left) left_max else right_max, seconds);
        const follower_max = if (follower_side == .left) left_max else right_max;
        if (self.synced) {
            // Follows exactly, every frame, so the two sides glide together.
            const offset = std.math.clamp(self.followerOffset(leader.scroll.offset_in_points), 0, follower_max);
            follower.scroll.offset_in_points = offset;
            follower.scroll.target_offset_in_points = offset;
        } else {
            follower.scroll.update(0, follower_max, seconds);
        }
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
        self.left.scroll.target_offset_in_points = @max(0, self.lineTop(@floatFromInt(block.left_start)) - placement);
        self.right.scroll.target_offset_in_points = @max(0, self.lineTop(@floatFromInt(block.right_start)) - placement);
        return true;
    }

    // ---- Drawing ----

    /// Lays out the area: left side, gutter, right side, each side with a header naming
    /// its file, and the scrollbar over the right edge: two lanes, one per side. Each
    /// part is clipped to itself, so a long line stops at its side's edge.
    /// A new file has nothing on the left, a deleted one nothing on the right: then only
    /// the other side is worth showing.
    pub fn onlySide(self: *const DiffView) ?Side {
        if (self.left.text.len == 0 and self.right.text.len > 0) return .right;
        if (self.right.text.len == 0 and self.left.text.len > 0) return .left;
        return null;
    }

    /// A new or deleted file: just its one side, the whole width, with a thin bar down the
    /// left edge saying which it is (green: added, red: deleted) instead of every line
    /// tinted. No gutter, no ribbons, nothing to sync.
    fn drawOneSide(self: *DiffView, renderer: *kit.Renderer, area: kit.Rect, side: Side, scroll_delta: f32, scroll_delta_x: f32, seconds: f32, mouse: kit.Mouse, home_path: []const u8) void {
        const header_height = self.lineHeight() + 2 * header_padding;
        const bar_width = 3;
        const content: kit.Rect = .{ .x = area.x + bar_width, .y = area.y + header_height, .width = area.width - bar_width, .height = area.height - header_height };
        self.visible_height = content.height;
        const the_side = self.sideOf(side);
        const content_height = self.contentHeight(side);
        self.single_scrollbar.handleMouse(&the_side.scroll, content, content_height, mouse);
        the_side.scroll.update(scroll_delta, @max(0, content_height - content.height), seconds);
        self.updateSidewaysScrolling(scroll_delta_x, content.width, seconds);

        renderer.setClip(content);
        self.drawPane(renderer, side, content);
        renderer.setClip(null);
        self.single_scrollbar.draw(renderer, content, content_height, the_side.scroll.offset_in_points);
        const bar_color = if (side == .right) theme.diff_inserted_marker else theme.diff_deleted_marker;
        renderer.drawRect(.{ .x = area.x, .y = content.y, .width = bar_width, .height = content.height }, .{ .fill_color = bar_color });
        renderer.drawRect(.{ .x = area.x, .y = area.y, .width = area.width, .height = header_height }, .{ .fill_color = theme.diff_header });
        self.drawHeader(renderer, the_side.label, .{ .x = area.x, .y = area.y, .width = area.width, .height = header_height }, home_path);
    }

    pub fn draw(self: *DiffView, renderer: *kit.Renderer, area: kit.Rect, scroll_delta: f32, scroll_delta_x: f32, seconds: f32, mouse: kit.Mouse, home_path: []const u8) void {
        const zone = kit.profiler.zone(@src());
        defer zone.end();
        if (self.onlySide()) |side| return self.drawOneSide(renderer, area, side, scroll_delta, scroll_delta_x, seconds, mouse, home_path);
        const header_height = self.lineHeight() + 2 * header_padding;
        const content_top = area.y + header_height;
        const content_height = area.height - header_height;
        const pane_width = @round((area.width - gutter_width) / 2);
        const gutter_x = area.x + pane_width;
        const right_x = gutter_x + gutter_width;
        const left_area: kit.Rect = .{ .x = area.x, .y = content_top, .width = pane_width, .height = content_height };
        const gutter: kit.Rect = .{ .x = gutter_x, .y = content_top, .width = gutter_width, .height = content_height };
        const right_area: kit.Rect = .{ .x = right_x, .y = content_top, .width = area.x + area.width - right_x, .height = content_height };
        // The scrollbar's lanes, side by side: the left file's, then the right file's.
        const lanes_x = area.x + area.width - 2 * theme.lane_width;
        const lane_areas = [_]kit.Rect{
            .{ .x = lanes_x, .y = content_top, .width = theme.lane_width, .height = content_height },
            .{ .x = lanes_x + theme.lane_width, .y = content_top, .width = theme.lane_width, .height = content_height },
        };
        self.visible_height = content_height;

        // A click or drag in a lane scrolls that side (and the other follows when synced).
        for ([_]Side{ .left, .right }, lane_areas) |side, lane_area| {
            const lane = self.laneOf(side);
            if (self.sideOf(side).lane_mouse.handleMouse(lane_area, &lane, mouse)) |line| self.centerOnLine(side, line);
        }
        self.updateScrolling(left_area, right_area, scroll_delta, seconds, mouse);
        // Sideways, both together: as far as the narrower side needs to show the widest line
        // (the right side's text stops at its scrollbar lanes).
        self.updateSidewaysScrolling(scroll_delta_x, @min(left_area.width, right_area.width - 2 * theme.lane_width), seconds);

        renderer.drawRect(gutter, .{ .fill_color = theme.diff_gutter });
        renderer.setClip(left_area);
        self.drawPane(renderer, .left, left_area);
        renderer.setClip(right_area);
        self.drawPane(renderer, .right, right_area);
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
        self.drawHeader(renderer, self.left.label, .{ .x = area.x, .y = area.y, .width = pane_width, .height = header_height }, home_path);
        self.drawHeader(renderer, self.right.label, .{ .x = right_x, .y = area.y, .width = right_area.width, .height = header_height }, home_path);
        for ([_]f32{ gutter_x, right_x - divider_width }) |x| {
            renderer.drawRect(.{ .x = x, .y = area.y, .width = divider_width, .height = area.height }, .{ .fill_color = theme.diff_divider });
        }
    }

    /// Scrolls both sides sideways, as far as shows the end of the widest line drawn last
    /// frame (with a little room after it) in a side `text_width` wide.
    fn updateSidewaysScrolling(self: *DiffView, scroll_delta_x: f32, text_width: f32, seconds: f32) void {
        const character_width = self.font.measureLineWidth("m");
        const most = @max(0, self.widest_line + 2 * theme.side_padding + 2 * character_width - text_width);
        self.horizontal.update(scroll_delta_x, most, seconds);
        self.widest_line = 0;
    }

    /// What one side's scrollbar lane shows.
    fn laneOf(self: *DiffView, side: Side) lane_scrollbar.Lane {
        const the_side = self.sideOf(side);
        const height = self.lineHeight();
        return .{
            .line_count = the_side.lines.len,
            .marks = the_side.lane_marks,
            .view_first_line = (the_side.scroll.offset_in_points - theme.top_padding) / height,
            .view_line_count = self.visible_height / height,
        };
    }

    /// Scrolls one side (gliding) so `line` is in its middle; when synced, the other follows.
    fn centerOnLine(self: *DiffView, side: Side, line: f32) void {
        self.leader = side;
        self.sideOf(side).scroll.target_offset_in_points = self.lineTop(line) - self.visible_height / 2;
    }

    /// The file's path, shortened to fit (folders abbreviated first), above its side.
    fn drawHeader(self: *const DiffView, renderer: *kit.Renderer, file_path: []const u8, header: kit.Rect, home_path: []const u8) void {
        var path_buffer: [1024]u8 = undefined;
        const full = directory.formatPathForDisplay(&path_buffer, file_path, home_path, false);
        var fitted_buffer: [1024]u8 = undefined;
        const fitted = kit.fitPath(&fitted_buffer, full, self.font, header.width - 2 * theme.side_padding);
        renderer.drawText(self.font, fitted, header.x + theme.side_padding, header.y + header_padding, theme.title_text);
    }

    fn blockRange(block: diff.Block, side: Side) struct { start: usize, end: usize } {
        return switch (side) {
            .left => .{ .start = block.left_start, .end = block.left_end },
            .right => .{ .start = block.right_start, .end = block.right_end },
        };
    }

    fn blockColor(kind: diff.BlockKind) kit.Color {
        return switch (kind) {
            .equal => theme.background,
            .deleted => theme.diff_deleted,
            .inserted => theme.diff_inserted,
            .changed => theme.diff_changed,
        };
    }

    fn drawPane(self: *DiffView, renderer: *kit.Renderer, side: Side, area: kit.Rect) void {
        const the_side = self.sideOf(side);
        const offset = the_side.scroll.offset_in_points;
        const height = self.lineHeight();
        const top_of_view = offset;
        const bottom_of_view = offset + area.height;

        // Highlights behind changed lines; a thin line where the other side's lines are
        // missing from this one (where they used to be, or where they'll go). Not for a new
        // or deleted file, where every line is a change.
        for (self.blocks) |block| {
            if (!isChange(block) or self.onlySide() != null) continue;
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
                const line: kit.Rect = .{ .x = area.x, .y = snapToPixel(renderer, y), .width = area.width, .height = thinnest_ribbon };
                renderer.drawRect(line, .{ .fill_color = blockColor(block.kind) });
            }
        }

        // The visible lines.
        const first_line: usize = @intFromFloat(@max(0, (offset - theme.top_padding) / height));
        const last_line = @min(the_side.lines.len, first_line + @as(usize, @intFromFloat(area.height / height)) + 2);
        for (first_line..last_line) |line| {
            const text = the_side.lines[line];
            const y = area.y + self.lineTop(@floatFromInt(line)) - offset;
            const x = area.x + theme.side_padding - self.horizontal.offset_in_points;
            the_side.layout_x_offsets.resize(self.allocator, text.len + 1) catch continue;
            self.font.layoutLine(text, the_side.layout_x_offsets.items);
            self.widest_line = @max(self.widest_line, the_side.layout_x_offsets.items[text.len]);
            const layout: text_view.RowLayout = .{ .start = 0, .text = text, .x_offsets = the_side.layout_x_offsets.items };
            if (code_line.kindsForLine(the_side.kinds, the_side.text, text)) |kinds| {
                text_view.drawRowWithKinds(renderer, self.font, layout, kinds, x, y);
            } else {
                renderer.drawText(self.font, text, x, y, theme.text);
            }
        }

    }

    /// The ribbons: for each change, a band from its lines on the left to its lines on the
    /// right, curving smoothly across the gutter. Each is one shape the GPU draws (see
    /// `Renderer.drawRibbon`), with smooth edges however steep it gets.
    fn drawRibbons(self: *DiffView, renderer: *kit.Renderer, gutter: kit.Rect) void {
        for (self.blocks) |block| {
            if (!isChange(block)) continue;
            // Each end at whole pixels, like the highlights and lines it joins. A side with
            // no lines (a deletion or insertion) ends in exactly the thin line's span, just
            // below the gap, so the ribbon's top edge carries straight on from the line's.
            const left_top = snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.left_start)) - self.left.scroll.offset_in_points);
            const right_top = snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.right_start)) - self.right.scroll.offset_in_points);
            const edges: kit.Renderer.RibbonEdges = .{
                .left_top = left_top,
                .left_bottom = if (block.left_end > block.left_start)
                    snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.left_end)) - self.left.scroll.offset_in_points)
                else
                    left_top + thinnest_ribbon,
                .right_top = right_top,
                .right_bottom = if (block.right_end > block.right_start)
                    snapToPixel(renderer, gutter.y + self.lineTop(@floatFromInt(block.right_end)) - self.right.scroll.offset_in_points)
                else
                    right_top + thinnest_ribbon,
            };
            renderer.drawRibbon(gutter.x, gutter.width, edges, thinnest_ribbon, blockColor(block.kind), blockColor(block.kind));
        }
    }
};

/// Rounds a height to the nearest whole screen pixel, so edges are crisp and things that
/// should line up land on exactly the same pixel row.
fn snapToPixel(renderer: *const kit.Renderer, value: f32) f32 {
    return @round(value * renderer.pixels_per_point) / renderer.pixels_per_point;
}

// ---- Commands ----

pub const commands = struct {
    pub const next_change = Command{ .name = "diff-next-change", .description = "Jump to the next change", .run = nextChange };
    pub const previous_change = Command{ .name = "diff-previous-change", .description = "Jump to the previous change", .run = previousChange };
    pub const visit_file = Command{ .name = "diff-visit-file", .description = "Open the file at the line you're looking at", .run = visitFile };
    pub const back_to_status = Command{ .name = "diff-back", .description = "Go back to the git status or commit this was opened from", .run = backToStatus };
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

    fn toggleSyncedScrolling(context: *Context) !void {
        const view = diffView(context) orelse return;
        view.synced = !view.synced;
        context.editor.showMessage("{s}", .{if (view.synced) "Scrolling both sides together" else "Scrolling each side on its own"});
    }
};

pub const keymap = [_]command.Binding{
    bind("n", &commands.next_change),
    bind("p", &commands.previous_change),
    bind("s", &commands.toggle_synced_scrolling),
    bind("q", &commands.back_to_status),
    bind("RET", &commands.visit_file),
};
