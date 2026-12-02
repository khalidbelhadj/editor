//! Go to definition (M-.), from tree-sitter alone: no language server, no types. Each
//! language has a small query (in grammars.zig) saying which nodes define a name and
//! which open a scope:
//!
//!   (function_declaration name: (identifier) @name) @definition.function
//!   (block) @scope.local
//!
//! A name is looked up the way you'd read the code:
//!
//!   1. Out from the cursor through the scopes it's in (block, function, struct, file).
//!      The nearest definition wins, so a parameter or a local is never mistaken for
//!      something elsewhere.
//!   2. Then by name, in every file of the language in the project. Only definitions
//!      anyone can reach count here: types, functions, fields, a file's constants (not
//!      what's inside a function).
//!
//! `a.b` narrows step 2 with what's written about `a`:
//!
//!   const a = @import("a.zig");     only a.zig's b
//!   a: *Editor                      Editor's b, if it has one
//!   self (in a Python class)        that class's b
//!
//! A Zig import is followed to what it names (`const Editor =
//! @import("editor.zig").Editor` goes to the struct, not the import). If a few are still
//! left: for a plain name, the one in this file; otherwise all of them, for the editor
//! to list.

const std = @import("std");
const core = @import("core");
const c = core.c;
const grammars = @import("grammars.zig");
const syntax = @import("syntax.zig");
const directory = @import("directory.zig");
const files_under = @import("files_under.zig");

/// What a definition is, from its capture's name (@definition.function, ...).
pub const Kind = enum {
    function,
    type,
    variable,
    field,
    parameter,
    /// A Zig payload: `|item|`.
    capture,
    label,
    constant,
    macro,
    /// A Python import (`import os`), which names something defined elsewhere.
    import,
    namespace,
    /// A C prototype, `int add(int a);`: the function itself is preferred.
    declaration,
    /// A Markdown heading (it names its section).
    heading,
    /// A JSON key.
    key,
    other,

    fn fromCapture(name: []const u8) Kind {
        const prefix = "definition.";
        if (!std.mem.startsWith(u8, name, prefix)) return .other;
        return std.meta.stringToEnum(Kind, name[prefix.len..]) orelse .other;
    }
};

/// A name being defined, found by the definitions query.
pub const Definition = struct {
    /// Points into the file's text.
    name: []const u8,
    name_start: usize,
    kind: Kind,
    /// What it defines: the whole declaration.
    start: usize,
    end: usize,
    /// Where it can be seen from: the scope it's declared in.
    scope_start: usize,
    scope_end: usize,
    /// Inside a function (or a block): only that can see it, nothing in other files.
    is_local: bool,
    /// The name of what it's declared in, other than a function: its struct or class.
    container: ?[]const u8 = null,
    /// Its type, as far as it's written: `editor: *Editor` is "Editor", and so is
    /// `const view = try Editor.init(...)`.
    type_name: ?[]const u8 = null,
    /// A Zig import: `@import("path.zig").A.B`.
    import: ?Import = null,
};

/// A Zig `@import` a definition is set from: which file, and what's picked out of it.
/// Followed by M-. to land on what the import names.
pub const Import = struct {
    /// As written: "editor/editor.zig", or "std".
    path: []const u8,
    /// What's picked out of it, dotted: "A.B" (empty for the file itself).
    members: []const u8,
};

/// Where a definition is.
pub const Location = struct {
    path: []const u8,
    /// Where its name starts.
    position: usize,
    /// Its line, from 0, and that line's text (trimmed): what a list of several shows.
    line: usize,
    line_text: []const u8,
    kind: Kind,
};

/// What `find` came back with for one M-.: one place, several to choose from, or why
/// there's none. The editor shows a message, jumps, or opens a `DefinitionList`.
pub const Answer = union(enum) {
    /// The cursor isn't on a name.
    no_name,
    /// The cursor is on the name where it's defined.
    is_definition: []const u8,
    found: Location,
    /// More than one could be it, most likely first.
    several: []const Location,
    not_found: []const u8,
};

/// A file whose text in the editor differs from the disk (it has unsaved changes).
pub const OpenFile = struct {
    path: []const u8,
    text: []const u8,
};

/// Everything `find` needs for one M-.: the file the cursor's in (its language, grammar
/// and text), where the cursor is, the project to search, and the open files with
/// unsaved changes. The editor fills one in each time; `find` only reads it.
pub const Request = struct {
    grammar: *const grammars.Grammar,
    language: syntax.Language,
    /// The file the cursor's in (absolute), and its text as it is in the editor.
    path: []const u8,
    text: []const u8,
    position: usize,
    /// Where to look for other files.
    project_root: []const u8,
    open_files: []const OpenFile = &.{},
};

/// Works out where the name at the cursor is defined. Everything in the answer is
/// allocated in `memory` (an arena: nothing is freed on its own).
pub fn find(memory: std.mem.Allocator, request: Request) !Answer {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    const parser = c.ts_parser_new() orelse return error.OutOfMemory;
    defer c.ts_parser_delete(parser);
    if (!c.ts_parser_set_language(parser, request.grammar.language)) return error.IncompatibleGrammar;
    var finder: Finder = .{ .memory = memory, .request = request, .parser = parser };
    return finder.find();
}

/// What `a` in `a.b` says about where b is, used to narrow the candidates: a file, a
/// container, both, or neither (empty means no narrowing).
const Hint = struct {
    /// Only this file's definitions (absolute path).
    file: ?[]const u8 = null,
    /// Only definitions inside this (a struct, a class).
    container: ?[]const u8 = null,
};

/// A definition with the right name somewhere in the project, and the file it's in: one
/// of the possible answers while looking, before they're narrowed down.
const Candidate = struct {
    file: *const File,
    definition: Definition,
};

/// A file read and parsed during one lookup: its path, its text (the editor's if it has
/// unsaved changes), and every definition in it. Each is read once, and kept by `Finder`.
const File = struct {
    path: []const u8,
    text: []const u8,
    definitions: []const Definition,
};

