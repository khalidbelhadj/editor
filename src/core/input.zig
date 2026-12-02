//! Keyboard input, turned into one ordered list of events per frame.
//!
//! SDL reports typing in two ways: "key down" events (a physical key went down) and
//! "text input" events (the characters that typing produced, after the keyboard layout
//! and Shift are applied). We keep each where it's most useful:
//! - Typed characters (letters, digits, punctuation, space) come from text input, so
//!   Shift+6 arrives as '^' whatever the keyboard layout.
//! - Everything else comes from key down: anything with Ctrl, Option or Cmd held,
//!   and special keys like Return, Tab, Backspace, Escape and the arrows.

const c = @import("c");

/// One key press that isn't plain typing (see the top of this file): which key, and
/// which modifiers were held. Made fresh for each press, as part of an `InputEvent`.
pub const Key = struct {
    /// SDL's key code. For letters, digits and punctuation this is the plain ASCII
    /// character ('x', not 'X'); special keys have values like `c.SDLK_RETURN`.
    code: c.SDL_Keycode,
    ctrl: bool,
    /// Option on a Mac keyboard (Emacs calls it Meta).
    meta: bool,
    /// Cmd on a Mac keyboard (Emacs calls it Super).
    super: bool,
    shift: bool,
    /// What this key types with Shift on the current keyboard layout ('<' for the ',' key
    /// on a US keyboard). Lets apps name shortcuts by the character, like Emacs's "M-<".
    shifted_code: c.SDL_Keycode = 0,
};

/// Where the mouse is and what its left button is doing, in window points
/// (0,0 is the window's top-left corner).
pub const Mouse = struct {
    x_in_points: f32 = 0,
    y_in_points: f32 = 0,
    left_button_is_down: bool = false,
    /// The left button went down since the last frame (a click started).
    left_button_was_pressed: bool = false,
    /// For the last press: 1 for a click, 2 for a double click, 3 for a triple click.
    click_count: u8 = 0,
    /// Shift was held for the last press (Shift+click usually extends a selection).
    shift_held: bool = false,
    /// Space is held down (for Space+drag panning, as in design tools).
    space_held: bool = false,
    /// How much a trackpad pinch has zoomed this frame: above 1 is in, below 1 out.
    pinch_scale: f32 = 1,
    /// Cmd is held down right now (Cmd+click, and showing what it would do on hover).
    command_held: bool = false,
    /// The pointer is over the window (so things under it can show they're hovered).
    is_in_window: bool = false,

    /// Whether the pointer is over `rect` (and the window).
    pub fn isOver(self: Mouse, rect: anytype) bool {
        return self.is_in_window and
            self.x_in_points >= rect.x and self.x_in_points < rect.x + rect.width and
            self.y_in_points >= rect.y and self.y_in_points < rect.y + rect.height;
    }
};

/// The mouse pointer's shape.
pub const Pointer = enum {
    arrow,
    text,
    /// Over something that's dragged left and right (like the line between two panes).
    resize_left_right,
    /// Over something that's dragged up and down.
    resize_up_down,
    /// Over a corner that's dragged diagonally (like a window's bottom-right corner).
    resize_diagonal,
};

/// One thing that happened at the keyboard: a key press or a typed character. `App`
/// collects them each frame, in the order they happened; read them with `App.inputEvents`.
pub const InputEvent = union(enum) {
    /// A key press that isn't plain typing. See the comment at the top of this file.
    key_press: Key,
    /// A printable ASCII character that was typed, including space.
    typed_character: u8,
};

/// Turns an SDL key down event into a `Key`, or null if it's plain typing
/// (which arrives separately as text input).
pub fn keyFromSdlKeyEvent(event: c.SDL_KeyboardEvent) ?Key {
    // Pressing Ctrl, Cmd, Option or Shift on its own isn't a key press yet; it only
    // changes the next one.
    switch (event.key) {
        c.SDLK_LCTRL, c.SDLK_RCTRL, c.SDLK_LGUI, c.SDLK_RGUI, c.SDLK_LALT, c.SDLK_RALT, c.SDLK_LSHIFT, c.SDLK_RSHIFT, c.SDLK_CAPSLOCK => return null,
        else => {},
    }
    const key: Key = .{
        .code = event.key,
        .ctrl = event.mod & c.SDL_KMOD_CTRL != 0,
        .meta = event.mod & c.SDL_KMOD_ALT != 0,
        .super = event.mod & c.SDL_KMOD_GUI != 0,
        .shift = event.mod & c.SDL_KMOD_SHIFT != 0,
        .shifted_code = c.SDL_GetKeyFromScancode(event.scancode, c.SDL_KMOD_SHIFT, false),
    };
    const has_command_modifier = key.ctrl or key.meta or key.super;
    if (has_command_modifier or isSpecialKey(key.code)) return key;
    return null;
}

pub fn isSpecialKey(code: c.SDL_Keycode) bool {
    return switch (code) {
        c.SDLK_RETURN, c.SDLK_KP_ENTER, c.SDLK_TAB, c.SDLK_BACKSPACE, c.SDLK_ESCAPE, c.SDLK_DELETE => true,
        c.SDLK_UP, c.SDLK_DOWN, c.SDLK_LEFT, c.SDLK_RIGHT => true,
        c.SDLK_HOME, c.SDLK_END, c.SDLK_PAGEUP, c.SDLK_PAGEDOWN => true,
        else => false,
    };
}

/// Text input can hold several characters. We keep only printable ASCII, since that's
/// all our fonts contain. (Option+letter on a Mac types symbols like '≈'; those are dropped.)
pub fn isTypeableCharacter(character: u8) bool {
    return character >= ' ' and character <= '~';
}
