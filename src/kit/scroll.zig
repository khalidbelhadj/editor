//! Smooth scrolling for one scrollable area.
//!
//! Scroll events don't arrive in step with frames: one frame might get two events and the
//! next none, so moving the content by exactly what arrived each frame looks jittery.
//! Instead, input moves a target, and the drawn position glides towards it every frame.

const std = @import("std");

pub const Scroll = struct {
    /// Where the user has scrolled to. Input moves this straight away.
    target_offset_in_points: f32 = 0,
    /// Where the content is drawn. Follows the target smoothly.
    offset_in_points: f32 = 0,

    /// How quickly the drawn position catches up with the target. Higher feels snappier,
    /// lower feels smoother. At 30, it covers about 95% of the gap in 0.1 seconds.
    const catch_up_speed_per_second = 30;

    /// Call once per frame. `scroll_delta_in_points` is positive when scrolling up.
    pub fn update(
        self: *Scroll,
        scroll_delta_in_points: f32,
        max_offset_in_points: f32,
        seconds_since_last_frame: f32,
    ) void {
        self.target_offset_in_points = std.math.clamp(self.target_offset_in_points - scroll_delta_in_points, 0, max_offset_in_points);

        // Move a fraction of the remaining gap. Using the frame time keeps the speed the
        // same on 60Hz and 120Hz screens.
        const fraction_of_gap_to_close = 1 - @exp(-catch_up_speed_per_second * seconds_since_last_frame);
        const gap = self.target_offset_in_points - self.offset_in_points;
        self.offset_in_points += gap * fraction_of_gap_to_close;

        // Land exactly on the target once we're close enough that nobody could tell.
        if (@abs(gap) < 0.01) self.offset_in_points = self.target_offset_in_points;
    }
};
