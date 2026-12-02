//! A minibuffer source for C-c C-h: what this file has that can be folded all at once,
//! with how many of each. RET folds all of the one picked, on top of what's folded already.
//!
//!   Fold:
//!   everything   41
//!   functions    23
//!   types         4
//!   comments     12
//!   imports       1

const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const FoldKind = @import("structure.zig").FoldKind;

/// One row of the list: a kind of thing to fold, and how many folds it would make.
pub const Entry = struct {
    kind: FoldKind,
    /// The count, written out ("23").
    count_text: []const u8,
};

/// What C-c C-h lists, as a minibuffer source: the kinds this file has (a kind with
/// nothing to fold isn't listed), counted when it opens. Made fresh each time; it belongs
/// to the minibuffer, which frees it when it closes.
pub const FoldList = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    pub fn init(allocator: std.mem.Allocator, counts: std.EnumArray(FoldKind, usize)) !FoldList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        for (std.enums.values(FoldKind)) |kind| {
            const count_of_kind = counts.get(kind);
            if (count_of_kind == 0) continue;
            try entries.append(memory, .{ .kind = kind, .count_text = try std.fmt.allocPrint(memory, "{d}", .{count_of_kind}) });
        }
        return .{ .arena = arena, .entries = entries.items };
    }

    pub fn deinit(self: *FoldList) void {
        self.arena.deinit();
    }

    pub fn count(self: *const FoldList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const FoldList, index: usize) []const u8 {
        return self.entries[index].kind.label();
    }

    pub fn score(self: *const FoldList, index: usize, input: []const u8) ?u32 {
        return fuzzy.score(self.name(index), input);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn accept(self: *const FoldList, list: *const Minibuffer) minibuffer.Action {
        const picked = list.selectedIndex() orelse return .no_match;
        return .{ .fold = self.entries[picked].kind };
    }
};
