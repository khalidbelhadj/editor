//! The project's code index (code_index.zig), kept by the editor for every open Zig file:
//! which lines make calls, and which functions they lead to. Reading a whole project takes
//! a moment, so it's built on a thread of its own, the first time a Zig file is shown, and
//! again after a Zig file in the project is saved. Until the first build is done there's
//! simply no index (and no circles beside calls).
//!
//! A graph borrowing an index holds it (`Index.hold`), so a rebuild can replace the
//! editor's copy while a graph still shows boxes cut from the old one.

const std = @import("std");
const code_index = @import("code_index.zig");
const grammars = @import("grammars.zig");
const findProjectRoot = @import("graph_view.zig").findProjectRoot;

pub const ProjectIndex = struct {
    allocator: std.mem.Allocator,
    /// The project it's for: the folder with build.zig (owned). Set once a build starts.
    root: ?[]u8 = null,
    /// The latest finished build, held by the editor.
    index: ?*code_index.Index = null,
    /// The build that's running, if one is.
    job: ?*Job = null,
    /// A file was saved while a build was running: build again when it's done.
    needs_rebuild: bool = false,
    /// The last build failed (no grammar, or the project couldn't be read): not tried
    /// again until a file's saved.
    failed: bool = false,

    pub fn init(allocator: std.mem.Allocator) ProjectIndex {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ProjectIndex) void {
        if (self.job) |job| if (job.finish()) |built| built.release(self.allocator);
        if (self.index) |index| index.release(self.allocator);
        if (self.root) |root| self.allocator.free(root);
    }

    /// The index, if one's been built.
    pub fn current(self: *const ProjectIndex) ?*code_index.Index {
        return self.index;
    }

    /// A Zig file at `path` is being shown: makes sure its project gets indexed. Cheap
    /// when it already is (or is being).
    pub fn want(self: *ProjectIndex, path: []const u8) void {
        if (self.root) |root| if (isUnder(path, root)) {
            if (self.index == null and self.job == null and !self.failed) self.start();
            return;
        };
        const directory = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse return];
        const root = findProjectRoot(directory) orelse return;
        // Another project than the one indexed: it's this one from now on.
        if (self.job != null) return; // after the running build
        const owned = self.allocator.dupe(u8, root) catch return;
        if (self.root) |old| self.allocator.free(old);
        self.root = owned;
        if (self.index) |old| old.release(self.allocator);
        self.index = null;
        self.failed = false;
        self.start();
    }

    /// A file was saved: if it's one of the project's Zig files, the index is built again.
    pub fn fileSaved(self: *ProjectIndex, path: []const u8) void {
        const root = self.root orelse return;
        if (!isUnder(path, root) or !std.mem.endsWith(u8, path, ".zig")) return;
        self.failed = false;
        if (self.job != null) {
            self.needs_rebuild = true;
            return;
        }
        self.start();
    }

    /// Once a frame: takes a finished build. Returns true when there's a new index.
    pub fn poll(self: *ProjectIndex) bool {
        const job = self.job orelse return false;
        if (!job.done.load(.acquire)) return false;
        self.job = null;
        const built = job.finish();
        if (built) |index| {
            if (self.index) |old| old.release(self.allocator);
            self.index = index;
        } else {
            self.failed = true;
        }
        if (self.needs_rebuild) {
            self.needs_rebuild = false;
            self.start();
        }
        return built != null;
    }

    fn start(self: *ProjectIndex) void {
        const root = self.root orelse return;
        const registry = grammars.active orelse return;
        // Without the Zig grammar there's nothing to read the code with (yet): it's
        // asked for again once it's installed.
        const grammar = registry.forLanguage(.zig) orelse return;
        self.job = Job.start(self.allocator, root, grammar) catch null;
        if (self.job == null) self.failed = true;
    }
};

/// One build, on its own thread. It writes `built`, then sets `done` (release); the
/// editor reads `done` (acquire) each frame, so `built` is complete when it sees it.
const Job = struct {
    allocator: std.mem.Allocator,
    thread: std.Thread,
    root: []u8,
    grammar: *const grammars.Grammar,
    done: std.atomic.Value(bool) = .init(false),
    built: ?*code_index.Index = null,

    fn start(allocator: std.mem.Allocator, root: []const u8, grammar: *const grammars.Grammar) !*Job {
        const self = try allocator.create(Job);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .thread = undefined, .root = try allocator.dupe(u8, root), .grammar = grammar };
        errdefer allocator.free(self.root);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        self.built = code_index.Index.build(self.allocator, self.root, self.grammar) catch null;
    }

    /// Waits for the thread, frees the job, and hands over what it built.
    fn finish(self: *Job) ?*code_index.Index {
        self.thread.join();
        const built = self.built;
        self.allocator.free(self.root);
        self.allocator.destroy(self);
        return built;
    }
};

fn isUnder(path: []const u8, root: []const u8) bool {
    return std.mem.startsWith(u8, path, root) and path.len > root.len and path[root.len] == '/';
}

test "a path is under a root only past a slash" {
    try std.testing.expect(isUnder("/a/kit/src/main.zig", "/a/kit"));
    try std.testing.expect(!isUnder("/a/kit2/src/main.zig", "/a/kit"));
    try std.testing.expect(!isUnder("/a/kit", "/a/kit"));
}
