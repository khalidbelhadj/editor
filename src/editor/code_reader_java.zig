//! Reading Java for the code index (code_index.zig): a file's classes, interfaces, enums
//! and records (nested ones inside their class), what each extends and implements,
//! their fields with their types, and their methods and constructors with their
//! parameters and return types; then each method's calls, worked out from the types Java
//! writes down.
//!
//!   foo(), this.foo()        a method of the class it's in (or of what it extends)
//!   Validate.notNull(x)      the named class's (a static method)
//!   tag.normalName()         the declared type of the local, parameter or field `tag`
//!   parent().child(0)        what the method before it returns
//!   new Element(tag)         Element's constructor
//!   Node::remove, this::add  method references are calls too
//!   super.foo(), super(x)    the superclass's method, its constructor
//!   name.trim()              a String's: outside the project, left out
//!
//! A local's type is the one it's declared with (`var` takes the type of what it's set
//! to); so are a for-each's, a catch's, a try-with-resources' and an `instanceof`'s.
//! Calls inside a lambda, or inside an anonymous class's methods, are the enclosing
//! method's calls (they run as part of it, as far as reading the code goes); inside an
//! anonymous `new NodeVisitor() { ... }`, `this` is a NodeVisitor.
//!
//! Overloads (`text()`, `text(String)`, `select(String)`, `select(Evaluator)`) are told
//! apart by how many arguments the call has, then by what's passed (a string, a number,
//! one of the project's types); ones still left are all kept, as maybes.
//!
//! A class a file imports from outside the project (`import org.w3c.dom.Document`) is
//! outside it there, even where the project has its own class by that name.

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
const isKind = code_index.isKind;
const fieldNode = code_index.fieldNode;
const firstNamedChildOfKind = code_index.firstNamedChildOfKind;
const lastNamedChild = code_index.lastNamedChild;

pub const reader: code_index.Reader = .{
    .language = .java,
    .extensions = &.{".java"},
    .file_is_a_type = false,
    .readDeclarations = readDeclarations,
    .readBody = readBody,
};

// ---- First pass: declarations ----

fn readDeclarations(declarations: *Declarations, root: c.TSNode) error{OutOfMemory}!void {
    for (0..c.ts_node_named_child_count(root)) |number| {
        const child = c.ts_node_named_child(root, @intCast(number));
        if (isKind(child, "package_declaration")) {
            // package org.jsoup.nodes;
            if (firstNamedChildOfKind(child, "scoped_identifier") orelse firstNamedChildOfKind(child, "identifier")) |name| {
                try declarations.setPackage(declarations.textOf(name));
            }
        } else if (isKind(child, "import_declaration")) {
            try readImport(declarations, child);
        } else {
            try readTypeDeclaration(declarations, child, declarations.fileContainer());
        }
    }
}

/// `import org.w3c.dom.Document;`: `Document` stands for that class in this file. Static
/// imports and `.*` ones don't name a class, and are left alone.
fn readImport(declarations: *Declarations, node: c.TSNode) !void {
    if (firstNamedChildOfKind(node, "asterisk") != null) return;
    for (0..c.ts_node_child_count(node)) |number| {
        if (isKind(c.ts_node_child(node, @intCast(number)), "static")) return;
    }
    const full_name_node = firstNamedChildOfKind(node, "scoped_identifier") orelse return;
    const full_name = declarations.textOf(full_name_node);
    const simple_name = full_name[if (std.mem.lastIndexOfScalar(u8, full_name, '.')) |dot| dot + 1 else 0..];
    try declarations.addImport(simple_name, .{ .qualified = full_name });
}

/// A class, interface, enum, record or annotation type, declared in `parent` (the file,
/// or the class it's nested in): its supertypes, fields, methods and nested types.
fn readTypeDeclaration(declarations: *Declarations, node: c.TSNode, parent: usize) error{OutOfMemory}!void {
    const kind: code_index.Container.Kind = if (isKind(node, "class_declaration"))
        .class
    else if (isKind(node, "interface_declaration") or isKind(node, "annotation_type_declaration"))
        .interface
    else if (isKind(node, "enum_declaration"))
        .@"enum"
    else if (isKind(node, "record_declaration"))
        .record
    else
        return;
    const name_node = fieldNode(node, "name") orelse return;
    const name = declarations.textOf(name_node);
    const container = try declarations.addContainer(name, parent, kind, c.ts_node_start_point(node).row);

    // What it extends and implements: `extends Node`, `implements Iterable<Element>`,
    // an interface's `extends A, B`.
    if (fieldNode(node, "superclass")) |superclass| try addSupertypesIn(declarations, container, superclass);
    if (fieldNode(node, "interfaces")) |interfaces| try addSupertypesIn(declarations, container, interfaces);
    if (firstNamedChildOfKind(node, "extends_interfaces")) |extends| try addSupertypesIn(declarations, container, extends);

    // A record's components are its fields.
    if (isKind(node, "record_declaration")) if (fieldNode(node, "parameters")) |components| {
        for (try readParameters(declarations, components)) |component| try declarations.addField(container, component);
    };

    const body = fieldNode(node, "body") orelse return;
    try readTypeBody(declarations, body, container, name);
}

