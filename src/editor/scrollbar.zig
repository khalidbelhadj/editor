//! The scrollbar: a plain rectangle on the right edge of a scrollable area. Its height
//! shows how much of the content is visible, and its position shows where you are.
//! You can drag it: grab it and it follows the mouse, or click elsewhere in its column
//! to jump it there (and keep dragging).

const std = @import("std");
const kit = @import("kit");
const theme = @import("theme.zig");

pub const Scrollbar = struct {
    /// While dragging: how far below the scrollbar's top edge the mouse grabbed it,
    /// so it moves with the mouse instead of snapping its top to the pointer.
    grab_offset_in_points: ?f32 = null,

    /// Call before `scroll.update` each frame. Starts, continues or ends a drag, and
    /// while dragging sets the scroll position directly (no gliding, so it tracks the mouse).
    pub fn handleMouse(self: *Scrollbar, scroll: *kit.Scroll, area: kit.Rect, content_height: f32, mouse: kit.Mouse) void {
        if (!mouse.left_button_is_down) self.grab_offset_in_points = null;
        const bar = barRect(area, content_height, scroll.offset_in_points) orelse return;

        if (mouse.left_button_was_pressed and isInScrollbarColumn(area, mouse)) {
            const clicked_on_bar = mouse.y_in_points >= bar.y and mouse.y_in_points <= bar.y + bar.height;
            // Clicking the bar grabs it where you clicked; clicking elsewhere in the column
            // grabs it by its middle, so it jumps to be centred under the mouse.
            self.grab_offset_in_points = if (clicked_on_bar) mouse.y_in_points - bar.y else bar.height / 2;
        }

        const grab_offset = self.grab_offset_in_points orelse return;
        const bar_top = mouse.y_in_points - grab_offset;
        const travel = area.height - bar.height; // how far the bar can move
        const fraction_scrolled = if (travel > 0) std.math.clamp((bar_top - area.y) / travel, 0, 1) else 0;
        scroll.target_offset_in_points = fraction_scrolled * (content_height - area.height);
        scroll.offset_in_points = scroll.target_offset_in_points;
    }

    pub fn isDragging(self: *const Scrollbar) bool {
        return self.grab_offset_in_points != null;
    }

    pub fn draw(self: *const Scrollbar, renderer: *kit.Renderer, area: kit.Rect, content_height: f32, scroll_offset: f32) void {
        const bar = barRect(area, content_height, scroll_offset) orelse return;
        const color = if (self.isDragging()) theme.scrollbar_dragging else theme.scrollbar;
        renderer.drawRect(bar, .{ .fill_color = color });
    }
};

/// Where the bar is drawn, or null when everything fits and there's nothing to scroll.
fn barRect(area: kit.Rect, content_height: f32, scroll_offset: f32) ?kit.Rect {
    if (content_height <= area.height) return null;
    const visible_fraction = area.height / content_height;
    const bar_height = @max(area.height * visible_fraction, theme.scrollbar_min_height);
    const scrolled_fraction = std.math.clamp(scroll_offset / (content_height - area.height), 0, 1);
    return .{
        .x = area.x + area.width - theme.scrollbar_width,
        .y = area.y + scrolled_fraction * (area.height - bar_height),
        .width = theme.scrollbar_width,
        .height = bar_height,
    };
}

fn isInScrollbarColumn(area: kit.Rect, mouse: kit.Mouse) bool {
    const column_left = area.x + area.width - theme.scrollbar_width;
    return mouse.x_in_points >= column_left and mouse.x_in_points <= area.x + area.width and
        mouse.y_in_points >= area.y and mouse.y_in_points <= area.y + area.height;
}
