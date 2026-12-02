//! An index of a project's code, read with tree-sitter: every type (a struct, a class,
//! an enum...) with its fields' types, every function with its parameters and return
//! type, and every call inside each function, worked out to the function it calls where
//! the code says enough. The graph view (graph_view.zig) and call links are built from it.
//!
//! This file is the part that's the same for every language: what's kept, building it
//! from a project's files, and the ways of working out what a name or a call means. Each
//! language has a reader of its own that knows its syntax (code_reader_zig.zig,
//! code_reader_java.zig), and tells the index what each file declares, then what each
//! function calls, using what's here:
//!
//!   first pass    the reader's `readDeclarations`, for each file: its types, fields,
//!                 functions and imports (`Declarations`)
//!   second pass   the reader's `readBody`, for each function: its locals and calls,
//!                 worked out with the index's help (`BodyReader`)
//!
//! Working out which function a call means follows the types the code writes down:
//!
//!   self.foo(), this.foo()   a method of the type the function's in (or a supertype's)
//!   Editor.init()            the named type's
//!   view.setCursor()         the declared type of the parameter, local or field
//!   a.b.c.foo()              each field's declared type, along the chain
//!   foo()                    the enclosing type's (or an outer one's, or the file's)
//!   x.foo(), x unknown       the only function named foo in the project, if there's one
//!
//! A name a few functions share keeps them all, as uncertain. What can't be told, like a
//! call through a function pointer, is left unresolved. Calls to anything outside the
//! project (a standard library, a C library: no function in the project has the name, or
//! it's called on something of a type from outside) are left out.
//!
//! Adding a language: write its reader (see code_reader_java.zig for one), add it to
//! `readers`, and its files are indexed wherever its grammar is installed.

const std = @import("std");
const core = @import("core");
const c = core.c;
const grammars = @import("grammars.zig");
const syntax = @import("syntax.zig");
const files_under = @import("files_under.zig");

// ---- Languages ----

/// What the index needs from a language to read its code: which files are its, and how
/// to read their declarations and their functions' bodies. One per language, in
/// `readers`; each in a file of its own (code_reader_<language>.zig).
pub const Reader = struct {
    language: syntax.Language,
    /// Its source files' endings (".zig", ".java").
    extensions: []const []const u8,
    /// Whether a file's top level is a type of its own, found by the file's name (a Zig
    /// file is a struct: `editor` in editor.zig). A Java file isn't: it holds classes,
    /// one usually named like the file, which is the one a name means.
    file_is_a_type: bool,
    /// The first pass, for each file: tells `declarations` about every type, field,
    /// function and import in the file, from its syntax tree's top node.
    readDeclarations: *const fn (declarations: *Declarations, root: c.TSNode) error{OutOfMemory}!void,
    /// The second pass, for each function with a body: walks the body, telling `body`
    /// about its locals and calls (`BodyReader.recordCall`).
    readBody: *const fn (body: *BodyReader, node: c.TSNode) error{OutOfMemory}!void,
};

/// Every language the index can read.
pub const readers = [_]*const Reader{
    &@import("code_reader_zig.zig").reader,
    &@import("code_reader_java.zig").reader,
};

/// The reader for a language, if the index can read it.
pub fn readerFor(language: syntax.Language) ?*const Reader {
    for (readers) |reader| {
        if (reader.language == language) return reader;
    }
    return null;
}

/// The reader for a file, by its ending, if the index can read it.
pub fn readerForPath(path: []const u8) ?*const Reader {
    for (readers) |reader| {
        for (reader.extensions) |extension| {
            if (std.mem.endsWith(u8, path, extension)) return reader;
        }
    }
    return null;
}

/// A language to read, with the grammar to parse it with.
pub const LanguageToRead = struct {
    reader: *const Reader,
    grammar: *const grammars.Grammar,
};

/// The languages the index can read whose grammars are installed, into `buffer`.
/// Loads the grammars, so it's for the main thread; a build then reads with them.
pub fn languagesToRead(registry: *grammars.Registry, buffer: *[readers.len]LanguageToRead) []LanguageToRead {
    var count: usize = 0;
    for (readers) |reader| {
        const grammar = registry.forLanguage(reader.language) orelse continue;
        buffer[count] = .{ .reader = reader, .grammar = grammar };
        count += 1;
    }
    return buffer[0..count];
}

// ---- What's kept ----

/// A type with fields and functions: a struct, union, enum, class, interface or record,
/// or a file (whose top level holds what's declared in it).
pub const Container = struct {
    name: []const u8,
    file: usize,
    /// The container it's declared in (null for a file).
    parent: ?usize,
    fields: std.ArrayList(Field) = .empty,
    /// The types it extends or implements, by name (Java's `extends Node`): a method or
    /// field not found in it is looked for in these.
    supertypes: std.ArrayList([]const u8) = .empty,
    /// What it is, and the line (from 0) it's declared on (0 for a file).
    kind: Kind = .file,
    line: usize = 0,

    /// Which kind of container it is: a whole file, or a type declared in one.
    pub const Kind = enum { file, @"struct", @"union", @"enum", @"opaque", class, interface, record };
};

/// A field, parameter or local variable: its name, and the name of its type (with any
/// pointer, optional or error union taken off: `*TextView` is "TextView").
pub const Field = struct {
    name: []const u8,
    type_name: ?[]const u8,
    /// It's written with a type (`items: std.ArrayList(u8)` has one, with no name the
    /// project knows): a type that isn't the project's is from outside it.
    has_type: bool = false,
    /// For a struct's field: its type as written (`?*const TextView`), and its default
    /// value (`= 0`), if it has one.
    type_text: ?[]const u8 = null,
    default_value: ?[]const u8 = null,
    /// For a parameter: it takes any number of values (Java's `String... parts`).
    is_variadic: bool = false,
};