/// The work of one M-. lookup: made by `find`, used once, and dropped when it returns.
/// It holds the request, a parser, and the files it has read so far (each parsed once,
/// however many names it looks up in them), all allocated in the caller's arena.
const Finder = struct {
    memory: std.mem.Allocator,
    request: Request,
    parser: *c.TSParser,
    /// Files read so far, by absolute path.
    files: std.StringHashMapUnmanaged(*const File) = .empty,
    /// The syntax tree of the file the cursor's in, while looking.
    root: c.TSNode = undefined,
    /// The project's files in this language (absolute paths), listed the first time
    /// they're needed.
    project_files: ?[]const []const u8 = null,

    fn find(self: *Finder) !Answer {
        const text = self.request.text;
        const tree = c.ts_parser_parse_string(self.parser, null, text.ptr, @intCast(text.len)) orelse return error.ParseFailed;
        defer c.ts_tree_delete(tree);
        const root = c.ts_tree_root_node(tree);
        self.root = root;
        const here = try self.memory.create(File);
        here.* = .{ .path = self.request.path, .text = text, .definitions = try collect(self.memory, self.request.grammar, text, root) };
        try self.files.put(self.memory, here.path, here);

        const position = self.request.position;
        const name_node = nameAt(root, text, position) orelse return .no_name;
        const name = nodeText(text, name_node);
        const name_start = c.ts_node_start_byte(name_node);

        // On the name being defined. An import's name goes to what it imports.
        for (here.definitions) |definition| {
            if (definition.name_start != name_start) continue;
            if (definition.import != null) {
                if (try self.followImport(here, definition, 0)) |location| return .{ .found = location };
            }
            return .{ .is_definition = name };
        }

        const member = memberAccess(name_node);
        var python_import: ?Definition = null;
        if (!member.is_member) {
            if (lookUp(here.definitions, name, position)) |index| {
                const definition = here.definitions[index];
                if (definition.import != null) {
                    if (try self.followImport(here, definition, 0)) |location| return .{ .found = location };
                    return .{ .found = self.locationOf(here, definition) };
                }
                // `from a import b`: b's definition, if it's in the project.
                if (definition.kind != .import) return .{ .found = self.locationOf(here, definition) };
                python_import = definition;
            }
        }

        var candidates = try self.candidatesNamed(name);
        const hint: Hint = if (member.receiver) |receiver| try self.hintFor(here, receiver, position, 0) else .{};
        narrow(&candidates, hint, here.path, member.is_member);
        switch (candidates.items.len) {
            0 => {
                if (python_import) |definition| return .{ .found = self.locationOf(here, definition) };
                return .{ .not_found = name };
            },
            1 => return .{ .found = self.locationOf(candidates.items[0].file, candidates.items[0].definition) },
            else => {
                // This file's first, then by path and place.
                std.mem.sort(Candidate, candidates.items, here.path, struct {
                    fn before(here_path: []const u8, left: Candidate, right: Candidate) bool {
                        const left_here = std.mem.eql(u8, left.file.path, here_path);
                        const right_here = std.mem.eql(u8, right.file.path, here_path);
                        if (left_here != right_here) return left_here;
                        const order = std.mem.order(u8, left.file.path, right.file.path);
                        if (order != .eq) return order == .lt;
                        return left.definition.name_start < right.definition.name_start;
                    }
                }.before);
                const locations = try self.memory.alloc(Location, candidates.items.len);
                for (candidates.items, locations) |candidate, *location| location.* = self.locationOf(candidate.file, candidate.definition);
                return .{ .several = locations };
            },
        }
    }

    /// What `receiver` in `receiver.name` says about where name is.
    fn hintFor(self: *Finder, here: *const File, receiver: c.TSNode, position: usize, depth: usize) std.mem.Allocator.Error!Hint {
        const text = nodeText(here.text, receiver);
        if (!isName(text)) return self.hintForMember(here, receiver, position, depth);
        if (lookUp(here.definitions, text, position)) |index| {
            const definition = here.definitions[index];
            if (definition.import) |import| {
                const path = try self.importedPath(here.path, import.path) orelse return .{};
                const last_member = if (std.mem.lastIndexOfScalar(u8, import.members, '.')) |dot| import.members[dot + 1 ..] else import.members;
                return .{ .file = path, .container = if (last_member.len > 0) last_member else null };
            }
            if (definition.type_name) |type_name| return .{ .container = type_name };
            if (definition.kind == .type or definition.kind == .namespace or (definition.kind == .variable and !definition.is_local)) {
                return .{ .container = definition.name };
            }
            // Set from a call: what that function returns.
            if (try self.typeOfValue(here, definition, position, depth)) |type_name| return .{ .container = type_name };
            return .{};
        }
        if (std.mem.eql(u8, text, "self") or std.mem.eql(u8, text, "this")) {
            return .{ .container = enclosingType(here.definitions, position) };
        }
        // A type or namespace written out: Kind.one, ns::draw.
        return .{ .container = text };
    }

    /// The hint from `a.b` (like self.text in self.text.deinit()): what a is, then b's
    /// definition in that, then b's type. Empty for anything else (a call, an index).
    fn hintForMember(self: *Finder, here: *const File, receiver: c.TSNode, position: usize, depth: usize) std.mem.Allocator.Error!Hint {
        if (depth > 6) return .{};
        const child_count = c.ts_node_named_child_count(receiver);
        if (child_count == 0) return .{};
        const member = c.ts_node_named_child(receiver, child_count - 1);
        const access = memberAccess(member);
        const inner = access.receiver orelse return .{};
        const member_name = nodeText(here.text, member);
        if (!access.is_member or !isName(member_name)) return .{};
        const outer = try self.hintFor(here, inner, position, depth + 1);
        if (outer.file == null and outer.container == null) return .{};
        const candidates = try self.candidatesNamed(member_name);
        for (candidates.items) |candidate| {
            if (outer.file) |path| if (!isInFile(path, candidate)) continue;
            if (outer.container) |container| if (!optionalEql(candidate.definition.container, container)) continue;
            const definition = candidate.definition;
            // A field or constant with a type: things of that type.
            if (definition.type_name) |type_name| return .{ .container = type_name };
            // A type itself (git.CommitDetails): what's in it.
            if (definition.kind == .type or definition.kind == .variable) return .{ .file = candidate.file.path, .container = definition.name };
        }
        return .{};
    }

    /// The type a variable gets from its value, when that's a call it can follow:
    /// `const view = editor.focusedTextView() orelse return;` is what focusedTextView
    /// returns (TextView); `w = Widget()` (Python) is a Widget.
    fn typeOfValue(self: *Finder, here: *const File, definition: Definition, position: usize, depth: usize) std.mem.Allocator.Error!?[]const u8 {
        if (depth > 6) return null;
        const node = c.ts_node_named_descendant_for_byte_range(self.root, @intCast(definition.start), @intCast(definition.end));
        if (c.ts_node_is_null(node)) return null;
        var value = c.ts_node_child_by_field_name(node, "value", 5);
        if (c.ts_node_is_null(value)) value = c.ts_node_child_by_field_name(node, "right", 5);
        if (c.ts_node_is_null(value)) {
            const count = c.ts_node_named_child_count(node);
            if (count < 2) return null;
            value = c.ts_node_named_child(node, count - 1);
        }
        // Through `try`, `catch`, `orelse` and brackets, to the call.
        var steps: usize = 0;
        while (steps < 6) : (steps += 1) {
            const kind = std.mem.span(c.ts_node_type(value));
            const inner = if (std.mem.eql(u8, kind, "binary_expression"))
                c.ts_node_child_by_field_name(value, "left", 4)
            else if (std.mem.eql(u8, kind, "try_expression") or std.mem.eql(u8, kind, "catch_expression") or std.mem.eql(u8, kind, "parenthesized_expression") or std.mem.eql(u8, kind, "await"))
                c.ts_node_named_child(value, 0)
            else
                break;
            if (c.ts_node_is_null(inner)) return null;
            value = inner;
        }
        const kind = std.mem.span(c.ts_node_type(value));
        if (!std.mem.eql(u8, kind, "call_expression") and !std.mem.eql(u8, kind, "call")) return null;
        var callee = c.ts_node_child_by_field_name(value, "function", 8);
        if (c.ts_node_is_null(callee)) return null;
        // `a.b(...)`: the b.
        const callee_children = c.ts_node_named_child_count(callee);
        if (callee_children > 0) callee = c.ts_node_named_child(callee, callee_children - 1);
        if (!isName(nodeText(here.text, callee))) return null;
        const called = try self.onlyDefinition(here, callee, position, depth + 1) orelse return null;
        if (called.definition.kind == .type) return called.definition.name;
        return called.definition.type_name;
    }

    /// The one definition `name_node` means, if there's just one (for working out types).
    fn onlyDefinition(self: *Finder, here: *const File, name_node: c.TSNode, position: usize, depth: usize) std.mem.Allocator.Error!?Candidate {
        const name = nodeText(here.text, name_node);
        const member = memberAccess(name_node);
        if (!member.is_member) {
            if (lookUp(here.definitions, name, position)) |index| {
                const definition = here.definitions[index];
                if (definition.import == null and definition.kind != .import) return .{ .file = here, .definition = definition };
            }
        }
        var candidates = try self.candidatesNamed(name);
        const hint: Hint = if (member.receiver) |receiver| try self.hintFor(here, receiver, position, depth + 1) else .{};
        narrow(&candidates, hint, here.path, member.is_member);
        return if (candidates.items.len == 1) candidates.items[0] else null;
    }

    /// Every definition named `name` that other files can reach, in the project's files
    /// of this language (this one included).
    fn candidatesNamed(self: *Finder, name: []const u8) std.mem.Allocator.Error!std.ArrayList(Candidate) {
        var candidates: std.ArrayList(Candidate) = .empty;
        for (try self.projectFiles()) |path| {
            const file = try self.fileWithName(path, name) orelse continue;
            for (file.definitions) |definition| {
                if (!std.mem.eql(u8, definition.name, name) or !isReachable(definition)) continue;
                try candidates.append(self.memory, .{ .file = file, .definition = definition });
            }
        }
        return candidates;
    }

    /// The project's files in this language (the grammar's: C++ and Metal share one).
    fn projectFiles(self: *Finder) std.mem.Allocator.Error![]const []const u8 {
        if (self.project_files) |paths| return paths;
        var paths: std.ArrayList([]const u8) = .empty;
        if (grammars.grammarNameFor(self.request.language)) |grammar_name| {
            if (files_under.listFilesUnder(self.memory, self.request.project_root)) |listing| {
                for (listing.entries) |entry| {
                    if (entry.is_directory) continue;
                    const entry_grammar = grammars.grammarNameFor(syntax.Language.forPath(entry.name)) orelse continue;
                    if (!std.mem.eql(u8, entry_grammar, grammar_name)) continue;
                    try paths.append(self.memory, try directory.joinPath(self.memory, self.request.project_root, entry.name));
                }
            } else |_| {}
        }
        self.project_files = paths.items;
        return paths.items;
    }

    /// A file's definitions (read and parsed the first time), or null if it can't be
    /// read or doesn't mention `name` at all (when given).
    fn fileWithName(self: *Finder, path: []const u8, name: ?[]const u8) std.mem.Allocator.Error!?*const File {
        if (self.files.get(path)) |file| return file;
        const text = self.textOf(path) orelse return null;
        if (name) |wanted| if (std.mem.indexOf(u8, text, wanted) == null) return null;
        const tree = c.ts_parser_parse_string(self.parser, null, text.ptr, @intCast(text.len)) orelse return null;
        defer c.ts_tree_delete(tree);
        const file = try self.memory.create(File);
        file.* = .{ .path = path, .text = text, .definitions = try collect(self.memory, self.request.grammar, text, c.ts_tree_root_node(tree)) };
        try self.files.put(self.memory, path, file);
        return file;
    }

    /// The editor's text for an open file with unsaved changes, otherwise the disk's.
    fn textOf(self: *Finder, path: []const u8) ?[]const u8 {
        for (self.request.open_files) |open_file| {
            if (std.mem.eql(u8, open_file.path, path)) return open_file.text;
        }
        return readFile(self.memory, path) catch null;
    }

    /// Where a Zig import leads: the definition it picks out of the file, or the file's
    /// start. Null if it's outside the project (std) or can't be read.
    fn followImport(self: *Finder, file: *const File, definition: Definition, depth: usize) !?Location {
        const import = definition.import orelse return null;
        if (depth > 8) return null;
        const path = try self.importedPath(file.path, import.path) orelse return null;
        const target = try self.fileWithName(path, null) orelse return null;
        if (import.members.len == 0) return self.locationAt(target, 0, .namespace);
        var container: ?[]const u8 = null;
        var found: ?Definition = null;
        var members = std.mem.splitScalar(u8, import.members, '.');
        while (members.next()) |member| {
            const next = for (target.definitions) |candidate| {
                if (!isReachable(candidate) or !std.mem.eql(u8, candidate.name, member)) continue;
                if (optionalEql(candidate.container, container)) break candidate;
            } else break;
            found = next;
            container = member;
        }
        const result = found orelse return self.locationAt(target, 0, .namespace);
        // Passed on from another file (`pub const Editor = @import("editor.zig").Editor`).
        if (result.import != null) {
            if (try self.followImport(target, result, depth + 1)) |location| return location;
        }
        return self.locationOf(target, result);
    }

    /// An import's file, as an absolute path, if it's one of the project's files.
    fn importedPath(self: *Finder, from_path: []const u8, import_path: []const u8) !?[]const u8 {
        if (!std.mem.endsWith(u8, import_path, ".zig")) return null;
        const joined = try directory.joinPath(self.memory, directory.parentPath(from_path), import_path);
        return try normalizePath(self.memory, joined);
    }

    fn locationOf(self: *Finder, file: *const File, definition: Definition) Location {
        return self.locationAt(file, definition.name_start, definition.kind);
    }

    fn locationAt(_: *Finder, file: *const File, position: usize, kind: Kind) Location {
        const line_start = if (std.mem.lastIndexOfScalar(u8, file.text[0..position], '\n')) |newline| newline + 1 else 0;
        const line_end = std.mem.indexOfScalarPos(u8, file.text, position, '\n') orelse file.text.len;
        const line_text = std.mem.trim(u8, file.text[line_start..line_end], " \t\r");
        return .{
            .path = file.path,
            .position = position,
            .line = std.mem.count(u8, file.text[0..line_start], "\n"),
            .line_text = line_text[0..@min(line_text.len, 200)],
            .kind = kind,
        };
    }
};

