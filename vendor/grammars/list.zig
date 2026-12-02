//! The tree-sitter grammars built into the editor: where each one's files are in this
//! folder, and where they were copied from. build.zig compiles their parsers (and
//! scanners) into a static library; grammars.zig embeds their highlighting queries.
//!
//! Each folder holds a grammar's src/ (its generated parser.c, a scanner.c if it has
//! one, and the tree_sitter/ headers they include), queries/highlights.scm and LICENSE.
//! Only those were copied: not the grammar's JavaScript source, bindings or tests.

/// One grammar.
pub const Source = struct {
    /// Its function's name is tree_sitter_<name>.
    name: []const u8,
    /// The folder holding its src/, from this one.
    folder: []const u8,
    /// The folder holding its queries/, when it's not `folder` (TypeScript's two
    /// grammars share one).
    queries_folder: ?[]const u8 = null,
    /// Whether src/ has a scanner.c: hand-written code for what the grammar can't say.
    has_scanner: bool,
    /// Where it was copied from, and the tag.
    repository: []const u8,
    version: []const u8,
};

pub const sources = [_]Source{
    .{ .name = "zig", .folder = "zig", .has_scanner = false, .repository = "https://github.com/tree-sitter-grammars/tree-sitter-zig", .version = "v1.1.2" },
    .{ .name = "bash", .folder = "bash", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-bash", .version = "v0.25.1" },
    .{ .name = "c", .folder = "c", .has_scanner = false, .repository = "https://github.com/tree-sitter/tree-sitter-c", .version = "v0.24.2" },
    .{ .name = "cpp", .folder = "cpp", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-cpp", .version = "v0.23.4" },
    .{ .name = "json", .folder = "json", .has_scanner = false, .repository = "https://github.com/tree-sitter/tree-sitter-json", .version = "v0.24.8" },
    .{ .name = "python", .folder = "python", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-python", .version = "v0.25.0" },
    // The block grammar only (tree-sitter-markdown/ in the repository), not the inline one.
    .{ .name = "markdown", .folder = "markdown", .has_scanner = true, .repository = "https://github.com/tree-sitter-grammars/tree-sitter-markdown", .version = "v0.5.4" },
    // JavaScript stays at 0.23, the version TypeScript's grammars are built from: their
    // highlighting adds to JavaScript's, so the two have to agree.
    .{ .name = "javascript", .folder = "javascript", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-javascript", .version = "v0.23.1" },
    // Two grammars from one repository, whose scanners share typescript/common/scanner.h.
    .{ .name = "typescript", .folder = "typescript/typescript", .queries_folder = "typescript", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-typescript", .version = "v0.23.2" },
    .{ .name = "tsx", .folder = "typescript/tsx", .queries_folder = "typescript", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-typescript", .version = "v0.23.2" },
    .{ .name = "html", .folder = "html", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-html", .version = "v0.23.2" },
    .{ .name = "css", .folder = "css", .has_scanner = true, .repository = "https://github.com/tree-sitter/tree-sitter-css", .version = "v0.25.0" },
    .{ .name = "java", .folder = "java", .has_scanner = false, .repository = "https://github.com/tree-sitter/tree-sitter-java", .version = "v0.23.5" },
};
