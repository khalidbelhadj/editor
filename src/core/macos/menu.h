// macOS-only: the app's menu bar. Implemented in menu.m.
#pragma once

/// Takes the keyboard shortcuts off every menu item (the menus still work with the mouse).
/// SDL's default menu claims Cmd+Q, Cmd+W, Cmd+H, Cmd+M and Ctrl+Cmd+F; without this,
/// an app that uses Cmd as a modifier (like Emacs's Meta) never sees those keys.
void core_remove_menu_shortcuts(void);
