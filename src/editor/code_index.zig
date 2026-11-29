//! An index of a Zig project's code, read with tree-sitter: every struct (and union and
//! enum) with its fields' types, every function with its parameters and return type,
//! and every call inside each function, worked out to the function it calls where the
//! code says enough. The graph view (graph_view.zig) is built from it.
//!
//! Working out which function a call means follows the types Zig writes down:
//!
//!   self.foo()               a method of the type `self` is (its parameter: self: *Editor)
//!   Editor.init()            the named type's
//!   text_view.setCursor()    the declared type of the parameter or local variable
//!   a.b.c.foo()              each field's declared type, along the chain
//!   foo()                    the enclosing type's (or the file's)
//!   x.foo(), x unknown       the only function named foo in the project, if there's one
//!
//! A local variable's type is the one it's declared with, or the type the function it's
//! set from returns (`const view = try TextView.init(...)`). A name a few functions share
//! keeps them all, as uncertain. What it can't tell, like a call through a function
//! pointer (`command.run(...)`), is left unresolved. Calls to anything outside the
//! project (std, C libraries: no function in the project has the name) are left out.

const std = @import("std");
const kit = @import("kit");
const c = kit.c;
const grammars = @import("grammars.zig");
const files_under = @import("files_under.zig");

/// A struct, union, enum or opaque type, or a file (whose top level is a struct too).
pub const Container = struct {
    name: []const u8,
    file: usize,
    /// The container it's declared in (null for a file).
    parent: ?usize,
    fields: std.ArrayList(Field) = .empty,
    /// What it is, and the line (from 0) it's declared on (0 for a file).
    kind: Kind = .file,
    line: usize = 0,

    pub const Kind = enum { file, @"struct", @"union", @"enum", @"opaque" };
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
};

pub const File = struct {
    /// Relative to the project's root, like "src/editor/editor.zig".
    path: []const u8,
    text: []const u8,
    /// Where each line starts, in bytes.
    line_starts: []const usize,
    container: usize,
    /// Where it imports other modules: `const std = @import("std")` maps "std" to "std".
    imports: std.StringHashMapUnmanaged([]const u8) = .empty,
};

