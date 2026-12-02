//! A minibuffer source that just reads what you type, with no list of candidates: for
//! questions like "Goto line: " or "Search in ~/Developer/kit/: ". The minibuffer shrinks
//! to one line for it.

const std = @import("std");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const directory_module = @import("directory.zig");

/// A question asked in the minibuffer, as a minibuffer source with no list: which
/// question it is, its label, and what the answer is for (the directory to search, or
/// the variable to set). Made fresh for each question; it belongs to the minibuffer, which
/// frees it when it closes.
pub const Prompt = struct {
    question: Question,
    /// For a project search: the directory to search (owned, freed with `allocator`).
    directory: []const u8 = "",
    allocator: ?std.mem.Allocator = null,
    /// For a project search: "Search in ~/Developer/kit/: ".
    label_buffer: [600]u8 = undefined,
    label_length: usize = 0,
    /// For a variable's value: which variable (its place in `variables.all`).
    variable_index: usize = 0,

    /// Which question is being asked: a line to go to (M-g g), what to search the project
    /// for (C-x p s), a grammar to install (M-x install-grammar), or a variable's number.
    pub const Question = enum { goto_line, project_search, install_grammar, variable_value };

    /// M-x set-variable's question for a number: "Set call-preview-delay-ms to: ".
    pub fn initVariableValue(index: usize) Prompt {
        var self: Prompt = .{ .question = .variable_value, .variable_index = index };
        const label_text = std.fmt.bufPrint(&self.label_buffer, "Set {s} to: ", .{@import("variables.zig").nameAt(index)}) catch "Set to: ";
        self.label_length = label_text.len;
        return self;
    }

    /// C-x p s's question: what to search `directory` for. It's called by its project's
    /// name, if it has one ("Search editor: "), otherwise by its path.
    pub fn initProjectSearch(allocator: std.mem.Allocator, directory: []const u8, home_path: []const u8, project_name: ?[]const u8) !Prompt {
        var self: Prompt = .{ .question = .project_search, .allocator = allocator, .directory = try allocator.dupe(u8, directory) };
        var path_buffer: [512]u8 = undefined;
        const shown_path = directory_module.formatPathForDisplay(&path_buffer, directory, home_path, true);
        const label_text = if (project_name) |name|
            std.fmt.bufPrint(&self.label_buffer, "Search {s}: ", .{name}) catch "Search: "
        else
            std.fmt.bufPrint(&self.label_buffer, "Search in {s}: ", .{shown_path}) catch "Search: ";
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
            .install_grammar => "Install grammar (" ++ @import("grammars.zig").installable_names ++ "): ",
            .variable_value => self.label_buffer[0..self.label_length],
        };
    }

    pub fn accept(self: *const Prompt, list: *const Minibuffer) minibuffer.Action {
        return switch (self.question) {
            .goto_line => .{ .goto_line = std.fmt.parseInt(usize, std.mem.trim(u8, list.input(), " "), 10) catch return .no_match },
            .project_search => if (list.input().len == 0) .no_match else .{ .project_search = .{ .directory = self.directory, .query = list.input() } },
            .install_grammar => .{ .install_grammar = std.mem.trim(u8, list.input(), " ") },
            .variable_value => if (list.input().len == 0) .no_match else .{ .set_variable = .{ .index = self.variable_index, .value = list.input() } },
        };
    }
};
