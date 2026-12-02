//! A minibuffer source for M-x set-variable: every variable with its value and what it
//! does; or, for a choice or a set variable, its values. RET on a bool turns it on or
//! off; on a choice or a set, lists its values; on a number, asks for one.
//!
//!   indent-guides     true       A faint line at each indentation step
//!   whitespace        trailing   Which spaces and tabs get a faint mark
//!
//! A set's values have a tick on those in it, and RET puts one in or takes it out,
//! keeping the list open to change others (C-g when done):
//!
//!   Fold on open:
//!   ✓ imports     Each block of imports, down to the first
//!     comments    Each comment over more than one line, down to its first

const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const variables_module = @import("variables.zig");
const Variables = variables_module.Variables;

/// What the list shows: every variable (the first step of M-x set-variable), or the values
/// of one choice variable (after RET on it).
pub const Mode = union(enum) {
    /// Every variable.
    all,
    /// The values of the choice variable at this index.
    choices: usize,
    /// The values of the set variable at this index, with a tick on those in it.
    members: usize,
};

/// One row of the list: a variable with its value and description, or one value of a
/// choice variable with what it means.
pub const Entry = struct {
    name: []const u8,
    /// Its value now (for a variable), or empty (for a choice's value).
    value: []const u8,
    description: []const u8,
    /// For a set's value: whether it's in the set (drawn as a tick).
    is_in_set: bool = false,
};

/// What M-x set-variable lists, as a minibuffer source: the rows for its `mode`, the
/// prompt's label, and the row to start on, all in an arena it owns. The values are a
/// snapshot taken when it opens. Made fresh each time (choosing a choice variable makes a
/// new one for its values); it belongs to the minibuffer, which frees it when it closes.
pub const VariableList = struct {
    arena: std.heap.ArenaAllocator,
    mode: Mode,
    entries: []const Entry,
    /// The entry to start on: a choice variable's current value.
    current: ?usize = null,
    label: []const u8,

    pub fn init(allocator: std.mem.Allocator, variables: *const Variables, mode: Mode) !VariableList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var buffer: [32]u8 = undefined;
        switch (mode) {
            .all => {
                const entries = try memory.alloc(Entry, variables_module.all.len);
                for (entries, 0..) |*entry, index| entry.* = .{
                    .name = variables_module.nameAt(index),
                    .value = try memory.dupe(u8, variables.text(index, &buffer)),
                    .description = variables_module.descriptionAt(index),
                };
                return .{ .arena = arena, .mode = mode, .entries = entries, .label = "Variable: " };
            },
            .members => |index| {
                const choices = variables_module.choicesAt(index);
                const entries = try memory.alloc(Entry, choices.len);
                for (entries, choices) |*entry, choice| entry.* = .{
                    .name = choice.name,
                    .value = "",
                    .description = choice.description,
                    .is_in_set = variables_module.setContains(variables, index, choice.name),
                };
                const label = try std.fmt.allocPrint(memory, "Toggle in {s}: ", .{variables_module.nameAt(index)});
                return .{ .arena = arena, .mode = mode, .entries = entries, .label = label };
            },
            .choices => |index| {
                const choices = variables_module.choicesAt(index);
                const now = variables.text(index, &buffer);
                const entries = try memory.alloc(Entry, choices.len);
                var current: ?usize = null;
                for (entries, choices, 0..) |*entry, choice, at| {
                    entry.* = .{ .name = choice.name, .value = "", .description = choice.description };
                    if (std.mem.eql(u8, choice.name, now)) current = at;
                }
                const label = try std.fmt.allocPrint(memory, "Set {s} to: ", .{variables_module.nameAt(index)});
                return .{ .arena = arena, .mode = mode, .entries = entries, .current = current, .label = label };
            },
        }
    }

    pub fn deinit(self: *VariableList) void {
        self.arena.deinit();
    }

    pub fn count(self: *const VariableList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const VariableList, index: usize) []const u8 {
        return self.entries[index].name;
    }

    pub fn score(self: *const VariableList, index: usize, input: []const u8) ?u32 {
        return fuzzy.score(self.entries[index].name, input);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn accept(self: *const VariableList, list: *const Minibuffer) minibuffer.Action {
        const picked = list.selectedIndex() orelse return .no_match;
        return switch (self.mode) {
            .all => switch (variables_module.kindAt(picked)) {
                // A bool flips straight away.
                .boolean => .{ .set_variable = .{ .index = picked, .value = if (std.mem.eql(u8, self.entries[picked].value, "true")) "false" else "true" } },
                .choice, .integer, .set => .{ .pick_variable = picked },
            },
            .choices => |index| .{ .set_variable = .{ .index = index, .value = self.entries[picked].name } },
            .members => |index| .{ .toggle_in_set = .{ .index = index, .member = self.entries[picked].name } },
        };
    }
};