/// Narrows the candidates, as long as some are left each time: a function's body over its
/// prototype; for `a.b`, not this file's own top level (a plain name would do for that);
/// then what the hint says; then, for a plain name, this file's.
fn narrow(candidates: *std.ArrayList(Candidate), hint: Hint, here_path: []const u8, is_member: bool) void {
    keepIf(candidates, {}, struct {
        fn keep(_: void, candidate: Candidate) bool {
            return candidate.definition.kind != .declaration;
        }
    }.keep);
    if (is_member) keepIf(candidates, here_path, struct {
        fn keep(path: []const u8, candidate: Candidate) bool {
            return candidate.definition.container != null or !isInFile(path, candidate);
        }
    }.keep);
    if (hint.file) |path| keepIf(candidates, path, isInFile);
    if (hint.container) |container| keepIf(candidates, container, struct {
        fn keep(wanted: []const u8, candidate: Candidate) bool {
            return optionalEql(candidate.definition.container, wanted);
        }
    }.keep);
    if (candidates.items.len > 1 and !is_member) keepIf(candidates, here_path, isInFile);
}

fn isInFile(path: []const u8, candidate: Candidate) bool {
    return std.mem.eql(u8, candidate.file.path, path);
}

/// Keeps the candidates `keep` says yes to, unless that's none of them.
fn keepIf(candidates: *std.ArrayList(Candidate), context: anytype, comptime keep: fn (@TypeOf(context), Candidate) bool) void {
    var kept: usize = 0;
    for (candidates.items) |candidate| {
        if (keep(context, candidate)) kept += 1;
    }
    if (kept == 0) return;
    var write: usize = 0;
    for (candidates.items) |candidate| {
        if (!keep(context, candidate)) continue;
        candidates.items[write] = candidate;
        write += 1;
    }
    candidates.shrinkRetainingCapacity(write);
}

