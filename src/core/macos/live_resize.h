// macOS-only: makes window resizing look right. Implemented in live_resize.m.
#pragma once

/// While you drag a window edge, each new frame arrives a moment after the window has
/// changed size. By default macOS stretches the old frame to fill the gap. This pins the
/// image to the window's top-left corner instead, and fills any uncovered strip with
/// the app's background colour (red, green, blue from 0 to 1) rather than black.
/// Call after the GPU has claimed the window. `ns_window` is the window's NSWindow.
void core_pin_window_contents_to_top_left(void *ns_window, float red, float green, float blue);
