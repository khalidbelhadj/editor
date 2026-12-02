//! Variables: the editor's named values, which its code reads to decide how to behave.
//! Wrapping lines, showing line numbers, which whitespace gets marked: each is a variable.
//! A feature (features.zig) is switched on and off by one too.
//!
//! Each is declared once, next to the code that reads it, with its type, its default and
//! what it does, and listed once in `all`:
//!
//!   pub const indent_guides: Variable(bool) = .{ .name = "indent-guides", .description = "...", .default = true };
//!   if (editor.variables.get(indent_guides)) ...
//!
//! There's one value per variable, for the whole editor (per buffer or per language may
//! come later). Code never keeps its own copy: it asks `get` each time, so a change shows
//! at once. A variable holds one of three types:
//!
//!   bool      on or off                wrap-lines, minimap, call-links
//!   integer   a whole number           (none yet)
//!   choice    one of an enum's names   whitespace: none, trailing, ...
//!   set       any of an enum's names   fold-on-open: imports, comments (std.EnumSet)
//!
//! Its value comes from, lowest first: its default, then config.zon, then M-x set-variable
//! (kept across reloads by the session). config.zon is just the values to start with, by
//! name; it's the one where the editor was started, or the one named with `-c` (or
//! `--config`):
//!
//!   .{ .@"wrap-lines" = true, .whitespace = .trailing, .@"fold-on-open" = .{ .imports, .comments } }

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core").c;
const command = @import("command.zig");
const Command = command.Command;
const Context = command.Context;
const text_view = @import("text_view.zig");
const minimap = @import("minimap.zig");
const scrollbar = @import("scrollbar.zig");
const profiler_overlay = @import("profiler_overlay.zig");
const call_links = @import("call_links.zig");
const graph_view = @import("graph_view.zig");

/// A variable's declaration: its name, what it does, and its default, holding a `T` (a
/// `bool`, an integer, an enum for a choice, or a `std.EnumSet` for a set). The value itself lives in `Variables`,
/// looked up with the declaration: `editor.variables.get(text_view.wrap_lines)`.
pub fn Variable(comptime T: type) type {
    return struct {
        /// "indent-guides": in M-x, the session and config.zon.
        name: []const u8,
        description: []const u8,
        default: T,
        /// For a choice or a set: what each value means, shown by M-x set-variable.
        choices: Choices(T) = if (Element(T) != void) .{} else {},
    };
}

fn Choices(comptime T: type) type {
    return if (Element(T) != void) std.enums.EnumFieldStruct(Element(T), []const u8, "") else void;
}

/// The enum a choice picks one of, or a set holds any of (void for a bool or an integer).
fn Element(comptime T: type) type {
    if (@typeInfo(T) == .@"enum") return T;
    if (isSet(T)) return T.Key;
    return void;
}

/// Whether `T` is a `std.EnumSet`: a set variable.
fn isSet(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "Key") and @typeInfo(T.Key) == .@"enum" and T == std.EnumSet(T.Key);
}

/// Every variable. Their order is the order M-x set-variable lists them in.
pub const all = .{
    &text_view.wrap_lines,
    &text_view.line_numbers,
    &minimap.variable,
    &text_view.indent_guides,
    &text_view.whitespace,
    &text_view.highlight_folded_lines,
    &text_view.sticky_lines,
    &text_view.git_gutter,
    &text_view.focus_mode,
    &text_view.fold_on_open,
    &scrollbar.auto_hide_variable,
    &profiler_overlay.variable,
    &call_links.variable,
    &graph_view.fit_boxes,
    &graph_view.open_boxes,
};

/// What type of value a variable holds, which decides how it's shown, typed and changed
/// (M-x set-variable toggles a boolean, asks for an integer, lists a choice's values, or
/// lists a set's values with a tick on those in it).
pub const Kind = enum { boolean, integer, choice, set };

fn kindOf(comptime T: type) Kind {
    return switch (@typeInfo(T)) {
        .bool => .boolean,
        .int => .integer,
        .@"enum" => .choice,
        .@"struct" => if (isSet(T)) .set else @compileError("a variable is a bool, an integer, an enum or a std.EnumSet, not " ++ @typeName(T)),
        else => @compileError("a variable is a bool, an integer, an enum or a std.EnumSet, not " ++ @typeName(T)),
    };
}

