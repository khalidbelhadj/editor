//! Searching every file under a directory for a regex, with ripgrep (`rg`): fast, skips
//! what .gitignore ignores and binary files, and its JSON output says exactly where each
//! match is. The results are grouped by file, each match with a line of context around
//! it, for the results view (results_view.zig) to show.

const std = @import("std");

/// Whether a `ResultLine` has a match in it, or is one of the lines of context around one.
pub const LineKind = enum { match, context };

/// One line of a result: a line with a match, or one of the lines around it.
pub const ResultLine = struct {
    /// Counting from 1, as shown.
    number: usize,
    /// Without its line break.
    text: []const u8,
    kind: LineKind,
    /// Where the matches are in `text` (none for context lines).
    matches: []const Span,
};

/// Where one match is in a line's text: bytes [start, end).
pub const Span = struct { start: usize, end: usize };

/// One file with matches in it: its path, its matching lines with their context lines in
/// order, and how many lines matched. Files without a match aren't listed. Lives in
/// `Results`'s arena; the results view shows each as a heading with its lines below.
pub const FileResult = struct {
    /// Relative to the directory searched, like "src/editor/diff_view.zig".
    path: []const u8,
    lines: []const ResultLine,
    match_count: usize,
};

/// Everything found, in one arena freed together.
pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    /// The directory searched (absolute) and what for.
    directory: []const u8,
    query: []const u8,
    /// Set when only one file in the directory was searched (C-s's C-c C-o).
    only_file: ?[]const u8,
    files: []const FileResult,

    pub fn deinit(self: *Results) void {
        self.arena.deinit();
    }

    pub fn matchCount(self: *const Results) usize {
        var count: usize = 0;
        for (self.files) |file| count += file.match_count;
        return count;
    }
};

/// Stops reading after this many lines, so a search for "e" in a huge tree stays quick.
const max_result_lines = 5000;

/// Runs the search, of every file under `directory`, or just `only_file` in it. Fails
/// with `error.RipgrepNotFound` if `rg` isn't installed.
pub fn run(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, query: []const u8, only_file: ?[]const u8) !Results {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const memory = arena.allocator();
    const owned_directory = try memory.dupe(u8, directory);
    const owned_query = try memory.dupe(u8, query);
    const owned_only_file = if (only_file) |name| try memory.dupe(u8, name) else null;

    const result = std.process.run(memory, io, .{
        .argv = &.{
            "rg",   "--json",        "--smart-case", "--context", "1",
            // Files in order of their paths, the same every time (rg is otherwise in
            // whatever order its threads finish).
            "--sort", "path",
            // Very long lines (minified files) are cut short rather than shown whole.
            "--max-columns", "500", "--max-columns-preview",
            "--max-count", "200",   "-e",           owned_query, owned_only_file orelse ".",
        },
        .cwd = .{ .path = owned_directory },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.RipgrepNotFound,
        else => return err,
    };
    // rg exits with 1 when nothing matches: that's an empty result, not an error. 2 is an
    // error, like a regex it can't parse.
    switch (result.term) {
        .exited => |code| if (code > 1) return error.InvalidSearch,
        else => return error.InvalidSearch,
    }
    const files = try parseJson(memory, result.stdout);
    // The arena is copied into the result last, after everything is allocated from it.
    return .{ .arena = arena, .directory = owned_directory, .query = owned_query, .only_file = owned_only_file, .files = files };
}

/// rg --json prints one JSON object per line: "begin" a file, then "match" and "context"
/// lines, then "end" it.
fn parseJson(allocator: std.mem.Allocator, output: []const u8) ![]const FileResult {
    var files: std.ArrayList(FileResult) = .empty;
    var lines: std.ArrayList(ResultLine) = .empty;
    var current_path: ?[]const u8 = null;
    var match_count: usize = 0;
    var total_lines: usize = 0;

    var records = std.mem.tokenizeScalar(u8, output, '\n');
    while (records.next()) |record| {
        if (total_lines >= max_result_lines) break;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, record, .{}) catch continue;
        const object = switch (parsed) {
            .object => |object| object,
            else => continue,
        };
        const kind = stringField(object, "type") orelse continue;
        const data = switch (object.get("data") orelse continue) {
            .object => |data| data,
            else => continue,
        };

        if (std.mem.eql(u8, kind, "begin")) {
            current_path = textField(data, "path");
            lines = .empty;
            match_count = 0;
        } else if (std.mem.eql(u8, kind, "match") or std.mem.eql(u8, kind, "context")) {
            // Lines that aren't valid UTF-8 come as base64 "bytes" instead of "text": skipped.
            const raw_text = textField(data, "lines") orelse continue;
            const number = switch (data.get("line_number") orelse continue) {
                .integer => |value| @as(usize, @intCast(value)),
                else => continue,
            };
            const text = std.mem.trimEnd(u8, raw_text, "\r\n");
            var spans: std.ArrayList(Span) = .empty;
            if (data.get("submatches")) |submatches| if (submatches == .array) {
                for (submatches.array.items) |submatch| {
                    if (submatch != .object) continue;
                    const start = integerField(submatch.object, "start") orelse continue;
                    const end = integerField(submatch.object, "end") orelse continue;
                    try spans.append(allocator, .{ .start = @min(start, text.len), .end = @min(end, text.len) });
                }
            };
            const is_match = std.mem.eql(u8, kind, "match");
            if (is_match) match_count += 1;
            try lines.append(allocator, .{ .number = number, .text = text, .kind = if (is_match) .match else .context, .matches = spans.items });
            total_lines += 1;
        } else if (std.mem.eql(u8, kind, "end")) {
            const path = current_path orelse continue;
            if (match_count > 0) {
                try files.append(allocator, .{ .path = withoutDotSlash(path), .lines = lines.items, .match_count = match_count });
            }
            current_path = null;
        }
    }
    // A search cut short ends without the last file's "end": keep what it has.
    if (current_path) |path| if (match_count > 0) {
        try files.append(allocator, .{ .path = withoutDotSlash(path), .lines = lines.items, .match_count = match_count });
    };
    return files.items;
}

