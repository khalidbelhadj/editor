//! Reading a repository's state by running the `git` command, the way Magit does, and
//! turning its text output into data the status view can draw.

const std = @import("std");

/// The lines of one change: what `git diff` calls a hunk (an "@@ ... @@" block).
pub const Change = struct {
    /// First line of the change in the old and new file (0-based).
    old_start: usize,
    new_start: usize,
    lines: []const Line,
};

/// One line of a `Change`, as `git diff` prints it: unchanged context, removed or added.
pub const Line = struct {
    kind: Kind,
    /// Without the leading ' ', '-' or '+'.
    text: []const u8,

    /// Which of the three a line is (its leading ' ', '-' or '+').
    pub const Kind = enum { context, removed, added };
};

/// One file with changes: a row under the git status's Untracked, Unstaged or Staged
/// sections, or in a commit's list of files. It holds the path, how many lines were added
/// and removed, and the changes themselves (only the status reads those; untracked files
/// and a commit's files leave them empty).
pub const ChangedFile = struct {
    /// Relative to the repository's root, like "src/editor/git.zig".
    path: []const u8,
    added_count: usize = 0,
    removed_count: usize = 0,
    changes: []const Change = &.{},
};

/// One commit, as the status view's "Recent commits" lists it.
pub const Commit = struct {
    hash: []const u8,
    short_hash: []const u8,
    /// The first line of the message.
    subject: []const u8,
};

/// Everything the status view shows. All of it lives in one arena, freed together.
pub const Status = struct {
    arena: std.heap.ArenaAllocator,
    /// The repository's top directory (absolute).
    root: []const u8,
    /// The checked-out branch, or empty when not on one.
    branch: []const u8,
    untracked: []const ChangedFile,
    /// Changed in the working tree but not staged.
    unstaged: []const ChangedFile,
    staged: []const ChangedFile,
    /// The latest commits on this branch, newest first.
    recent_commits: []const Commit,

    /// Reads the status of the repository containing `directory_path`.
    pub fn read(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8) !Status {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();

        const root = std.mem.trimEnd(u8, try runGit(memory, io, directory_path, &.{ "rev-parse", "--show-toplevel" }), "\n");
        const branch = std.mem.trimEnd(u8, try runGit(memory, io, root, &.{ "branch", "--show-current" }), "\n");
        // One line of unchanged context around each change: enough to see where it is.
        const unstaged_diff = try runGit(memory, io, root, &.{ "diff", "--no-color", "--no-ext-diff", "-U1" });
        const staged_diff = try runGit(memory, io, root, &.{ "diff", "--cached", "--no-color", "--no-ext-diff", "-U1" });
        const untracked_list = try runGit(memory, io, root, &.{ "ls-files", "--others", "--exclude-standard" });

        // A new repository has no commits yet, which git log reports as an error.
        const log = runGit(memory, io, root, &.{ "log", "-n", recent_commit_count, "--format=%H%x1f%h%x1f%s" }) catch |err| switch (err) {
            error.GitFailed => "",
            else => return err,
        };

        var untracked: std.ArrayList(ChangedFile) = .empty;
        var names = std.mem.tokenizeScalar(u8, untracked_list, '\n');
        while (names.next()) |name| try untracked.append(memory, .{ .path = name });

        const unstaged = try parseDiff(memory, unstaged_diff);
        const staged = try parseDiff(memory, staged_diff);
        const recent_commits = try parseLog(memory, log);
        // The arena is copied into the result last, after everything is allocated from it:
        // a copy taken earlier wouldn't know about memory allocated after it, and leak it.
        return .{
            .arena = arena,
            .root = root,
            .branch = branch,
            .untracked = untracked.items,
            .unstaged = unstaged,
            .staged = staged,
            .recent_commits = recent_commits,
        };
    }

    pub fn deinit(self: *Status) void {
        self.arena.deinit();
    }
};

/// How many commits "Recent commits" shows, like Magit.
const recent_commit_count = "10";