/// The members of a class's (or interface's, enum's...) body.
fn readTypeBody(declarations: *Declarations, body: c.TSNode, container: usize, type_name: []const u8) error{OutOfMemory}!void {
    for (0..c.ts_node_named_child_count(body)) |number| {
        const member = c.ts_node_named_child(body, @intCast(number));
        const kind = nodeKind(member);
        if (std.mem.eql(u8, kind, "field_declaration") or std.mem.eql(u8, kind, "constant_declaration")) {
            try readFieldDeclaration(declarations, member, container);
        } else if (std.mem.eql(u8, kind, "method_declaration")) {
            const method_name = fieldNode(member, "name") orelse continue;
            try declarations.addFunction(container, .{
                .name = declarations.textOf(method_name),
                .node = member,
                .body = fieldNode(member, "body"),
                .parameters = if (fieldNode(member, "parameters")) |list| try readParameters(declarations, list) else &.{},
                .return_type = if (fieldNode(member, "type")) |returned| typeName(declarations.text(), returned) else null,
            });
        } else if (std.mem.eql(u8, kind, "constructor_declaration") or std.mem.eql(u8, kind, "compact_constructor_declaration")) {
            // Named after its class, and gives one back.
            try declarations.addFunction(container, .{
                .name = type_name,
                .node = member,
                .body = fieldNode(member, "body"),
                .parameters = if (fieldNode(member, "parameters")) |list| try readParameters(declarations, list) else &.{},
                .return_type = type_name,
            });
        } else if (std.mem.eql(u8, kind, "enum_constant")) {
            // Each constant is a field holding one of the enum.
            const constant_name = fieldNode(member, "name") orelse continue;
            try declarations.addField(container, .{ .name = declarations.textOf(constant_name), .type_name = type_name, .has_type = true, .type_text = type_name });
        } else if (std.mem.eql(u8, kind, "enum_body_declarations")) {
            // An enum's fields and methods, after its constants.
            try readTypeBody(declarations, member, container, type_name);
        } else {
            try readTypeDeclaration(declarations, member, container);
        }
    }
}

/// `private final Tag tag, other = null;`: a field for each name.
fn readFieldDeclaration(declarations: *Declarations, node: c.TSNode, container: usize) !void {
    const type_node = fieldNode(node, "type") orelse return;
    for (0..c.ts_node_named_child_count(node)) |number| {
        const declarator = c.ts_node_named_child(node, @intCast(number));
        if (!isKind(declarator, "variable_declarator")) continue;
        const name = fieldNode(declarator, "name") orelse continue;
        try declarations.addField(container, .{
            .name = declarations.textOf(name),
            .type_name = typeName(declarations.text(), type_node),
            .has_type = true,
            .type_text = declarations.textOf(type_node),
            .default_value = if (fieldNode(declarator, "value")) |value| declarations.textOf(value) else null,
        });
    }
}

/// A method's (or a record's) parameters, with their types: `(String key, Node... nodes)`.
fn readParameters(declarations: *Declarations, list: c.TSNode) ![]const Field {
    var parameters: std.ArrayList(Field) = .empty;
    for (0..c.ts_node_named_child_count(list)) |number| {
        const parameter = c.ts_node_named_child(list, @intCast(number));
        const is_variadic = isKind(parameter, "spread_parameter");
        if (!isKind(parameter, "formal_parameter") and !is_variadic) continue;
        // A spread parameter's name is in its declarator: `Node... nodes`.
        const name = fieldNode(parameter, "name") orelse
            (if (firstNamedChildOfKind(parameter, "variable_declarator")) |declarator| fieldNode(declarator, "name") else null) orelse continue;
        const type_node = fieldNode(parameter, "type") orelse firstTypeChild(parameter);
        try parameters.append(declarations.memory(), .{
            .name = declarations.textOf(name),
            .type_name = if (type_node) |written| typeName(declarations.text(), written) else null,
            .has_type = type_node != null,
            .type_text = if (type_node) |written| declarations.textOf(written) else null,
            .is_variadic = is_variadic,
        });
    }
    return parameters.items;
}

/// Each type named in a `superclass`, `super_interfaces` or `extends_interfaces` node.
fn addSupertypesIn(declarations: *Declarations, container: usize, node: c.TSNode) !void {
    for (0..c.ts_node_named_child_count(node)) |number| {
        const child = c.ts_node_named_child(node, @intCast(number));
        if (isKind(child, "type_list")) {
            try addSupertypesIn(declarations, container, child);
        } else if (typeName(declarations.text(), child)) |name| {
            try declarations.addSupertype(container, name);
        }
    }
}

// ---- Second pass: a method's calls ----

fn readBody(body: *BodyReader, node: c.TSNode) error{OutOfMemory}!void {
    var walker: Walker = .{ .body = body, .this_type = .{ .project = body.container() } };
    try walker.walk(node);
}

/// What a value is, as far as calling methods on it goes: one of the project's types (its
/// container), something from outside the project (a String, a List: calls on it are
/// left out), or not known.
const Value = union(enum) {
    project: usize,
    /// With its type's name, when it's known (`String`, `int`).
    outside: ?[]const u8,
    unknown,
};

