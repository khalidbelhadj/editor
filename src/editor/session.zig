//! A session: what's open in the editor (files, panes, where you were in each), saved to
//! a file so a new run of the editor can put it all back. M-x reload-editor uses it to
//! restart with freshly built code without losing your place:
//!
//!   M-x reload-editor
//!     1. `zig build` (in the background; if it fails, you get the error and carry on)
//!     2. save the session, and any unsaved text, to the temporary directory
//!     3. replace this process with the new build:  editor --restore <session file>
//!     4. the new build opens the session's files and panes, and deletes the session
//!
//! The session is plain data, separate from the live structs (which are full of pointers
//! and caches): just what's needed to rebuild them. It refers to things by name (a file's
//! path, a function's name), never by pointer or by an index into something rebuilt.
//! Every field has a default, so a session saved by an older build still loads into a
//! newer one: fields it doesn't know about are skipped, and new ones get their default.
//!
//! Each part saves and restores itself, next to its own fields (`TextView.snapshot`,
//! `GraphView.snapshot`, ...). To keep them from silently forgetting a new field, the
//! tests check that every field is either saved or deliberately skipped (`expectEveryFieldDecided`).

const std = @import("std");
const core = @import("core");
const c = core.c;
const panes = @import("panes.zig");

/// Everything a saved session holds, the root of the file: the window's place and size,
/// the open buffers, the pane tree and which pane is selected, the variables changed from
/// their defaults, and the M-x history. Plain data, made fresh by `Editor.snapshot` when
/// M-x reload-editor saves, and read back by `load` when the new build starts with
/// --restore. The editor itself never keeps one.
pub const Session = struct {
    /// Where the window was, and its size.
    window: ?core.WindowFrame = null,
    /// The open buffers, most recently shown first.
    buffers: []const BufferSession = &.{},
    /// The pane tree, depth first: a split is followed by its first half, then its second.
    ///   split(side by side), pane, split(stacked), pane, pane   =   [ 1 | 2 ]
    ///                                                                [   | 3 ]
    panes: []const PaneSession = &.{},
    /// Which pane keys go to: its place among the panes, in reading order.
    selected_pane: usize = 0,
    /// The variables that differ from their defaults (see variables.zig), by name.
    variables: []const VariableSession = &.{},
    /// M-x's history, most recent first, by command name.
    command_history: []const []const u8 = &.{},
};

/// A variable's value, as text ("true", "500", "trailing").
pub const VariableSession = struct {
    name: []const u8,
    value: []const u8,
};

/// One open buffer, saved: a file, a directory, a git status or a graph. Other buffers
/// (diffs, commits, search results) aren't saved. One per entry in `Session.buffers`.
pub const BufferSession = union(enum) {
    file: FileSession,
    /// A directory (dired), by its path.
    directory: []const u8,
    /// The git status of the repository at this path.
    status: []const u8,
    graph: GraphSession,
};

/// One open file, saved: its path, where it was left off, and where its unsaved text went
/// (if it had any). The saved form of a `FileBuffer`.
pub const FileSession = struct {
    path: []const u8,
    /// Where the last pane showing it left off (a new pane showing it starts there).
    cursor: usize = 0,
    scroll: f32 = 0,
    /// Its text, when it has unsaved changes: the file it's been saved to.
    unsaved_text_path: ?[]const u8 = null,
};

/// One node of the pane tree, saved: a split (which way, and how much the first half
/// gets), or a pane (which buffer it shows, and its own view of it if that's a file).
/// `Session.panes` lists them depth first.
pub const PaneSession = union(enum) {
    split: struct { direction: panes.Direction, ratio: f32 = 0.5 },
    pane: struct {
        /// Which of `Session.buffers` it shows (null: one that couldn't be saved, like a
        /// diff; the pane then shows the most recent buffer).
        buffer: ?usize = null,
        /// When it shows a file: its own view of it.
        text_view: ?TextViewSession = null,
    },
};

/// A pane's view of a file: the cursor and mark (byte offsets), and how far it's scrolled.
pub const TextViewSession = struct {
    cursor: usize = 0,
    mark: ?usize = null,
    scroll: f32 = 0,
    scroll_x: f32 = 0,
};

/// One graph view, saved: the directory it was opened from, how it was panned and
/// zoomed, its boxes and the calls followed between them. The saved form of a `GraphView`.
pub const GraphSession = struct {
    /// The directory it was opened from: its project is indexed again.
    directory: []const u8,
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    zoom: f32 = 1,
    boxes: []const BoxSession = &.{},
    /// The calls followed between boxes: `from` and `to` are places in `boxes`.
    followed: []const FollowedSession = &.{},
};

