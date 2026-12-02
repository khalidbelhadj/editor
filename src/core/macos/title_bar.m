// Objective-C, macOS's own language. SDL gives us the window's NSWindow (macOS's window
// object); here we change three of its settings directly.

#import <Cocoa/Cocoa.h>
#include "title_bar.h"

CoreTitleBarSize core_extend_content_into_title_bar(void *ns_window) {
    NSWindow *window = (NSWindow *)ns_window;

    // 1. Our content fills the whole window, including the area behind the title bar.
    window.styleMask |= NSWindowStyleMaskFullSizeContentView;
    // 2. The title bar stops drawing its own background, so our drawing shows through.
    window.titlebarAppearsTransparent = YES;
    // 3. Hide the title text; the app draws its own.
    window.titleVisibility = NSWindowTitleHidden;

    // contentLayoutRect is the part of the window not covered by the title bar.
    NSRect whole_window = window.contentView.bounds;
    NSRect below_title_bar = window.contentLayoutRect;
    NSButton *zoom_button = [window standardWindowButton:NSWindowZoomButton];

    CoreTitleBarSize size;
    size.height_in_points = (float)(whole_window.size.height - below_title_bar.size.height);
    size.buttons_right_edge_in_points = (float)NSMaxX(zoom_button.frame);
    return size;
}