/// Walks one method's body in order: noting locals' types as they're declared (and
/// forgetting them at the end of their block), and recording each call with what it
/// calls. Lambdas and anonymous classes are walked as part of it.
const Walker = struct {
    body: *BodyReader,
    /// What `this` is: the method's class, or inside an anonymous class, what it's made
    /// from (`new NodeVisitor() { ... }`).
    this_type: Value,

    fn text(self: *const Walker, node: c.TSNode) []const u8 {
        return self.body.text(node);
    }

    fn index(self: *const Walker) *code_index.Index {
        return self.body.index;
    }

    fn walk(self: *Walker, node: c.TSNode) error{OutOfMemory}!void {
        const kind = nodeKind(node);
        if (std.mem.eql(u8, kind, "method_invocation")) {
            try self.recordMethodCall(node);
        } else if (std.mem.eql(u8, kind, "method_reference")) {
            try self.recordMethodReference(node);
        } else if (std.mem.eql(u8, kind, "explicit_constructor_invocation")) {
            try self.recordConstructorChain(node);
        } else if (std.mem.eql(u8, kind, "object_creation_expression")) {
            return self.walkObjectCreation(node);
        } else if (std.mem.eql(u8, kind, "lambda_expression")) {
            return self.walkLambda(node);
        } else if (std.mem.eql(u8, kind, "method_declaration") or std.mem.eql(u8, kind, "constructor_declaration")) {
            // A method of an anonymous or local class: its parameters are locals.
            const mark = self.body.localsMark();
            defer self.body.dropLocals(mark);
            if (fieldNode(node, "parameters")) |list| try self.addParameterLocals(list);
            if (fieldNode(node, "body")) |method_body| try self.walk(method_body);
            return;
        } else if (std.mem.eql(u8, kind, "local_variable_declaration")) {
            return self.walkLocalDeclaration(node);
        } else if (std.mem.eql(u8, kind, "enhanced_for_statement")) {
            return self.walkForEach(node);
        } else if (std.mem.eql(u8, kind, "catch_clause")) {
            const mark = self.body.localsMark();
            defer self.body.dropLocals(mark);
            if (firstNamedChildOfKind(node, "catch_formal_parameter")) |parameter| {
                const caught = firstNamedChildOfKind(parameter, "catch_type");
                const first_type = if (caught) |types| firstTypeChild(types) else null;
                if (fieldNode(parameter, "name")) |name| try self.addTypedLocal(name, first_type);
            }
            if (fieldNode(node, "body")) |catch_body| try self.walk(catch_body);
            return;
        } else if (std.mem.eql(u8, kind, "resource")) {
            // try (Reader reader = open()): the local lasts to the end of the try, which
            // drops it with its own block's mark (see "block" below).
            if (fieldNode(node, "value")) |value| try self.walk(value);
            if (fieldNode(node, "name")) |name| try self.addTypedLocal(name, fieldNode(node, "type"));
            return;
        } else if (std.mem.eql(u8, kind, "instanceof_expression")) {
            // x instanceof Element el: `el` is an Element from here on in its block.
            if (fieldNode(node, "left")) |left| try self.walk(left);
            if (fieldNode(node, "name")) |name| try self.addTypedLocal(name, fieldNode(node, "right"));
            return;
        }
        // A block (and the statements that open one: for, try) keeps its locals to itself.
        const opens_scope = std.mem.eql(u8, kind, "block") or std.mem.eql(u8, kind, "for_statement") or
            std.mem.eql(u8, kind, "try_with_resources_statement") or std.mem.eql(u8, kind, "switch_block_statement_group");
        const mark = self.body.localsMark();
        defer if (opens_scope) self.body.dropLocals(mark);
        for (0..c.ts_node_named_child_count(node)) |number| try self.walk(c.ts_node_named_child(node, @intCast(number)));
    }

    // ---- Locals ----

    /// `Element el = ..., other;` or `var el = new Element(tag);`: each name, with its
    /// declared type, or for `var`, the type of what it's set to.
    fn walkLocalDeclaration(self: *Walker, node: c.TSNode) !void {
        const type_node = fieldNode(node, "type");
        for (0..c.ts_node_named_child_count(node)) |number| {
            const declarator = c.ts_node_named_child(node, @intCast(number));
            if (!isKind(declarator, "variable_declarator")) continue;
            const value = fieldNode(declarator, "value");
            if (value) |set_to| try self.walk(set_to);
            const name = fieldNode(declarator, "name") orelse continue;
            if (type_node != null and !self.isVar(type_node.?)) {
                try self.addTypedLocal(name, type_node);
            } else {
                try self.addLocalWithValue(name, if (value) |set_to| self.valueOf(set_to, 0) else .unknown);
            }
        }
    }

    /// for (Node child : children): `child` is a Node, inside the loop.
    fn walkForEach(self: *Walker, node: c.TSNode) !void {
        if (fieldNode(node, "value")) |value| try self.walk(value);
        const mark = self.body.localsMark();
        defer self.body.dropLocals(mark);
        if (fieldNode(node, "name")) |name| {
            const type_node = fieldNode(node, "type");
            if (type_node != null and !self.isVar(type_node.?)) try self.addTypedLocal(name, type_node) else try self.addLocalWithValue(name, .unknown);
        }
        if (fieldNode(node, "body")) |loop_body| try self.walk(loop_body);
    }

    /// A lambda's calls are the method's; its parameters are locals inside it, typed if
    /// they're written with types (`(Node node) -> ...`), otherwise not known.
    fn walkLambda(self: *Walker, node: c.TSNode) !void {
        const mark = self.body.localsMark();
        defer self.body.dropLocals(mark);
        if (fieldNode(node, "parameters")) |parameters| {
            if (isKind(parameters, "identifier")) {
                try self.addLocalWithValue(parameters, .unknown);
            } else if (isKind(parameters, "formal_parameters")) {
                try self.addParameterLocals(parameters);
            } else {
                // (a, b): inferred, no types.
                for (0..c.ts_node_named_child_count(parameters)) |number| {
                    const name = c.ts_node_named_child(parameters, @intCast(number));
                    if (isKind(name, "identifier")) try self.addLocalWithValue(name, .unknown);
                }
            }
        }
        if (fieldNode(node, "body")) |lambda_body| try self.walk(lambda_body);
    }

    fn addParameterLocals(self: *Walker, list: c.TSNode) !void {
        for (0..c.ts_node_named_child_count(list)) |number| {
            const parameter = c.ts_node_named_child(list, @intCast(number));
            if (!isKind(parameter, "formal_parameter") and !isKind(parameter, "spread_parameter")) continue;
            const name = fieldNode(parameter, "name") orelse
                (if (firstNamedChildOfKind(parameter, "variable_declarator")) |declarator| fieldNode(declarator, "name") else null) orelse continue;
            try self.addTypedLocal(name, fieldNode(parameter, "type") orelse firstTypeChild(parameter));
        }
    }

    fn addTypedLocal(self: *Walker, name: c.TSNode, type_node: ?c.TSNode) !void {
        const written = type_node orelse return self.addLocalWithValue(name, .unknown);
        try self.addLocalWithValue(name, self.valueOfWrittenType(written));
    }

    fn addLocalWithValue(self: *Walker, name: c.TSNode, value: Value) !void {
        try self.body.addLocal(.{
            .name = self.text(name),
            .container = if (value == .project) value.project else null,
            .is_external = value == .outside,
            .type_name = if (value == .outside) value.outside else null,
        });
    }

    fn isVar(self: *const Walker, type_node: c.TSNode) bool {
        return std.mem.eql(u8, self.text(type_node), "var");
    }

    // ---- What a value is ----

    /// A type, by name as written in the file of `from` (a container), as a value: one
    /// of the project's, or, when it's written but isn't (or the file imports it from
    /// outside), from outside it. A type parameter (`T`) could be anything.
    fn valueOfTypeFrom(self: *const Walker, type_name: ?[]const u8, has_type: bool, from: usize) Value {
        if (type_name) |name| {
            if (isTypeParameter(name)) return .unknown;
            if (self.index().importsFromOutside(self.index().containers.items[from].file, name)) return .{ .outside = name };
            if (self.index().containerNamed(name, from)) |container| return .{ .project = container };
        }
        return if (has_type) .{ .outside = type_name } else .unknown;
    }

    fn valueOfType(self: *const Walker, type_name: ?[]const u8, has_type: bool) Value {
        return self.valueOfTypeFrom(type_name, has_type, self.body.container());
    }

    /// A type as written: a class's name (`Element`, `List<Node>`), or a primitive's
    /// (`int`, `boolean`), kept for telling overloads apart.
    fn valueOfWrittenType(self: *const Walker, type_node: c.TSNode) Value {
        if (typeName(self.body.file().text, type_node)) |name| return self.valueOfType(name, true);
        return .{ .outside = self.text(type_node) };
    }

    fn valueOfField(self: *const Walker, found: Field, declared_in: usize) Value {
        if (found.type_name == null and found.type_text != null) return .{ .outside = found.type_text };
        return self.valueOfTypeFrom(found.type_name, found.has_type, declared_in);
    }

    /// What an expression is.
    fn valueOf(self: *Walker, node: c.TSNode, depth: usize) Value {
        if (depth > 16) return .unknown;
        const kind = nodeKind(node);
        if (std.mem.eql(u8, kind, "identifier")) return self.valueOfName(self.text(node));
        if (std.mem.eql(u8, kind, "this")) return self.this_type;
        if (std.mem.eql(u8, kind, "super")) return self.superType();
        if (std.mem.eql(u8, kind, "field_access")) {
            const object = fieldNode(node, "object") orelse return .unknown;
            const member = fieldNode(node, "field") orelse return .unknown;
            const member_name = self.text(member);
            return switch (self.valueOf(object, depth + 1)) {
                .project => |container| if (self.index().inheritedField(container, member_name)) |found|
                    self.valueOfField(found[0], found[1])
                else if (self.index().nestedContainer(container, member_name)) |nested|
                    .{ .project = nested }
                else
                    .unknown,
                .outside => .{ .outside = null },
                .unknown => .unknown,
            };
        }
        if (std.mem.eql(u8, kind, "method_invocation")) {
            var buffer: [code_index.max_ambiguous_targets]usize = undefined;
            const targets, const resolution = self.resolveMethodCall(node, &buffer, depth + 1);
            if (resolution == .external) return .{ .outside = null };
            if (targets.len == 0) return .unknown;
            // Overloads still in doubt usually return the same type (`attr(String)` and
            // `attr(String, String)` give a String): then that's what this is.
            const first = self.index().functions.items[targets[0]];
            for (targets[1..]) |other| {
                const other_return = self.index().functions.items[other].return_type;
                if (other_return == null or first.return_type == null or !std.mem.eql(u8, other_return.?, first.return_type.?)) return .unknown;
            }
            return self.valueOfTypeFrom(first.return_type, first.return_type != null, first.container);
        }
        if (std.mem.eql(u8, kind, "object_creation_expression") or std.mem.eql(u8, kind, "cast_expression")) {
            const type_node = fieldNode(node, "type") orelse return .unknown;
            return self.valueOfWrittenType(type_node);
        }
        if (std.mem.eql(u8, kind, "parenthesized_expression")) {
            return self.valueOf(lastNamedChild(node) orelse return .unknown, depth + 1);
        }
        if (std.mem.eql(u8, kind, "ternary_expression")) {
            return self.valueOf(fieldNode(node, "consequence") orelse return .unknown, depth + 1);
        }
        // "text", 'c', 1, true, Foo.class: nothing of the project's, but of a type that
        // tells overloads apart.
        if (literalType(kind)) |type_name| return .{ .outside = type_name };
        // a + b, a == b: a String or a number or a boolean; nothing of the project's.
        if (std.mem.eql(u8, kind, "binary_expression")) return .{ .outside = null };
        return .unknown;
    }

    /// A name on its own: a local, a parameter, a field of the class (or of an outer
    /// class, or of what they extend), or a class (`Validate` in `Validate.notNull`). A
    /// capitalised name that's none of these is a class from outside the project
    /// (`Collections`, `String`).
    fn valueOfName(self: *Walker, name: []const u8) Value {
        if (self.body.localNamed(name)) |local| {
            if (local.container) |container| return .{ .project = container };
            return if (local.is_external) .{ .outside = local.type_name } else .unknown;
        }
        if (self.body.parameterNamed(name)) |parameter| return self.valueOfField(parameter, self.body.container());
        var scope: ?usize = self.body.container();
        while (scope) |current| : (scope = self.index().containers.items[current].parent) {
            if (self.index().inheritedField(current, name)) |found| return self.valueOfField(found[0], found[1]);
        }
        if (self.index().containerNamed(name, self.body.container())) |container| return .{ .project = container };
        if (name.len > 0 and std.ascii.isUpper(name[0]) and !isTypeParameter(name)) return .{ .outside = null };
        return .unknown;
    }

    /// What `super` is: the class's superclass, if it's one of the project's.
    fn superType(self: *const Walker) Value {
        const container = switch (self.this_type) {
            .project => |container| container,
            else => return .unknown,
        };
        for (self.index().containers.items[container].supertypes.items) |supertype_name| {
            if (self.index().containerNamed(supertype_name, container)) |supertype| return .{ .project = supertype };
        }
        return if (self.index().containers.items[container].supertypes.items.len > 0) .{ .outside = null } else .unknown;
    }

    // ---- Calls ----

    /// `object.name(arguments)`, or `name(arguments)`.
    fn recordMethodCall(self: *Walker, node: c.TSNode) !void {
        const name = fieldNode(node, "name") orelse return;
        var buffer: [code_index.max_ambiguous_targets]usize = undefined;
        const targets, const resolution = self.resolveMethodCall(node, &buffer, 0);
        // What's called, as written, without its arguments: "tag.normalName".
        const call_text = self.body.file().text[c.ts_node_start_byte(node)..c.ts_node_end_byte(name)];
        try self.body.recordCall(name, call_text, targets, resolution);
    }

    fn resolveMethodCall(self: *Walker, node: c.TSNode, buffer: []usize, depth: usize) struct { []const usize, Resolution } {
        const name = fieldNode(node, "name") orelse return .{ buffer[0..0], .unknown };
        const object = fieldNode(node, "object");
        return self.resolveCall(self.text(name), object, Arguments.of(node), buffer, depth);
    }

    /// The methods `name` means, called on `object` (null: on nothing, so this class's,
    /// an outer class's, or one imported statically) with `arguments` (null: not known,
    /// as for a method reference).
    fn resolveCall(self: *Walker, name: []const u8, object: ?c.TSNode, arguments: ?Arguments, buffer: []usize, depth: usize) struct { []const usize, Resolution } {
        const on = object orelse {
            // This class's, then an outer class's (each with what it extends).
            var scope: ?usize = switch (self.this_type) {
                .project => |container| container,
                else => self.body.container(),
            };
            while (scope) |current| : (scope = self.index().containers.items[current].parent) {
                var overloads: [max_overloads]usize = undefined;
                const found = self.index().inheritedMethods(current, name, &overloads);
                if (found.len > 0) return self.pickOverloads(found, arguments, buffer, depth);
            }
            return self.index().functionsNamed(name, buffer);
        };
        return switch (self.valueOf(on, depth + 1)) {
            .project => |container| {
                var overloads: [max_overloads]usize = undefined;
                const found = self.index().inheritedMethods(container, name, &overloads);
                if (found.len > 0) return self.pickOverloads(found, arguments, buffer, depth);
                // Not the project's: from something it extends from outside (an
                // ArrayList's add), or not known.
                return .{ buffer[0..0], if (self.index().extendsOutside(container)) .external else .unknown };
            },
            .outside => .{ buffer[0..0], .external },
            .unknown => self.index().functionsNamed(name, buffer),
        };
    }


    /// `Node::remove`, `this::visit`, `list::add`, `Element::new`: a call of the method
    /// named after `::`, on the type or value before it.
    fn recordMethodReference(self: *Walker, node: c.TSNode) !void {
        const target = c.ts_node_named_child(node, 0);
        const last = c.ts_node_child(node, c.ts_node_child_count(node) - 1);
        if (c.ts_node_is_null(target) or c.ts_node_is_null(last)) return;
        var buffer: [code_index.max_ambiguous_targets]usize = undefined;
        if (isKind(last, "new")) {
            // Element::new: a constructor.
            const created = self.valueOfType(typeName(self.body.file().text, target), true);
            const targets, const resolution = self.constructorsOf(created, null, &buffer, 0);
            return self.body.recordCall(target, self.text(node), targets, resolution);
        }
        if (!isKind(last, "identifier")) return;
        const targets, const resolution = self.resolveCall(self.text(last), target, null, &buffer, 0);
        try self.body.recordCall(last, self.text(node), targets, resolution);
    }

    /// `new Element(tag)`: Element's constructor (none recorded when it has no constructor
    /// of its own). With a body (`new NodeVisitor() { ... }`), an anonymous class: its
    /// methods' calls are walked as this method's, with `this` being what it's made from.
    fn walkObjectCreation(self: *Walker, node: c.TSNode) !void {
        const type_node = fieldNode(node, "type") orelse return;
        const created = self.valueOfType(typeName(self.body.file().text, type_node), true);
        if (fieldNode(node, "arguments")) |list| try self.walk(list);
        var buffer: [code_index.max_ambiguous_targets]usize = undefined;
        const targets, const resolution = self.constructorsOf(created, Arguments.of(node), &buffer, 0);
        // What's called: "new Element".
        const call_text = self.body.file().text[c.ts_node_start_byte(node)..c.ts_node_end_byte(type_node)];
        if (targets.len > 0) try self.body.recordCall(type_node, call_text, targets, resolution);
        if (firstNamedChildOfKind(node, "class_body")) |anonymous_body| {
            const outer_this = self.this_type;
            self.this_type = created;
            defer self.this_type = outer_this;
            try self.walk(anonymous_body);
        }
    }

    /// `this(...)` or `super(...)` in a constructor: another of the class's constructors,
    /// or its superclass's.
    fn recordConstructorChain(self: *Walker, node: c.TSNode) !void {
        const which = fieldNode(node, "constructor") orelse return;
        const of: Value = if (isKind(which, "super")) self.superType() else self.this_type;
        var buffer: [code_index.max_ambiguous_targets]usize = undefined;
        const targets, const resolution = self.constructorsOf(of, Arguments.of(node), &buffer, 0);
        if (targets.len > 0) try self.body.recordCall(which, self.text(which), targets, resolution);
    }

    fn constructorsOf(self: *Walker, created: Value, arguments: ?Arguments, buffer: []usize, depth: usize) struct { []const usize, Resolution } {
        const container = switch (created) {
            .project => |container| container,
            .outside => return .{ buffer[0..0], .external },
            .unknown => return .{ buffer[0..0], .unknown },
        };
        var overloads: [max_overloads]usize = undefined;
        const found = self.index().methodsNamed(container, self.index().containers.items[container].name, &overloads);
        if (found.len == 0) return .{ buffer[0..0], .external };
        return self.pickOverloads(found, arguments, buffer, depth);
    }

    // ---- Overloads ----

    /// Of the methods a name means (overloads, all of them in `found`), the ones
    /// `arguments` can be passed to: those taking that many, then of those, the ones
    /// whose parameters' types fit what's passed best. One left is it, for sure; a few
    /// are kept as maybes (as many as `buffer` holds, which is what's returned). Without
    /// the arguments (a method reference), or when none fit, all of them.
    fn pickOverloads(self: *Walker, found: []usize, arguments: ?Arguments, buffer: []usize, depth: usize) struct { []const usize, Resolution } {
        const picked, const resolution = self.pickOverloadsIn(found, arguments, depth);
        const kept = @min(picked.len, buffer.len);
        @memcpy(buffer[0..kept], picked[0..kept]);
        return .{ buffer[0..kept], resolution };
    }

    fn pickOverloadsIn(self: *Walker, found: []usize, arguments: ?Arguments, depth: usize) struct { []const usize, Resolution } {
        if (found.len == 1) return .{ found, .typed };
        const passed = arguments orelse return .{ found, .ambiguous };
        // What's passed, as far as it tells overloads apart.
        var passed_values: [max_compared_arguments]Value = undefined;
        const compared_count = @min(passed.count(), max_compared_arguments);
        for (passed_values[0..compared_count], 0..) |*value, number| value.* = self.valueOf(passed.at(number), depth + 1);

        var kept: usize = 0;
        var best_score: usize = 0;
        for (found) |candidate| {
            const parameters = self.index().functions.items[candidate].parameters;
            const is_variadic = parameters.len > 0 and parameters[parameters.len - 1].is_variadic;
            const count = passed.count();
            if (parameters.len != count and !(is_variadic and count + 1 >= parameters.len)) continue;
            // How many arguments certainly fit (none certainly not fitting).
            var score: usize = 0;
            const all_fit = for (passed_values[0..compared_count], 0..) |value, number| {
                const parameter = parameters[@min(number, parameters.len - 1)];
                switch (self.fits(value, parameter, candidate)) {
                    .yes => score += 1,
                    .maybe => {},
                    .no => break false,
                }
            } else true;
            if (!all_fit) continue;
            if (kept == 0 or score > best_score) {
                kept = 0;
                best_score = score;
            } else if (score < best_score) continue;
            found[kept] = candidate;
            kept += 1;
        }
        if (kept == 0) return .{ found, .ambiguous };
        return .{ found[0..kept], if (kept == 1) .typed else .ambiguous };
    }

    /// Whether a value can be passed for a parameter: certainly (the same type, or a
    /// subtype of it), certainly not (a string for one of the project's types, a number
    /// for a string...), or can't tell.
    fn fits(self: *const Walker, value: Value, parameter: Field, function: usize) enum { yes, no, maybe } {
        const parameter_type = parameter.type_name orelse parameter.type_text orelse return .maybe;
        const declared_in = self.index().functions.items[function].container;
        if (isTypeParameter(parameter_type)) return .maybe;
        const parameter_container = if (self.index().importsFromOutside(self.index().containers.items[declared_in].file, parameter_type))
            null
        else
            self.index().containerNamed(parameter_type, declared_in);
        switch (value) {
            .unknown => return .maybe,
            .project => |container| {
                const wanted = parameter_container orelse return if (isPrimitive(parameter_type) or std.mem.eql(u8, parameter_type, "String")) .no else .maybe;
                if (self.index().isSubtypeOf(container, wanted)) return .yes;
                // An interface it implements from outside could still be what's wanted;
                // another of the project's types it doesn't extend isn't.
                return .no;
            },
            .outside => |maybe_name| {
                const name = maybe_name orelse return .maybe;
                if (std.mem.eql(u8, name, parameter_type)) return .yes;
                if (parameter_container != null) return .no;
                const both_known = (isPrimitive(name) or std.mem.eql(u8, name, "String")) and
                    (isPrimitive(parameter_type) or std.mem.eql(u8, parameter_type, "String"));
                // int for long, char for int: widening; String for boolean: not.
                if (both_known) return if (isPrimitive(name) and isPrimitive(parameter_type) and !std.mem.eql(u8, name, "boolean") and !std.mem.eql(u8, parameter_type, "boolean")) .maybe else .no;
                return .maybe;
            },
        }
    }
};