/// Every variable's value: one for the whole editor (`Editor.variables`). A diff's sides
/// draw with a copy with a few turned off (no wrapping or line numbers there).
///
/// Values are kept in `all`'s order, each as an i64 (a bool as 0 or 1, a choice as its
/// position among the enum's values), and read back as their own type by `get`.
pub const Variables = struct {
    values: [all.len]i64 = defaultValues(),

    pub fn get(self: *const Variables, comptime variable: anytype) @TypeOf(variable.default) {
        return fromStored(@TypeOf(variable.default), self.values[comptime indexOf(variable.name).?]);
    }

    /// A bool variable's value, from a pointer to its declaration (for lists of them made
    /// at run time, like the features).
    pub fn getByName(self: *const Variables, variable: *const Variable(bool)) bool {
        return self.values[indexOf(variable.name).?] != 0;
    }

    pub fn set(self: *Variables, comptime variable: anytype, value: @TypeOf(variable.default)) void {
        self.values[comptime indexOf(variable.name).?] = toStored(value);
    }

    /// The variable's value as text: "true", "500", "trailing".
    pub fn text(self: *const Variables, index: usize, buffer: []u8) []const u8 {
        inline for (all, 0..) |variable, at| if (at == index) {
            const value = fromStored(@TypeOf(variable.default), self.values[at]);
            return switch (comptime kindOf(@TypeOf(variable.default))) {
                .boolean => if (value) "true" else "false",
                .integer => std.fmt.bufPrint(buffer, "{d}", .{value}) catch "",
                .choice => @tagName(value),
                .set => formatSet(value, buffer),
            };
        };
        return "";
    }

    /// Sets the variable at `index` from text, as `text` writes it. Fails, changing
    /// nothing, if the text isn't a value it can have.
    pub fn setText(self: *Variables, index: usize, value_text: []const u8) error{InvalidValue}!void {
        const trimmed = std.mem.trim(u8, value_text, " ");
        inline for (all, 0..) |variable, at| if (at == index) {
            const T = @TypeOf(variable.default);
            const value: T = switch (comptime kindOf(T)) {
                .boolean => if (std.mem.eql(u8, trimmed, "true")) true else if (std.mem.eql(u8, trimmed, "false")) false else return error.InvalidValue,
                .integer => std.fmt.parseInt(T, trimmed, 10) catch return error.InvalidValue,
                .choice => std.meta.stringToEnum(T, trimmed) orelse return error.InvalidValue,
                .set => parseSet(T, trimmed) orelse return error.InvalidValue,
            };
            self.values[at] = toStored(value);
            return;
        };
        return error.InvalidValue;
    }

    /// Back to its default.
    pub fn reset(self: *Variables, index: usize) void {
        self.values[index] = defaultValues()[index];
    }

    pub fn isDefault(self: *const Variables, index: usize) bool {
        return self.values[index] == defaultValues()[index];
    }

    /// Takes the values a config file sets (fields left null keep their value).
    pub fn apply(self: *Variables, config: Config) void {
        inline for (all, 0..) |variable, at| {
            if (@field(config, variable.name)) |value| {
                const T = @TypeOf(variable.default);
                self.values[at] = if (comptime isSet(T)) toStored(setOf(T, value)) else toStored(value);
            }
        }
    }
};

/// The defaults, for views drawn outside the editor (tests, the minibuffer's input).
pub const defaults: Variables = .{};

// ---- By position, for M-x, the session and config.zon ----

pub fn indexOf(name: []const u8) ?usize {
    inline for (all, 0..) |variable, at| {
        if (std.mem.eql(u8, variable.name, name)) return at;
    }
    return null;
}

pub fn nameAt(index: usize) []const u8 {
    inline for (all, 0..) |variable, at| if (at == index) return variable.name;
    return "";
}

pub fn descriptionAt(index: usize) []const u8 {
    inline for (all, 0..) |variable, at| if (at == index) return variable.description;
    return "";
}

pub fn kindAt(index: usize) Kind {
    inline for (all, 0..) |variable, at| if (at == index) return comptime kindOf(@TypeOf(variable.default));
    return .boolean;
}

/// A choice's (or a set's) values, and what each means, in the enum's order (empty for
/// other kinds).
pub fn choicesAt(index: usize) []const Choice {
    inline for (all, 0..) |variable, at| if (at == index) {
        const E = Element(@TypeOf(variable.default));
        if (E == void) return &.{};
        const list = comptime list: {
            var found: [std.enums.values(E).len]Choice = undefined;
            for (std.enums.values(E), &found) |value, *choice| choice.* = .{ .name = @tagName(value), .description = @field(variable.choices, @tagName(value)) };
            break :list found;
        };
        return &list;
    };
    return &.{};
}

