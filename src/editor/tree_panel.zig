//! A file's syntax tree, shown in a panel beside it (C-c t, or M-x show-syntax-tree), like
//! tree-sitter's playground: one row per node, indented by depth. The node the cursor
//! is in is highlighted, and so, more faintly, are the nodes it's inside; the panel
//! scrolls to follow the cursor. Clicking a row moves the cursor to that node.
//!
//!   source_file
//!     function_declaration
//!       name: identifier  score
//!       parameters
//!         parameter

const std = @import("std");
const core = @import("core");
const c = core.c;
const theme = @import("theme.zig");
const Buffer = @import("buffer.zig").Buffer;
const SyntaxTree = @import("syntax_tree.zig").SyntaxTree;
const Scrollbar = @import("scrollbar.zig").Scrollbar;

/// A node's place in the file as bytes [start, end), kept instead of the node itself (see
/// `cursor_range`).
pub const ByteRange = struct { start: usize, end: usize };

/// One row of the panel: a named node of the syntax tree, how deep it is, and its field
/// name in its parent. Built fresh from the tree whenever the file is edited.
const Row = struct {
    node: c.TSNode,
    depth: u32,
    /// The node's role in its parent, like "name" or "body", if it has one.
    field: ?[*:0]const u8,
};

/// How many columns each level of depth is indented.
const indent_columns = 2;
/// Leaf text past this many characters is cut off (it's a hint, not the code).
const max_leaf_text = 40;