/// How many of a call's arguments are compared with its overloads' parameters.
const max_compared_arguments = 8;

/// The most overloads of one name in one class that are told apart (more are rare).
const max_overloads = 32;

/// A call's arguments: `(a, b)` in `foo(a, b)` or `new Foo(a, b)`.
const Arguments = struct {
    list: ?c.TSNode,

    fn of(call: c.TSNode) Arguments {
        return .{ .list = fieldNode(call, "arguments") };
    }

    fn count(self: Arguments) usize {
        return if (self.list) |list| c.ts_node_named_child_count(list) else 0;
    }

    fn at(self: Arguments, number: usize) c.TSNode {
        return c.ts_node_named_child(self.list.?, @intCast(number));
    }
};

/// The type a literal is: "text" a String, 1 an int, true a boolean...
fn literalType(kind: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, kind, "string_literal") or std.mem.eql(u8, kind, "text_block")) return "String";
    if (std.mem.eql(u8, kind, "character_literal")) return "char";
    if (std.mem.eql(u8, kind, "true") or std.mem.eql(u8, kind, "false")) return "boolean";
    if (std.mem.eql(u8, kind, "decimal_integer_literal") or std.mem.eql(u8, kind, "hex_integer_literal") or
        std.mem.eql(u8, kind, "octal_integer_literal") or std.mem.eql(u8, kind, "binary_integer_literal")) return "int";
    if (std.mem.eql(u8, kind, "decimal_floating_point_literal") or std.mem.eql(u8, kind, "hex_floating_point_literal")) return "double";
    if (std.mem.eql(u8, kind, "class_literal")) return "Class";
    return null;
}

