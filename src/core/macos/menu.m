// Objective-C, macOS's own language. See menu.h.

#import <Cocoa/Cocoa.h>
#include "menu.h"

static void remove_shortcuts(NSMenu *menu) {
    for (NSMenuItem *item in menu.itemArray) {
        item.keyEquivalent = @"";
        if (item.submenu) remove_shortcuts(item.submenu);
    }
}

void core_remove_menu_shortcuts(void) {
    remove_shortcuts(NSApp.mainMenu);
}