/// rg prints paths under "." as "./src/main.zig".
fn withoutDotSlash(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// rg's {"text": "..."} wrapper around paths and lines.
fn textField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .object => |inner| stringField(inner, "text"),
        else => null,
    };
}

fn integerField(object: std.json.ObjectMap, name: []const u8) ?usize {
    return switch (object.get(name) orelse return null) {
        .integer => |value| if (value >= 0) @intCast(value) else null,
        else => null,
    };
}

test "parses ripgrep's JSON into files, lines and match spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const output =
        \\{"type":"begin","data":{"path":{"text":"./src/a.zig"}}}
        \\{"type":"context","data":{"path":{"text":"./src/a.zig"},"lines":{"text":"// before\n"},"line_number":9,"absolute_offset":0,"submatches":[]}}
        \\{"type":"match","data":{"path":{"text":"./src/a.zig"},"lines":{"text":"pub fn open() void {\n"},"line_number":10,"absolute_offset":10,"submatches":[{"match":{"text":"fn open"},"start":4,"end":11}]}}
        \\{"type":"end","data":{"path":{"text":"./src/a.zig"},"binary_offset":null,"stats":{}}}
        \\{"type":"begin","data":{"path":{"text":"./b.txt"}}}
        \\{"type":"end","data":{"path":{"text":"./b.txt"},"binary_offset":null,"stats":{}}}
        \\{"type":"summary","data":{}}
    ;
    const files = try parseJson(arena.allocator(), output);
    try std.testing.expectEqual(1, files.len); // b.txt had no matches
    try std.testing.expectEqualStrings("src/a.zig", files[0].path);
    try std.testing.expectEqual(1, files[0].match_count);
    try std.testing.expectEqual(2, files[0].lines.len);
    const match = files[0].lines[1];
    try std.testing.expectEqual(LineKind.match, match.kind);
    try std.testing.expectEqual(10, match.number);
    try std.testing.expectEqualStrings("pub fn open() void {", match.text);
    try std.testing.expectEqual(Span{ .start = 4, .end = 11 }, match.matches[0]);
}