fn isPrimitive(name: []const u8) bool {
    for ([_][]const u8{ "int", "long", "short", "byte", "char", "boolean", "float", "double" }) |primitive| {
        if (std.mem.eql(u8, name, primitive)) return true;
    }
    return false;
}

// ---- Reading Java's tree ----

/// The name of the class a type means, for calling methods on: `Element`, `List<Node>`
/// (List), `Document.OutputSettings` (OutputSettings), `@Nullable Element` (Element).
/// Arrays and primitive types give none (there's nothing of the project's to call).
fn typeName(text: []const u8, node: c.TSNode) ?[]const u8 {
    const kind = nodeKind(node);
    if (std.mem.eql(u8, kind, "type_identifier") or std.mem.eql(u8, kind, "identifier")) return nodeText(text, node);
    if (std.mem.eql(u8, kind, "scoped_type_identifier") or std.mem.eql(u8, kind, "scoped_identifier") or
        std.mem.eql(u8, kind, "field_access") or std.mem.eql(u8, kind, "annotated_type"))
    {
        return typeName(text, lastNamedChild(node) orelse return null);
    }
    if (std.mem.eql(u8, kind, "generic_type")) return typeName(text, c.ts_node_named_child(node, 0));
    // In a `superclass` (extends X) or a `catch_type`: the type in it.
    if (std.mem.eql(u8, kind, "superclass") or std.mem.eql(u8, kind, "catch_type")) {
        return typeName(text, firstTypeChild(node) orelse return null);
    }
    return null;
}

