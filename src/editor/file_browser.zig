//! A minibuffer source for browsing one directory at a time. The path is kept in two
//! parts: the directory you're in, and what you've typed after it (which filters the
//! directory's entries by substring). "/" and Backspace move between directories.
//!
//! Two purposes:
//!   - find_file (C-x C-f): files and directories; Return opens a file, or the
//!     highlighted path (a directory opens in dired).
//!   - pick_directory (C-x p f, first step): directories only; Return on the highlighted
//!     path searches every file under it.

const std = @import("std");
const directory = @import("directory.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;

/// The minibuffer's list for C-x C-f (and for picking a directory to find files under),
/// as a minibuffer source: one directory's entries, which typing filters. It holds the
/// directory being browsed and its listing, both replaced as "/" and Backspace move
/// between directories, so one browser lasts the whole time the minibuffer is open. Made
/// fresh each time; it belongs to the minibuffer, which frees it when it closes.
pub const FileBrowser = struct {
    allocator: std.mem.Allocator,
    purpose: Purpose,
    /// The directory being browsed. Absolute, no trailing slash (except "/").
    directory_path: []u8,
    listing: directory.Listing,

    /// What the browser is for, which decides what it lists and what Return does: opening
    /// a file (C-x C-f), or picking a directory to find files under.
    pub const Purpose = enum { find_file, pick_directory };

    pub fn init(allocator: std.mem.Allocator, directory_path: []const u8, purpose: Purpose) !FileBrowser {
        const owned_directory_path = try allocator.dupe(u8, directory_path);
        errdefer allocator.free(owned_directory_path);
        return .{
            .allocator = allocator,
            .purpose = purpose,
            .directory_path = owned_directory_path,
            .listing = try readListing(allocator, directory_path, purpose),
        };
    }

    pub fn deinit(self: *FileBrowser) void {
        self.listing.deinit();
        self.allocator.free(self.directory_path);
    }

    fn readListing(allocator: std.mem.Allocator, path: []const u8, purpose: Purpose) !directory.Listing {
        return directory.Listing.read(allocator, path, .{ .directories_only = purpose == .pick_directory });
    }

    pub fn promptLabel(self: *const FileBrowser) []const u8 {
        return switch (self.purpose) {
            .find_file => "Find file: ",
            .pick_directory => "Find files in directory: ",
        };
    }

    /// Entries whose names contain the input anywhere, ignoring case. All matches score
    /// the same, so they stay in the listing's order (directories first).
    pub fn score(name: []const u8, input: []const u8) ?u32 {
        return if (directory.containsIgnoringCase(name, input)) 0 else null;
    }

    /// Marks the characters the input matched, for highlighting: its first appearance.
    pub fn markMatches(name: []const u8, input: []const u8, matched: []bool) void {
        if (input.len == 0) return;
        const start = directory.indexOfIgnoringCase(name, input) orelse return;
        for (start..@min(start + input.len, matched.len)) |index| matched[index] = true;
    }

    /// Whether the path in the prompt names something real: the directory itself (nothing
    /// typed), or an entry whose name is exactly what's typed. That makes the prompt
    /// selectable, and selected by default.
    pub fn inputNamesSomething(self: *const FileBrowser, input: []const u8) bool {
        return input.len == 0 or self.listing.indexOfName(input) != null;
    }

    /// Typing "/" after a name enters it, like typing a path:
    /// "src/" enters src, "../" goes up, "~/" goes home, and "/" on its own goes to the root.
    /// Returns whether the character was handled here.
    pub fn handleCharacter(self: *FileBrowser, list: *Minibuffer, character: u8, home_path: []const u8) !bool {
        if (character != '/') return false;
        const typed = list.input();
        if (typed.len == 0) {
            try self.changeDirectory(list, "/");
        } else if (std.mem.eql(u8, typed, "~")) {
            try self.changeDirectory(list, home_path);
        } else if (std.mem.eql(u8, typed, "..")) {
            try self.goUpDirectory(list);
        } else if (std.mem.eql(u8, typed, ".")) {
            try list.setInput("");
        } else if (self.listing.indexOfName(typed)) |index| {
            if (self.listing.entries[index].is_directory) try self.enterDirectory(list, typed);
        }
        // Anything else: the slash is ignored.
        return true;
    }

    /// Tab: a directory is entered straight away; a file's name is filled in, ready for
    /// Return. With the prompt selected, Tab enters the directory the input names, if any.
    pub fn complete(self: *FileBrowser, list: *Minibuffer) !void {
        const entry = list.selectedEntry() orelse {
            const index = self.listing.indexOfName(list.input()) orelse return;
            if (self.listing.entries[index].is_directory) try self.enterDirectory(list, list.input());
            return;
        };
        if (entry.is_directory) return self.enterDirectory(list, entry.name);
        // The input now names an existing file, so the prompt becomes selected, ready for Return.
        try list.setInput(entry.name);
    }

    /// Return: a directory in the list is entered (like Tab). Only the prompt's own path
    /// (selected and highlighted) is opened, or searched when picking a directory.
    pub fn accept(self: *FileBrowser, list: *Minibuffer) !minibuffer.Action {
        if (list.selectedEntry()) |entry| {
            if (entry.is_directory) {
                try self.enterDirectory(list, entry.name);
                return .stay_open;
            }
            return .{ .open_path = try directory.joinPath(self.allocator, self.directory_path, entry.name) };
        }
        if (!list.promptIsSelectable()) return .no_match;
        const path = if (list.input().len == 0)
            try self.allocator.dupe(u8, self.directory_path)
        else
            try directory.joinPath(self.allocator, self.directory_path, list.input());
        return switch (self.purpose) {
            .find_file => .{ .open_path = path },
            .pick_directory => .{ .find_files_in = path },
        };
    }

    // ---- Moving between directories ----

    fn enterDirectory(self: *FileBrowser, list: *Minibuffer, name: []const u8) !void {
        const path = try directory.joinPath(self.allocator, self.directory_path, name);
        defer self.allocator.free(path);
        try self.changeDirectory(list, path);
    }

    /// Goes up one directory, with the prompt (the directory you're now in) selected, the
    /// same as when the minibuffer first opens.
    pub fn goUpDirectory(self: *FileBrowser, list: *Minibuffer) !void {
        if (std.mem.eql(u8, self.directory_path, "/")) return;
        try self.changeDirectory(list, directory.parentPath(self.directory_path));
    }

    /// Switches to another directory and clears the input. The new directory is read
    /// first, so if that fails (say, no permission) nothing changes.
    fn changeDirectory(self: *FileBrowser, list: *Minibuffer, path: []const u8) !void {
        const new_directory_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(new_directory_path);
        const new_listing = try readListing(self.allocator, new_directory_path, self.purpose);

        self.listing.deinit();
        self.allocator.free(self.directory_path);
        self.listing = new_listing;
        self.directory_path = new_directory_path;
        // Clearing the input selects the prompt: the directory you're now in.
        try list.setInput("");
    }
};