/// The syntax tree panel beside one text view, while it's open (C-c t opens and closes
/// it). It's the text view's `tree_panel` field, so each pane showing a file has its
/// own, or none; it shows the syntax tree of the file that view shows.
///
/// It holds every named node of the tree flattened into rows (built again after each
/// edit), which rows are the cursor's node and the nodes around it, and how far the
/// panel is scrolled. The tree itself belongs to the file, not the panel.
pub const TreePanel = struct {
    allocator: std.mem.Allocator,
    /// Every named node, in order, flattened (rebuilt whenever the tree changes).
    rows: std.ArrayList(Row) = .empty,
    built_for_edit_count: ?u64 = null,
    /// The row of the node the cursor is in, and the rows of the nodes it's inside.
    cursor_row: ?usize = null,
    /// That node's bytes, kept as numbers: the rows' nodes belong to the tree they were
    /// read from, which is freed when an edit reparses the file, before this panel next
    /// draws (and rebuilds its rows).
    cursor_range: ?ByteRange = null,
    ancestor_rows: std.ArrayList(usize) = .empty,
    found_for_cursor: ?usize = null,
    scroll: core.Scroll = .{},
    scrollbar: Scrollbar = .{},

    pub fn init(allocator: std.mem.Allocator) TreePanel {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TreePanel) void {
        self.rows.deinit(self.allocator);
        self.ancestor_rows.deinit(self.allocator);
    }

    /// The range of the node the cursor is in, to highlight in the code.
    pub fn cursorNodeRange(self: *const TreePanel) ?ByteRange {
        return self.cursor_range;
    }

    fn rebuild(self: *TreePanel, tree: *const SyntaxTree, edit_count: u64) void {
        if (self.built_for_edit_count == edit_count) return;
        self.rows.clearRetainingCapacity();
        self.built_for_edit_count = edit_count;
        self.found_for_cursor = null;
        self.cursor_row = null;
        self.ancestor_rows.clearRetainingCapacity();
        const root = tree.root() orelse return;
        self.addNode(root, 0, null) catch {};
    }

    fn addNode(self: *TreePanel, node: c.TSNode, depth: u32, field: ?[*:0]const u8) !void {
        try self.rows.append(self.allocator, .{ .node = node, .depth = depth, .field = field });
        const child_count = c.ts_node_named_child_count(node);
        var index: u32 = 0;
        while (index < child_count) : (index += 1) {
            const child_field = c.ts_node_field_name_for_named_child(node, index);
            try self.addNode(c.ts_node_named_child(node, index), depth + 1, if (child_field != null) child_field else null);
        }
    }

    /// Finds the rows of the deepest node containing the cursor, and of its ancestors.
    fn findCursor(self: *TreePanel, tree: *const SyntaxTree, cursor: usize) void {
        if (self.found_for_cursor == cursor) return;
        self.found_for_cursor = cursor;
        self.cursor_row = null;
        self.ancestor_rows.clearRetainingCapacity();
        const root = tree.root() orelse return;
        const position: u32 = @intCast(cursor);
        var node = c.ts_node_named_descendant_for_byte_range(root, position, position);
        if (c.ts_node_is_null(node)) {
            self.cursor_range = null;
            return;
        }
        self.cursor_row = self.rowOf(node);
        self.cursor_range = .{ .start = c.ts_node_start_byte(node), .end = c.ts_node_end_byte(node) };
        // Its ancestors, up to the root.
        while (true) {
            node = c.ts_node_parent(node);
            if (c.ts_node_is_null(node)) break;
            if (self.rowOf(node)) |row| self.ancestor_rows.append(self.allocator, row) catch {};
        }
    }

    fn rowOf(self: *const TreePanel, node: c.TSNode) ?usize {
        for (self.rows.items, 0..) |row, index| {
            if (c.ts_node_eq(row.node, node)) return index;
        }
        return null;
    }

    /// Draws the panel. Returns a position to move the cursor to (from a click).
    pub fn draw(self: *TreePanel, renderer: *core.Renderer, area: core.Rect, font: *const core.Font, tree: *const SyntaxTree, buffer: *const Buffer, cursor: usize, scroll_delta: f32, seconds: f32, mouse: core.Mouse) ?usize {
        self.rebuild(tree, buffer.edit_count);
        const previous_cursor_row = self.cursor_row;
        self.findCursor(tree, cursor);
        const height = font.line_height_in_points;
        const content_height = @as(f32, @floatFromInt(self.rows.items.len)) * height + 2 * theme.top_padding;

        // Follow the cursor: keep its node in view when it moves to another node.
        if (self.cursor_row) |row| if (previous_cursor_row != row) {
            const top = theme.top_padding + @as(f32, @floatFromInt(row)) * height;
            self.scroll.keepInView(top - 2 * height, 5 * height, area.height);
        };
        const wheel = if (mouse.isOver(area)) scroll_delta else 0;
        self.scrollbar.handleMouse(&self.scroll, area, content_height, mouse);
        const clicked = if (self.scrollbar.isDragging()) null else self.handleClick(mouse, area, height);
        self.scroll.update(wheel, @max(0, content_height - area.height), seconds);
        const offset = self.scroll.offset_in_points;

        renderer.setClip(area);
        defer renderer.setClip(null);
        renderer.drawRect(area, .{ .fill_color = theme.tree_panel_background });
        const character_width = font.measureLineWidth("m");
        const first_row: usize = @intFromFloat(@max(0, (offset - theme.top_padding) / height));
        const last_row = @min(self.rows.items.len, first_row + @as(usize, @intFromFloat(area.height / height)) + 2);
        var scratch: [max_leaf_text + 3]u8 = undefined;
        for (first_row..last_row) |index| {
            const row = self.rows.items[index];
            const y = area.y + theme.top_padding + @as(f32, @floatFromInt(index)) * height - offset;
            const row_rect: core.Rect = .{ .x = area.x, .y = y, .width = area.width, .height = height };
            if (self.cursor_row == index) {
                renderer.drawRect(row_rect, .{ .fill_color = theme.selection_background });
            } else if (std.mem.indexOfScalar(usize, self.ancestor_rows.items, index) != null) {
                renderer.drawRect(row_rect, .{ .fill_color = theme.hover_background });
            }

            var x = area.x + theme.side_padding + @as(f32, @floatFromInt(row.depth * indent_columns)) * character_width;
            if (row.field) |field_z| {
                const field = std.mem.span(field_z);
                renderer.drawText(font, field, x, y, theme.title_text);
                x += font.measureLineWidth(field);
                renderer.drawText(font, ": ", x, y, theme.title_text);
                x += 2 * character_width;
            }
            const node_type = std.mem.span(c.ts_node_type(row.node));
            renderer.drawText(font, node_type, x, y, theme.text);
            x += font.measureLineWidth(node_type) + 2 * character_width;
            // A leaf's text, like the name an identifier is.
            if (c.ts_node_named_child_count(row.node) == 0) {
                renderer.drawText(font, leafText(buffer, row.node, &scratch), x, y, theme.syntax_string);
            }
        }
        renderer.setClip(null);
        self.scrollbar.draw(renderer, area, content_height, offset);
        return clicked;
    }

    /// A click on a row moves the cursor to the start of that node.
    fn handleClick(self: *TreePanel, mouse: core.Mouse, area: core.Rect, height: f32) ?usize {
        if (!mouse.left_button_was_pressed or !mouse.isOver(area)) return null;
        const content_y = mouse.y_in_points - area.y + self.scroll.offset_in_points - theme.top_padding;
        if (content_y < 0) return null;
        const index: usize = @intFromFloat(content_y / height);
        if (index >= self.rows.items.len) return null;
        return c.ts_node_start_byte(self.rows.items[index].node);
    }
};

/// The first line of a node's text, cut off if it's long.
fn leafText(buffer: *const Buffer, node: c.TSNode, scratch: []u8) []const u8 {
    const start = c.ts_node_start_byte(node);
    const end = @min(c.ts_node_end_byte(node), start + max_leaf_text);
    var text = buffer.text.readRange(start, end, scratch[0..max_leaf_text]);
    if (std.mem.indexOfScalar(u8, text, '\n')) |line_end| text = text[0..line_end];
    if (c.ts_node_end_byte(node) - start > text.len and text.len + 3 <= scratch.len) {
        // Already in scratch when it straddled the gap; copy otherwise, then add "...".
        if (text.ptr != scratch.ptr) std.mem.copyForwards(u8, scratch[0..text.len], text);
        @memcpy(scratch[text.len..][0..3], "...");
        return scratch[0 .. text.len + 3];
    }
    return text;
}