/// Whether a set variable holds the value called `name` (false for other kinds).
pub fn setContains(variables: *const Variables, index: usize, name: []const u8) bool {
    inline for (all, 0..) |variable, at| if (at == index) {
        const T = @TypeOf(variable.default);
        if (comptime !isSet(T)) return false;
        const member = std.meta.stringToEnum(T.Key, name) orelse return false;
        return fromStored(T, variables.values[at]).contains(member);
    };
    return false;
}

/// A set variable's value with `name` taken out if it's in, put in if it's not (M-x
/// set-variable's RET on one of its values), as text for `setText`.
pub fn toggledSetText(variables: *const Variables, index: usize, name: []const u8, buffer: []u8) []const u8 {
    inline for (all, 0..) |variable, at| if (at == index) {
        const T = @TypeOf(variable.default);
        if (comptime !isSet(T)) return "";
        var value = fromStored(T, variables.values[at]);
        if (std.meta.stringToEnum(T.Key, name)) |member| value.toggle(member);
        return formatSet(value, buffer);
    };
    return "";
}

/// A set as text: its values' names, in the enum's order, with commas ("imports,comments";
/// empty for none).
fn formatSet(value: anytype, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var first = true;
    for (std.enums.values(@TypeOf(value).Key)) |member| if (value.contains(member)) {
        if (!first) writer.writeByte(',') catch break;
        writer.writeAll(@tagName(member)) catch break;
        first = false;
    };
    return writer.buffered();
}

/// A set from text as `formatSet` writes it, or null if a name isn't one of its values.
fn parseSet(comptime T: type, text: []const u8) ?T {
    var value: T = .initEmpty();
    var names = std.mem.tokenizeAny(u8, text, ", ");
    while (names.next()) |name| value.insert(std.meta.stringToEnum(T.Key, name) orelse return null);
    return value;
}

/// A set from a list of its values (how config.zon writes one: `.{ .imports, .comments }`).
fn setOf(comptime T: type, members: []const T.Key) T {
    var value: T = .initEmpty();
    for (members) |member| value.insert(member);
    return value;
}

/// One value a choice variable can have: its name ("trailing") and what it means. Built at
/// compile time from the variable's enum and its `choices` descriptions (`choicesAt`).
pub const Choice = struct { name: []const u8, description: []const u8 };

fn defaultValues() [all.len]i64 {
    var values: [all.len]i64 = undefined;
    inline for (all, &values) |variable, *value| value.* = toStored(variable.default);
    return values;
}

fn toStored(value: anytype) i64 {
    return switch (@typeInfo(@TypeOf(value))) {
        .bool => @intFromBool(value),
        .int => @intCast(value),
        .@"enum" => @intCast(std.mem.indexOfScalar(@TypeOf(value), std.enums.values(@TypeOf(value)), value).?),
        // A set: a bit per value, in the enum's order.
        .@"struct" => bits: {
            var bits: i64 = 0;
            for (std.enums.values(@TypeOf(value).Key), 0..) |member, bit| {
                if (value.contains(member)) bits |= @as(i64, 1) << @intCast(bit);
            }
            break :bits bits;
        },
        else => unreachable,
    };
}

fn fromStored(comptime T: type, stored: i64) T {
    return switch (@typeInfo(T)) {
        .bool => stored != 0,
        .int => std.math.cast(T, stored) orelse 0,
        .@"enum" => std.enums.values(T)[@intCast(std.math.clamp(stored, 0, std.enums.values(T).len - 1))],
        .@"struct" => set: {
            var value: T = .initEmpty();
            for (std.enums.values(T.Key), 0..) |member, bit| {
                if (stored & (@as(i64, 1) << @intCast(bit)) != 0) value.insert(member);
            }
            break :set value;
        },
        else => unreachable,
    };
}

// ---- A command for a key ----

/// A command turning a bool variable on and off, for binding to a key. M-x set-variable
/// changes any variable, so this is only for the few worth a key of their own:
///
///   pub const toggle_minimap = variables.toggleCommand("toggle-minimap", minimap.variable);
///   bind("C-c m", &commands.toggle_minimap),
pub fn toggleCommand(comptime command_name: []const u8, comptime variable: anytype) Command {
    return .{ .name = command_name, .description = variable.description, .run = struct {
        fn run(context: *Context) anyerror!void {
            const variables = &context.editor.variables;
            variables.set(variable, !variables.get(variable));
        }
    }.run };
}

// ---- config.zon ----

