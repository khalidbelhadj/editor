//! Small helpers for things that move smoothly over time.

/// Moves `current` part of the way towards `target`, covering the same fraction of the
/// remaining gap per second whatever the frame rate. Fast at first, then easing in.
/// Higher `catch_up_speed_per_second` arrives sooner: at 30, about 95% of the gap is
/// covered in 0.1 seconds.
pub fn glideTowards(current: f32, target: f32, catch_up_speed_per_second: f32, seconds_since_last_frame: f32) f32 {
    return glideTowardsWithin(current, target, catch_up_speed_per_second, seconds_since_last_frame, 0.01);
}

/// Like `glideTowards`, landing on the target once within `close_enough` of it (for values
/// where 0.01 isn't too small to see, like a zoom's logarithm).
pub fn glideTowardsWithin(current: f32, target: f32, catch_up_speed_per_second: f32, seconds_since_last_frame: f32, close_enough: f32) f32 {
    const fraction_of_gap_to_close = 1 - @exp(-catch_up_speed_per_second * seconds_since_last_frame);
    const gap = target - current;
    // Land exactly on the target once we're close enough that nobody could tell.
    if (@abs(gap) < close_enough) return target;
    return current + gap * fraction_of_gap_to_close;
}
