//! Reading Zig for the code index (code_index.zig): a file's structs, unions, enums and
//! opaque types (a file's top level is a struct too), their fields with their types, the
//! functions in them with their parameters and return types, and its `@import`s; then
//! each function's calls, worked out from the types Zig writes down.
//!
//!   self.foo()               a method of the type `self` is (its parameter: self: *Editor)
//!   Editor.init()            the named type's
//!   text_view.setCursor()    the declared type of the parameter or local variable
//!   a.b.c.foo()              each field's declared type, along the chain
//!   foo()                    the enclosing type's (or the file's)
//!   draw.line()              `const draw = @import("draw.zig")`: that file's
//!   std.debug.print()        std's: outside the project, left out
//!
//! A local variable's type is the one it's declared with, or the type the function it's
//! set from returns (`const view = try TextView.init(...)`). `if (x) |v|` and
//! `while (x) |v|` give v x's type; a switch on a union gives each case's payload the
//! type of the union's field it's named after.

const std = @import("std");
const core = @import("core");
const c = core.c;
const code_index = @import("code_index.zig");
const Declarations = code_index.Declarations;
const BodyReader = code_index.BodyReader;
const Field = code_index.Field;
const Resolution = code_index.Resolution;
const nodeKind = code_index.nodeKind;
const nodeText = code_index.nodeText;
const firstNamedChildOfKind = code_index.firstNamedChildOfKind;
const lastNamedChild = code_index.lastNamedChild;

pub const reader: code_index.Reader = .{
    .language = .zig,
    .extensions = &.{".zig"},
    .file_is_a_type = true,
    .readDeclarations = readDeclarations,
    .readBody = readBody,
};

// ---- First pass: declarations ----

fn readDeclarations(declarations: *Declarations, root: c.TSNode) error{OutOfMemory}!void {
    try readContainer(declarations, root, declarations.fileContainer());
}

