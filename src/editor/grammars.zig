//! tree-sitter grammars: one per language, built into the editor. Their sources are in
//! vendor/grammars (listed, with where they're from, in vendor/grammars/list.zig);
//! build.zig compiles them in and embeds each one's highlighting query.
//!
//! A grammar is loaded the first time a file in its language opens (`language_grammars`
//! says which grammar each language uses).
//!
//! Each language also has a query of the editor's own saying where names are defined and
//! which nodes open a scope, for M-. (see definitions.zig). They're written here rather
//! than taken from the grammars, whose tags.scm and locals.scm differ in what they mark.

const std = @import("std");
const core = @import("core");
const c = core.c;
const syntax = @import("syntax.zig");
const TokenKind = syntax.TokenKind;
const Pattern = @import("pattern.zig").Pattern;
const vendored = @import("vendored_grammars");

/// How the editor reads a grammar's highlighting query, when that's not the usual way.
pub const GrammarOptions = struct {
    /// The grammar's name, as in vendor/grammars/list.zig.
    name: []const u8,
    /// Grammars whose highlighting query this one's adds to (C++'s adds to C's), read
    /// before it.
    inherits: []const []const u8 = &.{},
    /// When several patterns colour the same text, which one wins. Most queries put
    /// general patterns first and specific ones after, for the later one to win; a few
    /// (like JSON's) are written the other way round, for the first one to win.
    first_pattern_wins: bool = false,
};

/// The grammars that aren't read the usual way.
const grammar_options = [_]GrammarOptions{
    .{ .name = "cpp", .inherits = &.{"c"} },
    // Its keys are matched before strings in general, so the first match must win.
    .{ .name = "json", .first_pattern_wins = true },
    // TypeScript's highlighting adds to JavaScript's.
    .{ .name = "typescript", .inherits = &.{"javascript"} },
    .{ .name = "tsx", .inherits = &.{"javascript"} },
};

fn optionsFor(name: []const u8) GrammarOptions {
    for (grammar_options) |options| {
        if (std.mem.eql(u8, options.name, name)) return options;
    }
    return .{ .name = name };
}

/// Which grammar colours each language, and patterns to add after the grammar's own
/// (later patterns win): the editor's own touches, or a dialect's extra words.
pub const LanguageGrammar = struct {
    language: syntax.Language,
    grammar: []const u8,
    extra_highlights: []const u8 = "",
    /// Where names are defined, and the scopes they're seen in (see definitions.zig):
    ///
    ///   (function_declaration name: (identifier) @name) @definition.function
    ///   (block) @scope.local
    ///
    /// @name is the name, @definition.<kind> what it names (kinds: definitions.Kind).
    /// @scope opens a scope whose definitions anyone can reach (a file, a struct, a
    /// class); @scope.local one whose definitions only it sees (a function, a block).
    definitions: []const u8 = "",
};

pub const language_grammars = [_]LanguageGrammar{
    .{
        .language = .zig,
        .grammar = "zig",
        // The name after `const` / `var`, like `std` in `const std = ...`.
        .extra_highlights = "(variable_declaration (identifier) @variable.declaration)\n",
        .definitions = zig_definitions,
    },
    .{ .language = .shell, .grammar = "bash", .definitions = shell_definitions },
    .{ .language = .c, .grammar = "c", .definitions = c_definitions },
    .{ .language = .cpp, .grammar = "cpp", .definitions = cpp_definitions },
    // Metal is C++ with a few GPU words: what a function is (kernel, vertex, fragment),
    // which memory a pointer points into, the vector and matrix types, and [[attributes]].
    .{ .language = .metal, .grammar = "cpp", .extra_highlights = metal_highlights, .definitions = cpp_definitions },
    .{ .language = .json, .grammar = "json", .definitions = json_definitions },
    .{ .language = .python, .grammar = "python", .definitions = python_definitions },
    .{ .language = .markdown, .grammar = "markdown", .definitions = markdown_definitions },
    .{ .language = .javascript, .grammar = "javascript", .extra_highlights = jsx_highlights, .definitions = javascript_definitions },
    .{ .language = .typescript, .grammar = "typescript", .definitions = typescript_definitions },
    .{ .language = .tsx, .grammar = "tsx", .extra_highlights = jsx_highlights, .definitions = typescript_definitions },
    .{ .language = .html, .grammar = "html" },
    .{ .language = .css, .grammar = "css" },
    .{ .language = .java, .grammar = "java", .extra_highlights = java_highlights, .definitions = java_definitions },
};