/// Whether other files (or `a.name` from anywhere) can mean this definition.
fn isReachable(definition: Definition) bool {
    return !definition.is_local and definition.import == null and definition.kind != .import;
}

/// The definition `name` at `position` means, looking out through the scopes around it:
/// the innermost scope's wins. In a function, a local counts only after it's declared,
/// and the nearest one before wins (a name declared again shadows the first). Fields
/// aren't seen by a plain name (in Zig and Python they need `self.`).
fn lookUp(definitions: []const Definition, name: []const u8, position: usize) ?usize {
    var best: ?usize = null;
    for (definitions, 0..) |definition, index| {
        if (!std.mem.eql(u8, definition.name, name) or definition.kind == .field) continue;
        if (position < definition.scope_start or position > definition.scope_end) continue;
        if (definition.is_local and definition.start > position) continue;
        const current = definitions[best orelse {
            best = index;
            continue;
        }];
        const size = definition.scope_end - definition.scope_start;
        const current_size = current.scope_end - current.scope_start;
        if (size != current_size) {
            if (size < current_size) best = index;
            continue;
        }
        // The same scope: the last one before the cursor, else the first after it.
        const is_before = definition.start <= position;
        const current_is_before = current.start <= position;
        if (is_before and (!current_is_before or definition.start > current.start)) best = index;
        if (!is_before and !current_is_before and definition.start < current.start) best = index;
    }
    return best;
}

