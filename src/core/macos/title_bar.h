// macOS-only window tweaks that SDL doesn't offer. Implemented in title_bar.m.
#pragma once

typedef struct {
    /// Height of the area the system title bar used to cover.
    float height_in_points;
    /// Distance from the window's left edge to just past the red/yellow/green buttons.
    float buttons_right_edge_in_points;
} CoreTitleBarSize;

/// Lets the app draw under the title bar: hides the title bar's background and text,
/// and keeps the close/minimise/zoom buttons. `ns_window` is the window's NSWindow.
CoreTitleBarSize core_extend_content_into_title_bar(void *ns_window);
