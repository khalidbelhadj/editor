//! The kill ring: Emacs's clipboard history. Cutting (C-w) and copying (M-w) add to it;
//! pasting (C-y, "yank") takes the newest. It's kept in step with the macOS clipboard, so
//! copy and paste work with other apps in both directions.

const std = @import("std");
const core = @import("core");
const c = core.c;

/// The kill ring: the last 60 pieces of text cut or copied, oldest first, and which one
/// the last yank pasted (for M-y). There's one for the whole editor (`Editor.kill_ring`),
/// shared by every pane and the minibuffer.
pub const KillRing = struct {
    allocator: std.mem.Allocator,
    /// Oldest first.
    entries: std.ArrayList([]u8) = .empty,
    /// Which entry the last yank (or M-y) pasted, so M-y can step to the one before it.
    yank_index: usize = 0,

    const max_entries = 60;

    pub fn deinit(self: *KillRing) void {
        for (self.entries.items) |entry| self.allocator.free(entry);
        self.entries.deinit(self.allocator);
    }

    /// Adds cut or copied text, and puts it on the system clipboard.
    pub fn push(self: *KillRing, text: []const u8) !void {
        try self.add(text);
        try self.copyNewestToClipboard();
    }

    /// Adds to the newest entry instead of starting a new one, so several kills in a row
    /// (C-k C-k C-k) paste back as one. Backward kills (M-DEL) go in front.
    pub fn appendToNewest(self: *KillRing, text: []const u8, in_front: bool) !void {
        if (self.entries.items.len == 0) return self.push(text);
        const newest_entry = self.entries.items[self.entries.items.len - 1];
        const joined = if (in_front)
            try std.mem.concat(self.allocator, u8, &.{ text, newest_entry })
        else
            try std.mem.concat(self.allocator, u8, &.{ newest_entry, text });
        self.allocator.free(newest_entry);
        self.entries.items[self.entries.items.len - 1] = joined;
        try self.copyNewestToClipboard();
    }

    fn copyNewestToClipboard(self: *KillRing) !void {
        const text_z = try self.allocator.dupeZ(u8, self.entries.getLast());
        defer self.allocator.free(text_z);
        _ = c.SDL_SetClipboardText(text_z);
    }

    /// For M-y: the entry before the one last pasted, going round to the newest after the
    /// oldest.
    pub fn older(self: *KillRing) ?[]const u8 {
        if (self.entries.items.len == 0) return null;
        self.yank_index = if (self.yank_index == 0) self.entries.items.len - 1 else self.yank_index - 1;
        return self.entries.items[self.yank_index];
    }

    /// What C-y pastes. If another app copied something since our last cut or copy, that
    /// comes first (and joins the ring), like Emacs does.
    pub fn newest(self: *KillRing) !?[]const u8 {
        if (c.SDL_HasClipboardText()) {
            const clipboard = c.SDL_GetClipboardText();
            defer c.SDL_free(clipboard);
            const clipboard_text = std.mem.span(clipboard);
            const is_new = self.entries.items.len == 0 or !std.mem.eql(u8, clipboard_text, self.entries.getLast());
            if (clipboard_text.len > 0 and is_new) try self.add(clipboard_text);
        }
        if (self.entries.items.len == 0) return null;
        self.yank_index = self.entries.items.len - 1;
        return self.entries.getLast();
    }

    fn add(self: *KillRing, text: []const u8) !void {
        if (self.entries.items.len == max_entries) self.allocator.free(self.entries.orderedRemove(0));
        try self.entries.append(self.allocator, try self.allocator.dupe(u8, text));
    }
};