/// The name of the innermost type (class, struct) around `position`.
fn enclosingType(definitions: []const Definition, position: usize) ?[]const u8 {
    var best: ?Definition = null;
    for (definitions) |definition| {
        if (definition.kind != .type and !(definition.kind == .variable and !definition.is_local)) continue;
        if (position < definition.start or position > definition.end) continue;
        if (best == null or definition.end - definition.start < best.?.end - best.?.start) best = definition;
    }
    return if (best) |definition| definition.name else null;
}

/// Every definition in a file, by running the language's definitions query over it.
pub fn collect(memory: std.mem.Allocator, grammar: *const grammars.Grammar, text: []const u8, root: c.TSNode) ![]Definition {
    const query = grammar.definitions orelse return &.{};
    const cursor = c.ts_query_cursor_new() orelse return error.OutOfMemory;
    defer c.ts_query_cursor_delete(cursor);
    c.ts_query_cursor_exec(cursor, query, root);

    const Found = struct { name: c.TSNode, node: c.TSNode, kind: Kind };
    var found: std.ArrayList(Found) = .empty;
    // Scopes by node, and whether they're local.
    var scopes: std.AutoHashMapUnmanaged(usize, bool) = .empty;
    var match: c.TSQueryMatch = undefined;
    while (c.ts_query_cursor_next_match(cursor, &match)) {
        if (!grammar.definitionPasses(&match, text, nodeText)) continue;
        var name_node: ?c.TSNode = null;
        var definition_node: ?c.TSNode = null;
        var kind: Kind = .other;
        for (match.captures[0..match.capture_count]) |capture| {
            var length: u32 = 0;
            const capture_name_pointer = c.ts_query_capture_name_for_id(query, capture.index, &length);
            const capture_name = capture_name_pointer[0..length];
            if (std.mem.eql(u8, capture_name, "name")) {
                name_node = capture.node;
            } else if (std.mem.eql(u8, capture_name, "scope")) {
                try scopes.put(memory, nodeId(capture.node), false);
            } else if (std.mem.eql(u8, capture_name, "scope.local")) {
                try scopes.put(memory, nodeId(capture.node), true);
            } else if (std.mem.startsWith(u8, capture_name, "definition")) {
                definition_node = capture.node;
                kind = Kind.fromCapture(capture_name);
            }
        }
        const name = name_node orelse continue;
        const node = definition_node orelse continue;
        // Two patterns can find the same name (C++'s add to C's): the first is kept, but
        // a function wins over a variable (JavaScript's `const f = () => ...`).
        const earlier_index = for (found.items, 0..) |earlier, at| {
            if (c.ts_node_start_byte(earlier.name) == c.ts_node_start_byte(name)) break at;
        } else null;
        if (earlier_index) |at| {
            if (kind == .function and found.items[at].kind == .variable) found.items[at] = .{ .name = name, .node = node, .kind = kind };
        } else {
            try found.append(memory, .{ .name = name, .node = node, .kind = kind });
        }
    }

    // Which definition each node is, to find what each one is declared in.
    var definition_at: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    for (found.items, 0..) |item, index| try definition_at.put(memory, nodeId(item.node), index);

    const definitions = try memory.alloc(Definition, found.items.len);
    for (found.items, definitions) |item, *definition| {
        definition.* = .{
            // Without what follows it on its line (an underlined Markdown heading's name
            // is its whole line, line break and all).
            .name = std.mem.trimEnd(u8, nodeText(text, item.name), " \t\r\n"),
            .name_start = c.ts_node_start_byte(item.name),
            .kind = item.kind,
            .start = c.ts_node_start_byte(item.node),
            .end = c.ts_node_end_byte(item.node),
            .scope_start = 0,
            .scope_end = text.len,
            .is_local = false,
            .type_name = typeName(text, item.node),
            .import = importOf(text, item.node, item.kind),
        };
        // Up through what it's in: the first scope is where it's seen; a local scope
        // anywhere above makes it local; the first definition above (not a function) is
        // its container.
        var has_scope = false;
        var node = c.ts_node_parent(item.node);
        while (!c.ts_node_is_null(node)) : (node = c.ts_node_parent(node)) {
            const id = nodeId(node);
            if (scopes.get(id)) |is_local| {
                if (!has_scope) {
                    has_scope = true;
                    definition.scope_start = c.ts_node_start_byte(node);
                    definition.scope_end = c.ts_node_end_byte(node);
                }
                if (is_local) definition.is_local = true;
            }
            if (definition.container == null) if (definition_at.get(id)) |outer| {
                const outer_kind = found.items[outer].kind;
                if (outer_kind != .function and outer_kind != .declaration) definition.container = std.mem.trimEnd(u8, nodeText(text, found.items[outer].name), " \t\r\n");
            };
        }
        // Python's self.x = ... is set in a method, but it's the object's.
        if (item.kind == .field) {
            definition.is_local = false;
            definition.scope_start = 0;
            definition.scope_end = text.len;
        }
    }
    return definitions;
}

/// The type a declaration names, as far as it's written down. With a type (`x: *Editor`,
/// `Editor *e`), its last name before any arguments: "Editor" from `?*const Editor` or
/// `std.ArrayList(u8)` gives "ArrayList". Without one, a value that starts with a type
/// (`try Editor.init(...)`, `Editor(...)`) gives that.
fn typeName(text: []const u8, node: c.TSNode) ?[]const u8 {
    const type_node = c.ts_node_child_by_field_name(node, "type", 4);
    if (!c.ts_node_is_null(type_node)) return lastNameBeforeArguments(nodeText(text, type_node));
    const declaration = nodeText(text, node);
    const equals = std.mem.indexOf(u8, declaration, "= ") orelse return null;
    var value = std.mem.trimStart(u8, declaration[equals + 2 ..], " ");
    if (std.mem.startsWith(u8, value, "try ")) value = value[4..];
    var end: usize = 0;
    while (end < value.len and isNameCharacter(value[end])) end += 1;
    if (end == 0 or end == value.len or !std.ascii.isUpper(value[0])) return null;
    if (value[end] != '.' and value[end] != '(' and value[end] != '{') return null;
    return value[0..end];
}

