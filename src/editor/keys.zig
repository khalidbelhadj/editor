//! Keys, written the way Emacs writes them: "C-x" is Ctrl+x, "M-v" is Option+v (Meta),
//! "s-s" is Cmd+s (Super), "S-" is Shift, plus "RET", "TAB", "DEL" (Backspace), "ESC",
//! "SPC", "<up>" and so on. A typed character is just itself: "n", "^", "/".
//!
//! Key sequences like "C-x C-f" are parsed by the compiler (`parseSequence`), so bindings
//! are plain numbers at run time and a misspelt key name doesn't build.

const std = @import("std");
const core = @import("core");
const c = core.c;

/// Which Mac key is Emacs's Meta (M-). With this on, Cmd is Meta and Option is Super (s-),
/// the usual Emacs-on-a-Mac setup; with it off, Option is Meta and Cmd is Super.
pub const command_key_is_meta = true;

/// One key press: a character or special key, and which modifiers were held. A plain
/// value: one is made for each key pressed (`fromInputEvent`), and bindings hold
/// sequences of them parsed at compile time (`parseSequence`).
pub const Key = struct {
    /// A character ('x', '^', ' ') or one of SDL's special key codes (c.SDLK_RETURN, ...).
    code: u32,
    ctrl: bool = false,
    meta: bool = false,
    super: bool = false,
    shift: bool = false,

    pub fn eql(a: Key, b: Key) bool {
        return a.code == b.code and a.ctrl == b.ctrl and a.meta == b.meta and a.super == b.super and a.shift == b.shift;
    }

    /// A plain printable character with no modifiers: something self-insert can type.
    pub fn typedCharacter(self: Key) ?u8 {
        if (self.ctrl or self.meta or self.super) return null;
        if (self.code < ' ' or self.code > '~') return null;
        return @intCast(self.code);
    }
};

/// The core's input event as a Key.
pub fn fromInputEvent(event: core.InputEvent) Key {
    return switch (event) {
        .typed_character => |character| .{ .code = character },
        .key_press => |press| .{
            .code = shiftedPunctuation(press) orelse press.code,
            .ctrl = press.ctrl,
            // The core reports Option as meta and Cmd as super; swap them if Cmd is Meta.
            .meta = if (command_key_is_meta) press.super else press.meta,
            .super = if (command_key_is_meta) press.meta else press.super,
            // Shift only counts alongside another modifier: Shift+a arrives as typed "A".
            // On punctuation and digits it's already in the character (M-S-, is M-<).
            .shift = press.shift and shiftedPunctuation(press) == null and
                (press.ctrl or press.meta or press.super or isSpecialCode(press.code)),
        },
    };
}

/// With Shift on a punctuation or digit key, the character it types instead: Cmd+Shift+,
/// is "M-<", as Emacs names it. Letters keep their Shift (C-S-f is shift-select).
fn shiftedPunctuation(press: core.Key) ?u32 {
    if (!press.shift) return null;
    const is_letter = press.code >= 'a' and press.code <= 'z';
    if (is_letter or isSpecialCode(press.code)) return null;
    const shifted = press.shifted_code;
    if (shifted == press.code or shifted < '!' or shifted > '~') return null;
    return shifted;
}

fn isSpecialCode(code: u32) bool {
    return code < ' ' or code > '~';
}

// ---- Names ----

/// A key with a name rather than a character, like "RET" for Return: the name used in
/// key sequences, and its SDL key code. The table of them is `named_keys` below.
const NamedKey = struct { name: []const u8, code: u32 };
const named_keys = [_]NamedKey{
    .{ .name = "RET", .code = c.SDLK_RETURN },
    .{ .name = "TAB", .code = c.SDLK_TAB },
    .{ .name = "DEL", .code = c.SDLK_BACKSPACE },
    .{ .name = "ESC", .code = c.SDLK_ESCAPE },
    .{ .name = "SPC", .code = ' ' },
    .{ .name = "<delete>", .code = c.SDLK_DELETE },
    .{ .name = "<up>", .code = c.SDLK_UP },
    .{ .name = "<down>", .code = c.SDLK_DOWN },
    .{ .name = "<left>", .code = c.SDLK_LEFT },
    .{ .name = "<right>", .code = c.SDLK_RIGHT },
    .{ .name = "<home>", .code = c.SDLK_HOME },
    .{ .name = "<end>", .code = c.SDLK_END },
    .{ .name = "<prior>", .code = c.SDLK_PAGEUP },
    .{ .name = "<next>", .code = c.SDLK_PAGEDOWN },
};

