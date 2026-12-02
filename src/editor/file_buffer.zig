//! A file being edited: its text and what's known about it (its language, its syntax
//! tree). It's shared by every pane showing the file; each pane has its own view of it
//! (cursor, scroll, ...: see text_view.zig), like Emacs's buffers and windows.

const std = @import("std");
const Buffer = @import("buffer.zig").Buffer;
const syntax = @import("syntax.zig");
const SyntaxTree = @import("syntax_tree.zig").SyntaxTree;
const grammars = @import("grammars.zig");
const GitGutter = @import("git_gutter.zig").GitGutter;
const directory = @import("directory.zig");

/// One file being edited: its text (`buffer`) and what's known about it, its language,
/// its comment marker, its syntax tree (which colours it) and its git changes (for the
/// gutter). Opening the same file again finds the one already open, so there's one per
/// open file, shared by every pane showing it; each of those panes has its own `TextView`
/// of it, with its own cursor and scroll.
///
/// Not every one is a file on disk: the minibuffer's input, the old side of a diff and a
/// file that has gone missing are `FileBuffer`s too (see the `init` functions below).
pub const FileBuffer = struct {
    allocator: std.mem.Allocator,
    buffer: Buffer,
    /// Which language to highlight the file as (from its name).
    language: syntax.Language,
    /// What starts a line comment in this file's language, for M-;.
    comment_prefix: []const u8,
    /// The file's syntax tree, when its language's grammar is installed (see
    /// grammars.zig). It colours the file; without one, the file is uncoloured.
    syntax_tree: ?SyntaxTree = null,
    /// Its git changes, for the gutter (fetched by the editor; see git_gutter.zig).
    git_gutter: GitGutter = .{},
    /// Where the last pane showing it left off, so the next pane to show it starts there.
    last_cursor: usize = 0,
    last_scroll: f32 = 0,
    /// The file on disk as this buffer last read or wrote it, to notice when something
    /// else writes it (see `checkDisk`). Null for text that isn't a file on disk.
    disk_stamp: ?directory.FileStamp = null,
    /// How the file on disk compares with this buffer, as of the last `checkDisk`.
    disk_status: DiskStatus = .in_step,

    /// How the file on disk compares with the buffer.
    pub const DiskStatus = enum {
        /// The buffer was read from (or saved to) the file as it is now.
        in_step,
        /// Something else wrote the file while the buffer had unsaved edits, so it wasn't
        /// reloaded (that would lose them). Saving asks first; `reload` takes the disk's.
        changed,
        /// The file is gone from disk. Saving writes it again.
        deleted,
    };

    /// What `checkDisk` found.
    pub const DiskCheck = enum {
        /// Nothing new (or not a file on disk).
        unchanged,
        /// The file changed and the buffer had no unsaved edits: it now has the file's text.
        reloaded,
        /// The file changed, but the buffer has unsaved edits: left alone, now `.changed`.
        changed_under_edits,
        /// The file was deleted: left alone, now `.deleted`.
        deleted,
    };

    pub fn open(allocator: std.mem.Allocator, file_path: []const u8) !FileBuffer {
        // Stamped before it's read: if the file changes in between, it's read again on the
        // next check, rather than the change being missed.
        const stamp = directory.fileStamp(file_path);
        return .{
            .allocator = allocator,
            .disk_stamp = stamp,
            .buffer = try Buffer.initFromFile(allocator, file_path),
            .language = syntax.Language.forPath(file_path),
            .comment_prefix = commentPrefixFor(file_path),
        };
    }

    /// Text that isn't a file, like the minibuffer's input.
    pub fn initWithText(allocator: std.mem.Allocator, text: []const u8) !FileBuffer {
        return .{
            .allocator = allocator,
            .buffer = try Buffer.initWithText(allocator, text),
            .language = .plain,
            .comment_prefix = "//",
            .last_cursor = text.len,
        };
    }

    /// A version of the file at `file_path` that isn't the file itself (like the one in
    /// the last commit): coloured and commented as that file is, but saved nowhere.
    pub fn initVersion(allocator: std.mem.Allocator, text: []const u8, file_path: []const u8) !FileBuffer {
        return .{
            .allocator = allocator,
            .buffer = try Buffer.initWithText(allocator, text),
            .language = syntax.Language.forPath(file_path),
            .comment_prefix = commentPrefixFor(file_path),
        };
    }

    /// A file that isn't on disk (any more): empty, but with its path, for unsaved text a
    /// session put back after the file went.
    pub fn initMissing(allocator: std.mem.Allocator, file_path: []const u8) !FileBuffer {
        var buffer = try Buffer.initWithText(allocator, "");
        errdefer buffer.deinit();
        buffer.file_path = try allocator.dupe(u8, file_path);
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .language = syntax.Language.forPath(file_path),
            .comment_prefix = commentPrefixFor(file_path),
        };
    }

    pub fn deinit(self: *FileBuffer) void {
        if (self.syntax_tree) |*tree| tree.deinit();
        self.git_gutter.deinit(self.allocator);
        self.buffer.deinit();
    }

    pub fn path(self: *const FileBuffer) []const u8 {
        return self.buffer.file_path orelse "";
    }

    // ---- Keeping in step with the file on disk ----

    /// Writes the buffer to its file, and remembers the file as written, so this save
    /// isn't later taken for someone else's change.
    pub fn save(self: *FileBuffer) !void {
        try self.buffer.save();
        self.disk_stamp = directory.fileStamp(self.path());
        self.disk_status = .in_step;
    }

    /// Looks at the file on disk (one stat), and if something else wrote it since this
    /// buffer last read or saved it: reloads it when there are no unsaved edits to lose,
    /// otherwise just notes it in `disk_status`. Each change is reported once. The editor
    /// calls this about once a second for every open file.
    pub fn checkDisk(self: *FileBuffer) DiskCheck {
        // Text that isn't a file (the minibuffer, an old version in a diff).
        if (self.path().len == 0) return .unchanged;
        const now = directory.fileStamp(self.path());
        const is_same = if (now) |stamp| (if (self.disk_stamp) |before| stamp.eql(before) else false) else self.disk_stamp == null;
        if (is_same) return .unchanged;
        self.disk_stamp = now;
        if (now == null) {
            self.disk_status = .deleted;
            return .deleted;
        }
        if (self.buffer.is_modified) {
            self.disk_status = .changed;
            return .changed_under_edits;
        }
        self.reload() catch return .unchanged;
        return .reloaded;
    }

    /// Takes the file's text from disk, dropping any unsaved edits (they can be had back
    /// with undo). Only the lines that differ change, so each pane's cursor stays where
    /// it was wherever the lines around it are the same (see `Buffer.replaceAllByLines`).
    pub fn reload(self: *FileBuffer) !void {
        const stamp = directory.fileStamp(self.path()) orelse return error.FileNotFound;
        var from_disk = try Buffer.initFromFile(self.allocator, self.path());
        defer from_disk.deinit();
        try self.buffer.replaceAllByLines(from_disk.contiguousText());
        self.buffer.is_modified = false;
        self.disk_stamp = stamp;
        self.disk_status = .in_step;
    }

    /// Starts keeping a syntax tree with `grammar`, which then colours the file.
    pub fn useGrammar(self: *FileBuffer, grammar: *const grammars.Grammar) void {
        if (self.syntax_tree != null) return;
        self.syntax_tree = SyntaxTree.init(self.allocator, grammar) catch return;
        self.buffer.records_syntax_edits = true;
        self.buffer.syntax_edits.clearRetainingCapacity();
    }
};