fn lastNameBeforeArguments(type_text: []const u8) ?[]const u8 {
    const before_arguments = type_text[0 .. std.mem.indexOfScalar(u8, type_text, '(') orelse type_text.len];
    var end = before_arguments.len;
    while (end > 0 and !isNameCharacter(before_arguments[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and isNameCharacter(before_arguments[start - 1])) start -= 1;
    if (start == end) return null;
    return before_arguments[start..end];
}

/// `@import("path").A.B` as a Zig declaration's value (not just anywhere in it: a struct
/// can use an import inside without being one).
fn importOf(text: []const u8, node: c.TSNode, kind: Kind) ?Import {
    if (kind != .variable) return null;
    const declaration = nodeText(text, node);
    const equals = std.mem.indexOf(u8, declaration, "= ") orelse return null;
    const value_start = equals + 2;
    const marker = "@import(\"";
    if (!std.mem.startsWith(u8, declaration[value_start..], marker)) return null;
    const path_start = value_start + marker.len;
    const path_end = std.mem.indexOfScalarPos(u8, declaration, path_start, '"') orelse return null;
    // Then .A.B, up to the end of the declaration.
    var members_end = path_end + 1;
    if (members_end < declaration.len and declaration[members_end] == ')') members_end += 1 else return null;
    const members_start = members_end;
    while (members_end < declaration.len and (declaration[members_end] == '.' or isNameCharacter(declaration[members_end]))) members_end += 1;
    const members = std.mem.trimStart(u8, declaration[members_start..members_end], ".");
    return .{ .path = declaration[path_start..path_end], .members = members };
}

/// The name under (or just before) `position`: a leaf node that's a word.
fn nameAt(root: c.TSNode, text: []const u8, position: usize) ?c.TSNode {
    for ([_]usize{ position, position -| 1 }) |at| {
        if (at >= text.len) continue;
        const node = c.ts_node_named_descendant_for_byte_range(root, @intCast(at), @intCast(at));
        if (c.ts_node_is_null(node) or c.ts_node_named_child_count(node) != 0) continue;
        if (c.ts_node_end_byte(node) < position) continue;
        if (isName(nodeText(text, node))) return node;
    }
    return null;
}

/// Whether `name` comes after a `.`, `->` or `::`, and what's before that.
fn memberAccess(name: c.TSNode) struct { is_member: bool, receiver: ?c.TSNode } {
    const separator = c.ts_node_prev_sibling(name);
    if (c.ts_node_is_null(separator) or c.ts_node_is_named(separator)) return .{ .is_member = false, .receiver = null };
    const separator_type = std.mem.span(c.ts_node_type(separator));
    const separators = [_][]const u8{ ".", "->", "::", "?." };
    const is_separator = for (separators) |candidate| {
        if (std.mem.eql(u8, separator_type, candidate)) break true;
    } else false;
    if (!is_separator) return .{ .is_member = false, .receiver = null };
    const receiver = c.ts_node_prev_sibling(separator);
    // Zig's `.one` and `.{ .x = 1 }` have nothing before the dot.
    return .{ .is_member = true, .receiver = if (c.ts_node_is_null(receiver)) null else receiver };
}

fn nodeText(text: []const u8, node: c.TSNode) []const u8 {
    const start = @min(c.ts_node_start_byte(node), text.len);
    return text[start..@min(c.ts_node_end_byte(node), text.len)];
}

fn nodeId(node: c.TSNode) usize {
    return @intFromPtr(node.id);
}

fn isNameCharacter(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_';
}

fn isName(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    for (text) |character| {
        if (!isNameCharacter(character)) return false;
    }
    return true;
}

fn optionalEql(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

/// Takes out "." and "a/.." parts: "/p/src/editor/../core/x.zig" is "/p/src/core/x.zig".
fn normalizePath(memory: std.mem.Allocator, path: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, path, '/');
    while (iterator.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
        } else {
            try parts.append(memory, part);
        }
    }
    const joined = try std.mem.join(memory, "/", parts.items);
    return std.fmt.allocPrint(memory, "/{s}", .{joined});
}

fn readFile(memory: std.mem.Allocator, path: []const u8) ![]const u8 {
    const path_z = try memory.dupeZ(u8, path);
    var length: usize = 0;
    const data = c.SDL_LoadFile(path_z, &length) orelse return error.CantRead;
    defer c.SDL_free(data);
    return memory.dupe(u8, @as([*]const u8, @ptrCast(data))[0..length]);
}

// ---- Tests ----

const testing = std.testing;

/// A project of a few Zig files in a temporary folder, to look names up in.
const TestProject = struct {
    arena: std.heap.ArenaAllocator,
    registry: grammars.Registry,
    root: []const u8,

    fn init() !?TestProject {
        const home = std.mem.span(c.getenv("HOME") orelse return null);
        var registry = try grammars.Registry.init(testing.allocator, home);
        if (registry.forLanguage(.zig) == null) {
            registry.deinit();
            return null;
        }
        var project: TestProject = .{ .arena = .init(testing.allocator), .registry = registry, .root = "" };
        // A folder of its own, away from the real project (a folder without .git
        // is walked file by file).
        const root = try std.fmt.allocPrintSentinel(project.arena.allocator(), "/tmp/editor-definitions-test-{d}", .{c.SDL_GetTicksNS()}, 0);
        if (!c.SDL_CreateDirectory(root.ptr)) return error.CantCreateDirectory;
        project.root = root;
        return project;
    }

    fn deinit(self: *TestProject) void {
        var buffer: [256]u8 = undefined;
        const command = std.fmt.bufPrintZ(&buffer, "rm -rf {s}", .{self.root}) catch "";
        _ = c.system(command.ptr);
        self.registry.deinit();
        self.arena.deinit();
    }

    fn write(self: *TestProject, name: []const u8, text: []const u8) !void {
        const path = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/{s}", .{ self.root, name }, 0);
        if (!c.SDL_SaveFile(path.ptr, text.ptr, text.len)) return error.CantWrite;
    }

    /// The answer for the cursor on the `occurrence`th (from 0) `name` in `file`.
    fn findName(self: *TestProject, file: []const u8, name: []const u8, occurrence: usize) !Answer {
        const memory = self.arena.allocator();
        const path = try std.fmt.allocPrint(memory, "{s}/{s}", .{ self.root, file });
        const text = try readFile(memory, path);
        var position: usize = 0;
        var remaining = occurrence + 1;
        var from: usize = 0;
        while (remaining > 0) : (remaining -= 1) {
            position = std.mem.indexOfPos(u8, text, from, name) orelse return error.NoSuchName;
            from = position + 1;
        }
        return find(memory, .{
            .grammar = self.registry.forLanguage(.zig).?,
            .language = .zig,
            .path = path,
            .text = text,
            .position = position,
            .project_root = self.root,
        });
    }

    fn expectLine(self: *TestProject, answer: Answer, file: []const u8, line_text: []const u8) !void {
        _ = self;
        switch (answer) {
            .found => |location| {
                try testing.expectEqualStrings(file, directory.lastPathComponent(location.path));
                try testing.expectEqualStrings(line_text, location.line_text);
            },
            else => {
                std.debug.print("expected {s}: {s}, got {s}\n", .{ file, line_text, @tagName(answer) });
                return error.TestUnexpectedResult;
            },
        }
    }
};

test "a name is looked up through the scopes around it, innermost first" {
    var project = try TestProject.init() orelse return error.SkipZigTest;
    defer project.deinit();
    try project.write("a.zig",
        \\const count = 1;
        \\fn first(count: u8) u8 {
        \\    return count;
        \\}
        \\fn second() u8 {
        \\    const total = count;
        \\    for (items) |count| { _ = count; }
        \\    return total;
        \\}
        \\
    );
    // The parameter, not the file's constant.
    try project.expectLine(try project.findName("a.zig", "count;", 0), "a.zig", "fn first(count: u8) u8 {");
    // No parameter here: the file's.
    try project.expectLine(try project.findName("a.zig", "count;", 1), "a.zig", "const count = 1;");
    // The payload, in its loop.
    try project.expectLine(try project.findName("a.zig", "count; }", 0), "a.zig", "for (items) |count| { _ = count; }");
    // A local, declared before.
    try project.expectLine(try project.findName("a.zig", "total;", 0), "a.zig", "const total = count;");
    // On the definition itself.
    try testing.expect(try project.findName("a.zig", "first", 0) == .is_definition);
}

test "a.b looks in what a is: an import, or its type" {
    var project = try TestProject.init() orelse return error.SkipZigTest;
    defer project.deinit();
    try project.write("main.zig",
        \\const helpers = @import("helpers.zig");
        \\const Editor = @import("editor.zig").Editor;
        \\fn run(editor: *Editor) void {
        \\    helpers.save();
        \\    editor.save();
        \\    const other = Editor.init();
        \\    other.save();
        \\    const panel = editor.panelOf() orelse return;
        \\    panel.save();
        \\}
        \\
    );
    try project.write("helpers.zig",
        \\pub fn save() void {}
        \\
    );
    try project.write("editor.zig",
        \\pub const Editor = struct {
        \\    panel: Panel,
        \\    pub fn init() Editor {}
        \\    pub fn panelOf(self: *Editor) ?*Panel {}
        \\    pub fn save(self: *Editor) void {
        \\        self.panel.save();
        \\    }
        \\};
        \\pub const Panel = struct {
        \\    pub fn save(self: *Panel) void {}
        \\};
        \\pub fn save() void {}
        \\
    );
    try project.expectLine(try project.findName("main.zig", "save", 0), "helpers.zig", "pub fn save() void {}");
    try project.expectLine(try project.findName("main.zig", "save", 1), "editor.zig", "pub fn save(self: *Editor) void {");
    try project.expectLine(try project.findName("main.zig", "save", 2), "editor.zig", "pub fn save(self: *Editor) void {");
    // An imported name goes to what it imports, not the import.
    try project.expectLine(try project.findName("main.zig", "Editor)", 0), "editor.zig", "pub const Editor = struct {");
    try project.expectLine(try project.findName("main.zig", "Editor = @import", 0), "editor.zig", "pub const Editor = struct {");
    try project.expectLine(try project.findName("main.zig", "helpers", 0), "helpers.zig", "pub fn save() void {}");
    // Set from a call: what it returns.
    try project.expectLine(try project.findName("main.zig", "save", 3), "editor.zig", "pub fn save(self: *Panel) void {}");
    // Along a chain: self.panel is a Panel.
    try project.expectLine(try project.findName("editor.zig", "save();", 0), "editor.zig", "pub fn save(self: *Panel) void {}");
}

test "with nothing to go on, several are listed" {
    var project = try TestProject.init() orelse return error.SkipZigTest;
    defer project.deinit();
    try project.write("main.zig",
        \\fn run(thing: anytype) void {
        \\    thing.draw();
        \\    missing();
        \\}
        \\fn draw() void {}
        \\
    );
    try project.write("one.zig", "pub fn draw() void {}\n");
    try project.write("two.zig", "pub fn draw() void {}\n");
    const answer = try project.findName("main.zig", "draw", 0);
    try testing.expectEqual(2, answer.several.len);
    try testing.expectEqualStrings("missing", (try project.findName("main.zig", "missing", 0)).not_found);
}

test "a type's name is its last name before any arguments" {
    try testing.expectEqualStrings("Editor", lastNameBeforeArguments("?*const Editor").?);
    try testing.expectEqualStrings("ArrayList", lastNameBeforeArguments("std.ArrayList(u8)").?);
    try testing.expectEqual(null, lastNameBeforeArguments("*"));
}

test "paths lose their . and .. parts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("/p/src/core/x.zig", try normalizePath(arena.allocator(), "/p/src/editor/../core/./x.zig"));
}

