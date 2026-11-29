//! Settings: named, typed values with a default, which the editor's code reads. Each is
//! declared once, next to the code that reads it, and listed once in `all`:
//!
//!   pub const indent_guides: Setting(bool) = .{ .name = "indent-guides", .description = "...", .default = true };
//!   if (editor.settings.get(indent_guides)) ...
//!
//! A setting is a bool, an integer, or a choice (an enum). Everything else comes from the
//! declaration: M-x toggle and cycle commands, M-x set-setting, saving in the session, and
//! reading ~/Library/Application Support/kit/config.zon. A value comes from, lowest first:
//! the default, then config.zon, then what's set with M-x (kept across reloads by the
//! session).

const std = @import("std");
const builtin = @import("builtin");
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const text_view = @import("text_view.zig");
const minimap = @import("minimap.zig");
const scrollbar = @import("scrollbar.zig");
const profiler_overlay = @import("profiler_overlay.zig");

/// A setting holding a `T`: `bool`, an integer, or an enum (a choice of named values).
pub fn Setting(comptime T: type) type {
    return struct {
        /// "indent-guides": in M-x, the session and config.zon.
        name: []const u8,
        description: []const u8,
        default: T,
        /// For a choice: what each value means, shown by M-x set-setting.
        choices: Choices(T) = if (@typeInfo(T) == .@"enum") .{} else {},
    };
}

fn Choices(comptime T: type) type {
    return if (@typeInfo(T) == .@"enum") std.enums.EnumFieldStruct(T, []const u8, "") else void;
}

/// Every setting. Their order is the order M-x set-setting lists them in.
pub const all = .{
    &text_view.wrap_lines,
    &text_view.line_numbers,
    &minimap.shown_setting,
    &text_view.indent_guides,
    &text_view.whitespace,
    &text_view.highlight_folded_lines,
    &text_view.focus_mode,
    &scrollbar.auto_hide_setting,
    &profiler_overlay.shown_setting,
};

pub const Kind = enum { boolean, integer, choice };

fn kindOf(comptime T: type) Kind {
    return switch (@typeInfo(T)) {
        .bool => .boolean,
        .int => .integer,
        .@"enum" => .choice,
        else => @compileError("a setting is a bool, an integer or an enum, not " ++ @typeName(T)),
    };
}

/// Every setting's value, in `all`'s order. Each is kept as an i64 (a bool as 0 or 1, a
/// choice as its position among the enum's values) and read back as its own type.
pub const Settings = struct {
    values: [all.len]i64 = defaultValues(),

    pub fn get(self: *const Settings, comptime setting: anytype) @TypeOf(setting.default) {
        return fromStored(@TypeOf(setting.default), self.values[comptime indexOf(setting.name).?]);
    }

    pub fn set(self: *Settings, comptime setting: anytype, value: @TypeOf(setting.default)) void {
        self.values[comptime indexOf(setting.name).?] = toStored(value);
    }

    /// The setting's value as text: "true", "500", "trailing".
    pub fn text(self: *const Settings, index: usize, buffer: []u8) []const u8 {
        inline for (all, 0..) |setting, at| if (at == index) {
            const value = fromStored(@TypeOf(setting.default), self.values[at]);
            return switch (comptime kindOf(@TypeOf(setting.default))) {
                .boolean => if (value) "true" else "false",
                .integer => std.fmt.bufPrint(buffer, "{d}", .{value}) catch "",
                .choice => @tagName(value),
            };
        };
        return "";
    }

    /// Sets the setting at `index` from text, as `text` writes it. Fails, changing
    /// nothing, if the text isn't a value it can have.
    pub fn setText(self: *Settings, index: usize, value_text: []const u8) error{InvalidValue}!void {
        const trimmed = std.mem.trim(u8, value_text, " ");
        inline for (all, 0..) |setting, at| if (at == index) {
            const T = @TypeOf(setting.default);
            const value: T = switch (comptime kindOf(T)) {
                .boolean => if (std.mem.eql(u8, trimmed, "true")) true else if (std.mem.eql(u8, trimmed, "false")) false else return error.InvalidValue,
                .integer => std.fmt.parseInt(T, trimmed, 10) catch return error.InvalidValue,
                .choice => std.meta.stringToEnum(T, trimmed) orelse return error.InvalidValue,
            };
            self.values[at] = toStored(value);
            return;
        };
        return error.InvalidValue;
    }

    /// Back to its default.
    pub fn reset(self: *Settings, index: usize) void {
        self.values[index] = defaultValues()[index];
    }

    pub fn isDefault(self: *const Settings, index: usize) bool {
        return self.values[index] == defaultValues()[index];
    }

    /// Takes the values a config file sets (fields left null keep their value).
    pub fn apply(self: *Settings, config: Config) void {
        inline for (all, 0..) |setting, at| {
            if (@field(config, setting.name)) |value| self.values[at] = toStored(value);
        }
    }
};

/// The defaults, for views drawn outside the editor (tests, the minibuffer's input).
pub const defaults: Settings = .{};

// ---- By position, for M-x, the session and config.zon ----

pub fn indexOf(name: []const u8) ?usize {
    inline for (all, 0..) |setting, at| {
        if (std.mem.eql(u8, setting.name, name)) return at;
    }
    return null;
}

pub fn nameAt(index: usize) []const u8 {
    inline for (all, 0..) |setting, at| if (at == index) return setting.name;
    return "";
}

pub fn descriptionAt(index: usize) []const u8 {
    inline for (all, 0..) |setting, at| if (at == index) return setting.description;
    return "";
}

