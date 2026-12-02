//! A scrollbar with lanes, like VS Code's diff editor: each lane stands for one file,
//! squeezed to the scrollbar's full height, with its changes as coloured marks (red where
//! lines were removed, green where they were added) and a grey box over the part on
//! screen. Click or drag in a lane to scroll that file there.
//!
//! It only draws and reports clicks. Whoever owns it says what each lane shows and does
//! the scrolling.

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");

/// A run of lines to mark: [start_line, end_line).
pub const Mark = struct {
    start_line: usize,
    end_line: usize,
    color: core.Color,
};

/// What one lane shows.
pub const Lane = struct {
    line_count: usize,
    marks: []const Mark,
    /// What's on screen, in lines (fractional while scrolling).
    view_first_line: f32,
    view_line_count: f32,

    /// The whole file fits the height, so a line is this tall. A file shorter than the
    /// view keeps the view's scale, so its marks sit level with its lines.
    fn lineHeight(self: *const Lane, area: core.Rect) f32 {
        return area.height / @max(1, @as(f32, @floatFromInt(self.line_count)), self.view_line_count);
    }
};

/// One lane's mouse state.
pub const LaneMouse = struct {
    is_dragging: bool = false,

    /// Call before scrolling. While the mouse is pressed in the lane (and dragged, even
    /// outside it), returns the line under the mouse, to centre the view on.
    pub fn handleMouse(self: *LaneMouse, area: core.Rect, lane: *const Lane, mouse: core.Mouse) ?f32 {
        if (!mouse.left_button_is_down) self.is_dragging = false;
        const inside = mouse.x_in_points >= area.x and mouse.x_in_points < area.x + area.width and
            mouse.y_in_points >= area.y and mouse.y_in_points < area.y + area.height;
        if (mouse.left_button_was_pressed and inside) self.is_dragging = true;
        if (!self.is_dragging) return null;
        return std.math.clamp(mouse.y_in_points - area.y, 0, area.height) / lane.lineHeight(area);
    }
};

/// Draws one lane: its marks, then the box over what's on screen.
pub fn drawLane(renderer: *core.Renderer, area: core.Rect, lane: *const Lane, is_dragging: bool) void {
    const line_height = lane.lineHeight(area);
    // At least 2 points tall, so a one-line change in a long file still shows.
    const thinnest = 2;
    for (lane.marks) |mark| {
        const top = area.y + @as(f32, @floatFromInt(mark.start_line)) * line_height;
        const height = @as(f32, @floatFromInt(mark.end_line - mark.start_line)) * line_height;
        renderer.drawRect(.{ .x = area.x, .y = top, .width = area.width, .height = @max(height, thinnest) }, .{ .fill_color = mark.color });
    }
    const box_top = area.y + lane.view_first_line * line_height;
    const box_height = @max(lane.view_line_count * line_height, 8);
    renderer.drawRect(.{ .x = area.x, .y = box_top, .width = area.width, .height = @min(box_height, area.y + area.height - box_top) }, .{
        .fill_color = if (is_dragging) theme.lane_scrollbar_box_dragging else theme.lane_scrollbar_box,
    });
}