/// The names a language's definitions query finds in `text`, with their kinds, or null
/// when that language's grammar isn't installed.
fn definitionsIn(memory: std.mem.Allocator, registry: *grammars.Registry, language: syntax.Language, text: []const u8) !?[]Definition {
    const grammar = registry.forLanguage(language) orelse return null;
    // A query that doesn't compile against the grammar leaves `definitions` unset.
    if (grammar.definitions == null) return error.DefinitionsQueryDidNotCompile;
    const parser = c.ts_parser_new() orelse return error.OutOfMemory;
    defer c.ts_parser_delete(parser);
    if (!c.ts_parser_set_language(parser, grammar.language)) return error.IncompatibleGrammar;
    const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse return error.ParseFailed;
    defer c.ts_tree_delete(tree);
    return try collect(memory, grammar, text, c.ts_tree_root_node(tree));
}

fn expectDefinition(found: []const Definition, name: []const u8, kind: Kind) !void {
    for (found) |definition| {
        if (std.mem.eql(u8, definition.name, name) and definition.kind == kind) return;
    }
    std.debug.print("no {s} named {s} among:\n", .{ @tagName(kind), name });
    for (found) |definition| std.debug.print("  {s} {s}\n", .{ @tagName(definition.kind), definition.name });
    return error.TestExpectedDefinition;
}

