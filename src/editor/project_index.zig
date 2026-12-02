//! A project's code index (code_index.zig): which lines make calls, and which functions
//! they lead to, and every function and type for C-x p i. Reading a whole project takes a
//! moment, so it's built on a thread of its own, the first time it's wanted, and again
//! after one of the project's source files (in a language the index reads) is saved. Until the first build is done there's
//! simply no index (and no dots beside calls).
//!
//! A graph borrowing an index holds it (`Index.hold`), so a rebuild can replace the
//! project's copy while a graph still shows boxes cut from the old one.

const std = @import("std");
const code_index = @import("code_index.zig");
const grammars = @import("grammars.zig");

/// The code index for one project: each `Project` has one, and it lives as long as the
/// project. It holds the latest finished index (if any), the build running on its thread
/// (if any), and whether to build again or not try again. `poll` is called once a frame
/// (through `Projects.poll`) to take a finished build.
pub const ProjectIndex = struct {
    allocator: std.mem.Allocator,
    /// The project's folder (its project's, which outlives it).
    root: []const u8,
    /// The latest finished build, held by the project.
    index: ?*code_index.Index = null,
    /// The build that's running, if one is.
    job: ?*Job = null,
    /// A file was saved while a build was running: build again when it's done.
    needs_rebuild: bool = false,
    /// The last build failed (no grammar, or the project couldn't be read): not tried
    /// again until a file's saved.
    failed: bool = false,

    pub fn init(allocator: std.mem.Allocator, root: []const u8) ProjectIndex {
        return .{ .allocator = allocator, .root = root };
    }

    pub fn deinit(self: *ProjectIndex) void {
        if (self.job) |job| if (job.finish()) |built| built.release(self.allocator);
        if (self.index) |index| index.release(self.allocator);
    }

    /// The index, if one's been built.
    pub fn current(self: *const ProjectIndex) ?*code_index.Index {
        return self.index;
    }

    /// Whether a build is running.
    pub fn isBuilding(self: *const ProjectIndex) bool {
        return self.job != null;
    }

    /// Makes sure the project gets indexed. Cheap when it already is (or is being).
    pub fn want(self: *ProjectIndex) void {
        if (self.index == null and self.job == null and !self.failed) self.start();
    }

    /// A file was saved: if it's one of the project's source files, in a language the
    /// index reads (and the project's been indexed), the index is built again.
    pub fn fileSaved(self: *ProjectIndex, path: []const u8) void {
        if (!isUnder(path, self.root) or code_index.readerForPath(path) == null) return;
        if (self.index == null and self.job == null and !self.failed) return; // never wanted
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
        const registry = grammars.active orelse return;
        // Without a grammar for any language the index reads, there's nothing to read the
        // code with (yet): it's asked for again once one's installed.
        var buffer: [code_index.readers.len]code_index.LanguageToRead = undefined;
        const languages = code_index.languagesToRead(registry, &buffer);
        if (languages.len == 0) return;
        self.job = Job.start(self.allocator, self.root, languages) catch null;
        if (self.job == null) self.failed = true;
    }
};

/// One build, on its own thread. It writes `built`, then sets `done` (release); the
/// editor reads `done` (acquire) each frame, so `built` is complete when it sees it.
const Job = struct {
    allocator: std.mem.Allocator,
    thread: std.Thread,
    root: []u8,
    /// The languages to read, with their grammars (loaded on the main thread first).
    languages: [code_index.readers.len]code_index.LanguageToRead,
    language_count: usize,
    done: std.atomic.Value(bool) = .init(false),
    built: ?*code_index.Index = null,

    fn start(allocator: std.mem.Allocator, root: []const u8, languages: []const code_index.LanguageToRead) !*Job {
        const self = try allocator.create(Job);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .thread = undefined, .root = try allocator.dupe(u8, root), .languages = undefined, .language_count = languages.len };
        @memcpy(self.languages[0..languages.len], languages);
        errdefer allocator.free(self.root);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        self.built = code_index.Index.build(self.allocator, self.root, self.languages[0..self.language_count]) catch null;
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

pub fn isUnder(path: []const u8, root: []const u8) bool {
    return std.mem.startsWith(u8, path, root) and path.len > root.len and path[root.len] == '/';
}

test "a path is under a root only past a slash" {
    try std.testing.expect(isUnder("/a/core/src/main.zig", "/a/core"));
    try std.testing.expect(!isUnder("/a/core2/src/main.zig", "/a/core"));
    try std.testing.expect(!isUnder("/a/core", "/a/core"));
}
