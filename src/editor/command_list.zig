//! A minibuffer source listing commands, for M-x (execute-extended-command). Each row
//! shows the command's name, its key binding (if it has one) and its description.
//! Commands you've run from M-x before come first, most recent first; the rest are
//! alphabetical. Typing fuzzy-filters them; Return runs the selected one.

const std = @import("std");
const command = @import("command.zig");
const Command = command.Command;
const keys = @import("keys.zig");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;

/// What M-x lists, as a minibuffer source: the commands that make sense in the main view,
/// in the order shown, plus the keymaps to look each one's key up in. Made fresh each time
/// M-x opens; it belongs to the minibuffer, which frees it when it closes.
pub const CommandList = struct {
    allocator: std.mem.Allocator,
    /// In the order they're listed.
    commands: []*const Command,
    /// Where to look up each command's key binding, to show it.
    keymaps: []const []const command.Binding,

    /// `history` is commands run from M-x before, most recent first.
    pub fn init(
        allocator: std.mem.Allocator,
        available: []const *const Command,
        keymaps: []const []const command.Binding,
        history: []const *const Command,
    ) !CommandList {
        const ordered = try allocator.dupe(*const Command, available);
        // Alphabetical first; then a stable sort brings recently used ones to the front.
        std.mem.sort(*const Command, ordered, {}, struct {
            fn byName(_: void, left: *const Command, right: *const Command) bool {
                return std.mem.lessThan(u8, left.name, right.name);
            }
        }.byName);
        std.mem.sort(*const Command, ordered, history, struct {
            fn recentFirst(recent: []const *const Command, left: *const Command, right: *const Command) bool {
                return historyRank(recent, left) < historyRank(recent, right);
            }
        }.recentFirst);
        return .{ .allocator = allocator, .commands = ordered, .keymaps = keymaps };
    }

    /// Position in the history (0 = most recent), or past the end if never used.
    fn historyRank(history: []const *const Command, wanted: *const Command) usize {
        for (history, 0..) |used, rank| {
            if (used == wanted) return rank;
        }
        return history.len;
    }

    pub fn deinit(self: *CommandList) void {
        self.allocator.free(self.commands);
    }

    pub fn count(self: *const CommandList) usize {
        return self.commands.len;
    }

    pub fn name(self: *const CommandList, index: usize) []const u8 {
        return self.commands[index].name;
    }

    pub fn description(self: *const CommandList, index: usize) []const u8 {
        return self.commands[index].description;
    }

    /// "(C-x C-s)", or null if the command has no key.
    pub fn bindingText(self: *const CommandList, index: usize, buffer: []u8) ?[]const u8 {
        const sequence = command.findBinding(self.keymaps, self.commands[index]) orelse return null;
        var writer: std.Io.Writer = .fixed(buffer);
        writer.writeByte('(') catch return null;
        keys.formatSequence(&writer, sequence) catch return null;
        writer.writeByte(')') catch return null;
        return writer.buffered();
    }

    /// By name first (fuzzily, like the other lists); failing that, by description: every
    /// word typed is somewhere in it, so "wrap" finds toggle-wrap-lines. Name matches
    /// always rank above description matches.
    pub fn score(self: *const CommandList, index: usize, input: []const u8) ?u32 {
        const candidate = self.commands[index];
        if (fuzzy.score(candidate.name, input)) |by_name| return by_name +| name_match_bonus;
        if (hasEveryWord(candidate.description, input)) return 1;
        return null;
    }

    const name_match_bonus = 1 << 20;

    /// Whether every word of `input` (split at spaces) is in `text`, ignoring case. Not
    /// when nothing's typed.
    fn hasEveryWord(text: []const u8, input: []const u8) bool {
        var words = std.mem.tokenizeScalar(u8, input, ' ');
        var any = false;
        while (words.next()) |word| {
            any = true;
            if (std.ascii.indexOfIgnoreCase(text, word) == null) return false;
        }
        return any;
    }

    pub fn markMatches(candidate_name: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(candidate_name, input, matched);
    }

    pub fn accept(self: *const CommandList, list: *const Minibuffer) minibuffer.Action {
        const index = list.selectedIndex() orelse return .no_match;
        return .{ .run_command = self.commands[index] };
    }
};

test "M-x finds a command by the words of its description, below name matches" {
    const wrap = Command{ .name = "toggle-wrap-lines", .description = "Wrap long lines onto more rows", .run = undefined };
    const save = Command{ .name = "save-file", .description = "Write the file to disk", .run = undefined };
    var commands = [_]*const Command{ &wrap, &save };
    const list: CommandList = .{ .allocator = std.testing.allocator, .commands = &commands, .keymaps = &.{} };
    try std.testing.expect(list.score(0, "wrap") != null);
    try std.testing.expect(list.score(1, "disk") != null);
    try std.testing.expect(list.score(1, "write disk") != null);
    try std.testing.expectEqual(null, list.score(1, "write rows"));
    try std.testing.expect(list.score(1, "save").? > list.score(1, "disk").?);
}
