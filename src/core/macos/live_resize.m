// Objective-C, macOS's own language. See live_resize.h.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include "live_resize.h"

// SDL puts a view inside the window whose layer is a CAMetalLayer: the surface our
// frames are shown on. Search the window's views for it.
static NSView *find_metal_view(NSView *view) {
    if ([view.layer isKindOfClass:[CAMetalLayer class]]) return view;
    for (NSView *child in view.subviews) {
        NSView *found = find_metal_view(child);
        if (found) return found;
    }
    return nil;
}

void core_pin_window_contents_to_top_left(void *ns_window, float red, float green, float blue) {
    NSWindow *window = (NSWindow *)ns_window;
    NSColor *background = [NSColor colorWithSRGBRed:red green:green blue:blue alpha:1];
    window.backgroundColor = background;

    NSView *metal_view = find_metal_view(window.contentView);
    if (!metal_view) return;
    // Keep the image at its real size, anchored top-left, instead of stretching it.
    metal_view.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
    metal_view.layer.contentsGravity = kCAGravityTopLeft;
    // Anything the image doesn't cover yet shows the background colour.
    metal_view.layer.backgroundColor = background.CGColor;
}
