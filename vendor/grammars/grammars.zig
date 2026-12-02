//! The built-in grammars, for the editor (imported as "vendored_grammars"): each one's
//! function, compiled in by build.zig, and its highlighting query, embedded.

const std = @import("std");

const list = @import("list.zig");

/// One grammar, ready to use.
pub const Grammar = struct {
    name: []const u8,
    /// tree_sitter_<name>: gives the grammar's TSLanguage (as an opaque pointer, so this
    /// module needn't know tree-sitter's types).
    language: *const fn () callconv(.c) ?*const anyopaque,
    /// Its queries/highlights.scm.
    highlights: []const u8,
};

pub const all = grammars: {
    var grammars: [list.sources.len]Grammar = undefined;
    for (list.sources, &grammars) |source, *grammar| {
        const queries_folder = source.queries_folder orelse source.folder;
        grammar.* = .{
            .name = source.name,
            .language = @extern(*const fn () callconv(.c) ?*const anyopaque, .{ .name = "tree_sitter_" ++ source.name }),
            .highlights = @embedFile(queries_folder ++ "/queries/highlights.scm"),
        };
    }
    break :grammars grammars;
};

/// The grammar called `name`, if it's built in.
pub fn named(name: []const u8) ?*const Grammar {
    for (&all) |*grammar| {
        if (std.mem.eql(u8, grammar.name, name)) return grammar;
    }
    return null;
}