/// The line-comment marker for a file, from its name. Defaults to "//".
fn commentPrefixFor(file_path: []const u8) []const u8 {
    const Language = struct { extensions: []const []const u8, prefix: []const u8 };
    const languages = [_]Language{
        .{ .extensions = &.{ ".py", ".sh", ".bash", ".zsh", ".bashrc", ".zshrc", ".profile", ".rb", ".toml", ".yaml", ".yml", ".nix", "Makefile" }, .prefix = "#" },
        .{ .extensions = &.{ ".el", ".lisp", ".clj", ".scm" }, .prefix = ";;" },
        .{ .extensions = &.{ ".lua", ".sql", ".hs" }, .prefix = "--" },
    };
    for (languages) |language| {
        for (language.extensions) |extension| {
            if (std.mem.endsWith(u8, file_path, extension)) return language.prefix;
        }
    }
    return "//";
}

test "every FileBuffer field is saved in a session, or deliberately left out" {
    // Its text is saved only when it has unsaved changes (otherwise it's read from disk again).
    @import("session.zig").expectEveryFieldDecided(FileBuffer, &.{ "buffer", "last_cursor", "last_scroll" }, &.{
        // Worked out again from its path.
        "allocator", "language", "comment_prefix", "syntax_tree",
        // Looked at again on disk.
        "disk_stamp", "disk_status",
        // Fetched again from git.
        "git_gutter",
    });
}
