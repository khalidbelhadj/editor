//! A minibuffer source that just reads what you type, with no list of candidates: for
//! questions like "Goto line: " or "Search in ~/Developer/kit/: ". The minibuffer shrinks
//! to one line for it.

const std = @import("std");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const directory_module = @import("directory.zig");

/// "zig, bash": the grammars M-x install-grammar knows, worked out when compiling.
const grammar_names = names: {
    var names: []const u8 = "";
    for (@import("grammars.zig").known, 0..) |grammar, index| {
        names = names ++ (if (index > 0) ", " else "") ++ grammar.name;
    }
    break :names names;
};

pub const Prompt = struct {
    question: Question,
    /// For a project search: the directory to search (owned, freed with `allocator`).
    directory: []const u8 = "",
    allocator: ?std.mem.Allocator = null,
    /// For a project search: "Search in ~/Developer/kit/: ".
    label_buffer: [600]u8 = undefined,
    label_length: usize = 0,

    pub const Question = enum { goto_line, project_search, install_grammar };

    /// C-x p s's question: what to search `directory` for.
    pub fn initProjectSearch(allocator: std.mem.Allocator, directory: []const u8, home_path: []const u8) !Prompt {
        var self: Prompt = .{ .question = .project_search, .allocator = allocator, .directory = try allocator.dupe(u8, directory) };
        var path_buffer: [512]u8 = undefined;
        const shown_path = directory_module.formatPathForDisplay(&path_buffer, directory, home_path, true);
        const label_text = std.fmt.bufPrint(&self.label_buffer, "Search in {s}: ", .{shown_path}) catch "Search: ";
        if (label_text.ptr != &self.label_buffer) {
            @memcpy(self.label_buffer[0..label_text.len], label_text);
        }
        self.label_length = label_text.len;
        return self;
    }

    pub fn deinit(self: *Prompt) void {
        if (self.allocator) |allocator| allocator.free(self.directory);
    }

    pub fn label(self: *const Prompt) []const u8 {
        return switch (self.question) {
            .goto_line => "Goto line: ",
            .project_search => self.label_buffer[0..self.label_length],
            .install_grammar => "Install grammar (" ++ grammar_names ++ "): ",
        };
    }

    pub fn accept(self: *const Prompt, list: *const Minibuffer) minibuffer.Action {
        return switch (self.question) {
            .goto_line => .{ .goto_line = std.fmt.parseInt(usize, std.mem.trim(u8, list.input(), " "), 10) catch return .no_match },
            .project_search => if (list.input().len == 0) .no_match else .{ .project_search = .{ .directory = self.directory, .query = list.input() } },
            .install_grammar => .{ .install_grammar = std.mem.trim(u8, list.input(), " ") },
        };
    }
};
