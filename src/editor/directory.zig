//! Reading a directory's contents, plus the path and formatting helpers that go with it.
//! Uses the C library (opendir, stat) because it gives us permissions and times directly.

const std = @import("std");
const core = @import("core");
const c = core.c;

/// One file or directory in a `Listing`: its name (not its full path), and what stat
/// says about it, for dired's columns and the file browser.
pub const Entry = struct {
    name: []const u8,
    is_directory: bool,
    size_in_bytes: u64,
    /// The Unix permission bits, like 0o755.
    permission_bits: u32,
    /// When the file last changed, in seconds since 1970.
    modified_time_in_seconds: i64,
};

/// Everything in one directory, sorted: directories first, then files, each alphabetical
/// ignoring case. All memory lives in one arena, freed together by `deinit`.
pub const Listing = struct {
    entries: []Entry,
    arena: std.heap.ArenaAllocator,

    /// What to leave in or out when reading a directory (dired and the file browser
    /// each ask for different things).
    pub const Options = struct {
        /// Adds ".." at the top, for going up a directory (dired shows it; find-file doesn't).
        include_parent_entry: bool = false,
        /// Leaves out files, for picking a directory.
        directories_only: bool = false,
    };

    pub fn read(allocator: std.mem.Allocator, directory_path: []const u8, options: Options) !Listing {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_allocator = arena.allocator();

        const directory_path_z = try arena_allocator.dupeZ(u8, directory_path);
        const directory = c.opendir(directory_path_z) orelse return error.CannotOpenDirectory;
        defer _ = c.closedir(directory);

        var entries: std.ArrayList(Entry) = .empty;
        while (c.readdir(directory)) |directory_entry| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&directory_entry.*.d_name)));
            const is_current_directory = std.mem.eql(u8, name, ".");
            const is_parent = std.mem.eql(u8, name, "..");
            if (is_current_directory) continue;
            if (is_parent and !options.include_parent_entry) continue;

            const full_path = try joinPath(arena_allocator, directory_path, name);
            const entry = try entryForPath(arena_allocator, full_path, name);
            if (options.directories_only and !entry.is_directory) continue;
            try entries.append(arena_allocator, entry);
        }

        std.mem.sort(Entry, entries.items, {}, entryLessThan);
        return .{ .entries = entries.items, .arena = arena };
    }

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
    }

    /// The entry with exactly this name, if there is one.
    pub fn indexOfName(self: *const Listing, name: []const u8) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, name)) return index;
        }
        return null;
    }
};

/// The details of one file or directory. `name` is what the entry is called in a list.
pub fn entryForPath(arena_allocator: std.mem.Allocator, full_path: []const u8, name: []const u8) !Entry {
    var entry: Entry = .{
        .name = try arena_allocator.dupe(u8, name),
        .is_directory = false,
        .size_in_bytes = 0,
        .permission_bits = 0,
        .modified_time_in_seconds = 0,
    };
    // stat follows symlinks, so a link to a directory counts as a directory.
    // If it fails (say, a broken link), the entry keeps its zeroed details.
    var details: c.struct_stat = undefined;
    const full_path_z = try arena_allocator.dupeZ(u8, full_path);
    if (c.stat(full_path_z, &details) == 0) {
        entry.is_directory = (details.st_mode & c.S_IFMT) == c.S_IFDIR;
        entry.size_in_bytes = @intCast(details.st_size);
        entry.permission_bits = details.st_mode & 0o777;
        entry.modified_time_in_seconds = details.st_mtimespec.tv_sec;
    }
    return entry;
}

/// ".." first, then directories, then files; alphabetical ignoring case within each.
fn entryLessThan(_: void, left: Entry, right: Entry) bool {
    const left_is_parent = std.mem.eql(u8, left.name, "..");
    const right_is_parent = std.mem.eql(u8, right.name, "..");
    if (left_is_parent != right_is_parent) return left_is_parent;
    if (left.is_directory != right.is_directory) return left.is_directory;
    return std.ascii.lessThanIgnoreCase(left.name, right.name);
}

// ---- Paths ----
// Directory paths are absolute and have no trailing slash, except the root, "/".

pub fn joinPath(allocator: std.mem.Allocator, directory_path: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, directory_path, "/")) return std.fmt.allocPrint(allocator, "/{s}", .{name});
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory_path, name });
}

/// "/a/b/c" gives "/a/b"; "/a" gives "/".
pub fn parentPath(path: []const u8) []const u8 {
    const last_slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    if (last_slash == 0) return "/";
    return path[0..last_slash];
}

/// "/a/b/c" gives "c".
pub fn lastPathComponent(path: []const u8) []const u8 {
    const last_slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[last_slash + 1 ..];
}

/// Turns a path the user gave (maybe relative, maybe with ".." in it) into a clean absolute one.
pub fn absolutePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    var resolved: [c.PATH_MAX]u8 = undefined;
    if (c.realpath(path_z, &resolved) == null) return error.PathNotFound;
    return allocator.dupe(u8, std.mem.sliceTo(&resolved, 0));
}

/// Whether anything (a file or a directory) is at `path`.
pub fn exists(path: []const u8) bool {
    var path_z: [c.PATH_MAX]u8 = undefined;
    if (path.len >= path_z.len) return false;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    var details: c.struct_stat = undefined;
    return c.stat(&path_z, &details) == 0;
}

pub fn isDirectory(path: []const u8) bool {
    var path_z: [c.PATH_MAX]u8 = undefined;
    if (path.len >= path_z.len) return false;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    var details: c.struct_stat = undefined;
    if (c.stat(&path_z, &details) != 0) return false;
    return (details.st_mode & c.S_IFMT) == c.S_IFDIR;
}

// ---- Noticing a file change on disk ----