/// What config.zon can hold: a field for each variable, by name, typed like it. Fields it
/// leaves out are null, and change nothing.
pub const Config = Config: {
    var names: [all.len][]const u8 = undefined;
    var types: [all.len]type = undefined;
    var attributes: [all.len]std.builtin.Type.StructField.Attributes = undefined;
    for (all, &names, &types, &attributes) |variable, *name, *Type, *attribute| {
        name.* = variable.name;
        // A set is written as a list of its values: `.{ .imports, .comments }`.
        const T = @TypeOf(variable.default);
        const Written = if (isSet(T)) []const T.Key else T;
        Type.* = ?Written;
        const no_value: ?Written = null;
        attribute.* = .{ .default_value_ptr = @ptrCast(&no_value) };
    }
    break :Config @Struct(.auto, null, &names, &types, &attributes);
};

/// The biggest config file read: a list of variables is a few hundred bytes, so this is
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

/// Parses a config file's text, in `config_parse_memory` (no heap). A set's list of values
/// (`.{ .imports, .comments }`) is read into that memory too, so the result is only good
/// until the next parse: take it (`Variables.apply`) straight away. A problem (a name
/// that isn't a variable, a value of the wrong type, a typo) is written to `problem`; then
/// what can still be read is, by ignoring names that aren't variables.
pub fn parseConfig(source: [:0]const u8, problem: *std.Io.Writer) ?Config {
    if (nestingDepth(source) > max_config_depth) {
        problem.print("nested more than {d} deep", .{max_config_depth}) catch {};
        return null;
    }
    var fixed = std.heap.FixedBufferAllocator.init(&config_parse_memory);
    var diagnostics: std.zon.parse.Diagnostics = .{};
    if (std.zon.parse.fromSliceAlloc(Config, fixed.allocator(), source, &diagnostics, .{})) |config| {
        return config;
    } else |err| switch (err) {
        error.OutOfMemory => {
            problem.writeAll("too complex to read") catch {};
            return null;
        },
        error.ParseZon => problem.print("{f}", .{diagnostics}) catch {},
    }
    // Again, without the names that aren't variables, so the rest still applies. The
    // memory's reused from the start (nothing from the first try is kept).
    fixed.reset();
    return std.zon.parse.fromSliceAlloc(Config, fixed.allocator(), source, null, .{ .ignore_unknown_fields = true }) catch null;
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

test "a variable's value is read as its type, and set from text" {
    var variables: Variables = .{};
    try std.testing.expectEqual(text_view.indent_guides.default, variables.get(text_view.indent_guides));
    variables.set(text_view.indent_guides, false);
    try std.testing.expect(!variables.get(text_view.indent_guides));
    const index = indexOf("whitespace").?;
    try variables.setText(index, "trailing");
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, variables.get(text_view.whitespace));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("trailing", variables.text(index, &buffer));
    try std.testing.expectError(error.InvalidValue, variables.setText(index, "sometimes"));
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, variables.get(text_view.whitespace));
    try std.testing.expect(choicesAt(index).len == 4);
}

test "a set variable is read, written as text and toggled" {
    var variables: Variables = .{};
    const index = indexOf("fold-on-open").?;
    try std.testing.expectEqual(Kind.set, kindAt(index));
    try std.testing.expectEqual(0, variables.get(text_view.fold_on_open).count());
    try variables.setText(index, "imports,comments");
    try std.testing.expect(variables.get(text_view.fold_on_open).contains(.imports));
    try std.testing.expect(setContains(&variables, index, "comments"));
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("comments,imports", variables.text(index, &buffer));
    try variables.setText(index, toggledSetText(&variables, index, "comments", &buffer));
    try std.testing.expectEqualStrings("imports", variables.text(index, &buffer));
    try std.testing.expectError(error.InvalidValue, variables.setText(index, "imports,nonsense"));
}

test "config.zon sets what it names, and a name that isn't a variable is reported" {
    var message: [256]u8 = undefined;
    var problem: std.Io.Writer = .fixed(&message);
    const config = parseConfig(
        \\.{ .@"indent-guides" = false, .whitespace = .trailing, .@"fold-on-open" = .{ .imports }, .@"no-such-variable" = 1 }
    , &problem).?;
    var variables: Variables = .{};
    variables.apply(config);
    try std.testing.expect(!variables.get(text_view.indent_guides));
    try std.testing.expectEqual(text_view.WhitespaceMarks.trailing, variables.get(text_view.whitespace));
    try std.testing.expect(variables.get(text_view.fold_on_open).contains(.imports));
    try std.testing.expect(std.mem.indexOf(u8, problem.buffered(), "no-such-variable") != null);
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
    const result = std.zon.parse.fromSliceAlloc(Config, fixed.allocator(), source[0..max_config_bytes :0], null, .{});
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