// Java's own highlighting names classes, interfaces and enums where they're declared;
// these add the newer declarations it leaves out: records, and annotation types.
const java_highlights =
    \\(record_declaration name: (identifier) @type)
    \\(annotation_type_declaration name: (identifier) @type)
    \\
;

// Java's definitions: classes, interfaces, enums, records and annotation types; their
// methods and constructors, fields and enum constants; and in a method, its parameters
// and local variables (a lambda's and a catch's too). An import names a class defined
// elsewhere, by the last part of its name (`Element` in `org.jsoup.nodes.Element`).
//
// A class body is a scope anyone can reach (`Element.text` from outside); a method, a
// lambda and a block keep their locals to themselves.
const java_definitions =
    \\(program) @scope
    \\(class_body) @scope
    \\(interface_body) @scope
    \\(enum_body) @scope
    \\(annotation_type_body) @scope
    \\(method_declaration) @scope.local
    \\(constructor_declaration) @scope.local
    \\(compact_constructor_declaration) @scope.local
    \\(lambda_expression) @scope.local
    \\(block) @scope.local
    \\(for_statement) @scope.local
    \\(enhanced_for_statement) @scope.local
    \\(catch_clause) @scope.local
    \\(try_with_resources_statement) @scope.local
    \\(class_declaration name: (identifier) @name) @definition.type
    \\(interface_declaration name: (identifier) @name) @definition.type
    \\(enum_declaration name: (identifier) @name) @definition.type
    \\(record_declaration name: (identifier) @name) @definition.type
    \\(annotation_type_declaration name: (identifier) @name) @definition.type
    \\(method_declaration name: (identifier) @name) @definition.function
    \\(constructor_declaration name: (identifier) @name) @definition.function
    \\(annotation_type_element_declaration name: (identifier) @name) @definition.function
    \\(field_declaration declarator: (variable_declarator name: (identifier) @name)) @definition.field
    \\; An interface's fields are constants (implicitly static final).
    \\(constant_declaration declarator: (variable_declarator name: (identifier) @name)) @definition.constant
    \\(enum_constant name: (identifier) @name) @definition.constant
    \\(local_variable_declaration declarator: (variable_declarator name: (identifier) @name)) @definition.variable
    \\(enhanced_for_statement name: (identifier) @name) @definition.variable
    \\(catch_formal_parameter name: (identifier) @name) @definition.variable
    \\(resource name: (identifier) @name) @definition.variable
    \\(formal_parameter name: (identifier) @name) @definition.parameter
    \\(spread_parameter (variable_declarator name: (identifier) @name)) @definition.parameter
    \\(lambda_expression parameters: (identifier) @name) @definition.parameter
    \\(inferred_parameters (identifier) @name) @definition.parameter
    \\(import_declaration (scoped_identifier name: (identifier) @name)) @definition.import
    \\
;