/// "C-x C-f" → two Keys. Runs at compile time; a bad name is a compile error.
pub fn parseSequence(comptime sequence: []const u8) []const Key {
    const parsed = comptime parsed: {
        // Parsing runs in the compiler, which limits how many loop steps it'll do by default.
        @setEvalBranchQuota(10_000);
        var list: []const Key = &.{};
        var names = std.mem.tokenizeScalar(u8, sequence, ' ');
        while (names.next()) |name| list = list ++ [_]Key{parseKey(name)};
        if (list.len == 0) @compileError("empty key sequence");
        // Frozen into a constant array, so it can be used at run time.
        break :parsed list[0..list.len].*;
    };
    return &parsed;
}

fn parseKey(comptime name: []const u8) Key {
    comptime {
        var key: Key = .{ .code = 0 };
        var rest = name;
        // Modifier prefixes: "C-", "M-", "S-", "s-". A lone "-" is the minus key itself.
        while (rest.len > 2 and rest[1] == '-') : (rest = rest[2..]) {
            switch (rest[0]) {
                'C' => key.ctrl = true,
                'M' => key.meta = true,
                'S' => key.shift = true,
                's' => key.super = true,
                else => @compileError("unknown modifier in key \"" ++ name ++ "\""),
            }
        }
        for (named_keys) |named| {
            if (std.mem.eql(u8, rest, named.name)) {
                key.code = named.code;
                return key;
            }
        }
        if (rest.len != 1) @compileError("unknown key \"" ++ name ++ "\"");
        key.code = rest[0];
        return key;
    }
}

/// Writes a key's name, like "C-x" or "RET", for messages such as "C-x q is undefined".
pub fn formatKey(writer: *std.Io.Writer, key: Key) !void {
    if (key.ctrl) try writer.writeAll("C-");
    if (key.meta) try writer.writeAll("M-");
    if (key.shift) try writer.writeAll("S-");
    if (key.super) try writer.writeAll("s-");
    for (named_keys) |named| {
        if (named.code == key.code) return writer.writeAll(named.name);
    }
    if (key.code >= '!' and key.code <= '~') return writer.writeByte(@intCast(key.code));
    try writer.print("<key-{d}>", .{key.code});
}

/// Writes a sequence of keys separated by spaces: "C-x C-f".
pub fn formatSequence(writer: *std.Io.Writer, sequence: []const Key) !void {
    for (sequence, 0..) |key, index| {
        if (index > 0) try writer.writeByte(' ');
        try formatKey(writer, key);
    }
}

test "parses key sequences" {
    const sequence = parseSequence("C-x C-f");
    try std.testing.expectEqual(2, sequence.len);
    try std.testing.expect(sequence[0].eql(.{ .code = 'x', .ctrl = true }));
    try std.testing.expect(parseSequence("M-v")[0].eql(.{ .code = 'v', .meta = true }));
    try std.testing.expect(parseSequence("RET")[0].eql(.{ .code = c.SDLK_RETURN }));
    try std.testing.expect(parseSequence("^")[0].eql(.{ .code = '^' }));
}

test "formats keys back into names" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try formatSequence(&writer, parseSequence("C-x <up> SPC"));
    try std.testing.expectEqualStrings("C-x <up> SPC", writer.buffered());
}

test "shifted punctuation becomes its character; letters keep Shift" {
    // Cmd+Shift+"," on a US keyboard, with Cmd as Meta: "M-<".
    const comma = fromInputEvent(.{ .key_press = .{ .code = ',', .ctrl = false, .meta = false, .super = true, .shift = true, .shifted_code = '<' } });
    try std.testing.expect(comma.eql(parseSequence("M-<")[0]));
    // Ctrl+Shift+f stays C-S-f, for shift-select.
    const letter = fromInputEvent(.{ .key_press = .{ .code = 'f', .ctrl = true, .meta = false, .super = false, .shift = true, .shifted_code = 'F' } });
    try std.testing.expect(letter.eql(parseSequence("C-S-f")[0]));
}
