//! Finding every file under a directory, for C-x p f, plus a guess at which directory
//! you'd want to search.

const std = @import("std");
const core = @import("core");
const c = core.c;
const directory = @import("directory.zig");

/// Stop collecting after this many files, so a huge folder (like your home directory)
/// doesn't freeze the editor.
pub const max_file_count = 50_000;

/// Folders never searched when walking a directory (git repositories use .gitignore instead).
/// Hidden folders, starting with ".", are skipped too.
const skipped_folder_names = [_][]const u8{ "node_modules", "zig-out", "target" };

/// Signs that a folder is the top of some code, checked after .git: a build file of any
/// language the editor knows. The one list for every part of the editor asking where a
/// project starts (C-x p, project search, the graph and its index).
pub const project_markers = [_][]const u8{
    "build.zig", // Zig
    "pom.xml", "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", // Java
    "package.json", "tsconfig.json", // JavaScript, TypeScript
    "Cargo.toml", "go.mod", "pyproject.toml", "CMakeLists.txt", "Makefile",
};

/// Where C-x p f's directory prompt starts, given where you are now: the nearest folder at
/// or above `path` that contains .git; failing that, the nearest with a build file; failing
/// that, `path` itself. The result is always `path` or a prefix of it.
pub fn suggestSearchDirectory(path: []const u8) []const u8 {
    return projectRootFor(path) orelse path;
}

/// The project `path` is in: the nearest folder at or above it that contains .git;
/// failing that, the nearest with a build file. Null if there's neither.
pub fn projectRootFor(path: []const u8) ?[]const u8 {
    if (nearestFolderContaining(path, &.{".git"})) |folder| return folder;
    return nearestFolderContaining(path, &project_markers);
}

fn nearestFolderContaining(path: []const u8, marker_names: []const []const u8) ?[]const u8 {
    var folder = path;
    while (true) {
        for (marker_names) |marker_name| {
            if (exists(folder, marker_name)) return folder;
        }
        if (std.mem.eql(u8, folder, "/")) return null;
        folder = directory.parentPath(folder);
    }
}

fn exists(folder: []const u8, name: []const u8) bool {
    var path_buffer: [c.PATH_MAX]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buffer, "{s}/{s}", .{ folder, name }) catch return false;
    var details: c.struct_stat = undefined;
    return c.stat(path.ptr, &details) == 0;
}

/// Every file under `root_path`, named by its path relative to the root ("src/main.zig").
/// Inside a git repository this asks git, which respects .gitignore; otherwise it walks
/// the folders itself. Sorted by path.
pub fn listFilesUnder(allocator: std.mem.Allocator, root_path: []const u8) !directory.Listing {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_allocator = arena.allocator();

    var entries: std.ArrayList(directory.Entry) = .empty;
    const asked_git = try addFilesFromGit(arena_allocator, root_path, &entries);
    if (!asked_git) try addFilesByWalking(arena_allocator, root_path, "", &entries);

    std.mem.sort(directory.Entry, entries.items, {}, struct {
        fn byPath(_: void, left: directory.Entry, right: directory.Entry) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.byPath);
    return .{ .entries = entries.items, .arena = arena };
}

/// Runs `git ls-files` in the folder: tracked files, plus new ones that aren't ignored.
/// Returns false if that folder isn't in a git repository (or git isn't installed).
fn addFilesFromGit(arena_allocator: std.mem.Allocator, root_path: []const u8, entries: *std.ArrayList(directory.Entry)) !bool {
    // The shell needs the path in single quotes, with any ' inside written as '\''.
    var quoted_path: std.ArrayList(u8) = .empty;
    for (root_path) |character| {
        if (character == '\'') try quoted_path.appendSlice(arena_allocator, "'\\''") else try quoted_path.append(arena_allocator, character);
    }
    const command = try std.fmt.allocPrintSentinel(
        arena_allocator,
        "git -C '{s}' ls-files -z --cached --others --exclude-standard 2>/dev/null",
        .{quoted_path.items},
        0,
    );

    // popen runs a shell command and lets us read what it prints.
    const pipe = c.popen(command.ptr, "r") orelse return false;
    var output: std.ArrayList(u8) = .empty;
    var read_buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const byte_count = c.fread(&read_buffer, 1, read_buffer.len, pipe);
        if (byte_count == 0) break;
        try output.appendSlice(arena_allocator, read_buffer[0..byte_count]);
    }
    const exit_status = c.pclose(pipe);
    if (exit_status != 0) return false;

    // -z separates the paths with zero bytes (so names with spaces or newlines are fine).
    var relative_paths = std.mem.splitScalar(u8, output.items, 0);
    while (relative_paths.next()) |relative_path| {
        if (relative_path.len == 0) continue;
        if (entries.items.len == max_file_count) break;
        const full_path = try directory.joinPath(arena_allocator, root_path, relative_path);
        const entry = try directory.entryForPath(arena_allocator, full_path, relative_path);
        // Git also lists deleted-but-tracked files (no details) and submodules (folders).
        if (entry.is_directory or entry.modified_time_in_seconds == 0) continue;
        try entries.append(arena_allocator, entry);
    }
    return true;
}

/// Walks the folders under `root_path`, adding every file. Skips hidden folders and the
/// usual build output folders, and doesn't follow symlinked folders (they can loop).
fn addFilesByWalking(
    arena_allocator: std.mem.Allocator,
    root_path: []const u8,
    relative_folder: []const u8,
    entries: *std.ArrayList(directory.Entry),
) !void {
    const folder_path = if (relative_folder.len == 0) root_path else try directory.joinPath(arena_allocator, root_path, relative_folder);
    const folder_path_z = try arena_allocator.dupeZ(u8, folder_path);
    const folder = c.opendir(folder_path_z) orelse return; // unreadable: skip it
    defer _ = c.closedir(folder);

    while (c.readdir(folder)) |folder_entry| {
        if (entries.items.len == max_file_count) return;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&folder_entry.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

        const relative_path = if (relative_folder.len == 0) try arena_allocator.dupe(u8, name) else try std.fmt.allocPrint(arena_allocator, "{s}/{s}", .{ relative_folder, name });
        const full_path = try directory.joinPath(arena_allocator, root_path, relative_path);

        // lstat, unlike stat, doesn't follow symlinks: a link to a folder isn't walked into.
        var details: c.struct_stat = undefined;
        const full_path_z = try arena_allocator.dupeZ(u8, full_path);
        if (c.lstat(full_path_z, &details) != 0) continue;
        const file_type = details.st_mode & c.S_IFMT;

        if (file_type == c.S_IFDIR) {
            if (name[0] == '.' or isSkippedFolder(name)) continue;
            try addFilesByWalking(arena_allocator, root_path, relative_path, entries);
        } else if (file_type == c.S_IFREG) {
            try entries.append(arena_allocator, try directory.entryForPath(arena_allocator, full_path, relative_path));
        }
    }
}

fn isSkippedFolder(name: []const u8) bool {
    for (skipped_folder_names) |skipped_name| {
        if (std.mem.eql(u8, name, skipped_name)) return true;
    }
    return false;
}