// JavaScript's definitions: functions (a function kept in a const counts), classes,
// methods, variables and parameters. Imports name things defined elsewhere.
const javascript_definitions =
    \\(program) @scope
    \\(class_body) @scope
    \\(statement_block) @scope.local
    \\(function_declaration) @scope.local
    \\(generator_function_declaration) @scope.local
    \\(function_expression) @scope.local
    \\(arrow_function) @scope.local
    \\(method_definition) @scope.local
    \\(for_statement) @scope.local
    \\(for_in_statement) @scope.local
    \\(catch_clause) @scope.local
    \\(function_declaration name: (identifier) @name) @definition.function
    \\(generator_function_declaration name: (identifier) @name) @definition.function
    \\(method_definition name: (property_identifier) @name) @definition.function
    \\; A function kept in a const is a function (it wins over the plain variable below).
    \\(variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)]) @definition.function
    \\(variable_declarator name: (identifier) @name) @definition.variable
    \\(catch_clause parameter: (identifier) @name) @definition.variable
    \\(import_specifier name: (identifier) @name) @definition.import
    \\(import_clause (identifier) @name) @definition.import
    \\(class_declaration name: (identifier) @name) @definition.type
    \\(field_definition property: (property_identifier) @name) @definition.field
    \\(formal_parameters (identifier) @name) @definition.parameter
    \\(formal_parameters (assignment_pattern left: (identifier) @name)) @definition.parameter
    \\(arrow_function parameter: (identifier) @name) @definition.parameter
    \\
;

// TypeScript's (and TSX's): JavaScript's, with its own declarations (interfaces, type
// aliases, enums, fields) and parameters written the TypeScript way.
const typescript_definitions =
    \\(program) @scope
    \\(class_body) @scope
    \\(statement_block) @scope.local
    \\(function_declaration) @scope.local
    \\(generator_function_declaration) @scope.local
    \\(function_expression) @scope.local
    \\(arrow_function) @scope.local
    \\(method_definition) @scope.local
    \\(for_statement) @scope.local
    \\(for_in_statement) @scope.local
    \\(catch_clause) @scope.local
    \\(interface_body) @scope
    \\(function_declaration name: (identifier) @name) @definition.function
    \\(generator_function_declaration name: (identifier) @name) @definition.function
    \\(method_definition name: (property_identifier) @name) @definition.function
    \\; A function kept in a const is a function (it wins over the plain variable below).
    \\(variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)]) @definition.function
    \\(variable_declarator name: (identifier) @name) @definition.variable
    \\(catch_clause parameter: (identifier) @name) @definition.variable
    \\(import_specifier name: (identifier) @name) @definition.import
    \\(import_clause (identifier) @name) @definition.import
    \\; Its classes, interfaces and type aliases are named by a type_identifier.
    \\(class_declaration name: (type_identifier) @name) @definition.type
    \\(abstract_class_declaration name: (type_identifier) @name) @definition.type
    \\(interface_declaration name: (type_identifier) @name) @definition.type
    \\(type_alias_declaration name: (type_identifier) @name) @definition.type
    \\(enum_declaration name: (identifier) @name) @definition.type
    \\(method_signature name: (property_identifier) @name) @definition.function
    \\(public_field_definition name: (property_identifier) @name) @definition.field
    \\(property_signature name: (property_identifier) @name) @definition.field
    \\(required_parameter pattern: (identifier) @name) @definition.parameter
    \\(optional_parameter pattern: (identifier) @name) @definition.parameter
    \\
;

// Markdown's headings, for M-g i: the document's outline.
const markdown_definitions =
    \\(document) @scope
    \\; A heading names its section (the heading and what follows, up to the next one as big).
    \\(section (atx_heading heading_content: (inline) @name)) @definition.heading
    \\(section (setext_heading heading_content: (paragraph) @name)) @definition.heading
    \\
;

// JSON's keys, nested ones under their parents' (`compilerOptions.strict`).
const json_definitions =
    \\(document) @scope
    \\(pair key: (string (string_content) @name)) @definition.key
    \\
;

/// JSX's tags and attributes, which JavaScript's own highlighting leaves plain (it keeps
/// them in a separate query). For .js/.jsx and .tsx: TypeScript's grammar has no JSX.
const jsx_highlights =
    \\(jsx_opening_element name: (identifier) @tag)
    \\(jsx_closing_element name: (identifier) @tag)
    \\(jsx_self_closing_element name: (identifier) @tag)
    \\(jsx_attribute (property_identifier) @attribute)
    \\
;