/// What one commit changed: its message, who made it and when, and its files.
pub const CommitDetails = struct {
    arena: std.heap.ArenaAllocator,
    hash: []const u8,
    short_hash: []const u8,
    author: []const u8,
    /// Like "3 days ago".
    relative_date: []const u8,
    /// The whole message: the subject line, then any more lines.
    message: []const u8,
    /// Each with its added and removed line counts (no changes: the diff view shows those).
    files: []const ChangedFile,

    pub fn read(allocator: std.mem.Allocator, io: std.Io, root: []const u8, hash: []const u8) !CommitDetails {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        // The fields, split by a character no message contains (the ASCII unit separator).
        const header = try runGit(memory, io, root, &.{ "show", "-s", "--format=%H%x1f%h%x1f%an%x1f%ar%x1f%B", hash });
        var fields = std.mem.splitScalar(u8, header, 0x1f);
        const full_hash = fields.next() orelse return error.GitFailed;
        const short_hash = fields.next() orelse return error.GitFailed;
        const author = fields.next() orelse return error.GitFailed;
        const relative_date = fields.next() orelse return error.GitFailed;
        const message = std.mem.trim(u8, fields.rest(), "\n");
        // "12\t3\tsrc/main.zig" per file: lines added, removed, the path ("-" counts for binary files).
        const numbers = try runGit(memory, io, root, &.{ "show", "--numstat", "--no-renames", "--format=", hash });
        const files = try parseNumstat(memory, numbers);
        // The arena is copied last, after everything is allocated from it (see Status.read).
        return .{
            .arena = arena,
            .hash = full_hash,
            .short_hash = short_hash,
            .author = author,
            .relative_date = relative_date,
            .message = message,
            .files = files,
        };
    }

    pub fn deinit(self: *CommitDetails) void {
        self.arena.deinit();
    }
};

/// `git log --format=%H%x1f%h%x1f%s` output: one commit per line, its fields split by 0x1f.
fn parseLog(allocator: std.mem.Allocator, log: []const u8) ![]const Commit {
    var commits: std.ArrayList(Commit) = .empty;
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, 0x1f);
        const hash = fields.next() orelse continue;
        const short_hash = fields.next() orelse continue;
        try commits.append(allocator, .{ .hash = hash, .short_hash = short_hash, .subject = fields.rest() });
    }
    return commits.items;
}

/// `git show --numstat` output: "added<TAB>removed<TAB>path" per file.
fn parseNumstat(allocator: std.mem.Allocator, numstat: []const u8) ![]const ChangedFile {
    var files: std.ArrayList(ChangedFile) = .empty;
    var lines = std.mem.tokenizeScalar(u8, numstat, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const added = fields.next() orelse continue;
        const removed = fields.next() orelse continue;
        try files.append(allocator, .{
            .path = fields.rest(),
            .added_count = std.fmt.parseInt(usize, added, 10) catch 0,
            .removed_count = std.fmt.parseInt(usize, removed, 10) catch 0,
        });
    }
    return files.items;
}

/// Runs `git -C directory <arguments>` and returns what it printed.
/// Fails with `error.GitFailed` if git does (say, not inside a repository).
pub fn runGit(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8, arguments: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "-C", directory_path });
    try argv.appendSlice(allocator, arguments);
    const result = try std.process.run(allocator, io, .{ .argv = argv.items });
    defer allocator.free(result.stderr);
    const succeeded = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!succeeded) {
        allocator.free(result.stdout);
        return error.GitFailed;
    }
    return result.stdout;
}

/// Turns `git diff` output (the "unified" format) into files and their changes:
///
///   diff --git a/src/main.zig b/src/main.zig
///   --- a/src/main.zig
///   +++ b/src/main.zig
///   @@ -10,3 +10,4 @@ pub fn main() !void {
///    unchanged line
///   -removed line
///   +added line
///
/// The slices point into `diff_text`, which must outlive the result.
pub fn parseDiff(allocator: std.mem.Allocator, diff_text: []const u8) ![]const ChangedFile {
    var files: std.ArrayList(ChangedFile) = .empty;
    var changes: std.ArrayList(Change) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    var current_file: ?ChangedFile = null;
    var current_change: ?Change = null;

    var text_lines = std.mem.splitScalar(u8, diff_text, '\n');
    while (text_lines.next()) |text_line| {
        if (std.mem.startsWith(u8, text_line, "diff --git ")) {
            try finishChange(allocator, &current_change, &changes, &lines);
            try finishFile(allocator, &current_file, &files, &changes);
            // "diff --git a/old b/new": the new name is after the last " b/".
            const marker = std.mem.lastIndexOf(u8, text_line, " b/") orelse continue;
            current_file = .{ .path = text_line[marker + 3 ..] };
        } else if (std.mem.startsWith(u8, text_line, "@@")) {
            try finishChange(allocator, &current_change, &changes, &lines);
            const starts = parseChangeHeader(text_line) orelse continue;
            current_change = .{ .old_start = starts.old, .new_start = starts.new, .lines = &.{} };
        } else if (current_change != null and text_line.len > 0) {
            const file = &(current_file orelse continue);
            const kind: Line.Kind = switch (text_line[0]) {
                ' ' => .context,
                '-' => .removed,
                '+' => .added,
                else => continue, // like "\ No newline at end of file"
            };
            if (kind == .removed) file.removed_count += 1;
            if (kind == .added) file.added_count += 1;
            try lines.append(allocator, .{ .kind = kind, .text = text_line[1..] });
        }
        // Anything else is a header line ("index ...", "--- a/...", "new file mode ...").
    }
    try finishChange(allocator, &current_change, &changes, &lines);
    try finishFile(allocator, &current_file, &files, &changes);
    return files.items;
}