/// The declarations directly in a container (a file's top level, or a struct's body):
/// nested types (read in turn), fields, functions, and imports.
fn readContainer(declarations: *Declarations, node: c.TSNode, container: usize) error{OutOfMemory}!void {
    const text = declarations.text();
    for (0..c.ts_node_named_child_count(node)) |child_number| {
        const child = c.ts_node_named_child(node, @intCast(child_number));
        const kind = nodeKind(child);
        if (std.mem.eql(u8, kind, "variable_declaration")) {
            const name_node = firstNamedChildOfKind(child, "identifier") orelse continue;
            const name = nodeText(text, name_node);
            for (0..c.ts_node_named_child_count(child)) |part_number| {
                const part = c.ts_node_named_child(child, @intCast(part_number));
                if (isContainerDeclaration(nodeKind(part))) {
                    const declaration_kind = nodeKind(part);
                    const container_kind = std.meta.stringToEnum(code_index.Container.Kind, declaration_kind[0 .. std.mem.indexOfScalar(u8, declaration_kind, '_') orelse declaration_kind.len]) orelse .@"struct";
                    const nested = try declarations.addContainer(name, container, container_kind, c.ts_node_start_point(child).row);
                    try readContainer(declarations, part, nested);
                } else if (importOf(text, part)) |imported| {
                    try declarations.addImport(name, importFor(imported));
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
            try declarations.addField(container, .{
                .name = nodeText(text, name_node),
                .type_name = typeName(text, type_node),
                .has_type = !c.ts_node_is_null(type_node),
                .type_text = if (c.ts_node_is_null(type_node)) null else nodeText(text, type_node),
                .default_value = default_value,
            });
        } else if (std.mem.eql(u8, kind, "function_declaration")) {
            try readFunction(declarations, child, container);
        }
    }
}

fn readFunction(declarations: *Declarations, node: c.TSNode, container: usize) !void {
    const text = declarations.text();
    const name_node = c.ts_node_child_by_field_name(node, "name", 4);
    if (c.ts_node_is_null(name_node)) return;
    var parameters: std.ArrayList(Field) = .empty;
    if (firstNamedChildOfKind(node, "parameters")) |list| {
        for (0..c.ts_node_named_child_count(list)) |number| {
            const parameter = c.ts_node_named_child(list, @intCast(number));
            const parameter_name = c.ts_node_child_by_field_name(parameter, "name", 4);
            if (c.ts_node_is_null(parameter_name)) continue;
            const type_node = c.ts_node_child_by_field_name(parameter, "type", 4);
            try parameters.append(declarations.memory(), .{
                .name = nodeText(text, parameter_name),
                .type_name = typeName(text, type_node),
                .has_type = !c.ts_node_is_null(type_node),
            });
        }
    }
    try declarations.addFunction(container, .{
        .name = nodeText(text, name_node),
        .node = node,
        .body = code_index.fieldNode(node, "body"),
        .parameters = parameters.items,
        .return_type = typeName(text, c.ts_node_child_by_field_name(node, "type", 4)),
    });
}

/// What an `@import("...")` stands for: another of the project's .zig files, std (or
/// builtin), which is outside the project, or a build module the index can't see into.
fn importFor(imported: []const u8) code_index.Import {
    if (std.mem.endsWith(u8, imported, ".zig")) return .{ .project_file = imported };
    if (std.mem.eql(u8, imported, "std") or std.mem.eql(u8, imported, "builtin")) return .outside;
    return .module;
}

// ---- Second pass: a function's calls ----

fn readBody(body: *BodyReader, node: c.TSNode) error{OutOfMemory}!void {
    var walker: Walker = .{ .body = body };
    try walker.walk(node);
}

/// Walks one function's body in order: noting local variables' types as they're
/// declared, and recording each call with what it calls.
const Walker = struct {
    body: *BodyReader,

    fn text(self: *const Walker, node: c.TSNode) []const u8 {
        return self.body.text(node);
    }

    fn index(self: *const Walker) *code_index.Index {
        return self.body.index;
    }

    fn walk(self: *Walker, node: c.TSNode) error{OutOfMemory}!void {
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
            const mark = self.body.localsMark();
            if (firstNamedChildOfKind(node, "payload")) |payload| if (firstNamedChildOfKind(payload, "identifier")) |name| {
                try self.body.addLocal(.{ .name = self.text(name), .container = if (c.ts_node_is_null(condition)) null else self.typeOf(condition, 0) });
            };
            for (0..c.ts_node_named_child_count(node)) |number| {
                const child = c.ts_node_named_child(node, @intCast(number));
                if (!c.ts_node_is_null(condition) and c.ts_node_eq(child, condition)) continue;
                try self.walk(child);
            }
            self.body.dropLocals(mark);
            return;
        }
        // `switch (v) { .text => |file| ... }`: file is the union's `text` field.
        if (std.mem.eql(u8, kind, "switch_expression") or std.mem.eql(u8, kind, "switch_statement")) {
            const value = c.ts_node_named_child(node, 0);
            try self.walk(value);
            const value_container = self.typeOf(value, 0);
            for (1..c.ts_node_named_child_count(node)) |number| {
                const case = c.ts_node_named_child(node, @intCast(number));
                const mark = self.body.localsMark();
                if (value_container) |union_container| if (firstNamedChildOfKind(case, "payload")) |payload| if (firstNamedChildOfKind(payload, "identifier")) |name| {
                    const tag = c.ts_node_named_child(case, 0);
                    const member = c.ts_node_child_by_field_name(tag, "member", 6);
                    const tag_name = self.text(if (c.ts_node_is_null(member)) tag else member);
                    try self.body.addLocal(.{ .name = self.text(name), .container = self.index().containerNamed(self.index().fieldType(union_container, tag_name), union_container) });
                };
                try self.walk(case);
                self.body.dropLocals(mark);
            }
            return;
        }
        for (0..c.ts_node_named_child_count(node)) |number| try self.walk(c.ts_node_named_child(node, @intCast(number)));
        if (std.mem.eql(u8, kind, "variable_declaration")) try self.noteLocal(node);
    }

    /// A local variable: its declared type, or the type of what it's set to.
    fn noteLocal(self: *Walker, node: c.TSNode) !void {
        const name_node = firstNamedChildOfKind(node, "identifier") orelse return;
        const declared = c.ts_node_child_by_field_name(node, "type", 4);
        if (!c.ts_node_is_null(declared)) {
            const local_container = self.index().containerNamed(typeName(self.body.file().text, declared), self.body.container());
            return self.body.addLocal(.{ .name = self.text(name_node), .container = local_container, .is_external = local_container == null });
        }
        const value = lastNamedChild(node) orelse return;
        if (c.ts_node_eq(value, name_node)) return;
        try self.body.addLocal(.{ .name = self.text(name_node), .container = self.typeOf(value, 0), .is_external = self.isExternalValue(value, 0) });
    }

    /// The container an expression's value is (or is: `Editor` in `Editor.init()`).
    fn typeOf(self: *Walker, node: c.TSNode, depth: usize) ?usize {
        if (depth > 16) return null;
        const kind = nodeKind(node);
        if (std.mem.eql(u8, kind, "identifier")) {
            const name = self.text(node);
            if (self.body.localNamed(name)) |local| return local.container;
            if (self.body.parameterNamed(name)) |parameter| return self.index().containerNamed(parameter.type_name, self.body.container());
            // `text_view_module` from `const text_view_module = @import("text_view.zig")`.
            if (self.body.importNamed(name)) |import| switch (import) {
                .project_file => |path| return self.index().fileContainer(path, self.index().functions.items[self.body.function].file),
                .outside, .module, .qualified => {},
            };
            return self.index().containerNamed(name, self.body.container());
        }
        if (std.mem.eql(u8, kind, "field_expression")) {
            const object = c.ts_node_child_by_field_name(node, "object", 6);
            const member = c.ts_node_child_by_field_name(node, "member", 6);
            if (c.ts_node_is_null(object) or c.ts_node_is_null(member)) return null;
            const member_name = self.text(member);
            if (self.typeOf(object, depth + 1)) |object_container| {
                if (self.index().fieldType(object_container, member_name)) |field_type| return self.index().containerNamed(field_type, object_container);
                // A type declared inside it (Outer.Inner).
                return self.index().nestedContainer(object_container, member_name);
            }
            if (self.isExternal(object)) return null;
            // module.Type.
            return self.index().containerNamed(member_name, self.body.container());
        }
        if (std.mem.eql(u8, kind, "call_expression")) {
            var buffer: [code_index.max_ambiguous_targets]usize = undefined;
            const targets, const resolution = self.resolve(c.ts_node_child_by_field_name(node, "function", 8), &buffer, depth + 1);
            if (targets.len != 1 or resolution == .ambiguous) return null;
            return self.index().returnedContainer(targets[0]);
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
    fn isExternal(self: *const Walker, node: c.TSNode) bool {
        var root = node;
        while (std.mem.eql(u8, nodeKind(root), "field_expression")) {
            const object = c.ts_node_child_by_field_name(root, "object", 6);
            if (c.ts_node_is_null(object)) break;
            root = object;
        }
        if (!std.mem.eql(u8, nodeKind(root), "identifier")) return false;
        const import = self.body.importNamed(self.text(root)) orelse return false;
        return import == .outside;
    }

    /// Whether a value is from outside the project: a variable or field declared with a
    /// type that isn't the project's (`items: std.ArrayList(u8)`), or what a call to
    /// something outside it returns. Calls on it are outside the project too.
    fn isExternalValue(self: *Walker, node: c.TSNode, depth: usize) bool {
        if (depth > 16) return false;
        const kind = nodeKind(node);
        if (std.mem.eql(u8, kind, "identifier")) {
            const name = self.text(node);
            if (self.body.localNamed(name)) |local| return local.is_external;
            if (self.body.parameterNamed(name)) |parameter| return self.index().isOutsideType(parameter, self.body.container());
            return self.isExternal(node);
        }
        if (std.mem.eql(u8, kind, "field_expression")) {
            const object = c.ts_node_child_by_field_name(node, "object", 6);
            const member = c.ts_node_child_by_field_name(node, "member", 6);
            if (c.ts_node_is_null(object) or c.ts_node_is_null(member)) return false;
            if (self.typeOf(object, depth + 1)) |object_container| {
                const found = self.index().fieldNamed(object_container, self.text(member)) orelse return false;
                return self.index().isOutsideType(found, object_container);
            }
            return self.isExternalValue(object, depth + 1);
        }
        if (std.mem.eql(u8, kind, "call_expression")) {
            var buffer: [code_index.max_ambiguous_targets]usize = undefined;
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
    fn resolve(self: *Walker, function_node: c.TSNode, buffer: []usize, depth: usize) struct { []const usize, Resolution } {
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
            var scope: ?usize = self.body.container();
            while (scope) |current| : (scope = self.index().containers.items[current].parent) {
                const found = self.index().methodsNamed(current, name, buffer);
                if (found.len > 0) return .{ found[0..1], .typed };
            }
            return self.index().functionsNamed(name, buffer);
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
                const found = self.index().methodsNamed(declared_container, name, buffer);
                return if (found.len == 0) .{ buffer[0..0], .unknown } else .{ found[0..1], .typed };
            }
            if (self.typeOf(object, depth)) |object_container| {
                const found = self.index().methodsNamed(object_container, name, buffer);
                // Not a method of the type: a field holding a function, most likely.
                if (found.len == 0) return .{ buffer[0..0], .unknown };
                return .{ found[0..1], .typed };
            }
            if (self.isExternal(object) or self.isExternalValue(object, depth)) return .{ buffer[0..0], .external };
            return self.index().functionsNamed(name, buffer);
        }
        return .{ buffer[0..0], .unknown };
    }

    /// The declared type of the variable a value is being given to, if it's one of the
    /// project's: for `var x: T = .init()` it's T. (Outside the project: null.)
    fn declaredTypeAround(self: *const Walker, node: c.TSNode) ?usize {
        var parent = c.ts_node_parent(node);
        var steps: usize = 0;
        while (!c.ts_node_is_null(parent) and steps < 4) : ({
            parent = c.ts_node_parent(parent);
            steps += 1;
        }) {
            if (!std.mem.eql(u8, nodeKind(parent), "variable_declaration")) continue;
            const declared = c.ts_node_child_by_field_name(parent, "type", 4);
            if (c.ts_node_is_null(declared)) return null;
            return self.index().containerNamed(typeName(self.body.file().text, declared), self.body.container());
        }
        return null;
    }

    fn recordCall(self: *Walker, node: c.TSNode) !void {
        const function_node = c.ts_node_child_by_field_name(node, "function", 8);
        if (c.ts_node_is_null(function_node)) return;
        if (self.isExternal(function_node)) return;
        var buffer: [code_index.max_ambiguous_targets]usize = undefined;
        const targets, const resolution = self.resolve(function_node, &buffer, 0);
        try self.body.recordCall(function_node, self.text(function_node), targets, resolution);
    }
};

// ---- Reading Zig's tree ----

fn isContainerDeclaration(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "struct_declaration") or std.mem.eql(u8, kind, "union_declaration") or
        std.mem.eql(u8, kind, "enum_declaration") or std.mem.eql(u8, kind, "opaque_declaration");
}

/// The name of the type a type expression means, with pointers, optionals and error
/// unions taken off: `*TextView`, `?TextView`, `!TextView` and `core.Font` all give the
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
