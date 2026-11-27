//! A minibuffer source that just reads what you type, with no list of candidates: for
//! questions like "Goto line: ". The minibuffer shrinks to one line for it.

const std = @import("std");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;

pub const Prompt = struct {
    question: Question,

    pub const Question = enum { goto_line };

    pub fn deinit(_: *Prompt) void {}

    pub fn label(self: *const Prompt) []const u8 {
        return switch (self.question) {
            .goto_line => "Goto line: ",
        };
    }

    pub fn accept(self: *const Prompt, list: *const Minibuffer) minibuffer.Action {
        return switch (self.question) {
            .goto_line => .{ .goto_line = std.fmt.parseInt(usize, std.mem.trim(u8, list.input(), " "), 10) catch return .no_match },
        };
    }
};
