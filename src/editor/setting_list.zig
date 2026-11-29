//! A minibuffer source for M-x set-setting: every setting with its value and what it
//! does; or, for a choice setting, its values. RET on a bool turns it on or off; on a
//! choice, lists its values; on a number, asks for one.
//!
//!   indent-guides     true       A faint line at each indentation step
//!   whitespace        trailing   Which spaces and tabs get a faint mark

const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const settings_module = @import("settings.zig");
const Settings = settings_module.Settings;

pub const Mode = union(enum) {
    /// Every setting.
    all,
    /// The values of the choice setting at this index.
    choices: usize,
};

pub const Entry = struct {
    name: []const u8,
    /// Its value now (for a setting), or empty (for a choice's value).
    value: []const u8,
    description: []const u8,
};

pub const SettingList = struct {
    arena: std.heap.ArenaAllocator,
    mode: Mode,
    entries: []const Entry,
    /// The entry to start on: a choice setting's current value.
    current: ?usize = null,
    label: []const u8,

    pub fn init(allocator: std.mem.Allocator, settings: *const Settings, mode: Mode) !SettingList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var buffer: [32]u8 = undefined;
        switch (mode) {
            .all => {
                const entries = try memory.alloc(Entry, settings_module.all.len);
                for (entries, 0..) |*entry, index| entry.* = .{
                    .name = settings_module.nameAt(index),
                    .value = try memory.dupe(u8, settings.text(index, &buffer)),
                    .description = settings_module.descriptionAt(index),
                };
                return .{ .arena = arena, .mode = mode, .entries = entries, .label = "Setting: " };
            },
            .choices => |index| {
                const choices = settings_module.choicesAt(index);
                const now = settings.text(index, &buffer);
                const entries = try memory.alloc(Entry, choices.len);
                var current: ?usize = null;
                for (entries, choices, 0..) |*entry, choice, at| {
                    entry.* = .{ .name = choice.name, .value = "", .description = choice.description };
                    if (std.mem.eql(u8, choice.name, now)) current = at;
                }
                const label = try std.fmt.allocPrint(memory, "Set {s} to: ", .{settings_module.nameAt(index)});
                return .{ .arena = arena, .mode = mode, .entries = entries, .current = current, .label = label };
            },
        }
    }

    pub fn deinit(self: *SettingList) void {
        self.arena.deinit();
    }

    pub fn count(self: *const SettingList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const SettingList, index: usize) []const u8 {
        return self.entries[index].name;
    }

    pub fn score(self: *const SettingList, index: usize, input: []const u8) ?u32 {
        return fuzzy.score(self.entries[index].name, input);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn accept(self: *const SettingList, list: *const Minibuffer) minibuffer.Action {
        const picked = list.selectedIndex() orelse return .no_match;
        return switch (self.mode) {
            .all => switch (settings_module.kindAt(picked)) {
                // A bool flips straight away.
                .boolean => .{ .set_setting = .{ .index = picked, .value = if (std.mem.eql(u8, self.entries[picked].value, "true")) "false" else "true" } },
                .choice, .integer => .{ .pick_setting = picked },
            },
            .choices => |index| .{ .set_setting = .{ .index = index, .value = self.entries[picked].name } },
        };
    }
};