/// One box in a saved graph: the function it shows (by file, type and name, since the
/// index is rebuilt), where it sits, whether it's open, and its size and scroll.
pub const BoxSession = struct {
    /// Which function: its file (relative to the project), its type, and its name.
    file: []const u8,
    type_name: ?[]const u8 = null,
    name: []const u8,
    x: f32 = 0,
    y: f32 = 0,
    is_open: bool = true,
    is_root: bool = false,
    custom_width: ?f32 = null,
    custom_line_count: ?usize = null,
    code_scroll: f32 = 0,
    code_scroll_x: f32 = 0,
};

/// One call followed in a saved graph: the box it's in and the box it leads to (places in
/// `GraphSession.boxes`), and the call's text, to find it again in the code.
pub const FollowedSession = struct { from: usize, to: usize, call: []const u8 };

// ---- Saving and loading ----

/// Where this run of the editor saves its session for a reload: in the temporary
/// directory, named after the process (so two editors don't share one). The caller frees it.
pub fn defaultPath(allocator: std.mem.Allocator) ![]u8 {
    const temporary = if (c.getenv("TMPDIR")) |directory| std.mem.span(directory) else "/tmp/";
    const separator = if (std.mem.endsWith(u8, temporary, "/")) "" else "/";
    return std.fmt.allocPrint(allocator, "{s}{s}editor-session-{d}.zon", .{ temporary, separator, std.c.getpid() });
}

/// Where a buffer's unsaved text goes, next to the session. The caller frees it.
pub fn unsavedTextPath(allocator: std.mem.Allocator, session_path: []const u8, buffer_number: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.unsaved-{d}.txt", .{ session_path, buffer_number });
}

pub fn save(allocator: std.mem.Allocator, session: Session, path: []const u8) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try std.zon.stringify.serialize(session, .{ .emit_default_optional_fields = false }, &text.writer);
    try writeFile(allocator, path, text.written());
}

/// A loaded session, and the memory its strings and lists are in.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    session: Session,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

/// Reads a session saved by `save`. Fields it doesn't know are skipped (it may be from
/// an older or newer build).
pub fn load(allocator: std.mem.Allocator, path: []const u8) !Loaded {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const memory = arena.allocator();
    const source = try readFile(memory, path);
    const session = try std.zon.parse.fromSliceAlloc(Session, memory, source, null, .{ .ignore_unknown_fields = true });
    return .{ .arena = arena, .session = session };
}

/// Deletes a session and its unsaved text files, once it's been restored.
pub fn delete(allocator: std.mem.Allocator, loaded: *const Loaded, path: []const u8) void {
    for (loaded.session.buffers) |buffer| {
        if (buffer == .file) if (buffer.file.unsaved_text_path) |unsaved| removeFile(allocator, unsaved);
    }
    removeFile(allocator, path);
}

/// Writes `data` to a temporary file next to `path`, then renames it into place, so a
/// crash halfway through never leaves half a file.
pub fn writeFile(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const temporary_z = try std.fmt.allocPrintSentinel(allocator, "{s}.partial", .{path}, 0);
    defer allocator.free(temporary_z);
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    if (!c.SDL_SaveFile(temporary_z, data.ptr, data.len)) return error.CannotWriteFile;
    if (!c.SDL_RenamePath(temporary_z, path_z)) return error.CannotWriteFile;
}

/// The whole file, with a 0 after it (for the ZON parser).
pub fn readFile(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    var length: usize = 0;
    const data = c.SDL_LoadFile(path_z, &length) orelse return error.CannotReadFile;
    defer c.SDL_free(data);
    return allocator.dupeZ(u8, @as([*]const u8, @ptrCast(data))[0..length]);
}

fn removeFile(allocator: std.mem.Allocator, path: []const u8) void {
    const path_z = allocator.dupeZ(u8, path) catch return;
    defer allocator.free(path_z);
    _ = c.SDL_RemovePath(path_z);
}

// ---- Building before a reload ----