fn finishChange(allocator: std.mem.Allocator, change: *?Change, changes: *std.ArrayList(Change), lines: *std.ArrayList(Line)) !void {
    var finished = change.* orelse return;
    finished.lines = try lines.toOwnedSlice(allocator);
    try changes.append(allocator, finished);
    change.* = null;
}

fn finishFile(allocator: std.mem.Allocator, file: *?ChangedFile, files: *std.ArrayList(ChangedFile), changes: *std.ArrayList(Change)) !void {
    var finished = file.* orelse return;
    finished.changes = try changes.toOwnedSlice(allocator);
    try files.append(allocator, finished);
    file.* = null;
}

/// "@@ -10,3 +12,4 @@ ..." -> where the change starts on each side, 0-based. A side
/// with no lines ("-10,0") names the line before the gap, so it's one less than usual.
fn parseChangeHeader(header: []const u8) ?struct { old: usize, new: usize } {
    var parts = std.mem.tokenizeScalar(u8, header, ' ');
    _ = parts.next(); // "@@"
    const old = parseRange(parts.next() orelse return null) orelse return null;
    const new = parseRange(parts.next() orelse return null) orelse return null;
    return .{ .old = old, .new = new };
}

/// "-10,3" or "+12" -> the 0-based first line.
fn parseRange(range: []const u8) ?usize {
    if (range.len < 2) return null;
    const numbers = range[1..];
    const comma = std.mem.indexOfScalar(u8, numbers, ',');
    const start = std.fmt.parseInt(usize, numbers[0 .. comma orelse numbers.len], 10) catch return null;
    const count = if (comma) |index| std.fmt.parseInt(usize, numbers[index + 1 ..], 10) catch return null else 1;
    // An empty side names the line *before* the gap; the change sits just after it.
    return if (count == 0) start else start -| 1;
}

// ---- Tests ----

test "parses git log and numstat output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const commits = try parseLog(arena.allocator(), "aaaa\x1faa\x1fFirst\nbbbb\x1fbb\x1fSecond: with a colon\n");
    try std.testing.expectEqual(2, commits.len);
    try std.testing.expectEqualStrings("aa", commits[0].short_hash);
    try std.testing.expectEqualStrings("Second: with a colon", commits[1].subject);

    const files = try parseNumstat(arena.allocator(), "12\t3\tsrc/main.zig\n-\t-\tassets/logo.png\n");
    try std.testing.expectEqual(2, files.len);
    try std.testing.expectEqualStrings("src/main.zig", files[0].path);
    try std.testing.expectEqual(12, files[0].added_count);
    try std.testing.expectEqual(3, files[0].removed_count);
    try std.testing.expectEqual(0, files[1].added_count); // a binary file
}

test "parses files, changes and counts from git diff output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diff_text =
        \\diff --git a/src/a.zig b/src/a.zig
        \\index 1111111..2222222 100644
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -3,3 +3,3 @@ fn one() void {
        \\ keep
        \\-old
        \\+new
        \\@@ -20,0 +21,2 @@ fn two() void {
        \\+added one
        \\+added two
        \\diff --git a/b.txt b/b.txt
        \\deleted file mode 100644
        \\--- a/b.txt
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-gone
        \\\ No newline at end of file
        \\
    ;
    const files = try parseDiff(arena.allocator(), diff_text);
    try std.testing.expectEqual(2, files.len);

    const a = files[0];
    try std.testing.expectEqualStrings("src/a.zig", a.path);
    try std.testing.expectEqual(3, a.added_count);
    try std.testing.expectEqual(1, a.removed_count);
    try std.testing.expectEqual(2, a.changes.len);
    try std.testing.expectEqual(2, a.changes[0].old_start);
    try std.testing.expectEqual(3, a.changes[0].lines.len);
    try std.testing.expectEqual(Line.Kind.removed, a.changes[0].lines[1].kind);
    try std.testing.expectEqualStrings("new", a.changes[0].lines[2].text);
    try std.testing.expectEqual(20, a.changes[1].old_start);
    try std.testing.expectEqual(20, a.changes[1].new_start);

    const b = files[1];
    try std.testing.expectEqualStrings("b.txt", b.path);
    try std.testing.expectEqual(0, b.added_count);
    try std.testing.expectEqual(1, b.removed_count);
    try std.testing.expectEqual(1, b.changes[0].lines.len);
}
