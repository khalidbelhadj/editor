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

pub const Line = struct {
    kind: Kind,
    /// Without the leading ' ', '-' or '+'.
    text: []const u8,

    pub const Kind = enum { context, removed, added };
};

pub const ChangedFile = struct {
    /// Relative to the repository's root, like "src/editor/git.zig".
    path: []const u8,
    added_count: usize = 0,
    removed_count: usize = 0,
    changes: []const Change = &.{},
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

        var untracked: std.ArrayList(ChangedFile) = .empty;
        var names = std.mem.tokenizeScalar(u8, untracked_list, '\n');
        while (names.next()) |name| try untracked.append(memory, .{ .path = name });

        return .{
            .arena = arena,
            .root = root,
            .branch = branch,
            .untracked = untracked.items,
            .unstaged = try parseDiff(memory, unstaged_diff),
            .staged = try parseDiff(memory, staged_diff),
        };
    }

    pub fn deinit(self: *Status) void {
        self.arena.deinit();
    }
};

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