/// `zig build`, run in the background (it takes a few seconds) so the editor keeps
/// working meanwhile. The editor checks `isDone` each frame, then reloads if it built.
pub const Build = struct {
    allocator: std.mem.Allocator,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
    succeeded: bool = false,
    /// When it failed: the compiler's first error (or why it couldn't run).
    failure_buffer: [512]u8 = undefined,
    failure_length: usize = 0,

    pub fn start(allocator: std.mem.Allocator, io: std.Io) !*Build {
        const self = try allocator.create(Build);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .thread = undefined };
        self.thread = try std.Thread.spawn(.{}, run, .{ self, io });
        return self;
    }

    pub fn isDone(self: *const Build) bool {
        return self.done.load(.acquire);
    }

    pub fn failure(self: *const Build) []const u8 {
        return self.failure_buffer[0..self.failure_length];
    }

    /// Call once it's done: waits for the thread and frees it.
    pub fn finish(self: *Build) void {
        self.thread.join();
        self.allocator.destroy(self);
    }

    fn run(self: *Build, io: std.Io) void {
        defer self.done.store(true, .release);
        const result = std.process.run(self.allocator, io, .{ .argv = &.{ "zig", "build" } }) catch |err| {
            return self.setFailure("couldn't run zig build: {s}", .{@errorName(err)});
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        self.succeeded = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!self.succeeded) self.setFailure("{s}", .{firstError(result.stderr)});
    }

    fn setFailure(self: *Build, comptime format: []const u8, arguments: anytype) void {
        const message: []const u8 = std.fmt.bufPrint(&self.failure_buffer, format, arguments) catch &self.failure_buffer;
        self.failure_length = message.len;
    }
};

/// The first line of the compiler's output that says "error:", like
/// "src/editor/editor.zig:12:5: error: use of undeclared identifier 'x'" (the whole
/// output, if none does).
fn firstError(output: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "error:") != null) return std.mem.trim(u8, line, " ");
    }
    return std.mem.trim(u8, output, " \n");
}

test "a failed build's message is its first error" {
    const output =
        \\install
        \\+- compile exe editor Debug native 1 errors
        \\src/editor/editor.zig:12:5: error: use of undeclared identifier 'x'
        \\error: 1 compilation errors
    ;
    try std.testing.expectEqualStrings("src/editor/editor.zig:12:5: error: use of undeclared identifier 'x'", firstError(output));
}

// ---- Keeping the session complete ----

/// Fails (at compile time) when `T` has a field that's in neither list: a new field has to
/// be either saved in the session or deliberately left out. Call it from a test, next to
/// the struct's `snapshot`.
pub fn expectEveryFieldDecided(comptime T: type, comptime saved: []const []const u8, comptime skipped: []const []const u8) void {
    comptime {
        @setEvalBranchQuota(100_000);
        for (std.meta.fields(T)) |field| {
            if (!contains(saved, field.name) and !contains(skipped, field.name)) {
                @compileError(@typeName(T) ++ "." ++ field.name ++ " is new: save it in the session (session.zig), or add it to the skipped fields");
            }
        }
        // And no stale names left in the lists.
        for (saved ++ skipped) |name| {
            if (!@hasField(T, name)) @compileError(@typeName(T) ++ " has no field " ++ name ++ " any more: take it out of the lists");
        }
    }
}

fn contains(comptime names: []const []const u8, comptime wanted: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, wanted)) return true;
    return false;
}

test "a session survives saving and loading, and fields it doesn't know are skipped" {
    const allocator = std.testing.allocator;
    const original: Session = .{
        .window = .{ .x = 10, .y = 20, .width = 800, .height = 600 },
        .buffers = &.{
            .{ .file = .{ .path = "/a/b.zig", .cursor = 42, .scroll = 18.5 } },
            .{ .directory = "/a" },
        },
        .panes = &.{
            .{ .split = .{ .direction = .side_by_side, .ratio = 0.3 } },
            .{ .pane = .{ .buffer = 0, .text_view = .{ .cursor = 42, .mark = 7 } } },
            .{ .pane = .{ .buffer = 1 } },
        },
        .selected_pane = 1,
        .variables = &.{.{ .name = "wrap-lines", .value = "false" }},
        .command_history = &.{ "graph-view", "find-file" },
    };
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try std.zon.stringify.serialize(original, .{ .emit_default_optional_fields = false }, &text.writer);
    // As if a newer build had added a field this one doesn't know.
    const with_extra = try std.mem.concatWithSentinel(allocator, u8, &.{ ".{ .from_the_future = 3,", text.written()[2..] }, 0);
    defer allocator.free(with_extra);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const loaded = try std.zon.parse.fromSliceAlloc(Session, arena.allocator(), with_extra, null, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(800, loaded.window.?.width);
    try std.testing.expectEqualStrings("/a/b.zig", loaded.buffers[0].file.path);
    try std.testing.expectEqual(42, loaded.buffers[0].file.cursor);
    try std.testing.expectEqualStrings("/a", loaded.buffers[1].directory);
    try std.testing.expectEqual(0.3, loaded.panes[0].split.ratio);
    try std.testing.expectEqual(7, loaded.panes[1].pane.text_view.?.mark.?);
    try std.testing.expectEqual(null, loaded.panes[2].pane.text_view);
    try std.testing.expectEqualStrings("wrap-lines", loaded.variables[0].name);
    try std.testing.expectEqualStrings("false", loaded.variables[0].value);
    try std.testing.expectEqualStrings("find-file", loaded.command_history[1]);
}
