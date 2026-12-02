//! The scrollbar: a plain rectangle along the right edge of a scrollable area (or the
//! bottom, for sideways scrolling). Its length shows how much of the content is visible,
//! and its position shows where you are. You can drag it: grab it and it follows the
//! mouse, or click elsewhere in its track to jump it there (and keep dragging).
//!
//! By default it only shows while it's needed, like macOS's: it appears when the content
//! moves, or the mouse is over it, and fades away a moment after
//! (M-x toggle-auto-hide-scroll-bars turns that off, to always show it).

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");

/// Whether scrollbars hide until they're needed (for every scrollbar).
pub var auto_hide = true;

/// The variable `auto_hide` follows (the editor copies it over each frame).
pub const auto_hide_variable: @import("variables.zig").Variable(bool) = .{ .name = "auto-hide-scroll-bars", .description = "Show scrollbars only while scrolling", .default = true };
/// How long the last frame took, for fading. The editor sets it each frame.
pub var seconds_since_last_frame: f32 = 0;

/// How long a scrollbar stays after the content stops moving, then how long it fades.
const linger_seconds = 0.8;
const fade_seconds = 0.3;

/// Which way a scrollbar runs: up the right edge (vertical), or along the bottom
/// (horizontal, for sideways scrolling).
pub const Axis = enum { vertical, horizontal };

/// One scrollbar's state from frame to frame: which way it runs, whether it's being
/// dragged (and where it was grabbed), whether the mouse is over it, and how long until
/// it fades. It doesn't hold the scroll position itself; that's the `core.Scroll` it's
/// given each frame. Each scrollable view keeps its own (a `TextView` has two, one each
/// way; dired, the git status and the others have one).
pub const Scrollbar = struct {
    axis: Axis = .vertical,
    /// While dragging: how far along the bar the mouse grabbed it, so it moves with the
    /// mouse instead of snapping its end to the pointer.
    grab_offset_in_points: ?f32 = null,
    /// The mouse is over its track (from the last `handleMouse`).
    is_hovered: bool = false,
    /// Where the content was scrolled to last frame (moving shows the bar).
    last_offset: f32 = 0,
    /// How much longer it shows, then fades: reset whenever it's needed.
    seconds_left: f32 = 0,

    /// Call before `scroll.update` each frame. Starts, continues or ends a drag, and
    /// while dragging sets the scroll position directly (no gliding, so it tracks the mouse).
    /// `content_length` is the content's height (or width, for a horizontal one).
    pub fn handleMouse(self: *Scrollbar, scroll: *core.Scroll, area: core.Rect, content_length: f32, mouse: core.Mouse) void {
        if (!mouse.left_button_is_down) self.grab_offset_in_points = null;
        self.is_hovered = self.isInTrack(area, mouse);
        const bar = self.barRect(area, content_length, scroll.offset_in_points) orelse return;
        const mouse_along = self.along(mouse.x_in_points, mouse.y_in_points);
        const bar_start = self.along(bar.x, bar.y);
        const bar_length = self.lengthOf(bar);

        if (mouse.left_button_was_pressed and self.is_hovered) {
            const clicked_on_bar = mouse_along >= bar_start and mouse_along <= bar_start + bar_length;
            // Clicking the bar grabs it where you clicked; clicking elsewhere in the track
            // grabs it by its middle, so it jumps to be centred under the mouse.
            self.grab_offset_in_points = if (clicked_on_bar) mouse_along - bar_start else bar_length / 2;
        }

        const grab_offset = self.grab_offset_in_points orelse return;
        const area_start = self.along(area.x, area.y);
        const area_length = self.lengthOf(area);
        const travel = area_length - bar_length; // how far the bar can move
        const fraction_scrolled = if (travel > 0) std.math.clamp((mouse_along - grab_offset - area_start) / travel, 0, 1) else 0;
        scroll.target_offset_in_points = fraction_scrolled * (content_length - area_length);
        scroll.offset_in_points = scroll.target_offset_in_points;
    }

    pub fn isDragging(self: *const Scrollbar) bool {
        return self.grab_offset_in_points != null;
    }

    pub fn draw(self: *Scrollbar, renderer: *core.Renderer, area: core.Rect, content_length: f32, scroll_offset: f32) void {
        // Shown while the content moves, the mouse is over it or it's dragged; then it
        // lingers a moment and fades.
        const moved = scroll_offset != self.last_offset;
        self.last_offset = scroll_offset;
        if (moved or self.is_hovered or self.isDragging()) {
            self.seconds_left = linger_seconds + fade_seconds;
        } else {
            self.seconds_left = @max(0, self.seconds_left - seconds_since_last_frame);
        }
        const opacity: f32 = if (auto_hide) @min(1, self.seconds_left / fade_seconds) else 1;
        if (opacity == 0) return;
        const bar = self.barRect(area, content_length, scroll_offset) orelse return;
        var color = if (self.isDragging()) theme.scrollbar_dragging else theme.scrollbar;
        color[3] *= opacity;
        renderer.drawRect(bar, .{ .fill_color = color });
    }

    /// Where the bar is drawn, or null when everything fits and there's nothing to scroll.
    fn barRect(self: *const Scrollbar, area: core.Rect, content_length: f32, scroll_offset: f32) ?core.Rect {
        const area_length = self.lengthOf(area);
        if (content_length <= area_length) return null;
        const bar_length = @max(area_length * area_length / content_length, theme.scrollbar_min_height);
        const scrolled_fraction = std.math.clamp(scroll_offset / (content_length - area_length), 0, 1);
        const bar_start = scrolled_fraction * (area_length - bar_length);
        return switch (self.axis) {
            .vertical => .{ .x = area.x + area.width - theme.scrollbar_width, .y = area.y + bar_start, .width = theme.scrollbar_width, .height = bar_length },
            .horizontal => .{ .x = area.x + bar_start, .y = area.y + area.height - theme.scrollbar_width, .width = bar_length, .height = theme.scrollbar_width },
        };
    }

    /// The strip along the edge where the bar runs.
    fn isInTrack(self: *const Scrollbar, area: core.Rect, mouse: core.Mouse) bool {
        const track: core.Rect = switch (self.axis) {
            .vertical => .{ .x = area.x + area.width - theme.scrollbar_width, .y = area.y, .width = theme.scrollbar_width, .height = area.height },
            .horizontal => .{ .x = area.x, .y = area.y + area.height - theme.scrollbar_width, .width = area.width, .height = theme.scrollbar_width },
        };
        return mouse.isOver(track);
    }

    /// A point's position along the bar's direction.
    fn along(self: *const Scrollbar, x: f32, y: f32) f32 {
        return if (self.axis == .vertical) y else x;
    }

    fn lengthOf(self: *const Scrollbar, rect: core.Rect) f32 {
        return if (self.axis == .vertical) rect.height else rect.width;
    }
};
