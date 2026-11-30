//! Settings: named, typed values with a default, which the editor's code reads. Each is
//! declared once, next to the code that reads it, and listed once in `all`:
//!
//!   pub const indent_guides: Setting(bool) = .{ .name = "indent-guides", .description = "...", .default = true };
//!   if (editor.settings.get(indent_guides)) ...
//!
//! A setting is a bool, an integer, or a choice (an enum). Everything else comes from the
//! declaration: M-x toggle and cycle commands, M-x set-setting, saving in the session, and
//! reading the config file. A value comes from, lowest first:
//! the default, then the config file, then what's set with M-x (kept across reloads by
//! the session). The config file is `config.zon` where the editor was started, or the
//! one named with `-c` (or `--config`).

const std = @import("std");
const builtin = @import("builtin");
const c = @import("kit").c;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const text_view = @import("text_view.zig");
const minimap = @import("minimap.zig");
const scrollbar = @import("scrollbar.zig");
const profiler_overlay = @import("profiler_overlay.zig");
const call_links = @import("call_links.zig");
const graph_view = @import("graph_view.zig");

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
    &text_view.sticky_lines,
    &text_view.git_gutter,
    &text_view.focus_mode,
    &scrollbar.auto_hide_setting,
    &profiler_overlay.shown_setting,
    &call_links.enabled,
    &graph_view.fit_boxes,
    &graph_view.open_boxes,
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

/// The biggest config file read: a list of settings is a few hundred bytes, so this is
/// generous. A bigger file isn't read at all.
pub const max_config_bytes = 16 * 1024;
/// What parsing the biggest config can take (its tokens and syntax tree): the densest
/// 16 KB measured 568 KB. Checked by the test "the biggest config.zon parses in the fixed
/// memory". Static memory the system only backs with pages once they're touched.
const config_parse_bytes = 1024 * 1024;
/// How deeply brackets can nest. The parser goes one call deeper per level, so 16 KB of
/// `.{` would run it out of stack; a config needs 2 or 3.
pub const max_config_depth = 8;

/// Both static: in the program's zeroed memory from the start, never the heap, and reused
/// by every read. So only one config read at a time, on one thread (the main one).
var config_source: [max_config_bytes + 1]u8 = undefined; // +1 for the 0 after the text
var config_parse_memory: [config_parse_bytes]u8 = undefined;

pub const ReadError = error{ CannotRead, TooBig };

/// Reads the config file at `path` into `config_source`. It asks for one byte more than
/// the limit, so a file that's too big is caught however it changed since it was opened.
pub fn readConfig(path: []const u8) ReadError![:0]const u8 {
    var path_z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= path_z.len) return error.CannotRead;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const file = c.SDL_IOFromFile(&path_z, "rb") orelse return error.CannotRead;
    defer _ = c.SDL_CloseIO(file);
    var length: usize = 0;
    while (length < config_source.len) {
        const read = c.SDL_ReadIO(file, config_source[length..].ptr, config_source.len - length);
        if (read == 0) break;
        length += read;
    }
    if (length > max_config_bytes) return error.TooBig;
    config_source[length] = 0;
    return config_source[0..length :0];
}

/// Parses a config file's text, in `config_parse_memory` (no heap). A problem (a name
/// that isn't a setting, a value of the wrong type, a typo) is written to `problem`; then
/// what can still be read is, by ignoring names that aren't settings.
pub fn parseConfig(source: [:0]const u8, problem: *std.Io.Writer) ?Config {
    if (nestingDepth(source) > max_config_depth) {
        problem.print("nested more than {d} deep", .{max_config_depth}) catch {};
        return null;
    }
    var fixed = std.heap.FixedBufferAllocator.init(&config_parse_memory);
    var diagnostics: std.zon.parse.Diagnostics = .{};
    if (std.zon.parse.fromSlice(Config, fixed.allocator(), source, &diagnostics, .{})) |config| {
        return config;
    } else |err| switch (err) {
        error.OutOfMemory => {
            problem.writeAll("too complex to read") catch {};
            return null;
        },
        error.ParseZon => problem.print("{f}", .{diagnostics}) catch {},
    }
    // Again, without the names that aren't settings, so the rest still applies. The
    // memory's reused from the start (nothing from the first try is kept).
    fixed.reset();
    return std.zon.parse.fromSlice(Config, fixed.allocator(), source, null, .{ .ignore_unknown_fields = true }) catch null;
}

/// How deeply `{`, `[` and `(` nest in ZON text, not counting any in strings, characters
/// or comments.
fn nestingDepth(source: []const u8) usize {
    var depth: usize = 0;
    var deepest: usize = 0;
    var at: usize = 0;
    while (at < source.len) : (at += 1) {
        switch (source[at]) {
            '{', '[', '(' => {
                depth += 1;
                deepest = @max(deepest, depth);
            },
            '}', ']', ')' => depth -|= 1,
            '"', '\'' => |quote| {
                // To the closing quote, past escaped ones.
                at += 1;
                while (at < source.len and source[at] != quote and source[at] != '\n') : (at += 1) {
                    if (source[at] == '\\') at += 1;
                }
            },
            '/', '\\' => if (at + 1 < source.len and source[at + 1] == source[at]) {
                // A comment, or a line of a multiline string: to the end of the line.
                while (at < source.len and source[at] != '\n') at += 1;
            },
            else => {},
        }
    }
    return deepest;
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
    var message: [256]u8 = undefined;
    var problem: std.Io.Writer = .fixed(&message);
    const config = parseConfig(
        \\.{ .@"indent-guides" = false, .whitespace = .trailing, .@"no-such-setting" = 1 }
    , &problem).?;
    var settings: Settings = .{};
    settings.apply(config);
    try std.testing.expect(!settings.get(text_view.indent_guides));
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, settings.get(text_view.whitespace));
    try std.testing.expect(std.mem.indexOf(u8, problem.buffered(), "no-such-setting") != null);
}

test "the biggest config.zon parses in the fixed memory" {
    // The densest in tokens: `.a=1,` over and over, filling the whole limit. A parse
    // error is fine; running out of memory isn't.
    var source: [max_config_bytes:0]u8 = undefined;
    source[0] = '.';
    source[1] = '{';
    var length: usize = 2;
    while (length + 5 < max_config_bytes) : (length += 5) @memcpy(source[length..][0..5], ".a=1,");
    while (length < max_config_bytes) : (length += 1) source[length] = '}';
    source[max_config_bytes] = 0;
    var fixed = std.heap.FixedBufferAllocator.init(&config_parse_memory);
    const result = std.zon.parse.fromSlice(Config, fixed.allocator(), source[0..max_config_bytes :0], null, .{});
    try std.testing.expect(result != error.OutOfMemory);
}

test "config.zon nested too deeply is refused before it's parsed" {
    // Parsed, 16 KB of `.{` would run the parser out of stack.
    var source: [max_config_bytes:0]u8 = undefined;
    var length: usize = 0;
    while (length + 2 <= max_config_bytes) : (length += 2) @memcpy(source[length..][0..2], ".{");
    source[length] = 0;
    var message: [256]u8 = undefined;
    var problem: std.Io.Writer = .fixed(&message);
    try std.testing.expectEqual(null, parseConfig(source[0..length :0], &problem));
    try std.testing.expect(std.mem.indexOf(u8, problem.buffered(), "nested") != null);
    // Brackets in strings and comments don't count.
    try std.testing.expectEqual(2, nestingDepth(".{ .a = .{ .b = \"{{{{\" } } // {{{{"));
}
