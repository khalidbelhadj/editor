//! A minibuffer source listing the open buffers, for C-x b, most recently shown first.
//! Files and everything else (directories, the git status, commits, diffs, search
//! results) are mixed; the others are in a fainter colour. Typing fuzzy-filters them.
//!
//!   main.zig                 ~/Developer/kit/src
//!   diff_view.zig            ~/Developer/kit/src/editor
//!   status core               ~/Developer/core
//!   search bonus_\w+         ~/Developer/core

const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;

/// One row of the C-x b list: an open buffer, the name it's listed as, and where it is.
/// The editor makes a fresh set of these each time C-x b opens (`Editor.listBuffers`).
pub const Entry = struct {
    /// The buffer to show (an `*OpenBuffer`, which this file doesn't need to know about).
    buffer: *const anyopaque,
    /// What it's listed as, like "main.zig" or "status editor".
    name: []const u8,
    /// Shown after the name, dimmed: where it is.
    detail: []const u8,
    is_file: bool,
};

/// What C-x b lists, as a minibuffer source: a snapshot of the open buffers taken when
/// C-x b opens. It holds the entries and the arena their names and details live in, and
/// belongs to the minibuffer, which frees it when it closes.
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

    /// The better match first, files or not (ties keep the most recently shown first).
    pub fn score(self: *const BufferList, index: usize, input: []const u8) ?u32 {
        return fuzzy.score(self.entries[index].name, input);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn accept(self: *const BufferList, list: *const Minibuffer) minibuffer.Action {
        const index = list.selectedIndex() orelse return .no_match;
        return .{ .switch_to_buffer = self.entries[index].buffer };
    }
};