pub const Function = struct {
    name: []const u8,
    file: usize,
    container: usize,
    /// Its lines in the file (from 0), from `fn` (or `pub fn`) to the closing brace.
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

pub const Call = struct {
    /// Its line in the file (from 0).
    line: usize,
    /// What's called, as written: "self.file.buffer.replace".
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
const max_ambiguous_targets = 3;

pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    files: std.ArrayList(File) = .empty,
    containers: std.ArrayList(Container) = .empty,
    functions: std.ArrayList(Function) = .empty,
    calls: std.ArrayList(Call) = .empty,
    functions_by_name: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
    containers_by_name: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
    stats: Stats = .{},
    /// While building: each function's node (its tree lives until the build's done).
    function_nodes: std.ArrayList(c.TSNode) = .empty,
    /// How many hold it: whoever built it, plus each graph that's borrowed it (`hold`).
    /// The last to `release` it frees it, so a graph's boxes (slices of its files) stay
    /// good after the editor has moved on to a newer index.
    holders: usize = 1,
    /// Each file's calls by line, worked out the first time they're asked for (see
    /// `callSitesIn`). Only used on the main thread, once the index is built.
    call_sites: std.AutoHashMapUnmanaged(usize, []const CallSite) = .empty,

    /// Reads and indexes every .zig file under `root` (skipping what git ignores).
    pub fn build(allocator: std.mem.Allocator, root: []const u8, grammar: *const grammars.Grammar) !*Index {
        const self = try allocator.create(Index);
        errdefer allocator.destroy(self);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(allocator), .root = undefined };
        errdefer self.arena.deinit();
        const memory = self.arena.allocator();
        self.root = try memory.dupe(u8, root);

        const parser = c.ts_parser_new() orelse return error.OutOfMemory;
        defer c.ts_parser_delete(parser);
        if (!c.ts_parser_set_language(parser, grammar.language)) return error.IncompatibleGrammar;

        var listing = try files_under.listFilesUnder(allocator, root);
        defer listing.deinit();
        var trees: std.ArrayList(*c.TSTree) = .empty;
        defer {
            for (trees.items) |tree| c.ts_tree_delete(tree);
            trees.deinit(allocator);
        }
        // First pass: what's declared where.
        for (listing.entries) |entry| {
            if (entry.is_directory or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
            const text = try readFile(memory, root, entry.name) orelse continue;
            const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse continue;
            try trees.append(allocator, tree);
            const file_index = self.files.items.len;
            const container = try self.addContainer(fileStem(entry.name), file_index, null);
            try self.files.append(memory, .{ .path = try memory.dupe(u8, entry.name), .text = text, .line_starts = try lineStarts(memory, text), .container = container });
            try self.collectDeclarations(file_index, c.ts_tree_root_node(tree), container);
        }
        // Second pass: every call in every function, worked out.
        var locals: std.ArrayList(Local) = .empty;
        defer locals.deinit(allocator);
        for (self.functions.items, self.function_nodes.items, 0..) |*function, node, function_index| {
            const body = c.ts_node_child_by_field_name(node, "body", 4);
            if (c.ts_node_is_null(body)) continue;
            function.first_call = self.calls.items.len;
            locals.clearRetainingCapacity();
            var walker: BodyWalker = .{ .index = self, .function = function_index, .locals = &locals, .allocator = allocator };
            try walker.walk(body);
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
    /// "replace". It's what's looked for on the line, and what's underlined.
    pub fn calledName(call: Call) []const u8 {
        const dot = std.mem.lastIndexOfScalar(u8, call.text, '.') orelse return call.text;
        return call.text[dot + 1 ..];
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

    // ---- First pass ----

    fn addContainer(self: *Index, name: []const u8, file: usize, parent: ?usize) !usize {
        const memory = self.arena.allocator();
        const index = self.containers.items.len;
        try self.containers.append(memory, .{ .name = name, .file = file, .parent = parent });
        const entry = try self.containers_by_name.getOrPut(memory, name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(memory, index);
        return index;
    }

    /// The declarations directly in a container (a file's top level, or a struct's
    /// body): nested types (recursed into), fields, functions, and imports.
    fn collectDeclarations(self: *Index, file: usize, node: c.TSNode, container: usize) !void {
        const memory = self.arena.allocator();
        const text = self.files.items[file].text;
        for (0..c.ts_node_named_child_count(node)) |child_number| {
            const child = c.ts_node_named_child(node, @intCast(child_number));
            const kind = nodeKind(child);
            if (std.mem.eql(u8, kind, "variable_declaration")) {
                const name_node = firstNamedChildOfKind(child, "identifier") orelse continue;
                const name = nodeText(text, name_node);
                for (0..c.ts_node_named_child_count(child)) |part_number| {
                    const part = c.ts_node_named_child(child, @intCast(part_number));
                    if (isContainerDeclaration(nodeKind(part))) {
                        const nested = try self.addContainer(name, file, container);
                        const declaration_kind = nodeKind(part);
                        self.containers.items[nested].kind = std.meta.stringToEnum(Container.Kind, declaration_kind[0 .. std.mem.indexOfScalar(u8, declaration_kind, '_') orelse declaration_kind.len]) orelse .@"struct";
                        self.containers.items[nested].line = c.ts_node_start_point(child).row;
                        try self.collectDeclarations(file, part, nested);
                    } else if (importOf(text, part)) |imported| {
                        try self.files.items[file].imports.put(memory, name, imported);
                    }
                }
            } else if (std.mem.eql(u8, kind, "container_field")) {
                const name_node = c.ts_node_child_by_field_name(child, "name", 4);
                if (c.ts_node_is_null(name_node)) continue;
                const type_node = c.ts_node_child_by_field_name(child, "type", 4);
                // The default: the part after the name and the type (`= .{}`, `= 0`).
                var default_value: ?[]const u8 = null;
                const last = c.ts_node_named_child(child, c.ts_node_named_child_count(child) - 1);
                if (!c.ts_node_eq(last, name_node) and (c.ts_node_is_null(type_node) or !c.ts_node_eq(last, type_node))) {
                    default_value = nodeText(text, last);
                }
                try self.containers.items[container].fields.append(memory, .{
                    .name = nodeText(text, name_node),
                    .type_name = typeName(text, type_node),
                    .has_type = !c.ts_node_is_null(type_node),
                    .type_text = if (c.ts_node_is_null(type_node)) null else nodeText(text, type_node),
                    .default_value = default_value,
                });
            } else if (std.mem.eql(u8, kind, "function_declaration")) {
                try self.addFunction(file, child, container);
            }
        }
    }

    fn addFunction(self: *Index, file: usize, node: c.TSNode, container: usize) !void {
        const memory = self.arena.allocator();
        const text = self.files.items[file].text;
        const name_node = c.ts_node_child_by_field_name(node, "name", 4);
        if (c.ts_node_is_null(name_node)) return;
        var parameters: std.ArrayList(Field) = .empty;
        if (firstNamedChildOfKind(node, "parameters")) |list| {
            for (0..c.ts_node_named_child_count(list)) |number| {
                const parameter = c.ts_node_named_child(list, @intCast(number));
                const parameter_name = c.ts_node_child_by_field_name(parameter, "name", 4);
                if (c.ts_node_is_null(parameter_name)) continue;
                const type_node = c.ts_node_child_by_field_name(parameter, "type", 4);
                try parameters.append(memory, .{
                    .name = nodeText(text, parameter_name),
                    .type_name = typeName(text, type_node),
                    .has_type = !c.ts_node_is_null(type_node),
                });
            }
        }
        const name = nodeText(text, name_node);
        const index = self.functions.items.len;
        try self.functions.append(memory, .{
            .name = name,
            .file = file,
            .container = container,
            .first_line = c.ts_node_start_point(node).row,
            .last_line = c.ts_node_end_point(node).row,
            .parameters = parameters.items,
            .return_type = typeName(text, c.ts_node_child_by_field_name(node, "type", 4)),
        });
        try self.function_nodes.append(memory, node);
        const entry = try self.functions_by_name.getOrPut(memory, name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(memory, index);
    }

    // ---- Second pass: working out types and calls ----

    /// The container a type name means, seen from a container: "Self" is that container;
    /// otherwise the one with that name (the one in the same file, if several are).
    fn containerNamed(self: *const Index, name: ?[]const u8, from_container: usize) ?usize {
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
    /// "../kit/draw.zig") from `from_file`: the file with that name, nearest first.
    fn fileContainer(self: *const Index, imported: []const u8, from_file: usize) ?usize {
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

    fn fieldType(self: *const Index, container: usize, field_name: []const u8) ?[]const u8 {
        const field = self.fieldNamed(container, field_name) orelse return null;
        return field.type_name;
    }

    fn fieldNamed(self: *const Index, container: usize, field_name: []const u8) ?Field {
        for (self.containers.items[container].fields.items) |field| {
            if (std.mem.eql(u8, field.name, field_name)) return field;
        }
        return null;
    }

    /// Whether something declared with this type holds a value from outside the project
    /// (its type is written, but isn't one of the project's).
    fn isOutsideType(self: *const Index, field: Field, from_container: usize) bool {
        return field.has_type and self.containerNamed(field.type_name, from_container) == null;
    }

    /// The functions named `name` declared directly in `container`.
    fn methodsNamed(self: *const Index, container: usize, name: []const u8, buffer: []usize) []usize {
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
};

const Local = struct {
    name: []const u8,
    container: ?usize,
    /// Its value is from outside the project (a std type, say): calls on it are too.
    is_external: bool = false,
};

/// Walks one function's body in order: noting local variables' types as they're
/// declared, and recording each call with what it calls.
const BodyWalker = struct {
    index: *Index,
    function: usize,
    locals: *std.ArrayList(Local),
    allocator: std.mem.Allocator,

    fn file(self: *const BodyWalker) *const File {
        return &self.index.files.items[self.index.functions.items[self.function].file];
    }

    fn container(self: *const BodyWalker) usize {
        return self.index.functions.items[self.function].container;
    }

    fn text(self: *const BodyWalker, node: c.TSNode) []const u8 {
        return nodeText(self.file().text, node);
    }

    fn walk(self: *BodyWalker, node: c.TSNode) error{OutOfMemory}!void {
        const kind = nodeKind(node);
        // Types declared inside a function aren't indexed: their bodies aren't this
        // function's code.
        if (isContainerDeclaration(kind)) return;
        if (std.mem.eql(u8, kind, "call_expression")) try self.recordCall(node);
        // `if (x) |v|` and `while (x) |v|`: v is what's inside x.
        if (std.mem.eql(u8, kind, "if_statement") or std.mem.eql(u8, kind, "if_expression") or
            std.mem.eql(u8, kind, "while_statement") or std.mem.eql(u8, kind, "while_expression"))
        {
            const condition = c.ts_node_child_by_field_name(node, "condition", 9);
            if (!c.ts_node_is_null(condition)) try self.walk(condition);
            const locals_before = self.locals.items.len;
            if (firstNamedChildOfKind(node, "payload")) |payload| if (firstNamedChildOfKind(payload, "identifier")) |name| {
                try self.locals.append(self.allocator, .{ .name = self.text(name), .container = if (c.ts_node_is_null(condition)) null else self.typeOf(condition, 0) });
            };
            for (0..c.ts_node_named_child_count(node)) |number| {
                const child = c.ts_node_named_child(node, @intCast(number));
                if (!c.ts_node_is_null(condition) and c.ts_node_eq(child, condition)) continue;
                try self.walk(child);
            }
            self.locals.shrinkRetainingCapacity(locals_before);
            return;
        }
        // `switch (v) { .text => |file| ... }`: file is the union's `text` field.
        if (std.mem.eql(u8, kind, "switch_expression") or std.mem.eql(u8, kind, "switch_statement")) {
            const value = c.ts_node_named_child(node, 0);
            try self.walk(value);
            const value_container = self.typeOf(value, 0);
            for (1..c.ts_node_named_child_count(node)) |number| {
                const case = c.ts_node_named_child(node, @intCast(number));
                const locals_before = self.locals.items.len;
                if (value_container) |union_container| if (firstNamedChildOfKind(case, "payload")) |payload| if (firstNamedChildOfKind(payload, "identifier")) |name| {
                    const tag = c.ts_node_named_child(case, 0);
                    const member = c.ts_node_child_by_field_name(tag, "member", 6);
                    const tag_name = self.text(if (c.ts_node_is_null(member)) tag else member);
                    try self.locals.append(self.allocator, .{ .name = self.text(name), .container = self.index.containerNamed(self.index.fieldType(union_container, tag_name), union_container) });
                };
                try self.walk(case);
                self.locals.shrinkRetainingCapacity(locals_before);
            }
            return;
        }
        for (0..c.ts_node_named_child_count(node)) |number| try self.walk(c.ts_node_named_child(node, @intCast(number)));
        if (std.mem.eql(u8, kind, "variable_declaration")) try self.noteLocal(node);
    }

    /// A local variable: its declared type, or the type of what it's set to.
    fn noteLocal(self: *BodyWalker, node: c.TSNode) !void {
        const name_node = firstNamedChildOfKind(node, "identifier") orelse return;
        const declared = c.ts_node_child_by_field_name(node, "type", 4);
        if (!c.ts_node_is_null(declared)) {
            const local_container = self.index.containerNamed(typeName(self.file().text, declared), self.container());
            return self.locals.append(self.allocator, .{ .name = self.text(name_node), .container = local_container, .is_external = local_container == null });
        }
        const value = lastNamedChild(node) orelse return;
        if (c.ts_node_eq(value, name_node)) return;
        try self.locals.append(self.allocator, .{ .name = self.text(name_node), .container = self.typeOf(value, 0), .is_external = self.isExternalValue(value, 0) });
    }

    /// The container an expression's value is (or is: `Editor` in `Editor.init()`).
    fn typeOf(self: *BodyWalker, node: c.TSNode, depth: usize) ?usize {
        if (depth > 16) return null;
        const kind = nodeKind(node);
        if (std.mem.eql(u8, kind, "identifier")) {
            const name = self.text(node);
            var local_number = self.locals.items.len;
            while (local_number > 0) {
                local_number -= 1;
                const local = self.locals.items[local_number];
                if (std.mem.eql(u8, local.name, name)) return local.container;
            }
            for (self.index.functions.items[self.function].parameters) |parameter| {
                if (std.mem.eql(u8, parameter.name, name)) return self.index.containerNamed(parameter.type_name, self.container());
            }
            // `text_view_module` from `const text_view_module = @import("text_view.zig")`.
            if (self.file().imports.get(name)) |imported| {
                if (std.mem.endsWith(u8, imported, ".zig")) return self.index.fileContainer(imported, self.index.functions.items[self.function].file);
            }
            return self.index.containerNamed(name, self.container());
        }
        if (std.mem.eql(u8, kind, "field_expression")) {
            const object = c.ts_node_child_by_field_name(node, "object", 6);
            const member = c.ts_node_child_by_field_name(node, "member", 6);
            if (c.ts_node_is_null(object) or c.ts_node_is_null(member)) return null;
            const member_name = self.text(member);
            if (self.typeOf(object, depth + 1)) |object_container| {
                if (self.index.fieldType(object_container, member_name)) |field_type| return self.index.containerNamed(field_type, object_container);
                // A type declared inside it (Outer.Inner).
                const nested = self.index.containers_by_name.get(member_name) orelse return null;
                for (nested.items) |candidate| {
                    if (self.index.containers.items[candidate].parent == object_container) return candidate;
                }
                return null;
            }
            if (self.isExternal(object)) return null;
            // module.Type.
            return self.index.containerNamed(member_name, self.container());
        }
        if (std.mem.eql(u8, kind, "call_expression")) {
            var buffer: [max_ambiguous_targets]usize = undefined;
            const targets, const resolution = self.resolve(c.ts_node_child_by_field_name(node, "function", 8), &buffer, depth + 1);
            if (targets.len != 1 or resolution == .ambiguous) return null;
            const called = self.index.functions.items[targets[0]];
            return self.index.containerNamed(called.return_type, called.container);
        }
        // `x orelse y`, `x catch y`: x's (unwrapped).
        if (std.mem.eql(u8, kind, "binary_expression")) {
            const operator = c.ts_node_child(node, 1);
            const operator_kind = if (c.ts_node_is_null(operator)) "" else nodeKind(operator);
            if (!std.mem.eql(u8, operator_kind, "orelse") and !std.mem.eql(u8, operator_kind, "catch")) return null;
            const left = c.ts_node_child_by_field_name(node, "left", 4);
            return if (c.ts_node_is_null(left)) null else self.typeOf(left, depth + 1);
        }
        // try x, &x, (x), comptime x, x.*, x.?: the value inside (anything wrapping a
        // single value).
        if (std.mem.eql(u8, kind, "try_expression") or std.mem.eql(u8, kind, "unary_expression") or
            std.mem.eql(u8, kind, "parenthesized_expression") or std.mem.eql(u8, kind, "comptime_expression") or
            c.ts_node_named_child_count(node) == 1)
        {
            const inner = lastNamedChild(node) orelse return null;
            return self.typeOf(inner, depth + 1);
        }
        return null;
    }

    /// Whether an expression starts from a module outside the project (std, builtin).
    fn isExternal(self: *const BodyWalker, node: c.TSNode) bool {
        var root = node;
        while (std.mem.eql(u8, nodeKind(root), "field_expression")) {
            const object = c.ts_node_child_by_field_name(root, "object", 6);
            if (c.ts_node_is_null(object)) break;
            root = object;
        }
        if (!std.mem.eql(u8, nodeKind(root), "identifier")) return false;
        const imported = self.file().imports.get(self.text(root)) orelse return false;
        return std.mem.eql(u8, imported, "std") or std.mem.eql(u8, imported, "builtin");
    }

    /// Whether a value is from outside the project: a variable or field declared with a
    /// type that isn't the project's (`items: std.ArrayList(u8)`), or what a call to
    /// something outside it returns. Calls on it are outside the project too.
    fn isExternalValue(self: *BodyWalker, node: c.TSNode, depth: usize) bool {
        if (depth > 16) return false;
        const kind = nodeKind(node);
        if (std.mem.eql(u8, kind, "identifier")) {
            const name = self.text(node);
            var local_number = self.locals.items.len;
            while (local_number > 0) {
                local_number -= 1;
                const local = self.locals.items[local_number];
                if (std.mem.eql(u8, local.name, name)) return local.is_external;
            }
            for (self.index.functions.items[self.function].parameters) |parameter| {
                if (std.mem.eql(u8, parameter.name, name)) return self.index.isOutsideType(parameter, self.container());
            }
            return self.isExternal(node);
        }
        if (std.mem.eql(u8, kind, "field_expression")) {
            const object = c.ts_node_child_by_field_name(node, "object", 6);
            const member = c.ts_node_child_by_field_name(node, "member", 6);
            if (c.ts_node_is_null(object) or c.ts_node_is_null(member)) return false;
            if (self.typeOf(object, depth + 1)) |object_container| {
                const field = self.index.fieldNamed(object_container, self.text(member)) orelse return false;
                return self.index.isOutsideType(field, object_container);
            }
            return self.isExternalValue(object, depth + 1);
        }
        if (std.mem.eql(u8, kind, "call_expression")) {
            var buffer: [max_ambiguous_targets]usize = undefined;
            _, const resolution = self.resolve(c.ts_node_child_by_field_name(node, "function", 8), &buffer, depth + 1);
            return resolution == .external;
        }
        if (std.mem.eql(u8, kind, "try_expression") or std.mem.eql(u8, kind, "unary_expression") or
            std.mem.eql(u8, kind, "parenthesized_expression") or std.mem.eql(u8, kind, "binary_expression"))
        {
            const inner = if (std.mem.eql(u8, kind, "binary_expression")) c.ts_node_child_by_field_name(node, "left", 4) else lastNamedChild(node) orelse return false;
            return !c.ts_node_is_null(inner) and self.isExternalValue(inner, depth + 1);
        }
        return false;
    }

    /// The functions a called expression means, and how sure that is.
    fn resolve(self: *BodyWalker, function_node: c.TSNode, buffer: []usize, depth: usize) struct { []const usize, Resolution } {
        if (c.ts_node_is_null(function_node)) return .{ buffer[0..0], .unknown };
        const kind = nodeKind(function_node);
        // `!foo(x)` reads as a call of `!foo`: it's foo.
        if (std.mem.eql(u8, kind, "error_union_type") or std.mem.eql(u8, kind, "unary_expression")) {
            const inner = lastNamedChild(function_node) orelse return .{ buffer[0..0], .unknown };
            return self.resolve(inner, buffer, depth + 1);
        }
        if (std.mem.eql(u8, kind, "identifier")) {
            const name = self.text(function_node);
            // The enclosing type's (or an outer one's, up to the file's).
            var scope: ?usize = self.container();
            while (scope) |current| : (scope = self.index.containers.items[current].parent) {
                const found = self.index.methodsNamed(current, name, buffer);
                if (found.len > 0) return .{ found[0..1], .typed };
            }
            return self.byName(name, buffer);
        }
        if (std.mem.eql(u8, kind, "field_expression")) {
            const object = c.ts_node_child_by_field_name(function_node, "object", 6);
            const member = c.ts_node_child_by_field_name(function_node, "member", 6);
            if (c.ts_node_is_null(member)) return .{ buffer[0..0], .unknown };
            const name = self.text(member);
            // `.init(...)` with no object: a function of the type it's being given to
            // (`var list: List = .init(...)`).
            if (c.ts_node_is_null(object)) {
                const declared_container = self.declaredTypeAround(function_node) orelse return .{ buffer[0..0], .external };
                const found = self.index.methodsNamed(declared_container, name, buffer);
                return if (found.len == 0) .{ buffer[0..0], .unknown } else .{ found[0..1], .typed };
            }
            if (self.typeOf(object, depth)) |object_container| {
                const found = self.index.methodsNamed(object_container, name, buffer);
                // Not a method of the type: a field holding a function, most likely.
                if (found.len == 0) return .{ buffer[0..0], .unknown };
                return .{ found[0..1], .typed };
            }
            if (self.isExternal(object) or self.isExternalValue(object, depth)) return .{ buffer[0..0], .external };
            return self.byName(name, buffer);
        }
        return .{ buffer[0..0], .unknown };
    }

    /// The declared type of the variable a value is being given to, if it's one of the
    /// project's: for `var x: T = .init()` it's T. (Outside the project: null.)
    fn declaredTypeAround(self: *const BodyWalker, node: c.TSNode) ?usize {
        var parent = c.ts_node_parent(node);
        var steps: usize = 0;
        while (!c.ts_node_is_null(parent) and steps < 4) : ({
            parent = c.ts_node_parent(parent);
            steps += 1;
        }) {
            if (!std.mem.eql(u8, nodeKind(parent), "variable_declaration")) continue;
            const declared = c.ts_node_child_by_field_name(parent, "type", 4);
            if (c.ts_node_is_null(declared)) return null;
            return self.index.containerNamed(typeName(self.file().text, declared), self.container());
        }
        return null;
    }

    /// Every function with the name: one is it; a few are kept as maybes.
    fn byName(self: *const BodyWalker, name: []const u8, buffer: []usize) struct { []const usize, Resolution } {
        const candidates = self.index.functions_by_name.get(name) orelse return .{ buffer[0..0], .external };
        if (candidates.items.len == 1) {
            buffer[0] = candidates.items[0];
            return .{ buffer[0..1], .unique_name };
        }
        if (candidates.items.len > buffer.len) return .{ buffer[0..0], .unknown };
        @memcpy(buffer[0..candidates.items.len], candidates.items);
        return .{ buffer[0..candidates.items.len], .ambiguous };
    }

    fn recordCall(self: *BodyWalker, node: c.TSNode) !void {
        const function_node = c.ts_node_child_by_field_name(node, "function", 8);
        if (c.ts_node_is_null(function_node)) return;
        if (self.isExternal(function_node)) return;
        var buffer: [max_ambiguous_targets]usize = undefined;
        const targets, const resolution = self.resolve(function_node, &buffer, 0);
        if (resolution == .external) return;
        const memory = self.index.arena.allocator();
        try self.index.calls.append(memory, .{
            .line = c.ts_node_start_point(function_node).row,
            .text = self.text(function_node),
            .targets = try memory.dupe(usize, targets),
            .resolution = resolution,
        });
    }
};

// ---- Reading the tree ----

fn nodeKind(node: c.TSNode) []const u8 {
    return std.mem.span(c.ts_node_type(node));
}

fn nodeText(text: []const u8, node: c.TSNode) []const u8 {
    const start = @min(c.ts_node_start_byte(node), text.len);
    const end = @min(c.ts_node_end_byte(node), text.len);
    return text[start..end];
}

fn isContainerDeclaration(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "struct_declaration") or std.mem.eql(u8, kind, "union_declaration") or
        std.mem.eql(u8, kind, "enum_declaration") or std.mem.eql(u8, kind, "opaque_declaration");
}

fn firstNamedChildOfKind(node: c.TSNode, kind: []const u8) ?c.TSNode {
    for (0..c.ts_node_named_child_count(node)) |number| {
        const child = c.ts_node_named_child(node, @intCast(number));
        if (std.mem.eql(u8, nodeKind(child), kind)) return child;
    }
    return null;
}

fn lastNamedChild(node: c.TSNode) ?c.TSNode {
    const count = c.ts_node_named_child_count(node);
    if (count == 0) return null;
    return c.ts_node_named_child(node, count - 1);
}

/// The name of the type a type expression means, with pointers, optionals and error
/// unions taken off: `*TextView`, `?TextView`, `!TextView` and `kit.Font` all give the
/// last name. Slices, arrays and built-in types give none (nothing to call methods on).
fn typeName(text: []const u8, node: c.TSNode) ?[]const u8 {
    if (c.ts_node_is_null(node)) return null;
    const kind = nodeKind(node);
    if (std.mem.eql(u8, kind, "identifier")) return nodeText(text, node);
    if (std.mem.eql(u8, kind, "field_expression")) {
        const member = c.ts_node_child_by_field_name(node, "member", 6);
        return if (c.ts_node_is_null(member)) null else nodeText(text, member);
    }
    if (std.mem.eql(u8, kind, "error_union_type")) {
        const ok = c.ts_node_child_by_field_name(node, "ok", 2);
        if (!c.ts_node_is_null(ok)) return typeName(text, ok);
        return typeName(text, lastNamedChild(node) orelse return null);
    }
    if (std.mem.eql(u8, kind, "pointer_type") or std.mem.eql(u8, kind, "nullable_type") or std.mem.eql(u8, kind, "optional_type")) {
        return typeName(text, lastNamedChild(node) orelse return null);
    }
    return null;
}

/// What an `@import("...")` imports, if the node is one.
fn importOf(text: []const u8, node: c.TSNode) ?[]const u8 {
    if (!std.mem.eql(u8, nodeKind(node), "builtin_function")) return null;
    const name = firstNamedChildOfKind(node, "builtin_identifier") orelse return null;
    if (!std.mem.eql(u8, nodeText(text, name), "@import")) return null;
    const arguments = firstNamedChildOfKind(node, "arguments") orelse return null;
    const string = firstNamedChildOfKind(arguments, "string") orelse return null;
    const content = firstNamedChildOfKind(string, "string_content") orelse return null;
    return nodeText(text, content);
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

/// A file's name without .zig: the name of the struct its top level is.
fn fileStem(path: []const u8) []const u8 {
    const name = fileName(path);
    return if (std.mem.endsWith(u8, name, ".zig")) name[0 .. name.len - 4] else name;
}

test "indexing this project resolves its calls" {
    // Needs the Zig grammar installed (M-x install-grammar); skipped without it.
    const allocator = std.testing.allocator;
    const home = std.mem.span(c.getenv("HOME") orelse return error.SkipZigTest);
    var registry = try grammars.Registry.init(allocator, home);
    defer registry.deinit();
    const grammar = registry.forLanguage(.zig) orelse return error.SkipZigTest;
    const index = try Index.build(allocator, ".", grammar);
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
