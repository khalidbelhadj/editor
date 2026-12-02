//! Commands: the named things a key (or, later, M-x) can do, like "find-file" or
//! "dired-up-directory". Each is a plain function plus a name and a description,
//! defined next to the feature it belongs to. Keymaps bind key sequences to them.
//!
//! Commands are the front door for anything you trigger, so they get a name, a key and
//! (later) undo grouping and M-x. Not everything has to be one: dragging the scrollbar,
//! animations and background work handle things directly.

const std = @import("std");
const keys = @import("keys.zig");
const Editor = @import("editor.zig").Editor;

/// One command: its name (for M-x and messages), a line saying what it does, and the
/// function that runs it. Each is a constant declared next to the feature it belongs to
/// (in that file's `commands`), so there's exactly one of each for the whole program, and
/// keymaps and M-x point at it.
pub const Command = struct {
    /// Like "find-file": for M-x, help, and messages.
    name: []const u8,
    /// One line saying what it does.
    description: []const u8,
    run: *const fn (context: *Context) anyerror!void,
    /// Listed in M-x. Off for commands that only make sense from a key (like self-insert,
    /// which needs the typed character).
    in_m_x: bool = true,
};

/// Every command declared in the given namespaces (structs of `pub const x = Command{...}`),
/// that's meant for M-x. Collected by the compiler, so it's a constant list at run time.
pub fn collect(comptime namespaces: []const type) []const *const Command {
    const list = comptime list: {
        var found: []const *const Command = &.{};
        for (namespaces) |namespace| {
            for (@typeInfo(namespace).@"struct".decls) |declaration| {
                const value = &@field(namespace, declaration.name);
                if (@TypeOf(value.*) == Command and value.in_m_x) found = found ++ [_]*const Command{value};
            }
        }
        break :list found[0..found.len].*;
    };
    return &list;
}

/// The first key sequence bound to `wanted` in these keymaps, if any.
pub fn findBinding(keymaps: []const []const Binding, wanted: *const Command) ?[]const keys.Key {
    for (keymaps) |keymap| {
        for (keymap) |binding| {
            if (binding.command == wanted) return binding.keys;
        }
    }
    return null;
}

/// What a command gets to work with. Made fresh, on the stack, for each command run.
pub const Context = struct {
    editor: *Editor,
    /// For self-insert: the character that was typed.
    typed_character: ?u8 = null,
    /// A count, like Emacs's C-u 4 or Vim's 3j. Null when none was given (not hooked up yet).
    prefix_argument: ?i64 = null,
    /// The command that ran just before this one (for "press again to confirm", and undo).
    previous_command: ?*const Command = null,
    /// Shift was held on a key that's only bound without it (like S-<right>), so movement
    /// commands should select as they move (Emacs's shift-select-mode).
    shift_selected: bool = false,

    pub fn repeatCount(self: *const Context) usize {
        const count = self.prefix_argument orelse 1;
        return if (count > 0) @intCast(count) else 1;
    }
};

/// One line of a keymap: a key sequence (like C-x C-f) and the command it runs. A keymap
/// is a constant list of these, written with `bind`.
pub const Binding = struct {
    keys: []const keys.Key,
    command: *const Command,
};

/// A binding, with its keys parsed at compile time: bind("C-x C-f", &find_file).
pub fn bind(comptime sequence: []const u8, command: *const Command) Binding {
    return .{ .keys = comptime keys.parseSequence(sequence), .command = command };
}

/// What a typed sequence means in one keymap.
pub const Lookup = union(enum) {
    /// The sequence is bound to this command.
    command: *const Command,
    /// The sequence is the start of a longer binding (like "C-x" of "C-x C-f").
    prefix,
    none,
};

pub fn lookup(keymap: []const Binding, sequence: []const keys.Key) Lookup {
    var is_prefix = false;
    for (keymap) |binding| {
        if (!startsWith(binding.keys, sequence)) continue;
        if (binding.keys.len == sequence.len) return .{ .command = binding.command };
        is_prefix = true;
    }
    return if (is_prefix) .prefix else .none;
}

fn startsWith(sequence: []const keys.Key, prefix: []const keys.Key) bool {
    if (prefix.len > sequence.len) return false;
    for (sequence[0..prefix.len], prefix) |a, b| {
        if (!a.eql(b)) return false;
    }
    return true;
}