/// The first child of a node that's a type (skipping modifiers and annotations).
fn firstTypeChild(node: c.TSNode) ?c.TSNode {
    for (0..c.ts_node_named_child_count(node)) |number| {
        const child = c.ts_node_named_child(node, @intCast(number));
        const kind = nodeKind(child);
        if (std.mem.endsWith(u8, kind, "type") or std.mem.endsWith(u8, kind, "type_identifier")) return child;
    }
    return null;
}

/// A type parameter's name (`T`, `E`, `K`): one capital letter, maybe with a digit. A
/// value of it could be anything.
fn isTypeParameter(name: []const u8) bool {
    return name.len <= 2 and name.len > 0 and std.ascii.isUpper(name[0]) and (name.len == 1 or std.ascii.isDigit(name[1]));
}

// ---- Tests ----

/// A few small Java files, written to a folder of their own, to index in the test below.
const test_files = [_]struct { path: []const u8, text: []const u8 }{
    .{ .path = "Node.java", .text = 
    \\package org.example;
    \\
    \\public abstract class Node {
    \\    protected Element parentNode;
    \\    public Node parent() { return parentNode; }
    \\    public void remove() { parentNode.removeChild(this); }
    \\    public abstract String nodeName();
    \\    public Node traverse(NodeVisitor visitor) { visitor.head(this, 0); return this; }
    \\}
    \\
    },
    .{ .path = "NodeVisitor.java", .text = 
    \\package org.example;
    \\
    \\public interface NodeVisitor {
    \\    void head(Node node, int depth);
    \\    default void tail(Node node, int depth) {}
    \\}
    \\
    },
    .{ .path = "Tag.java", .text = 
    \\package org.example;
    \\
    \\public class Tag {
    \\    private String name;
    \\    public static Tag valueOf(String name) { return new Tag(); }
    \\    public String getName() { return name; }
    \\}
    \\
    },
    .{ .path = "Element.java", .text = 
    \\package org.example;
    \\
    \\import java.util.ArrayList;
    \\import java.util.List;
    \\
    \\public class Element extends Node {
    \\    private final Tag tag;
    \\    List<Node> childNodes = new ArrayList<>();
    \\
    \\    public Element(Tag tag) { this.tag = tag; }
    \\    public Element(String name) { this(Tag.valueOf(name)); }
    \\
    \\    @Override
    \\    public String nodeName() { return tag.getName(); }
    \\    public String text() { return text(false); }
    \\    public String text(boolean trim) {
    \\        StringBuilder builder = new StringBuilder();
    \\        childNodes.forEach(Node::remove);
    \\        traverse(new NodeVisitor() {
    \\            public void head(Node node, int depth) { node.parent(); }
    \\        });
    \\        childNodes.stream().map(child -> child.parent()).forEach(this::appendTo);
    \\        for (Node child : childNodes) child.remove();
    \\        var other = new Element("p");
    \\        other.text();
    \\        builder.append("x");
    \\        super.remove();
    \\        try (Element held = create()) { held.nodeName(); } catch (RuntimeException error) { error.getMessage(); }
    \\        select("p");
    \\        select(tag);
    \\        return other.nodeName();
    \\    }
    \\    Element select(String query) { return this; }
    \\    Element select(Tag tag) { return this; }
    \\    void appendTo(Node node) {}
    \\    void removeChild(Node node) {}
    \\    static Element create() { return new Element("div"); }
    \\}
    \\
    },
};