test "definitions in Markdown, JSON, JavaScript, TypeScript and Java (with their grammars installed)" {
    const home = std.mem.span(c.getenv("HOME") orelse return error.SkipZigTest);
    var registry = try grammars.Registry.init(testing.allocator, home);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    if (try definitionsIn(memory, &registry, .markdown, "# Title\n\nText.\n\n## Part one\n\nMore.\n\nSetext\n======\n")) |found| {
        try expectDefinition(found, "Title", .heading);
        try expectDefinition(found, "Part one", .heading);
        try expectDefinition(found, "Setext", .heading);
    }
    if (try definitionsIn(memory, &registry, .json, "{ \"name\": \"editor\", \"compilerOptions\": { \"strict\": true } }\n")) |found| {
        try expectDefinition(found, "name", .key);
        try expectDefinition(found, "strict", .key);
        for (found) |definition| if (std.mem.eql(u8, definition.name, "strict")) {
            try testing.expectEqualStrings("compilerOptions", definition.container.?);
        };
    }
    const script =
        \\import { join } from "path";
        \\function main(argument) { const local = 1; }
        \\const handler = (event) => event;
        \\class Widget { draw(size) {} }
        \\
    ;
    if (try definitionsIn(memory, &registry, .javascript, script)) |found| {
        try expectDefinition(found, "main", .function);
        try expectDefinition(found, "handler", .function);
        try expectDefinition(found, "Widget", .type);
        try expectDefinition(found, "draw", .function);
        try expectDefinition(found, "argument", .parameter);
    }
    const typed =
        \\interface Shape { area(): number; name: string }
        \\type Id = string;
        \\enum Colour { Red }
        \\class Square implements Shape { side = 1; area(): number { return 1; } }
        \\function scale(shape: Shape, by?: number) {}
        \\
    ;
    for ([_]syntax.Language{ .typescript, .tsx }) |language| {
        if (try definitionsIn(memory, &registry, language, typed)) |found| {
            try expectDefinition(found, "Shape", .type);
            try expectDefinition(found, "Id", .type);
            try expectDefinition(found, "Colour", .type);
            try expectDefinition(found, "Square", .type);
            try expectDefinition(found, "scale", .function);
            try expectDefinition(found, "shape", .parameter);
            try expectDefinition(found, "by", .parameter);
        }
    }
    const java =
        \\package org.example;
        \\import java.util.List;
        \\public class Element extends Node implements Iterable<Node> {
        \\    private static final int MAX = 4;
        \\    private String tag, text;
        \\    public Element(String tag) { this.tag = tag; }
        \\    public String text(int depth, String... parts) {
        \\        StringBuilder builder = new StringBuilder();
        \\        for (Node child : children) builder.append(child);
        \\        children.forEach(node -> node.remove());
        \\        try (Reader reader = open()) {} catch (IOException error) {}
        \\        return builder.toString();
        \\    }
        \\    interface Visitor { int LIMIT = 10; void visit(Node node); }
        \\    enum Kind { BLOCK, INLINE }
        \\    record Range(int start, int end) {}
        \\}
        \\
    ;
    if (try definitionsIn(memory, &registry, .java, java)) |found| {
        try expectDefinition(found, "List", .import);
        try expectDefinition(found, "Element", .type);
        try expectDefinition(found, "Visitor", .type);
        try expectDefinition(found, "Kind", .type);
        try expectDefinition(found, "Range", .type);
        try expectDefinition(found, "MAX", .field);
        try expectDefinition(found, "text", .field);
        try expectDefinition(found, "text", .function);
        try expectDefinition(found, "Element", .function);
        try expectDefinition(found, "visit", .function);
        try expectDefinition(found, "LIMIT", .constant);
        try expectDefinition(found, "BLOCK", .constant);
        try expectDefinition(found, "depth", .parameter);
        try expectDefinition(found, "parts", .parameter);
        try expectDefinition(found, "node", .parameter);
        try expectDefinition(found, "builder", .variable);
        try expectDefinition(found, "child", .variable);
        try expectDefinition(found, "reader", .variable);
        try expectDefinition(found, "error", .variable);
        for (found) |definition| if (std.mem.eql(u8, definition.name, "visit")) {
            try testing.expectEqualStrings("Visitor", definition.container.?);
        };
    }
}
