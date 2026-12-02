//! A minibuffer source listing the projects (project.zig), most recently used first, to
//! pick which one a command works in. Typing fuzzy-filters by name or folder.
//!
//!   core        ~/Developer/core
//!   notes      ~/Documents/notes

const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;
const directory = @import("directory.zig");
const Project = @import("project.zig").Project;

/// What happens in the project picked.
pub const Then = enum {
    find_file,
    search,
    find_symbol,

    pub fn label(self: Then) []const u8 {
        return switch (self) {
            .find_file => "Find file in project: ",
            .search => "Search in project: ",
            .find_symbol => "Find symbol in project: ",
        };
    }
};

/// One row of the list: one project (pointing to the one `Projects` owns), with its name
/// and folder as shown.
pub const Entry = struct {
    project: *Project,
    name: []const u8,
    /// Its folder, as shown: "~/Developer/editor".
    detail: []const u8,
};

/// The list of projects open in the minibuffer, to pick one (C-x p p, or C-x p f, s or i
/// from outside any project): one of the minibuffer's sources
/// (`Minibuffer.Source.project_list`), made fresh each time and gone when it closes.
///
/// It holds one `Entry` per project, in its own arena, and `then`: what to do in the
/// project picked (find a file, search, or find a symbol).
pub const ProjectList = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,
    then: Then,

    pub fn init(allocator: std.mem.Allocator, projects: []const *Project, home_path: []const u8, then: Then) !ProjectList {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        const entries = try memory.alloc(Entry, projects.len);
        for (projects, entries) |project, *entry| {
            var path_buffer: [1024]u8 = undefined;
            entry.* = .{
                .project = project,
                .name = project.name(),
                .detail = try memory.dupe(u8, directory.formatPathForDisplay(&path_buffer, project.root, home_path, false)),
            };
        }
        return .{ .arena = arena, .entries = entries, .then = then };
    }

    pub fn deinit(self: *ProjectList) void {
        self.arena.deinit();
    }

    pub fn count(self: *const ProjectList) usize {
        return self.entries.len;
    }

    pub fn name(self: *const ProjectList, index: usize) []const u8 {
        return self.entries[index].name;
    }

    /// By name or folder, whichever matches better. With nothing typed, the most
    /// recently used first.
    pub fn score(self: *const ProjectList, index: usize, input: []const u8) ?u32 {
        const entry = self.entries[index];
        const by_name = fuzzy.score(entry.name, input);
        const by_folder = fuzzy.score(entry.detail, input);
        if (by_name == null and by_folder == null) return null;
        // The name counts for more, so "editor" puts editor above editor-old/editor.
        return @max(if (by_name) |value| value *| 2 else 0, by_folder orelse 0);
    }

    pub fn markMatches(name_text: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name_text, input, matched);
    }

    pub fn accept(self: *const ProjectList, list: *const Minibuffer) minibuffer.Action {
        const index = list.selectedIndex() orelse return .no_match;
        return .{ .pick_project = .{ .project = self.entries[index].project, .then = self.then } };
    }
};
