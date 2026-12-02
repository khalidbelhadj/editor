//! Smooth scrolling for one scrollable area.
//!
//! Scroll events don't arrive in step with frames: one frame might get two events and the
//! next none, so moving the content by exactly what arrived each frame looks jittery.
//! Instead, input moves a target, and the drawn position glides towards it every frame.

const std = @import("std");
const glideTowards = @import("animation.zig").glideTowards;

/// The scroll position of one scrollable area, along one direction: where it's been
/// scrolled to (the target) and where it's drawn (gliding after it). Whatever scrolls
/// keeps its own, like each text view (two: down and across), dired buffer, or panel.
pub const Scroll = struct {
    /// Where the user has scrolled to. Input moves this straight away.
    target_offset_in_points: f32 = 0,
    /// Where the content is drawn. Follows the target smoothly.
    offset_in_points: f32 = 0,

    /// How quickly the drawn position catches up with the target. Higher feels snappier,
    /// lower feels smoother.
    const catch_up_speed_per_second = 30;

    /// Call once per frame. `scroll_delta_in_points` is positive when scrolling up.
    pub fn update(
        self: *Scroll,
        scroll_delta_in_points: f32,
        max_offset_in_points: f32,
        seconds_since_last_frame: f32,
    ) void {
        self.target_offset_in_points = std.math.clamp(self.target_offset_in_points - scroll_delta_in_points, 0, max_offset_in_points);
        self.offset_in_points = glideTowards(self.offset_in_points, self.target_offset_in_points, catch_up_speed_per_second, seconds_since_last_frame);
    }

    /// Scrolls just enough that the band from `top` to `top + height` (in content
    /// coordinates) is inside a view `visible_height` tall. Does nothing if it already is.
    pub fn keepInView(self: *Scroll, top: f32, height: f32, visible_height: f32) void {
        if (top < self.target_offset_in_points) {
            self.target_offset_in_points = top;
        } else if (top + height > self.target_offset_in_points + visible_height) {
            self.target_offset_in_points = top + height - visible_height;
        }
    }
};