/// What a name a file imports stands for (Zig's `const draw = @import("draw.zig")`).
pub const Import = union(enum) {
    /// Another of the project's files, by its path as written: that file's top level.
    project_file: []const u8,
    /// Something outside the project (Zig's std): calls through it aren't recorded.
    outside,
    /// A module the index can't see into (one of Zig's build modules, like "core").
    module,
    /// A class by its full name (Java's `import org.w3c.dom.Document`): the project's if
    /// its package is one of the project's, otherwise from outside it (so `Document`
    /// there isn't the project's own Document).
    qualified: []const u8,
};

/// One source file of the project, as the index read it: its path, its whole text and
/// where each line starts (kept, so boxes in the graph can show the code), the container
/// that is its top level, and its imports. One per file, in `Index.files`.
pub const File = struct {
    /// Relative to the project's root, like "src/editor/editor.zig".
    path: []const u8,
    text: []const u8,
    /// Where each line starts, in bytes.
    line_starts: []const usize,
    container: usize,
    /// What the names it imports stand for, by name.
    imports: std.StringHashMapUnmanaged(Import) = .empty,
    /// The package (namespace) it declares its contents in, if its language has them
    /// (Java's `package org.jsoup.nodes;`).
    package: ?[]const u8 = null,
};

/// One function declared in the project (a method, a constructor): where it is (file,
/// container, lines), its parameters and return type, and which of `Index.calls` are the
/// calls in its body. In `Index.functions`.
pub const Function = struct {
    name: []const u8,
    file: usize,
    container: usize,
    /// Its lines in the file (from 0), from its first line to its closing brace.
    first_line: usize,
    last_line: usize,
    parameters: []const Field,
    return_type: ?[]const u8,
    /// Its calls: `calls[first_call..][0..call_count]`.
    first_call: usize = 0,
    call_count: usize = 0,
};

/// How a call's target was worked out.
pub const Resolution = enum {
    /// From types the code writes down: the function it calls, for sure.
    typed,
    /// Only one function in the project has the name.
    unique_name,
    /// A few functions share the name: they're all kept, as maybes.
    ambiguous,
    /// No idea which of the project's functions it is.
    unknown,
    /// No function in the project has the name: something outside it (std, a C
    /// library). Not recorded.
    external,
};

/// One call inside a function's body: where it is, what it says, and the project's
/// functions it was worked out to call (and how sure that is). Calls to anything outside
/// the project aren't recorded. In `Index.calls`, each function's calls together.
pub const Call = struct {
    /// Its line in the file (from 0): the line the called name is on.
    line: usize,
    /// What's called, as written: "self.file.buffer.replace", "Node::remove".
    text: []const u8,
    /// The functions it calls (one, unless ambiguous; none if unknown).
    targets: []const usize,
    resolution: Resolution,
};

/// A call on a line of a file, that leads to a function in the project: the call (in
/// `calls`) and the function it's in.
pub const CallSite = struct {
    line: usize,
    call: usize,
    function: usize,
};

/// Counts from one build of the index: how many files, functions and calls it found, and
/// how many calls were worked out each way (see `Resolution`). Shown in a message when
/// M-x graph-view opens.
pub const Stats = struct {
    files: usize = 0,
    functions: usize = 0,
    calls: usize = 0,
    typed: usize = 0,
    unique_name: usize = 0,
    ambiguous: usize = 0,
    unknown: usize = 0,
};

/// A name a few functions can share before it's given up on (too many to be useful).
pub const max_ambiguous_targets = 3;

/// How far up a chain of supertypes a method or field is looked for (a cycle, which
/// shouldn't compile, can't loop forever).
const max_supertype_depth = 8;

// ---- The index ----