pub fn kindAt(index: usize) Kind {
    inline for (all, 0..) |setting, at| if (at == index) return comptime kindOf(@TypeOf(setting.default));
    return .boolean;
}

/// A choice's values, and what each means, in the enum's order (empty for other kinds).
pub fn choicesAt(index: usize) []const Choice {
    inline for (all, 0..) |setting, at| if (at == index) {
        const T = @TypeOf(setting.default);
        if (comptime kindOf(T) != .choice) return &.{};
        const list = comptime list: {
            var found: [std.enums.values(T).len]Choice = undefined;
            for (std.enums.values(T), &found) |value, *choice| choice.* = .{ .name = @tagName(value), .description = @field(setting.choices, @tagName(value)) };
            break :list found;
        };
        return &list;
    };
    return &.{};
}

pub const Choice = struct { name: []const u8, description: []const u8 };

fn defaultValues() [all.len]i64 {
    var values: [all.len]i64 = undefined;
    inline for (all, &values) |setting, *value| value.* = toStored(setting.default);
    return values;
}

fn toStored(value: anytype) i64 {
    return switch (@typeInfo(@TypeOf(value))) {
        .bool => @intFromBool(value),
        .int => @intCast(value),
        .@"enum" => @intCast(std.mem.indexOfScalar(@TypeOf(value), std.enums.values(@TypeOf(value)), value).?),
        else => unreachable,
    };
}

fn fromStored(comptime T: type, stored: i64) T {
    return switch (@typeInfo(T)) {
        .bool => stored != 0,
        .int => std.math.cast(T, stored) orelse 0,
        .@"enum" => std.enums.values(T)[@intCast(std.math.clamp(stored, 0, std.enums.values(T).len - 1))],
        else => unreachable,
    };
}

// ---- Commands made from settings ----

/// An M-x command turning a bool setting on and off.
pub fn toggleCommand(comptime command_name: []const u8, comptime setting: anytype) Command {
    return .{ .name = command_name, .description = setting.description, .run = struct {
        fn run(context: *Context) anyerror!void {
            const settings = &context.editor.settings;
            settings.set(setting, !settings.get(setting));
        }
    }.run };
}

/// An M-x command stepping a choice setting to its next value (after the last, the first).
pub fn cycleCommand(comptime command_name: []const u8, comptime setting: anytype) Command {
    return .{ .name = command_name, .description = setting.description, .run = struct {
        fn run(context: *Context) anyerror!void {
            const editor = context.editor;
            const T = @TypeOf(setting.default);
            const values = std.enums.values(T);
            const now = std.mem.indexOfScalar(T, values, editor.settings.get(setting)).?;
            const next = values[(now + 1) % values.len];
            editor.settings.set(setting, next);
            editor.showMessage("{s}: {s}", .{ setting.name, @tagName(next) });
        }
    }.run };
}

// ---- config.zon ----

/// What config.zon can hold: a field for each setting, by name, typed like it. Fields it
/// leaves out are null, and change nothing.
pub const Config = Config: {
    var names: [all.len][]const u8 = undefined;
    var types: [all.len]type = undefined;
    var attributes: [all.len]std.builtin.Type.StructField.Attributes = undefined;
    for (all, &names, &types, &attributes) |setting, *name, *Type, *attribute| {
        name.* = setting.name;
        Type.* = ?@TypeOf(setting.default);
        const no_value: ?@TypeOf(setting.default) = null;
        attribute.* = .{ .default_value_ptr = @ptrCast(&no_value) };
    }
    break :Config @Struct(.auto, null, &names, &types, &attributes);
};

/// Reads a config file's text. A problem (a name that isn't a setting, a value of the
/// wrong type, a typo) is described in `problem`; then the parts that can be read are
/// still taken if they can be, by ignoring names that aren't settings.
pub fn parseConfig(allocator: std.mem.Allocator, source: [:0]const u8, problem: *std.Io.Writer) ?Config {
    var diagnostics: std.zon.parse.Diagnostics = .{};
    defer diagnostics.deinit(allocator);
    if (std.zon.parse.fromSlice(Config, allocator, source, &diagnostics, .{})) |config| return config else |_| {}
    problem.print("{f}", .{diagnostics}) catch {};
    return std.zon.parse.fromSlice(Config, allocator, source, null, .{ .ignore_unknown_fields = true }) catch null;
}

test "a setting's value is read as its type, and set from text" {
    var settings: Settings = .{};
    try std.testing.expectEqual(text_view.indent_guides.default, settings.get(text_view.indent_guides));
    settings.set(text_view.indent_guides, false);
    try std.testing.expect(!settings.get(text_view.indent_guides));
    const index = indexOf("whitespace").?;
    try settings.setText(index, "trailing");
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, settings.get(text_view.whitespace));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("trailing", settings.text(index, &buffer));
    try std.testing.expectError(error.InvalidValue, settings.setText(index, "sometimes"));
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, settings.get(text_view.whitespace));
    try std.testing.expect(choicesAt(index).len == 4);
}

test "config.zon sets what it names, and a name that isn't a setting is reported" {
    var problem: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer problem.deinit();
    const config = parseConfig(std.testing.allocator,
        \\.{ .@"indent-guides" = false, .whitespace = .trailing, .@"no-such-setting" = 1 }
    , &problem.writer).?;
    var settings: Settings = .{};
    settings.apply(config);
    try std.testing.expect(!settings.get(text_view.indent_guides));
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, settings.get(text_view.whitespace));
    try std.testing.expect(std.mem.indexOf(u8, problem.written(), "no-such-setting") != null);
}