const metal_highlights =
    \\([(identifier) (type_identifier) (primitive_type)] @keyword
    \\  (#any-of? @keyword "kernel" "vertex" "fragment" "device" "constant" "threadgroup" "thread"))
    \\((type_identifier) @type.builtin
    \\  (#match? @type.builtin "^(float|half|int|uint|short|ushort|char|uchar|bool)([2-4](x[2-4])?)?$"))
    \\(attribute_declaration) @attribute
    \\
;

// The grammar treats `x = 5;` as a variable_declaration too: a definition needs its
// `const` or `var`.
const zig_definitions =
    \\(source_file) @scope
    \\(struct_declaration) @scope
    \\(enum_declaration) @scope
    \\(union_declaration) @scope
    \\(opaque_declaration) @scope
    \\(function_declaration) @scope.local
    \\(test_declaration) @scope.local
    \\(block) @scope.local
    \\(for_statement) @scope.local
    \\(while_statement) @scope.local
    \\(if_statement) @scope.local
    \\(for_expression) @scope.local
    \\(while_expression) @scope.local
    \\(if_expression) @scope.local
    \\(catch_expression) @scope.local
    \\(switch_case) @scope.local
    \\(function_declaration name: (identifier) @name) @definition.function
    \\(variable_declaration ["const" "var"] . (identifier) @name) @definition.variable
    \\(container_field name: (identifier) @name) @definition.field
    \\(parameter name: (identifier) @name) @definition.parameter
    \\(payload (identifier) @name) @definition.capture
    \\(block_label (identifier) @name) @definition.label
    \\
;

const python_definitions =
    \\(module) @scope
    \\(class_definition) @scope
    \\(function_definition) @scope.local
    \\(lambda) @scope.local
    \\(function_definition name: (identifier) @name) @definition.function
    \\(class_definition name: (identifier) @name) @definition.type
    \\(assignment left: (identifier) @name) @definition.variable
    \\(assignment left: (pattern_list (identifier) @name)) @definition.variable
    \\(assignment left: (attribute object: (identifier) @_object attribute: (identifier) @name) (#eq? @_object "self")) @definition.field
    \\(parameters (identifier) @name) @definition.parameter
    \\(default_parameter name: (identifier) @name) @definition.parameter
    \\(typed_parameter (identifier) @name) @definition.parameter
    \\(typed_default_parameter name: (identifier) @name) @definition.parameter
    \\(list_splat_pattern (identifier) @name) @definition.parameter
    \\(dictionary_splat_pattern (identifier) @name) @definition.parameter
    \\(lambda_parameters (identifier) @name) @definition.parameter
    \\(for_statement left: (identifier) @name) @definition.variable
    \\(for_statement left: (pattern_list (identifier) @name)) @definition.variable
    \\(as_pattern alias: (as_pattern_target (identifier) @name)) @definition.variable
    \\(import_statement name: (dotted_name . (identifier) @name)) @definition.import
    \\(aliased_import alias: (identifier) @name) @definition.import
    \\(import_from_statement name: (dotted_name . (identifier) @name)) @definition.import
    \\
;

// A prototype (`int add(int a);`) is a declaration: the function's body wins over it.
// Its parameters get a scope of their own, so they aren't taken for the file's.
const c_definitions =
    \\(translation_unit) @scope
    \\(function_definition) @scope.local
    \\(compound_statement) @scope.local
    \\(for_statement) @scope.local
    \\(declaration declarator: (function_declarator parameters: (parameter_list) @scope.local))
    \\(declaration declarator: (_ declarator: (function_declarator parameters: (parameter_list) @scope.local)))
    \\(function_definition declarator: (function_declarator declarator: (identifier) @name)) @definition.function
    \\(function_definition declarator: (_ declarator: (function_declarator declarator: (identifier) @name))) @definition.function
    \\(declaration declarator: (function_declarator declarator: (identifier) @name)) @definition.declaration
    \\(declaration declarator: (_ declarator: (function_declarator declarator: (identifier) @name))) @definition.declaration
    \\(struct_specifier name: (type_identifier) @name body: (_)) @definition.type
    \\(union_specifier name: (type_identifier) @name body: (_)) @definition.type
    \\(enum_specifier name: (type_identifier) @name body: (_)) @definition.type
    \\(type_definition declarator: (type_identifier) @name) @definition.type
    \\(enumerator name: (identifier) @name) @definition.constant
    \\(field_declaration declarator: (field_identifier) @name) @definition.field
    \\(field_declaration declarator: (pointer_declarator declarator: (field_identifier) @name)) @definition.field
    \\(field_declaration declarator: (array_declarator declarator: (field_identifier) @name)) @definition.field
    \\(preproc_def name: (identifier) @name) @definition.macro
    \\(preproc_function_def name: (identifier) @name) @definition.macro
    \\(declaration declarator: (identifier) @name) @definition.variable
    \\(declaration declarator: (pointer_declarator declarator: (identifier) @name)) @definition.variable
    \\(declaration declarator: (array_declarator declarator: (identifier) @name)) @definition.variable
    \\(declaration declarator: (init_declarator declarator: (identifier) @name)) @definition.variable
    \\(declaration declarator: (init_declarator declarator: (pointer_declarator declarator: (identifier) @name))) @definition.variable
    \\(declaration declarator: (init_declarator declarator: (array_declarator declarator: (identifier) @name))) @definition.variable
    \\(parameter_declaration declarator: (identifier) @name) @definition.parameter
    \\(parameter_declaration declarator: (pointer_declarator declarator: (identifier) @name)) @definition.parameter
    \\(parameter_declaration declarator: (array_declarator declarator: (identifier) @name)) @definition.parameter
    \\
;

// C's, plus classes, namespaces and methods (declared in the class, or defined outside
// it as Widget::draw).
const cpp_definitions = c_definitions ++
    \\(class_specifier name: (type_identifier) @name body: (_)) @definition.type
    \\(namespace_definition name: (namespace_identifier) @name) @definition.namespace
    \\(function_definition declarator: (function_declarator declarator: (field_identifier) @name)) @definition.function
    \\(function_definition declarator: (function_declarator declarator: (qualified_identifier name: (identifier) @name))) @definition.function
    \\(function_definition declarator: (function_declarator declarator: (qualified_identifier name: (qualified_identifier name: (identifier) @name)))) @definition.function
    \\(field_declaration declarator: (function_declarator declarator: (field_identifier) @name)) @definition.declaration
    \\(field_declaration declarator: (function_declarator parameters: (parameter_list) @scope.local))
    \\
;

const shell_definitions =
    \\(function_definition name: (word) @name) @definition.function
    \\(variable_assignment name: (variable_name) @name) @definition.variable
    \\
;

fn languageGrammarIndex(language: syntax.Language) ?usize {
    for (language_grammars, 0..) |entry, index| {
        if (entry.language == language) return index;
    }
    return null;
}

/// The name of the grammar that colours `language`, if there is one.
pub fn grammarNameFor(language: syntax.Language) ?[]const u8 {
    const index = languageGrammarIndex(language) orelse return null;
    return language_grammars[index].grammar;
}

// ---- Loaded grammars ----

/// The editor's registry, for code that colours text without a file of its own (a diff's
/// sides, search results). Set by the editor while it's running.
pub var active: ?*Registry = null;

/// A text check on a pattern's captures, like (#eq? @x "_") or (#lua-match? @type "^[A-Z]").
/// tree-sitter finds the matches; these checks are the editor's job.
const Predicate = struct {
    capture_id: u32,
    kind: enum { equal, any_of, match },
    negated: bool,
    strings: []const []const u8,
    pattern: ?Pattern = null,
};

/// A grammar, loaded: the language, and its highlighting query, compiled.
pub const Grammar = struct {
    language: *const c.TSLanguage,
    query: *c.TSQuery,
    /// What colour each of the query's captures (by id) is, or null to leave it alone.
    capture_kinds: []?TokenKind,
    /// Each pattern's text checks (by pattern index).
    predicates: [][]Predicate,
    /// See `GrammarOptions.first_pattern_wins`.
    first_pattern_wins: bool,
    pattern_count: u32,
    /// Where names are defined (see `LanguageGrammar.definitions`), and its patterns'
    /// text checks. Null for a language without one.
    definitions: ?*c.TSQuery = null,
    definition_predicates: [][]Predicate = &.{},

    /// Whether a highlighting match passes its pattern's text checks. `textOf` reads a
    /// node's text.
    pub fn passes(self: *const Grammar, match: *const c.TSQueryMatch, context: anytype, comptime textOf: fn (@TypeOf(context), c.TSNode) []const u8) bool {
        return passesChecks(self.predicates, match, context, textOf);
    }

    /// The same, for a match of the definitions query.
    pub fn definitionPasses(self: *const Grammar, match: *const c.TSQueryMatch, context: anytype, comptime textOf: fn (@TypeOf(context), c.TSNode) []const u8) bool {
        return passesChecks(self.definition_predicates, match, context, textOf);
    }
};

fn passesChecks(all_predicates: []const []Predicate, match: *const c.TSQueryMatch, context: anytype, comptime textOf: fn (@TypeOf(context), c.TSNode) []const u8) bool {
    for (all_predicates[match.pattern_index]) |predicate| {
        const captures = match.captures[0..match.capture_count];
        for (captures) |capture| {
            if (capture.index != predicate.capture_id) continue;
            const text = textOf(context, capture.node);
            const holds = switch (predicate.kind) {
                .equal => std.mem.eql(u8, text, predicate.strings[0]),
                .any_of => for (predicate.strings) |string| {
                    if (std.mem.eql(u8, text, string)) break true;
                } else false,
                .match => if (predicate.pattern) |*pattern| pattern.find(text, 0) != null else true,
            };
            if (holds == predicate.negated) return false;
        }
    }
    return true;
}

/// Loaded grammars, by language: loaded the first time they're asked for.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    /// Everything a loaded grammar keeps (its tables), freed with the registry.
    arena: std.heap.ArenaAllocator,
    /// By language (an index into `language_grammars`).
    loaded: [language_grammars.len]?Grammar = @splat(null),
    tried: [language_grammars.len]bool = @splat(false),

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Registry) void {
        for (&self.loaded) |*maybe_grammar| {
            const grammar = maybe_grammar.* orelse continue;
            for ([_][][]Predicate{ grammar.predicates, grammar.definition_predicates }) |all_predicates| {
                for (all_predicates) |predicates| {
                    for (predicates) |*predicate| if (predicate.pattern) |*pattern| pattern.deinit();
                }
            }
            c.ts_query_delete(grammar.query);
            if (grammar.definitions) |definitions| c.ts_query_delete(definitions);
        }
        self.arena.deinit();
    }

    /// The grammar for `language`, if it has one (loading it the first time).
    pub fn forLanguage(self: *Registry, language: syntax.Language) ?*const Grammar {
        const index = languageGrammarIndex(language) orelse return null;
        if (!self.tried[index]) {
            self.tried[index] = true;
            self.loaded[index] = self.load(&language_grammars[index]) catch null;
        }
        return if (self.loaded[index]) |*loaded| loaded else null;
    }

    fn load(self: *Registry, entry: *const LanguageGrammar) !Grammar {
        const memory = self.arena.allocator();
        const grammar = vendored.named(entry.grammar) orelse return error.NoSuchGrammar;
        const options = optionsFor(grammar.name);
        const language: *const c.TSLanguage = @ptrCast(grammar.language() orelse return error.NoSuchGrammar);

        // The highlighting query: the grammars it inherits from first, then its own, then
        // the editor's patterns for this language.
        var query_parts: std.ArrayList([]const u8) = .empty;
        for (options.inherits) |inherited_name| {
            const inherited = vendored.named(inherited_name) orelse return error.NoSuchGrammar;
            try query_parts.append(memory, inherited.highlights);
        }
        try query_parts.append(memory, grammar.highlights);
        try query_parts.append(memory, entry.extra_highlights);
        const query_source = try std.mem.join(memory, "\n", query_parts.items);
        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = c.TSQueryErrorNone;
        const query = c.ts_query_new(language, query_source.ptr, @intCast(query_source.len), &error_offset, &error_type) orelse {
            std.debug.print("{s} highlights.scm: query error {d} at byte {d}\n", .{ grammar.name, error_type, error_offset });
            return error.InvalidQuery;
        };

        const capture_count = c.ts_query_capture_count(query);
        const capture_kinds = try memory.alloc(?TokenKind, capture_count);
        for (capture_kinds, 0..) |*kind, id| {
            var length: u32 = 0;
            const name = c.ts_query_capture_name_for_id(query, @intCast(id), &length);
            kind.* = kindForCapture(name[0..length]);
        }
        var loaded: Grammar = .{
            .language = language,
            .query = query,
            .capture_kinds = capture_kinds,
            .predicates = try readPredicates(memory, query),
            .first_pattern_wins = options.first_pattern_wins,
            .pattern_count = c.ts_query_pattern_count(query),
        };
        // Go to definition: a mistake in its query (say, a grammar version that renamed a
        // node) leaves just that out, not the colours.
        if (entry.definitions.len > 0) {
            if (c.ts_query_new(language, entry.definitions.ptr, @intCast(entry.definitions.len), &error_offset, &error_type)) |definitions| {
                loaded.definitions = definitions;
                loaded.definition_predicates = try readPredicates(memory, definitions);
            } else {
                std.debug.print("{s} definitions query: error {d} at byte {d}\n", .{ grammar.name, error_type, error_offset });
            }
        }
        return loaded;
    }
};

/// What colour a highlighting capture gets. The names are the ones grammars share
/// (Neovim's): "keyword.return" is a kind of "keyword", and so on.
fn kindForCapture(name: []const u8) ?TokenKind {
    const Rule = struct { prefix: []const u8, kind: ?TokenKind };
    const rules = [_]Rule{
        .{ .prefix = "string.special.key", .kind = .variable_name }, // JSON's keys
        .{ .prefix = "variable.builtin", .kind = .constant }, // this, self
        .{ .prefix = "constructor", .kind = .type },
        .{ .prefix = "function.special", .kind = .builtin }, // C macros
        .{ .prefix = "attribute", .kind = .builtin }, // [[attributes]], @decorators
        .{ .prefix = "escape", .kind = .constant }, // \n in strings
        .{ .prefix = "text.title", .kind = .keyword }, // Markdown headings
        .{ .prefix = "markup.heading", .kind = .keyword },
        .{ .prefix = "text.literal", .kind = .string }, // Markdown code
        .{ .prefix = "markup.raw", .kind = .string },
        .{ .prefix = "text.uri", .kind = .constant }, // links
        .{ .prefix = "text.reference", .kind = .constant },
        .{ .prefix = "markup.link", .kind = .constant },
        .{ .prefix = "punctuation.special", .kind = .keyword }, // Markdown's #, -, >
        .{ .prefix = "tag", .kind = .keyword }, // HTML and JSX tags, CSS selectors like div
        .{ .prefix = "variable.declaration", .kind = .variable_name },
        // @import and @cImport stay the builtin colour, like the other @functions.
        .{ .prefix = "keyword.import", .kind = .builtin },
        .{ .prefix = "keyword", .kind = .keyword },
        .{ .prefix = "type", .kind = .type },
        .{ .prefix = "function.builtin", .kind = .builtin },
        .{ .prefix = "function.call", .kind = .plain },
        .{ .prefix = "function", .kind = .function_name },
        .{ .prefix = "string", .kind = .string },
        .{ .prefix = "character", .kind = .string },
        .{ .prefix = "number", .kind = .number },
        .{ .prefix = "boolean", .kind = .constant },
        .{ .prefix = "constant", .kind = .constant }, // and constant.builtin; in shell, flags like -la
        .{ .prefix = "property", .kind = .variable_name }, // shell variables, like $HOME
        .{ .prefix = "comment", .kind = .comment },
        // Everything else (variables, operators, punctuation, ...) is plain text, and
        // markers that aren't colours (like @spell) are left alone.
        .{ .prefix = "spell", .kind = null },
    };
    for (rules) |rule| {
        if (std.mem.eql(u8, name, rule.prefix) or (std.mem.startsWith(u8, name, rule.prefix) and name.len > rule.prefix.len and name[rule.prefix.len] == '.')) return rule.kind;
    }
    return .plain;
}

/// Reads each pattern's predicates out of the query: a predicate is a run of steps (its
/// name, then captures and strings) ending in a "done" step.
fn readPredicates(allocator: std.mem.Allocator, query: *c.TSQuery) ![][]Predicate {
    const pattern_count = c.ts_query_pattern_count(query);
    const all = try allocator.alloc([]Predicate, pattern_count);
    for (all, 0..) |*pattern_predicates, pattern_index| {
        var step_count: u32 = 0;
        const steps_pointer = c.ts_query_predicates_for_pattern(query, @intCast(pattern_index), &step_count);
        const steps = if (step_count > 0) steps_pointer[0..step_count] else &[_]c.TSQueryPredicateStep{};
        var predicates: std.ArrayList(Predicate) = .empty;
        var start: usize = 0;
        while (start < steps.len) {
            var end = start;
            while (end < steps.len and steps[end].type != c.TSQueryPredicateStepTypeDone) end += 1;
            if (try readPredicate(allocator, query, steps[start..end])) |predicate| try predicates.append(allocator, predicate);
            start = end + 1;
        }
        pattern_predicates.* = predicates.items;
    }
    return all;
}

fn readPredicate(allocator: std.mem.Allocator, query: *c.TSQuery, steps: []const c.TSQueryPredicateStep) !?Predicate {
    if (steps.len < 3 or steps[0].type != c.TSQueryPredicateStepTypeString or steps[1].type != c.TSQueryPredicateStepTypeCapture) return null;
    const name = stringValue(query, steps[0].value_id);
    var strings: std.ArrayList([]const u8) = .empty;
    for (steps[2..]) |step| {
        if (step.type == c.TSQueryPredicateStepTypeString) try strings.append(allocator, stringValue(query, step.value_id));
    }
    if (strings.items.len == 0) return null;
    const negated = std.mem.startsWith(u8, name, "not-");
    const base = if (negated) name[4..] else name;
    var predicate: Predicate = .{ .capture_id = steps[1].value_id, .kind = .equal, .negated = negated, .strings = strings.items };
    if (std.mem.eql(u8, base, "eq?")) {
        predicate.kind = .equal;
    } else if (std.mem.eql(u8, base, "any-of?")) {
        predicate.kind = .any_of;
    } else if (std.mem.eql(u8, base, "match?") or std.mem.eql(u8, base, "lua-match?")) {
        predicate.kind = .match;
        // Lua patterns escape with % where regexes use \.
        const source = try allocator.dupe(u8, strings.items[0]);
        if (std.mem.eql(u8, base, "lua-match?")) std.mem.replaceScalar(u8, source, '%', '\\');
        predicate.pattern = Pattern.compileExact(allocator, source) catch null;
    } else {
        return null; // like #set!, which isn't a check
    }
    return predicate;
}

fn stringValue(query: *c.TSQuery, id: u32) []const u8 {
    var length: u32 = 0;
    const value = c.ts_query_string_value_for_id(query, id, &length);
    return value[0..length];
}


test "capture names map to colours" {
    try std.testing.expectEqual(TokenKind.keyword, kindForCapture("keyword.return").?);
    try std.testing.expectEqual(TokenKind.keyword, kindForCapture("keyword").?);
    try std.testing.expectEqual(TokenKind.function_name, kindForCapture("function").?);
    try std.testing.expectEqual(TokenKind.plain, kindForCapture("function.call").?);
    try std.testing.expectEqual(TokenKind.builtin, kindForCapture("function.builtin").?);
    try std.testing.expectEqual(TokenKind.plain, kindForCapture("variable.member").?);
    try std.testing.expectEqual(TokenKind.plain, kindForCapture("keywordish").?); // not "keyword."
    try std.testing.expectEqual(@as(?TokenKind, null), kindForCapture("spell"));
}