/// The index of one project's code: built once by reading and parsing every file under
/// the project's folder in a language it can read, and not changed after that (apart
/// from `call_sites`, filled in as they're asked for). Each project has one at a time,
/// built in the background (see project_index.zig); saving one of its files builds a new
/// one to replace it. A graph view opened with M-x graph-view builds one of its own.
///
/// It holds every file, every container (files and the types in them), every function,
/// and every call in those functions, in flat lists that refer to each other by index,
/// with lookups by name, and counts of what it found (`stats`). Everything lives in one
/// arena. It's on the heap and shared: whoever built it and each graph that borrows it
/// hold it (`hold` and `release`), and the last to let go frees it.
pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    files: std.ArrayList(File) = .empty,
    containers: std.ArrayList(Container) = .empty,
    functions: std.ArrayList(Function) = .empty,
    calls: std.ArrayList(Call) = .empty,
    functions_by_name: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
    containers_by_name: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
    /// Every package the project's files declare (see `File.package`).
    packages: std.StringHashMapUnmanaged(void) = .empty,
    stats: Stats = .{},
    /// While building: each function's body (null for one without, like an interface's
    /// method), and which reader reads it. Their trees live until the build's done.
    function_bodies: std.ArrayList(?c.TSNode) = .empty,
    function_readers: std.ArrayList(*const Reader) = .empty,
    /// How many hold it: whoever built it, plus each graph that's borrowed it (`hold`).
    /// The last to `release` it frees it, so a graph's boxes (slices of its files) stay
    /// good after the editor has moved on to a newer index.
    holders: usize = 1,
    /// Each file's calls by line, worked out the first time they're asked for (see
    /// `callSitesIn`). Only used on the main thread, once the index is built.
    call_sites: std.AutoHashMapUnmanaged(usize, []const CallSite) = .empty,

    /// Reads and indexes every file under `root` (skipping what git ignores) in one of
    /// `languages`.
    pub fn build(allocator: std.mem.Allocator, root: []const u8, languages: []const LanguageToRead) !*Index {
        const self = try allocator.create(Index);
        errdefer allocator.destroy(self);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(allocator), .root = undefined };
        errdefer self.arena.deinit();
        const memory = self.arena.allocator();
        self.root = try memory.dupe(u8, root);

        const parser = c.ts_parser_new() orelse return error.OutOfMemory;
        defer c.ts_parser_delete(parser);

        var listing = try files_under.listFilesUnder(allocator, root);
        defer listing.deinit();
        var trees: std.ArrayList(*c.TSTree) = .empty;
        defer {
            for (trees.items) |tree| c.ts_tree_delete(tree);
            trees.deinit(allocator);
        }

        // ---- First pass: what's declared where ----

        for (listing.entries) |entry| {
            if (entry.is_directory) continue;
            const language = for (languages) |language| {
                if (readerForPath(entry.name) == language.reader) break language;
            } else continue;
            if (!c.ts_parser_set_language(parser, language.grammar.language)) return error.IncompatibleGrammar;
            const text = try readFile(memory, root, entry.name) orelse continue;
            const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse continue;
            try trees.append(allocator, tree);
            const file_index = self.files.items.len;
            const container = try self.addContainer(fileStem(entry.name), file_index, null, language.reader.file_is_a_type);
            try self.files.append(memory, .{ .path = try memory.dupe(u8, entry.name), .text = text, .line_starts = try lineStarts(memory, text), .container = container });
            var declarations: Declarations = .{ .index = self, .file = file_index, .reader = language.reader };
            try language.reader.readDeclarations(&declarations, c.ts_tree_root_node(tree));
        }

        // ---- Second pass: every call in every function, worked out ----

        var locals: std.ArrayList(Local) = .empty;
        defer locals.deinit(allocator);
        for (self.function_bodies.items, self.function_readers.items, 0..) |maybe_body, reader, function_index| {
            const body = maybe_body orelse continue;
            self.functions.items[function_index].first_call = self.calls.items.len;
            locals.clearRetainingCapacity();
            var body_reader: BodyReader = .{ .index = self, .function = function_index, .locals = &locals, .allocator = allocator };
            try reader.readBody(&body_reader, body);
            self.functions.items[function_index].call_count = self.calls.items.len - self.functions.items[function_index].first_call;
        }
        self.stats.files = self.files.items.len;
        self.stats.functions = self.functions.items.len;
        self.stats.calls = self.calls.items.len;
        for (self.calls.items) |call| switch (call.resolution) {
            .typed => self.stats.typed += 1,
            .unique_name => self.stats.unique_name += 1,
            .ambiguous => self.stats.ambiguous += 1,
            .unknown => self.stats.unknown += 1,
            .external => {},
        };
        return self;
    }

    pub fn destroy(self: *Index, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// Another holder: it isn't freed until they `release` it too.
    pub fn hold(self: *Index) *Index {
        self.holders += 1;
        return self;
    }

    /// Lets go of it; the last holder to let go frees it.
    pub fn release(self: *Index, allocator: std.mem.Allocator) void {
        self.holders -= 1;
        if (self.holders == 0) self.destroy(allocator);
    }

    // ---- Looking things up (for the graph and call links) ----

    /// The file at `full_path` (an absolute path), if it's one of the project's.
    pub fn fileAt(self: *const Index, full_path: []const u8) ?usize {
        if (!std.mem.startsWith(u8, full_path, self.root) or full_path.len <= self.root.len + 1 or full_path[self.root.len] != '/') return null;
        const relative = full_path[self.root.len + 1 ..];
        for (self.files.items, 0..) |file, index| {
            if (std.mem.eql(u8, file.path, relative)) return index;
        }
        return null;
    }

    /// The calls in a file that lead somewhere in the project, in line order (several
    /// can share a line). Worked out once per file, into the index's own memory.
    pub fn callSitesIn(self: *Index, file: usize) []const CallSite {
        if (self.call_sites.get(file)) |sites| return sites;
        const memory = self.arena.allocator();
        var sites: std.ArrayList(CallSite) = .empty;
        for (self.functions.items, 0..) |function, function_index| {
            if (function.file != file) continue;
            for (self.callsOf(function_index), function.first_call..) |call, call_index| {
                if (call.targets.len == 0) continue;
                sites.append(memory, .{ .line = call.line, .call = call_index, .function = function_index }) catch return &.{};
            }
        }
        std.mem.sort(CallSite, sites.items, {}, struct {
            fn byLine(_: void, left: CallSite, right: CallSite) bool {
                return left.line < right.line or (left.line == right.line and left.call < right.call);
            }
        }.byLine);
        self.call_sites.put(memory, file, sites.items) catch return &.{};
        return sites.items;
    }

    /// The call sites on one line, out of a file's (`callSitesIn`).
    pub fn callSitesOnLine(sites: []const CallSite, line: usize) []const CallSite {
        var first: usize = 0;
        var last: usize = sites.len;
        while (first < last) {
            const middle = (first + last) / 2;
            if (sites[middle].line < line) first = middle + 1 else last = middle;
        }
        var end = first;
        while (end < sites.len and sites[end].line == line) end += 1;
        return sites[first..end];
    }

    /// The name a call ends with, as it's written: "self.file.buffer.replace" is
    /// "replace", "Node::remove" is "remove", "new Element" is "Element". It's what's
    /// looked for on the line, and what's underlined.
    pub fn calledName(call: Call) []const u8 {
        const last_separator = std.mem.lastIndexOfAny(u8, call.text, ".: ") orelse return call.text;
        return call.text[last_separator + 1 ..];
    }

    /// The full path of a function's file.
    pub fn pathOf(self: *const Index, allocator: std.mem.Allocator, function: usize) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.root, self.files.items[self.functions.items[function].file].path });
    }

    pub fn callsOf(self: *const Index, function: usize) []const Call {
        const f = self.functions.items[function];
        return self.calls.items[f.first_call..][0..f.call_count];
    }

    /// The functions calling `function` (each once, leaving out the function itself), in
    /// the order they're in the project: by file path, then by line. The caller frees it.
    pub fn callersOf(self: *const Index, allocator: std.mem.Allocator, function: usize) ![]usize {
        var found: std.ArrayList(usize) = .empty;
        errdefer found.deinit(allocator);
        for (0..self.functions.items.len) |caller| {
            if (caller != function and self.makesCallTo(caller, function)) try found.append(allocator, caller);
        }
        std.mem.sort(usize, found.items, self, isEarlierInProject);
        return found.toOwnedSlice(allocator);
    }

    /// How many functions call `function` (as `callersOf` would list them).
    pub fn callerCount(self: *const Index, function: usize) usize {
        var count: usize = 0;
        for (0..self.functions.items.len) |caller| {
            if (caller != function and self.makesCallTo(caller, function)) count += 1;
        }
        return count;
    }

    /// Whether `caller` makes a call that can be to `function`.
    fn makesCallTo(self: *const Index, caller: usize, function: usize) bool {
        for (self.callsOf(caller)) |call| {
            if (std.mem.indexOfScalar(usize, call.targets, function) != null) return true;
        }
        return false;
    }

    fn isEarlierInProject(self: *const Index, a: usize, b: usize) bool {
        const function_a = self.functions.items[a];
        const function_b = self.functions.items[b];
        const order = std.mem.order(u8, self.files.items[function_a.file].path, self.files.items[function_b.file].path);
        if (order != .eq) return order == .lt;
        return function_a.first_line < function_b.first_line;
    }

    /// The function's type, if it's a method (null for one at a file's top level).
    pub fn typeNameOf(self: *const Index, function: usize) ?[]const u8 {
        const container = self.containers.items[self.functions.items[function].container];
        return if (container.parent == null) null else container.name;
    }

    /// The function named `name` at the top of a file named `file_name` (preferring
    /// src/), like main in main.zig.
    pub fn findTopLevel(self: *const Index, file_name: []const u8, name: []const u8) ?usize {
        var found: ?usize = null;
        const candidates = self.functions_by_name.get(name) orelse return null;
        for (candidates.items) |index| {
            const function = self.functions.items[index];
            if (self.containers.items[function.container].parent != null) continue;
            const path = self.files.items[function.file].path;
            if (!std.mem.eql(u8, fileName(path), file_name)) continue;
            if (found == null or std.mem.startsWith(u8, path, "src/")) found = index;
        }
        return found;
    }

    /// Where the program starts, to start a graph from: Zig's main in main.zig, or else
    /// any function called main (Java's `public static void main`), outside tests if
    /// there's one there.
    pub fn findMain(self: *const Index) ?usize {
        if (self.findTopLevel("main.zig", "main")) |found| return found;
        const candidates = self.functions_by_name.get("main") orelse return null;
        for (candidates.items) |index| {
            const path = self.files.items[self.functions.items[index].file].path;
            if (std.mem.indexOf(u8, path, "test") == null) return index;
        }
        return if (candidates.items.len > 0) candidates.items[0] else null;
    }

    /// The function `name` in the file at `file_path` (relative to the root), as a method
    /// of `type_name` (null: at the file's top level). How a session names a function.
    pub fn findFunction(self: *const Index, file_path: []const u8, type_name: ?[]const u8, name: []const u8) ?usize {
        const candidates = self.functions_by_name.get(name) orelse return null;
        for (candidates.items) |index| {
            if (!std.mem.eql(u8, self.files.items[self.functions.items[index].file].path, file_path)) continue;
            const found_type = self.typeNameOf(index);
            if (found_type == null and type_name == null) return index;
            if (found_type != null and type_name != null and std.mem.eql(u8, found_type.?, type_name.?)) return index;
        }
        return null;
    }

    /// The function containing a position in a file (given by its full path), if any:
    /// the innermost one.
    pub fn functionAt(self: *const Index, full_path: []const u8, line: usize) ?usize {
        var found: ?usize = null;
        for (self.functions.items, 0..) |function, index| {
            const path = self.files.items[function.file].path;
            if (!std.mem.endsWith(u8, full_path, path) or full_path.len < path.len + 1 or full_path[full_path.len - path.len - 1] != '/') continue;
            if (line < function.first_line or line > function.last_line) continue;
            if (found == null or function.first_line >= self.functions.items[found.?].first_line) found = index;
        }
        return found;
    }

    // ---- Working out types and calls (for the readers) ----

    /// The container a type name means, seen from a container: "Self" is that container;
    /// otherwise the one with that name (the one in the same file, if several are).
    pub fn containerNamed(self: *const Index, name: ?[]const u8, from_container: usize) ?usize {
        const type_name = name orelse return null;
        if (std.mem.eql(u8, type_name, "Self")) return from_container;
        const candidates = self.containers_by_name.get(type_name) orelse return null;
        if (candidates.items.len == 1) return candidates.items[0];
        const file = self.containers.items[from_container].file;
        for (candidates.items) |candidate| {
            if (self.containers.items[candidate].file == file) return candidate;
        }
        return null;
    }

    /// The top-level container of a file imported as `imported` (like "text_view.zig" or
    /// "../core/draw.zig") from `from_file`: the file with that name, nearest first.
    pub fn fileContainer(self: *const Index, imported: []const u8, from_file: usize) ?usize {
        const name = fileName(imported);
        const from_directory = directoryOf(self.files.items[from_file].path);
        var found: ?usize = null;
        for (self.files.items) |each| {
            if (!std.mem.eql(u8, fileName(each.path), name)) continue;
            if (std.mem.eql(u8, directoryOf(each.path), from_directory)) return each.container;
            if (found == null) found = each.container;
        }
        return found;
    }

    /// A type declared directly inside `container` (Outer.Inner), by name.
    pub fn nestedContainer(self: *const Index, container: usize, name: []const u8) ?usize {
        const candidates = self.containers_by_name.get(name) orelse return null;
        for (candidates.items) |candidate| {
            if (self.containers.items[candidate].parent == container) return candidate;
        }
        return null;
    }

    pub fn fieldType(self: *const Index, container: usize, field_name: []const u8) ?[]const u8 {
        const field = self.fieldNamed(container, field_name) orelse return null;
        return field.type_name;
    }

    /// The field named `field_name` declared directly in `container`.
    pub fn fieldNamed(self: *const Index, container: usize, field_name: []const u8) ?Field {
        for (self.containers.items[container].fields.items) |field| {
            if (std.mem.eql(u8, field.name, field_name)) return field;
        }
        return null;
    }

    /// The field named `field_name` in `container` or, failing that, in the types it
    /// extends (a Java class's fields include its superclass's), with the container it's
    /// declared in (where its type name is to be looked up from).
    pub fn inheritedField(self: *const Index, container: usize, field_name: []const u8) ?struct { Field, usize } {
        return self.inheritedFieldWithin(container, field_name, 0);
    }

    fn inheritedFieldWithin(self: *const Index, container: usize, field_name: []const u8, depth: usize) ?struct { Field, usize } {
        if (self.fieldNamed(container, field_name)) |field| return .{ field, container };
        if (depth >= max_supertype_depth) return null;
        for (self.containers.items[container].supertypes.items) |supertype_name| {
            const supertype = self.containerNamed(supertype_name, container) orelse continue;
            if (self.inheritedFieldWithin(supertype, field_name, depth + 1)) |found| return found;
        }
        return null;
    }

    /// Whether a type name, as written in `file`, is one the file imports from outside
    /// the project (`Document` where `org.w3c.dom.Document` is imported), whatever the
    /// project itself may have by that name.
    pub fn importsFromOutside(self: *const Index, file: usize, name: []const u8) bool {
        const import = self.files.items[file].imports.get(name) orelse return false;
        return switch (import) {
            .outside => true,
            .qualified => |full_name| !self.packages.contains(full_name[0 .. std.mem.lastIndexOfScalar(u8, full_name, '.') orelse 0]),
            .project_file, .module => false,
        };
    }

    /// Whether a type extends or implements something from outside the project, itself
    /// or through the project's types it extends (so it has methods the index can't see).
    pub fn extendsOutside(self: *const Index, container: usize) bool {
        return self.extendsOutsideWithin(container, 0);
    }

    fn extendsOutsideWithin(self: *const Index, container: usize, depth: usize) bool {
        if (depth >= max_supertype_depth) return false;
        for (self.containers.items[container].supertypes.items) |supertype_name| {
            const supertype = self.containerNamed(supertype_name, container) orelse return true;
            if (self.importsFromOutside(self.containers.items[container].file, supertype_name)) return true;
            if (self.extendsOutsideWithin(supertype, depth + 1)) return true;
        }
        return false;
    }

    /// Whether `container` is `other`, or extends or implements it (directly or further up).
    pub fn isSubtypeOf(self: *const Index, container: usize, other: usize) bool {
        return self.isSubtypeWithin(container, other, 0);
    }

    fn isSubtypeWithin(self: *const Index, container: usize, other: usize, depth: usize) bool {
        if (container == other) return true;
        if (depth >= max_supertype_depth) return false;
        for (self.containers.items[container].supertypes.items) |supertype_name| {
            const supertype = self.containerNamed(supertype_name, container) orelse continue;
            if (self.isSubtypeWithin(supertype, other, depth + 1)) return true;
        }
        return false;
    }

    /// Whether something declared with this type holds a value from outside the project
    /// (its type is written, but isn't one of the project's).
    pub fn isOutsideType(self: *const Index, field: Field, from_container: usize) bool {
        return field.has_type and self.containerNamed(field.type_name, from_container) == null;
    }

    /// The functions named `name` declared directly in `container`.
    pub fn methodsNamed(self: *const Index, container: usize, name: []const u8, buffer: []usize) []usize {
        var count: usize = 0;
        const candidates = self.functions_by_name.get(name) orelse return buffer[0..0];
        for (candidates.items) |candidate| {
            if (self.functions.items[candidate].container == container and count < buffer.len) {
                buffer[count] = candidate;
                count += 1;
            }
        }
        return buffer[0..count];
    }

    /// The functions named `name` in `container` or, failing that, in the nearest of the
    /// types it extends or implements that has some (a Java class's methods include its
    /// superclass's).
    pub fn inheritedMethods(self: *const Index, container: usize, name: []const u8, buffer: []usize) []usize {
        return self.inheritedMethodsWithin(container, name, buffer, 0);
    }

    fn inheritedMethodsWithin(self: *const Index, container: usize, name: []const u8, buffer: []usize, depth: usize) []usize {
        const found = self.methodsNamed(container, name, buffer);
        if (found.len > 0 or depth >= max_supertype_depth) return found;
        for (self.containers.items[container].supertypes.items) |supertype_name| {
            const supertype = self.containerNamed(supertype_name, container) orelse continue;
            const inherited = self.inheritedMethodsWithin(supertype, name, buffer, depth + 1);
            if (inherited.len > 0) return inherited;
        }
        return buffer[0..0];
    }

    /// Every function in the project with the name: if there's one, it's it; a few are
    /// kept as maybes; none means it's from outside the project.
    pub fn functionsNamed(self: *const Index, name: []const u8, buffer: []usize) struct { []const usize, Resolution } {
        const candidates = self.functions_by_name.get(name) orelse return .{ buffer[0..0], .external };
        if (candidates.items.len == 1) {
            buffer[0] = candidates.items[0];
            return .{ buffer[0..1], .unique_name };
        }
        if (candidates.items.len > buffer.len) return .{ buffer[0..0], .unknown };
        @memcpy(buffer[0..candidates.items.len], candidates.items);
        return .{ buffer[0..candidates.items.len], .ambiguous };
    }

    /// The container a function returns, if it's one of the project's.
    pub fn returnedContainer(self: *const Index, function: usize) ?usize {
        const called = self.functions.items[function];
        return self.containerNamed(called.return_type, called.container);
    }

    // ---- Building ----

    /// A new container; `is_named` lists it by its name, for `containerNamed` to find.
    fn addContainer(self: *Index, name: []const u8, file: usize, parent: ?usize, is_named: bool) !usize {
        const memory = self.arena.allocator();
        const index = self.containers.items.len;
        try self.containers.append(memory, .{ .name = name, .file = file, .parent = parent });
        if (!is_named) return index;
        const entry = try self.containers_by_name.getOrPut(memory, name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(memory, index);
        return index;
    }
};

