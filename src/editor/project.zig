//! Projects: the folders you work in, each with its own code index. A project is the
//! nearest folder above a file with .git (or, failing that, a build file), found the
//! first time one of its files or folders is opened. The list is remembered between
//! runs, most recently used first, so C-x p p (and C-x p f, s and i, from outside any
//! project) can offer the others:
//!
//!   core        ~/Developer/core
//!   notes      ~/Documents/notes
//!
//! Kept in ~/Library/Application Support/kit/projects, one folder per line.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const c = core.c;
const directory = @import("directory.zig");
const files_under = @import("files_under.zig");
const code_index = @import("code_index.zig");
const project_index = @import("project_index.zig");
const ProjectIndex = project_index.ProjectIndex;

/// One project: one folder you work in (like ~/Developer/core), and its code index. There's
/// one per folder, made the first time a file or folder in it is opened (or when the
/// remembered list is read at start-up), and owned by `Projects`; others point to it.
pub const Project = struct {
    /// Its folder (owned).
    root: []u8,
    index: ProjectIndex,

    /// What it's called: its folder's name.
    pub fn name(self: *const Project) []const u8 {
        return directory.lastPathComponent(self.root);
    }
};

/// The most projects remembered (the least recently used go first).
const max_projects = 50;

/// Every project the editor knows about: one for the whole editor (`Editor.projects`).
///
/// It owns each `Project`, keeps them most recently used first, saves the list to disk
/// so the next run remembers it, and answers which project a path is in (remembering
/// the answers so asking every frame stays cheap).
pub const Projects = struct {
    allocator: std.mem.Allocator,
    /// Most recently used first.
    list: std.ArrayList(*Project) = .empty,
    /// Where the list is kept between runs (owned), or null: tests keep theirs to themselves.
    save_path: ?[]u8 = null,
    /// What `forPath` found for each path it's been asked about (the paths owned), so
    /// asking every frame doesn't look at the disk every frame.
    found: std.StringHashMapUnmanaged(?*Project) = .empty,

    pub fn init(allocator: std.mem.Allocator, home_path: []const u8) Projects {
        var self: Projects = .{ .allocator = allocator };
        if (builtin.is_test or home_path.len == 0) return self;
        self.save_path = std.fmt.allocPrint(allocator, "{s}/Library/Application Support/kit/projects", .{home_path}) catch null;
        self.load();
        return self;
    }

    pub fn deinit(self: *Projects) void {
        for (self.list.items) |project| self.destroy(project);
        self.list.deinit(self.allocator);
        self.forgetFound();
        self.found.deinit(self.allocator);
        if (self.save_path) |path| self.allocator.free(path);
    }

    fn forgetFound(self: *Projects) void {
        var keys = self.found.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.found.clearRetainingCapacity();
    }

    fn destroy(self: *Projects, project: *Project) void {
        project.index.deinit();
        self.allocator.free(project.root);
        self.allocator.destroy(project);
    }

    /// The project with this folder, if it's known.
    pub fn find(self: *const Projects, root: []const u8) ?*Project {
        for (self.list.items) |project| {
            if (std.mem.eql(u8, project.root, root)) return project;
        }
        return null;
    }

    /// The project a file or folder is in (remembering it, if it's new). Null outside any.
    pub fn forPath(self: *Projects, path: []const u8) ?*Project {
        if (self.found.get(path)) |project| return project;
        const project = if (files_under.projectRootFor(path)) |root| self.forRoot(root) else null;
        const key = self.allocator.dupe(u8, path) catch return project;
        self.found.put(self.allocator, key, project) catch self.allocator.free(key);
        return project;
    }

    /// The project with this folder, added (last) if it's new.
    pub fn forRoot(self: *Projects, root: []const u8) ?*Project {
        if (self.find(root)) |project| return project;
        const project = self.add(root) catch return null;
        self.save();
        return project;
    }

    fn add(self: *Projects, root: []const u8) !*Project {
        const project = try self.allocator.create(Project);
        errdefer self.allocator.destroy(project);
        const owned = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(owned);
        project.* = .{ .root = owned, .index = undefined };
        project.index = ProjectIndex.init(self.allocator, project.root);
        try self.list.append(self.allocator, project);
        // Too many: the least recently used goes (unless a build of it is running).
        if (self.list.items.len > max_projects) {
            const oldest = self.list.items[self.list.items.len - 2];
            if (!oldest.index.isBuilding()) {
                _ = self.list.orderedRemove(self.list.items.len - 2);
                self.destroy(oldest);
                self.forgetFound();
            }
        }
        return project;
    }

    /// The project was just used: it goes to the top of the list.
    pub fn use(self: *Projects, project: *Project) void {
        const at = std.mem.indexOfScalar(*Project, self.list.items, project) orelse return;
        if (at == 0) return;
        _ = self.list.orderedRemove(at);
        self.list.insertAssumeCapacity(0, project);
        self.save();
    }

    /// The most recently used project, if there is one.
    pub fn latest(self: *const Projects) ?*Project {
        return if (self.list.items.len > 0) self.list.items[0] else null;
    }

    /// The index of the project a file is in (asking for it to be built, if it isn't):
    /// null until it's ready.
    pub fn indexFor(self: *Projects, path: []const u8) ?*code_index.Index {
        const project = self.forPath(path) orelse return null;
        project.index.want();
        return project.index.current();
    }

    /// Once a frame: takes finished builds. Returns the project whose index just
    /// arrived, if one did.
    pub fn poll(self: *Projects) ?*Project {
        var arrived: ?*Project = null;
        for (self.list.items) |project| {
            if (project.index.poll()) arrived = project;
        }
        return arrived;
    }

    pub fn fileSaved(self: *Projects, path: []const u8) void {
        for (self.list.items) |project| project.index.fileSaved(path);
    }

    // ---- Remembered between runs ----

    fn load(self: *Projects) void {
        const path = self.save_path orelse return;
        const path_z = self.allocator.dupeZ(u8, path) catch return;
        defer self.allocator.free(path_z);
        var length: usize = 0;
        const data = c.SDL_LoadFile(path_z, &length) orelse return;
        defer c.SDL_free(data);
        var lines = std.mem.tokenizeScalar(u8, @as([*]const u8, @ptrCast(data))[0..length], '\n');
        while (lines.next()) |line| {
            const root = std.mem.trim(u8, line, " \r\t");
            // Folders that have gone since are forgotten.
            if (root.len == 0 or !directory.isDirectory(root) or self.find(root) != null) continue;
            _ = self.add(root) catch return;
        }
    }

    fn save(self: *const Projects) void {
        const path = self.save_path orelse return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        for (self.list.items) |project| {
            text.appendSlice(self.allocator, project.root) catch return;
            text.append(self.allocator, '\n') catch return;
        }
        const folder_z = self.allocator.dupeZ(u8, directory.parentPath(path)) catch return;
        defer self.allocator.free(folder_z);
        _ = c.SDL_CreateDirectory(folder_z);
        @import("session.zig").writeFile(self.allocator, path, text.items) catch {};
    }
};

test "a file's project is found once, and the latest used comes first" {
    var projects = Projects.init(std.testing.allocator, "");
    defer projects.deinit();
    // The tests run at the editor's own project's top (it has .git and build.zig).
    var path_buffer: [c.PATH_MAX]u8 = undefined;
    const here_pointer = c.realpath("src/editor", &path_buffer) orelse return error.SkipZigTest;
    const here = std.mem.span(here_pointer);
    const project = projects.forPath(here) orelse return error.NoProject;
    try std.testing.expect(projects.forPath(here) == project);
    try std.testing.expectEqual(1, projects.list.items.len);
    const other = projects.forRoot("/tmp").?;
    try std.testing.expect(projects.latest() == project);
    projects.use(other);
    try std.testing.expect(projects.latest() == other);
    try std.testing.expectEqualStrings("tmp", other.name());
}
