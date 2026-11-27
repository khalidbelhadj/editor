//! A minibuffer source listing the open buffers, for C-x b. Files come first, then
//! everything else (directories, the git status, commits, diffs, search results) in a
//! fainter colour, each group most recently shown first. Typing fuzzy-filters both.
//!
//!   main.zig                 ~/Developer/kit/src
//!   diff_view.zig            ~/Developer/kit/src/editor
//!   status kit               ~/Developer/kit
//!   search bonus_\w+         ~/Developer/kit

const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;

pub const Entry = struct {
    /// The buffer to show (an `*OpenBuffer`, which this file doesn't need to know about).
    buffer: *const anyopaque,
    /// What it's listed as, like "main.zig" or "status kit".
    name: []const u8,
    /// Shown after the name, dimmed: where it is.
    detail: []const u8,
    is_file: bool,
};

pub const BufferList = struct {
    allocator: std.mem.Allocator,
    /// The names and details live here.
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    /// Takes ownership of `arena`, which `entries` (and their strings) were allocated in.
    pub fn init(allocator: std.mem.Allocator, arena: std.heap.ArenaAllocator, entries: []const Entry) BufferList {
        return .{ .allocator = allocator, .arena = arena, .entries = entries };
    }

    pub fn deinit(self: *BufferList) void {
        self.arena.deinit();
    }

    pub fn count(self: *const BufferList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const BufferList, index: usize) []const u8 {
        return self.entries[index].name;
    }

    /// Files rank above everything else whatever the match, so they stay a group of their
    /// own at the top; within each group, the better match first.
    pub fn score(self: *const BufferList, index: usize, input: []const u8) ?u32 {
        const match_score = fuzzy.score(self.entries[index].name, input) orelse return null;
        const file_bonus: u32 = if (self.entries[index].is_file) 1 << 24 else 0;
        return file_bonus + @min(match_score, (1 << 24) - 1);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn accept(self: *const BufferList, list: *const Minibuffer) minibuffer.Action {
        const index = list.selectedIndex() orelse return .no_match;
        return .{ .switch_to_buffer = self.entries[index].buffer };
    }
};
