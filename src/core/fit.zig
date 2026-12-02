//! Making text fit a width: shortening names and paths with "..." so the parts that
//! matter stay readable. Everything is measured with the font, so it works for any font.

const std = @import("std");
const Font = @import("font.zig").Font;

const ellipsis = "...";

/// Where to cut text that's too wide.
pub const Cut = enum {
    /// Keep the start and the end ("very_long_fi...name.zig"): for names, where the end
    /// (the extension) matters too.
    middle,
    /// Keep the start ("Some long message..."): for sentences.
    end,
};

/// `text` if it fits in `max_width`, otherwise a shortened copy (written into `buffer`).
pub fn fitText(buffer: []u8, text: []const u8, font: *const Font, max_width: f32, cut: Cut) []const u8 {
    if (font.measureLineWidth(text) <= max_width) return text;
    // Keep one character fewer each time until it fits. (These are short strings, so
    // measuring repeatedly is cheap.)
    var kept = @min(text.len, buffer.len -| ellipsis.len);
    while (kept > 0) : (kept -= 1) {
        const shortened = switch (cut) {
            .end => std.fmt.bufPrint(buffer, "{s}{s}", .{ text[0..kept], ellipsis }),
            .middle => middle: {
                const kept_at_end = kept / 2;
                const kept_at_start = kept - kept_at_end;
                break :middle std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ text[0..kept_at_start], ellipsis, text[text.len - kept_at_end ..] });
            },
        } catch continue;
        if (font.measureLineWidth(shortened) <= max_width) return shortened;
    }
    return ellipsis;
}

/// `path` if it fits, otherwise shortened in steps until it does (written into `buffer`):
///   1. folder names become their first letter, from the left ("~/D/k/src/main.zig"), but
///      the last folder and the name stay whole;
///   2. folders are dropped from the middle ("~/D/.../src/main.zig");
///   3. the name itself is shortened in the middle.
/// A trailing "/" (a directory) is kept.
pub fn fitPath(buffer: []u8, path: []const u8, font: *const Font, max_width: f32) []const u8 {
    if (font.measureLineWidth(path) <= max_width) return path;

    const trailing_slash = std.mem.endsWith(u8, path, "/") and path.len > 1;
    const trimmed = if (trailing_slash) path[0 .. path.len - 1] else path;
    var parts_buffer: [64][]const u8 = undefined;
    var part_count: usize = 0;
    var split = std.mem.splitScalar(u8, trimmed, '/');
    while (split.next()) |part| {
        if (part_count == parts_buffer.len) break;
        parts_buffer[part_count] = part;
        part_count += 1;
    }
    const parts = parts_buffer[0..part_count];
    // Too few parts to shorten: just the text.
    if (parts.len < 3) return fitText(buffer, path, font, max_width, .middle);

    // Parts that can be shortened: everything after the first ("~" or "" for "/") and
    // before the last folder and the name.
    var abbreviated: [64][]const u8 = undefined;
    @memcpy(abbreviated[0..parts.len], parts);
    const last_shortenable = parts.len - 2;

    // 1. First letters, from the left. (".git" keeps the dot: ".g".)
    for (1..last_shortenable) |index| {
        const part = parts[index];
        const letters: usize = if (part.len > 1 and part[0] == '.') 2 else 1;
        abbreviated[index] = part[0..@min(letters, part.len)];
        const candidate = joinParts(buffer, abbreviated[0..parts.len], 0, 0, trailing_slash);
        if (font.measureLineWidth(candidate) <= max_width) return candidate;
    }

    // 2. Drop folders from the middle, one at a time.
    var dropped: usize = 1;
    while (dropped <= last_shortenable - 1) : (dropped += 1) {
        const candidate = joinParts(buffer, abbreviated[0..parts.len], 1, dropped, trailing_slash);
        if (font.measureLineWidth(candidate) <= max_width) return candidate;
    }

    // 3. Just the head, "...", and the name, with the name itself shortened to fit.
    var name_buffer: [256]u8 = undefined;
    const head_width = font.measureLineWidth(parts[0]) + font.measureLineWidth("/.../");
    const name = fitText(&name_buffer, parts[parts.len - 1], font, max_width - head_width, .middle);
    return std.fmt.bufPrint(buffer, "{s}/.../{s}{s}", .{ parts[0], name, if (trailing_slash) "/" else "" }) catch path;
}

/// Joins path parts with "/", replacing `dropped_count` parts from `dropped_start` with "...".
fn joinParts(buffer: []u8, parts: []const []const u8, dropped_start: usize, dropped_count: usize, trailing_slash: bool) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var index: usize = 0;
    while (index < parts.len) : (index += 1) {
        if (index > 0) writer.writeByte('/') catch break;
        if (dropped_count > 0 and index == dropped_start) {
            writer.writeAll(ellipsis) catch break;
            index += dropped_count - 1;
            continue;
        }
        writer.writeAll(parts[index]) catch break;
    }
    if (trailing_slash) writer.writeByte('/') catch {};
    return writer.buffered();
}