// ---- First pass: what a reader tells the index about a file ----

/// What a reader's `readDeclarations` is given for one file: its text, the container
/// that is its top level, and ways to add what it declares to the index.
pub const Declarations = struct {
    index: *Index,
    file: usize,
    reader: *const Reader,

    /// The file's text: the syntax tree's nodes point into it.
    pub fn text(self: *const Declarations) []const u8 {
        return self.index.files.items[self.file].text;
    }

    /// The text of a node.
    pub fn textOf(self: *const Declarations, node: c.TSNode) []const u8 {
        return nodeText(self.text(), node);
    }

    /// Memory that lasts as long as the index (for lists the reader builds, like a
    /// function's parameters).
    pub fn memory(self: *const Declarations) std.mem.Allocator {
        return self.index.arena.allocator();
    }

    /// The container that is the file's top level.
    pub fn fileContainer(self: *const Declarations) usize {
        return self.index.files.items[self.file].container;
    }

    /// A type declared in `parent` (the file's top level, or another type): returns the
    /// new container, to add its fields and functions to.
    pub fn addContainer(self: *Declarations, name: []const u8, parent: usize, kind: Container.Kind, line: usize) !usize {
        const container = try self.index.addContainer(name, self.file, parent, true);
        self.index.containers.items[container].kind = kind;
        self.index.containers.items[container].line = line;
        return container;
    }

    /// A type `container` extends or implements, by name.
    pub fn addSupertype(self: *Declarations, container: usize, type_name: []const u8) !void {
        try self.index.containers.items[container].supertypes.append(self.memory(), type_name);
    }

    pub fn addField(self: *Declarations, container: usize, field: Field) !void {
        try self.index.containers.items[container].fields.append(self.memory(), field);
    }

    /// A name the file imports, and what it stands for.
    pub fn addImport(self: *Declarations, name: []const u8, import: Import) !void {
        try self.index.files.items[self.file].imports.put(self.memory(), name, import);
    }

    /// The package the file declares its contents in.
    pub fn setPackage(self: *Declarations, package: []const u8) !void {
        self.index.files.items[self.file].package = package;
        try self.index.packages.put(self.memory(), package, {});
    }

    /// A function (or method, or constructor) declared in `container`. `node` is all of
    /// it (its lines are the box's in the graph); `body` is what the second pass reads
    /// for its calls (null for one without, like an interface's method).
    pub fn addFunction(self: *Declarations, container: usize, function: struct {
        name: []const u8,
        node: c.TSNode,
        body: ?c.TSNode,
        parameters: []const Field,
        return_type: ?[]const u8,
    }) !void {
        const index = self.index;
        const memory_to_use = self.memory();
        const function_index = index.functions.items.len;
        try index.functions.append(memory_to_use, .{
            .name = function.name,
            .file = self.file,
            .container = container,
            .first_line = c.ts_node_start_point(function.node).row,
            .last_line = c.ts_node_end_point(function.node).row,
            .parameters = function.parameters,
            .return_type = function.return_type,
        });
        try index.function_bodies.append(memory_to_use, function.body);
        try index.function_readers.append(memory_to_use, self.reader);
        const entry = try index.functions_by_name.getOrPut(memory_to_use, function.name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(memory_to_use, function_index);
    }
};

// ---- Second pass: what a reader is given to read a function's body ----

/// A local variable seen so far while reading one function's body: its name and the
/// container its value is, if known, to work out calls on it (`view.draw()`).
pub const Local = struct {
    name: []const u8,
    container: ?usize,
    /// Its value is from outside the project (a std type, say): calls on it are too.
    is_external: bool = false,
    /// Its type's name as written, if known (`String`, `int`): for telling overloads
    /// apart by what's passed to them.
    type_name: ?[]const u8 = null,
};

/// What a reader's `readBody` is given for one function: the function, the locals seen
/// so far (the reader adds them as it goes, and drops them at the end of their scope),
/// the index to look things up in, and `recordCall` for each call it works out.
pub const BodyReader = struct {
    index: *Index,
    function: usize,
    locals: *std.ArrayList(Local),
    allocator: std.mem.Allocator,

    pub fn file(self: *const BodyReader) *const File {
        return &self.index.files.items[self.index.functions.items[self.function].file];
    }

    /// The container the function's in: its type, or its file's top level.
    pub fn container(self: *const BodyReader) usize {
        return self.index.functions.items[self.function].container;
    }

    pub fn text(self: *const BodyReader, node: c.TSNode) []const u8 {
        return nodeText(self.file().text, node);
    }

    pub fn addLocal(self: *BodyReader, local: Local) !void {
        try self.locals.append(self.allocator, local);
    }

    /// Where the locals are up to, to drop those added after it when a scope ends
    /// (`dropLocals`).
    pub fn localsMark(self: *const BodyReader) usize {
        return self.locals.items.len;
    }

    pub fn dropLocals(self: *BodyReader, mark: usize) void {
        self.locals.shrinkRetainingCapacity(mark);
    }

    /// The innermost local with the name, if there's one.
    pub fn localNamed(self: *const BodyReader, name: []const u8) ?Local {
        var local_number = self.locals.items.len;
        while (local_number > 0) {
            local_number -= 1;
            const local = self.locals.items[local_number];
            if (std.mem.eql(u8, local.name, name)) return local;
        }
        return null;
    }

    /// The function's parameter with the name, if there's one.
    pub fn parameterNamed(self: *const BodyReader, name: []const u8) ?Field {
        for (self.index.functions.items[self.function].parameters) |parameter| {
            if (std.mem.eql(u8, parameter.name, name)) return parameter;
        }
        return null;
    }

    /// What a name the file imports stands for, if it imports one by that name.
    pub fn importNamed(self: *const BodyReader, name: []const u8) ?Import {
        return self.file().imports.get(name);
    }

    /// Records a call in the function's body, with what it was worked out to call
    /// (calls to something outside the project are left out). `name_node` is the name
    /// it calls (its line is the call's line); `call_text` is what's called, as written.
    pub fn recordCall(self: *BodyReader, name_node: c.TSNode, call_text: []const u8, targets: []const usize, resolution: Resolution) !void {
        if (resolution == .external) return;
        const memory = self.index.arena.allocator();
        try self.index.calls.append(memory, .{
            .line = c.ts_node_start_point(name_node).row,
            .text = call_text,
            .targets = try memory.dupe(usize, targets),
            .resolution = resolution,
        });
    }
};

// ---- Reading the tree (shared by the readers) ----

pub fn nodeKind(node: c.TSNode) []const u8 {
    return std.mem.span(c.ts_node_type(node));
}

pub fn nodeText(text: []const u8, node: c.TSNode) []const u8 {
    const start = @min(c.ts_node_start_byte(node), text.len);
    const end = @min(c.ts_node_end_byte(node), text.len);
    return text[start..end];
}

pub fn isKind(node: c.TSNode, kind: []const u8) bool {
    return std.mem.eql(u8, nodeKind(node), kind);
}

/// A node's child by its field name (tree-sitter's `name:`, `body:`...), or null.
pub fn fieldNode(node: c.TSNode, name: []const u8) ?c.TSNode {
    const child = c.ts_node_child_by_field_name(node, name.ptr, @intCast(name.len));
    return if (c.ts_node_is_null(child)) null else child;
}

pub fn firstNamedChildOfKind(node: c.TSNode, kind: []const u8) ?c.TSNode {
    for (0..c.ts_node_named_child_count(node)) |number| {
        const child = c.ts_node_named_child(node, @intCast(number));
        if (std.mem.eql(u8, nodeKind(child), kind)) return child;
    }
    return null;
}

pub fn lastNamedChild(node: c.TSNode) ?c.TSNode {
    const count = c.ts_node_named_child_count(node);
    if (count == 0) return null;
    return c.ts_node_named_child(node, count - 1);
}

// ---- Files ----

fn readFile(memory: std.mem.Allocator, root: []const u8, relative_path: []const u8) !?[]const u8 {
    const path = try std.fmt.allocPrintSentinel(memory, "{s}/{s}", .{ root, relative_path }, 0);
    var length: usize = 0;
    const data = c.SDL_LoadFile(path, &length) orelse return null;
    defer c.SDL_free(data);
    return try memory.dupe(u8, @as([*]const u8, @ptrCast(data))[0..length]);
}

fn lineStarts(memory: std.mem.Allocator, text: []const u8) ![]const usize {
    var starts: std.ArrayList(usize) = .empty;
    try starts.append(memory, 0);
    for (text, 0..) |byte, position| {
        if (byte == '\n') try starts.append(memory, position + 1);
    }
    return starts.items;
}

fn directoryOf(path: []const u8) []const u8 {
    return path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
}

fn fileName(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
}

/// A file's name without its ending (".zig", ".java"): what its top level is called.
fn fileStem(path: []const u8) []const u8 {
    const name = fileName(path);
    return name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
}

// ---- Tests ----

test "indexing this project resolves its calls" {
    // Needs the Zig grammar installed (M-x install-grammar); skipped without it.
    const allocator = std.testing.allocator;
    const home = std.mem.span(c.getenv("HOME") orelse return error.SkipZigTest);
    var registry = try grammars.Registry.init(allocator, home);
    defer registry.deinit();
    const grammar = registry.forLanguage(.zig) orelse return error.SkipZigTest;
    const index = try Index.build(allocator, ".", &.{.{ .reader = readerFor(.zig).?, .grammar = grammar }});
    defer index.destroy(allocator);
    // Nearly every call resolves from types alone (96% when this was written).
    const stats = index.stats;
    try std.testing.expect(stats.functions > 100);
    try std.testing.expect(stats.typed * 10 > stats.calls * 9);

    const expectations = [_]struct { caller_type: []const u8, caller: []const u8, call: []const u8, callee_type: ?[]const u8, callee: []const u8 }{
        .{ .caller_type = "Editor", .caller = "frame", .call = "self.handleInput", .callee_type = "Editor", .callee = "handleInput" },
        .{ .caller_type = "commands", .caller = "insert", .call = "text_view.file.buffer.replace", .callee_type = "Buffer", .callee = "replace" },
        .{ .caller_type = "commands", .caller = "insert", .call = "text_view.setCursor", .callee_type = "TextView", .callee = "setCursor" },
        .{ .caller_type = "Buffer", .caller = "replace", .call = "self.text.insert", .callee_type = "GapBuffer", .callee = "insert" },
        .{ .caller_type = "Buffer", .caller = "replace", .call = "adjustForEdit", .callee_type = null, .callee = "adjustForEdit" },
    };
    for (expectations) |expected| {
        const caller = for (index.functions.items, 0..) |function, number| {
            const type_name = index.typeNameOf(number) orelse continue;
            if (std.mem.eql(u8, function.name, expected.caller) and std.mem.eql(u8, type_name, expected.caller_type)) break number;
        } else return error.CallerNotFound;
        const call = for (index.callsOf(caller)) |call| {
            if (std.mem.eql(u8, call.text, expected.call)) break call;
        } else return error.CallNotFound;
        if (call.targets.len != 1) return error.NotResolved;
        const callee = index.functions.items[call.targets[0]];
        try std.testing.expectEqualStrings(expected.callee, callee.name);
        if (expected.callee_type) |callee_type| try std.testing.expectEqualStrings(callee_type, index.typeNameOf(call.targets[0]).?);
    }

    // Finding a function by its file, type and name (as a session names it).
    const replace = index.findFunction("src/editor/buffer.zig", "Buffer", "replace").?;
    try std.testing.expectEqualStrings("replace", index.functions.items[replace].name);
    try std.testing.expect(index.findFunction("src/editor/buffer.zig", null, "adjustForEdit") != null);
    try std.testing.expect(index.findFunction("src/editor/buffer.zig", null, "replace") == null);
    try std.testing.expectEqualStrings("main", index.functions.items[index.findMain().?].name);

    // A file's calls by line (the circles beside calls): Buffer.replace's call to
    // self.text.insert is on its line, found by the name it calls.
    const buffer_file = index.fileAt("./src/editor/buffer.zig").?;
    try std.testing.expect(index.fileAt("./src/editor/nothing.zig") == null);
    const sites = index.callSitesIn(buffer_file);
    try std.testing.expect(sites.len > 10);
    for (sites[1..], sites[0 .. sites.len - 1]) |site, before| try std.testing.expect(site.line >= before.line);
    try std.testing.expectEqual(sites.ptr, index.callSitesIn(buffer_file).ptr); // worked out once
    const insert_call = for (index.callsOf(replace)) |call| {
        if (std.mem.eql(u8, call.text, "self.text.insert")) break call;
    } else return error.CallNotFound;
    try std.testing.expectEqualStrings("insert", Index.calledName(insert_call));
    const on_line = Index.callSitesOnLine(sites, insert_call.line);
    try std.testing.expect(on_line.len >= 1);
    for (on_line) |site| try std.testing.expectEqual(insert_call.line, site.line);
    try std.testing.expectEqual(@as(usize, 0), Index.callSitesOnLine(sites, 0).len);

    // Who calls a function: commands.insert calls Buffer.replace, in file order.
    const callers = try index.callersOf(allocator, replace);
    defer allocator.free(callers);
    try std.testing.expectEqual(callers.len, index.callerCount(replace));
    const insert = for (callers) |caller| {
        if (std.mem.eql(u8, index.functions.items[caller].name, "insert")) break caller;
    } else return error.CallerNotFound;
    try std.testing.expectEqualStrings("commands", index.typeNameOf(insert).?);
    for (callers[1..], callers[0 .. callers.len - 1]) |later, earlier| try std.testing.expect(index.isEarlierInProject(earlier, later));
}

test "calledName: the name at the end of what's called" {
    try std.testing.expectEqualStrings("replace", Index.calledName(.{ .line = 0, .text = "self.file.buffer.replace", .targets = &.{}, .resolution = .typed }));
    try std.testing.expectEqualStrings("remove", Index.calledName(.{ .line = 0, .text = "Node::remove", .targets = &.{}, .resolution = .typed }));
    try std.testing.expectEqualStrings("Element", Index.calledName(.{ .line = 0, .text = "new Element", .targets = &.{}, .resolution = .typed }));
}