test "reading Java: methods, constructors, overloads, method references, lambdas and anonymous classes" {
    const allocator = std.testing.allocator;
    const home = std.mem.span(c.getenv("HOME") orelse return error.SkipZigTest);
    var registry = try @import("grammars.zig").Registry.init(allocator, home);
    defer registry.deinit();
    const grammar = registry.forLanguage(.java) orelse return error.SkipZigTest;

    // The files, in a folder outside any git repository (so it's walked, not asked of git).
    var folder_buffer: [64]u8 = undefined;
    const folder = try std.fmt.bufPrintZ(&folder_buffer, "/tmp/editor-java-reader-{d}", .{c.SDL_GetTicksNS()});
    if (!c.SDL_CreateDirectory(folder.ptr)) return error.SkipZigTest;
    defer {
        for (test_files) |file| {
            var path_buffer: [128]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buffer, "{s}/{s}", .{ folder, file.path }) catch continue;
            _ = c.SDL_RemovePath(path.ptr);
        }
        _ = c.SDL_RemovePath(folder.ptr);
    }
    for (test_files) |file| {
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrintZ(&path_buffer, "{s}/{s}", .{ folder, file.path });
        if (!c.SDL_SaveFile(path.ptr, file.text.ptr, file.text.len)) return error.SkipZigTest;
    }

    const index = try code_index.Index.build(allocator, folder, &.{.{ .reader = &reader, .grammar = grammar }});
    defer index.destroy(allocator);

    // What each call was worked out to call: "Type.name", and how sure (null: not recorded,
    // as it's outside the project).
    const Expected = struct {
        caller: []const u8,
        call: []const u8,
        callee: ?[]const u8,
        resolution: Resolution = .typed,
        targets: usize = 1,
        /// Which overload: its first parameter's type.
        first_parameter: ?[]const u8 = null,
    };
    const expectations = [_]Expected{
        // A field's declared type; a static method; another constructor (this(...)), of
        // which two take one argument: the one taking the Tag Tag.valueOf returns.
        .{ .caller = "Element.nodeName", .call = "tag.getName", .callee = "Tag.getName" },
        .{ .caller = "Element.Element/1", .call = "Tag.valueOf", .callee = "Tag.valueOf" },
        .{ .caller = "Element.Element/1", .call = "this", .callee = "Element.Element", .first_parameter = "Tag" },
        .{ .caller = "Element.create", .call = "new Element", .callee = "Element.Element", .first_parameter = "String" },
        // Overloads, picked by their argument count, then by what's passed.
        .{ .caller = "Element.text/0", .call = "text", .callee = "Element.text" },
        // Method references, a method inherited from the superclass, an anonymous class's
        // method (its parameter typed), a lambda (its parameter not typed: by name).
        .{ .caller = "Element.text/1", .call = "Node::remove", .callee = "Node.remove" },
        .{ .caller = "Element.text/1", .call = "this::appendTo", .callee = "Element.appendTo" },
        .{ .caller = "Element.text/1", .call = "traverse", .callee = "Node.traverse" },
        .{ .caller = "Element.text/1", .call = "node.parent", .callee = "Node.parent" },
        .{ .caller = "Element.text/1", .call = "child.parent", .callee = "Node.parent", .resolution = .unique_name },
        // A for-each's local, `var`, super, try-with-resources.
        .{ .caller = "Element.text/1", .call = "child.remove", .callee = "Node.remove" },
        .{ .caller = "Element.text/1", .call = "other.text", .callee = "Element.text" },
        .{ .caller = "Element.text/1", .call = "super.remove", .callee = "Node.remove" },
        .{ .caller = "Element.text/1", .call = "held.nodeName", .callee = "Element.nodeName" },
        // Outside the project: a List's, a StringBuilder's, an exception's.
        .{ .caller = "Element.text/1", .call = "childNodes.forEach", .callee = null },
        .{ .caller = "Element.text/1", .call = "builder.append", .callee = null },
        .{ .caller = "Element.text/1", .call = "error.getMessage", .callee = null },
        // A field typed as a class of the project; an interface's method.
        .{ .caller = "Node.remove", .call = "parentNode.removeChild", .callee = "Element.removeChild" },
        .{ .caller = "Node.traverse", .call = "visitor.head", .callee = "NodeVisitor.head" },
    };
    for (expectations) |expected| {
        // The call, in whichever function matches (two constructors take one argument).
        var call: ?code_index.Call = null;
        var any_caller = false;
        for (0..index.functions.items.len) |number| {
            if (!isFunction(index, number, expected.caller)) continue;
            any_caller = true;
            for (index.callsOf(number)) |each| {
                if (std.mem.eql(u8, each.text, expected.call)) call = each;
            }
        }
        if (!any_caller) {
            std.debug.print("no function {s}\n", .{expected.caller});
            return error.CallerNotFound;
        }
        const callee = expected.callee orelse {
            if (call != null) std.debug.print("{s} in {s} should be left out\n", .{ expected.call, expected.caller });
            try std.testing.expect(call == null);
            continue;
        };
        const found = call orelse {
            std.debug.print("no call {s} in {s}\n", .{ expected.call, expected.caller });
            return error.CallNotFound;
        };
        std.testing.expectEqual(expected.resolution, found.resolution) catch |err| {
            std.debug.print("{s} in {s}\n", .{ expected.call, expected.caller });
            return err;
        };
        try std.testing.expectEqual(expected.targets, found.targets.len);
        var name_buffer: [64]u8 = undefined;
        const callee_name = try std.fmt.bufPrint(&name_buffer, "{s}.{s}", .{ index.typeNameOf(found.targets[0]).?, index.functions.items[found.targets[0]].name });
        try std.testing.expectEqualStrings(callee, callee_name);
        if (expected.first_parameter) |wanted| try std.testing.expectEqualStrings(wanted, index.functions.items[found.targets[0]].parameters[0].type_text.?);
    }
    // Both calls of select, each to its own overload.
    const text_one = for (0..index.functions.items.len) |number| {
        if (isFunction(index, number, "Element.text/1")) break number;
    } else unreachable;
    var select_parameters: [2][]const u8 = undefined;
    var select_count: usize = 0;
    for (index.callsOf(text_one)) |call| {
        if (!std.mem.eql(u8, call.text, "select")) continue;
        try std.testing.expectEqual(Resolution.typed, call.resolution);
        select_parameters[select_count] = index.functions.items[call.targets[0]].parameters[0].type_text.?;
        select_count += 1;
    }
    try std.testing.expectEqual(2, select_count);
    try std.testing.expectEqualStrings("String", select_parameters[0]);
    try std.testing.expectEqualStrings("Tag", select_parameters[1]);
    // Where a Java project's graph starts, when there's no main: nowhere in particular.
    try std.testing.expectEqual(null, index.findMain());
}

/// Whether function `number` is "Type.name", or with "Type.name/2", the overload taking
/// 2 parameters.
fn isFunction(index: *const code_index.Index, number: usize, wanted: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, wanted, '/');
    const qualified = wanted[0 .. slash orelse wanted.len];
    const parameter_count = if (slash) |at| std.fmt.parseInt(usize, wanted[at + 1 ..], 10) catch null else null;
    const dot = std.mem.indexOfScalar(u8, qualified, '.') orelse return false;
    const function = index.functions.items[number];
    const type_name = index.typeNameOf(number) orelse return false;
    if (!std.mem.eql(u8, type_name, qualified[0..dot]) or !std.mem.eql(u8, function.name, qualified[dot + 1 ..])) return false;
    if (parameter_count) |count| if (function.parameters.len != count) return false;
    return true;
}
