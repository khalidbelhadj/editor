//! A minibuffer source listing every file under a directory as one flat list, like
//! Emacs's project-find-file. Typing fuzzy-filters it; Return opens the selected file.

const std = @import("std");
const core = @import("core");
const directory = @import("directory.zig");
const files_under = @import("files_under.zig");
const fuzzy = @import("fuzzy.zig");
const minibuffer = @import("minibuffer.zig");
const Minibuffer = minibuffer.Minibuffer;

/// The minibuffer's list for C-x p f, as a minibuffer source: every file under one
/// directory (the project's, or one picked first), read once when it opens, with names
/// relative to that directory. Made fresh each time; it belongs to the minibuffer, which
/// frees it when it closes.
pub const FileList = struct {
    allocator: std.mem.Allocator,
    /// The directory searched. Entry names are relative to it.
    root_path: []u8,
    listing: directory.Listing,

    pub fn init(allocator: std.mem.Allocator, root_path: []const u8) !FileList {
        const owned_root_path = try allocator.dupe(u8, root_path);
        errdefer allocator.free(owned_root_path);
        return .{
            .allocator = allocator,
            .root_path = owned_root_path,
            .listing = try files_under.listFilesUnder(allocator, root_path),
        };
    }

    pub fn deinit(self: *FileList) void {
        self.listing.deinit();
        self.allocator.free(self.root_path);
    }

    /// "Find file in ~/Developer/kit/: ", with the path shortened to fit `max_width`.
    pub fn promptLabel(self: *const FileList, buffer: []u8, home_path: []const u8, font: *const core.Font, max_width: f32) []const u8 {
        var path_buffer: [1024]u8 = undefined;
        const root_text = directory.formatPathForDisplay(&path_buffer, self.root_path, home_path, true);
        var fitted_buffer: [1024]u8 = undefined;
        const fitted_root = core.fitPath(&fitted_buffer, root_text, font, max_width - font.measureLineWidth("Find file in : "));
        return std.fmt.bufPrint(buffer, "Find file in {s}: ", .{fitted_root}) catch "Find file: ";
    }

    pub fn score(name: []const u8, input: []const u8) ?u32 {
        return fuzzy.score(name, input);
    }

    pub fn markMatches(name: []const u8, input: []const u8, matched: []bool) void {
        fuzzy.markMatches(name, input, matched);
    }

    pub fn accept(self: *FileList, list: *Minibuffer) !minibuffer.Action {
        const entry = list.selectedEntry() orelse return .no_match;
        return .{ .open_path = try directory.joinPath(self.allocator, self.root_path, entry.name) };
    }
};
