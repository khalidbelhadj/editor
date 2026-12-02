//! Features: parts of the editor that are there or not as a whole, like the minimap, the
//! git gutter or call links. Each is switched on and off by a bool variable (see
//! variables.zig) of its own name, so M-x set-variable, config.zon and the session turn
//! a feature on or off the same way they change any variable:
//!
//!   .{ .minimap = false, .@"call-links" = true }      (in config.zon)
//!
//! Most features just ask their variable while drawing (`variables.get(minimap.variable)`)
//! and need nothing else. A feature that keeps things of its own around while it's on
//! (call links keeps graphs open beside files) says what to do as it's turned on or off,
//! in `enable` and `disable`. The editor watches every feature's variable once a frame
//! (`Features.follow`), so those run however the variable was changed.
//!
//! A feature is something that's there or not: a panel, a gutter, marks over the text. A
//! variable that changes how something else behaves (wrapping lines, which whitespace is
//! marked) is just a variable.

const std = @import("std");
const variables = @import("variables.zig");
const Variable = variables.Variable;
const Editor = @import("editor.zig").Editor;
const text_view = @import("text_view.zig");
const minimap = @import("minimap.zig");
const profiler_overlay = @import("profiler_overlay.zig");
const call_links = @import("call_links.zig");

/// A feature: the bool variable that turns it on (its name is the feature's name, and its
/// description says what it is), and what to do as it's turned on or off, if anything.
pub const Feature = struct {
    variable: *const Variable(bool),
    /// Runs once as the variable turns true (null: nothing to set up).
    enable: ?*const fn (editor: *Editor) void = null,
    /// Runs once as the variable turns false, to tidy away what it left (null: nothing).
    disable: ?*const fn (editor: *Editor) void = null,
};

/// Every feature.
pub const all = [_]Feature{
    .{ .variable = &minimap.variable },
    .{ .variable = &text_view.line_numbers },
    .{ .variable = &text_view.git_gutter },
    .{ .variable = &text_view.indent_guides },
    .{ .variable = &text_view.sticky_lines },
    .{ .variable = &text_view.focus_mode },
    // Turned off, every link goes and the graphs they opened close.
    .{ .variable = &call_links.variable, .disable = disableCallLinks },
    .{ .variable = &profiler_overlay.variable },
};

fn disableCallLinks(editor: *Editor) void {
    editor.call_links.shutDown(editor);
}

/// Which features were on last frame, to notice one being turned on or off. One for the
/// whole editor (`Editor.features`).
pub const Features = struct {
    was_on: [all.len]bool = @splat(false),

    /// Once a frame, before anything's laid out: runs `enable` or `disable` for each
    /// feature whose variable changed since last frame. The first frame counts every
    /// feature that starts on as just turned on.
    pub fn follow(self: *Features, editor: *Editor) void {
        for (all, &self.was_on) |feature, *was_on| {
            const is_on = editor.variables.getByName(feature.variable);
            if (is_on == was_on.*) continue;
            was_on.* = is_on;
            const run = if (is_on) feature.enable else feature.disable;
            if (run) |action| action(editor);
        }
    }
};

test "every feature's variable is in the list of variables" {
    for (all) |feature| try std.testing.expect(variables.indexOf(feature.variable.name) != null);
}