/// What a file on disk looked like at one moment: when it was last written, to the
/// nanosecond, and how long it was. If either differs later, something wrote the file in
/// between. (Comparing the text itself would be surer, but means reading every open file
/// every time; this is one stat.)
pub const FileStamp = struct {
    modified_seconds: i64,
    modified_nanoseconds: i64,
    size_in_bytes: i64,

    pub fn eql(a: FileStamp, b: FileStamp) bool {
        return a.modified_seconds == b.modified_seconds and a.modified_nanoseconds == b.modified_nanoseconds and a.size_in_bytes == b.size_in_bytes;
    }
};

/// The file at `path`, as it is now; null if there's nothing there (or it can't be read).
pub fn fileStamp(path: []const u8) ?FileStamp {
    var path_z: [c.PATH_MAX]u8 = undefined;
    if (path.len == 0 or path.len >= path_z.len) return null;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    var details: c.struct_stat = undefined;
    if (c.stat(&path_z, &details) != 0) return null;
    return .{
        .modified_seconds = @intCast(details.st_mtimespec.tv_sec),
        .modified_nanoseconds = @intCast(details.st_mtimespec.tv_nsec),
        .size_in_bytes = @intCast(details.st_size),
    };
}

/// Shows the home directory as "~", like shells and Emacs do. Directories get a trailing
/// slash when `is_directory`, so "/Users/me/src" shows as "~/src/".
pub fn formatPathForDisplay(buffer: []u8, path: []const u8, home_path: []const u8, is_directory: bool) []const u8 {
    const trailing_slash = if (is_directory and !std.mem.eql(u8, path, "/")) "/" else "";
    const is_inside_home = home_path.len > 0 and std.mem.startsWith(u8, path, home_path) and
        (path.len == home_path.len or path[home_path.len] == '/');
    if (is_inside_home) {
        return std.fmt.bufPrint(buffer, "~{s}{s}", .{ path[home_path.len..], trailing_slash }) catch path;
    }
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ path, trailing_slash }) catch path;
}

// ---- Formatting entry details ----

/// Like `ls -l`: "drwxr-xr-x". The first letter is 'd' for directories.
pub fn formatPermissions(buffer: *[10]u8, entry: Entry) []const u8 {
    buffer[0] = if (entry.is_directory) 'd' else '-';
    const letters = "rwxrwxrwx";
    for (0..9) |index| {
        const bit = @as(u32, 1) << @intCast(8 - index);
        buffer[1 + index] = if (entry.permission_bits & bit != 0) letters[index] else '-';
    }
    return buffer;
}

/// Like `ls -lh`: "12", "3.7k", "1.1M".
pub fn formatSize(buffer: []u8, size_in_bytes: u64) []const u8 {
    if (size_in_bytes < 1024) return std.fmt.bufPrint(buffer, "{d}", .{size_in_bytes}) catch "?";
    const units = "kMGT";
    var size: f64 = @floatFromInt(size_in_bytes);
    var unit_index: usize = 0;
    size /= 1024;
    while (size >= 1024 and unit_index + 1 < units.len) : (unit_index += 1) size /= 1024;
    return std.fmt.bufPrint(buffer, "{d:.1}{c}", .{ size, units[unit_index] }) catch "?";
}

/// "just now", "5 minutes ago", "3 days ago", "2 years ago".
pub fn formatTimeAgo(buffer: []u8, modified_time_in_seconds: i64, now_in_seconds: i64) []const u8 {
    const seconds_ago = @max(0, now_in_seconds - modified_time_in_seconds);
    const Unit = struct { name: []const u8, seconds: i64 };
    const units = [_]Unit{
        .{ .name = "year", .seconds = 365 * 24 * 60 * 60 },
        .{ .name = "month", .seconds = 30 * 24 * 60 * 60 },
        .{ .name = "week", .seconds = 7 * 24 * 60 * 60 },
        .{ .name = "day", .seconds = 24 * 60 * 60 },
        .{ .name = "hour", .seconds = 60 * 60 },
        .{ .name = "minute", .seconds = 60 },
    };
    for (units) |unit| {
        const count = @divFloor(seconds_ago, unit.seconds);
        if (count >= 1) {
            const plural = if (count == 1) "" else "s";
            return std.fmt.bufPrint(buffer, "{d} {s}{s} ago", .{ count, unit.name, plural }) catch "?";
        }
    }
    return "just now";
}

/// Like `ls -l`: "Nov 22 10:15" for the last six months, "Nov 22  2024" for older.
pub fn formatDate(buffer: []u8, modified_time_in_seconds: i64, now_in_seconds: i64) []const u8 {
    const six_months_in_seconds = 182 * 24 * 60 * 60;
    const is_recent = now_in_seconds - modified_time_in_seconds < six_months_in_seconds;
    const format: [*:0]const u8 = if (is_recent) "%b %e %H:%M" else "%b %e  %Y";

    const time: c.time_t = @intCast(modified_time_in_seconds);
    var local_time: c.struct_tm = undefined;
    if (c.localtime_r(&time, &local_time) == null) return "?";
    const length = c.strftime(buffer.ptr, buffer.len, format, &local_time);
    return buffer[0..length];
}

pub fn currentTimeInSeconds() i64 {
    return @intCast(c.time(null));
}

/// Whether `needle` appears anywhere in `haystack`, ignoring upper/lower case.
pub fn containsIgnoringCase(haystack: []const u8, needle: []const u8) bool {
    return indexOfIgnoringCase(haystack, needle) != null;
}

/// Where `needle` first appears in `haystack`, ignoring upper/lower case.
pub fn indexOfIgnoringCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.startsWithIgnoreCase(haystack[start..], needle)) return start;
    }
    return null;
}
