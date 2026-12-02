//! Trays: a struct's methods kept together in the graph, on a tray with the struct's
//! name and fields across the top. A method's box goes in its struct's tray as it comes
//! in, and the tray grows round wherever its methods are (it's worked out again every
//! frame, in `updateTrays`). Drag a method, or the tray's top, and they move together.
//!
//!   ┌ Editor ────────────────────────────────┐
//!   │ ┌────────────────────────────────────┐ │
//!   │ │ allocator   std.mem.Allocator      │ │  ← its fields ("+N more" opens the rest)
//!   │ │ zoom        f32               = 1  │ │
//!   │ │ +38 more                           │ │
//!   │ └────────────────────────────────────┘ │
//!   │ ┌ > frame ─────┐                       │  ← its methods' boxes
//!   │ ┌ > openPath ──┐                       │
//!   └────────────────────────────────────────┘
//!
//! A type added on its own with + gets a tray of its own (`PinnedTray`), which stays
//! where it was put even before any of its methods come in. Hovering a tray's top dims
//! every box that doesn't use its struct.
//!
//! The functions here take the graph rather than being its methods only because Zig
//! keeps a struct in one file: `GraphView` makes them methods again (`self.updateTrays()`).

const std = @import("std");
const core = @import("core");
const theme = @import("theme.zig");
const syntax = @import("syntax.zig");
const code_index = @import("code_index.zig");
const highlightText = @import("syntax_tree.zig").highlightText;
const graph_view = @import("graph_view.zig");
const GraphView = graph_view.GraphView;

// From the graph view: its types, helpers and sizes, shared with these.
const Node = graph_view.Node;
const View = graph_view.View;
const drawFittedCode = graph_view.drawFittedCode;
const mentionsWord = graph_view.mentionsWord;
const column_gap = graph_view.column_gap;
const corner_radius = graph_view.corner_radius;
const intersect = graph_view.intersect;
const overlaps = graph_view.overlaps;
const row_gap = graph_view.row_gap;
const side_padding = graph_view.side_padding;
const tray_gap = graph_view.tray_gap;
const tray_padding = graph_view.tray_padding;

// ---- What a tray is ----

/// A struct's tray, behind its methods: in canvas points, round them, with room for the
/// struct's name and fields across the top.
pub const Tray = struct {
    container: usize,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

/// A type added on its own: its tray's top-left corner (canvas points).
pub const PinnedTray = struct {
    container: usize,
    x: f32,
    y: f32,
    drag_start_x: f32 = 0,
    drag_start_y: f32 = 0,
    is_selected: bool = false,
    layout_target: ?[2]f32 = null,
};

/// A struct's fields' syntax colours: each field's type and default, as slices of one
/// highlighted snippet (null for a field without one, or without a grammar).
pub const FieldColours = struct {
    all: ?[]syntax.TokenKind,
    fields: []Field,

    /// One field's colours: of its type, and of its default value (each null without one).
    const Field = struct { type_kinds: ?[]const syntax.TokenKind = null, default_kinds: ?[]const syntax.TokenKind = null };

    /// Highlights a type's fields all at once, written out in its language: as Zig,
    ///   const _ = struct {
    ///       allocator: std.mem.Allocator,
    ///       zoom: f32 = 1,
    ///   };
    /// or as Java, `class _ { Tag tag = null; }`.
    pub fn of(allocator: std.mem.Allocator, language: syntax.Language, fields: []const code_index.Field) !FieldColours {
        const is_java = language == .java;
        var snippet: std.ArrayList(u8) = .empty;
        defer snippet.deinit(allocator);
        const Spans = struct { type_start: usize = 0, default_start: usize = 0 };
        const spans = try allocator.alloc(Spans, fields.len);
        defer allocator.free(spans);
        try snippet.appendSlice(allocator, if (is_java) "class _ {\n" else "const _ = struct {\n");
        for (fields, spans) |field, *span| {
            // Java: the type, then the name. Zig: the name, then the type.
            if (is_java) {
                try snippet.appendSlice(allocator, "    ");
                span.type_start = snippet.items.len;
                try snippet.appendSlice(allocator, field.type_text orelse "Object");
                try snippet.appendSlice(allocator, " f");
            } else {
                try snippet.appendSlice(allocator, "    f");
                if (field.type_text) |type_text| {
                    try snippet.appendSlice(allocator, ": ");
                    span.type_start = snippet.items.len;
                    try snippet.appendSlice(allocator, type_text);
                }
            }
            if (field.default_value) |value| {
                try snippet.appendSlice(allocator, " = ");
                span.default_start = snippet.items.len;
                try snippet.appendSlice(allocator, value);
            }
            try snippet.appendSlice(allocator, if (is_java) ";\n" else ",\n");
        }
        try snippet.appendSlice(allocator, if (is_java) "}\n" else "};\n");
        const result_fields = try allocator.alloc(Field, fields.len);
        @memset(result_fields, .{});
        const all = highlightText(allocator, language, snippet.items) orelse return .{ .all = null, .fields = result_fields };
        for (fields, spans, result_fields) |field, span, *colours| {
            if (field.type_text) |type_text| colours.type_kinds = all[span.type_start..][0..type_text.len];
            if (field.default_value) |value| colours.default_kinds = all[span.default_start..][0..value.len];
        }
        return .{ .all = all, .fields = result_fields };
    }

    pub fn deinit(self: *FieldColours, allocator: std.mem.Allocator) void {
        if (self.all) |all| allocator.free(all);
        allocator.free(self.fields);
    }
};

/// A tray with no methods in it is at least this wide.
const min_pinned_tray_width = 180;

/// A tray's fields block: the gap above it, and inside it.
const fields_block_gap = 4;

const fields_block_padding = 4;

/// The most rows a fields block shows until it's opened up: the first fields, then
/// "+N more" (a click shows them all).
const max_field_rows = 8;

/// The widest a fields block gets (long types and defaults are cut short), and its types'
/// column (in characters).
const max_fields_block_width = 520;

const max_type_columns = 22;


// ---- Where trays are, and what's in them ----

/// Works out each tray from where its methods are: round them all.
pub fn updateTrays(graph: *GraphView, code_font: *const core.Font) void {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    graph.trays.clearRetainingCapacity();
    const index = graph.index orelse return;
    for (graph.nodes.items) |node| {
        if (!node.is_visible) continue;
        const container = node.container orelse continue;
        const tray = for (graph.trays.items) |*tray| {
            if (tray.container == container) break tray;
        } else new: {
            graph.trays.append(graph.allocator, .{ .container = container, .x = node.x, .y = node.y, .width = 0, .height = 0 }) catch return;
            const tray = &graph.trays.items[graph.trays.items.len - 1];
            // Its right and bottom edges, until they're turned into a size below.
            tray.width = node.x + node.width;
            tray.height = node.y + node.height;
            break :new tray;
        };
        const right = @max(tray.width, node.x + node.width);
        const bottom = @max(tray.height, node.y + node.height);
        tray.x = @min(tray.x, node.x);
        tray.y = @min(tray.y, node.y);
        tray.width = right;
        tray.height = bottom;
    }
    // Each struct's fields' colours, the first time.
    for (graph.trays.items) |tray| {
        if (graph.field_colours.contains(tray.container)) continue;
        const colours = FieldColours.of(graph.allocator, syntax.Language.forPath(index.files.items[index.containers.items[tray.container].file].path), index.containers.items[tray.container].fields.items) catch continue;
        graph.field_colours.put(graph.allocator, tray.container, colours) catch {
            var unused = colours;
            unused.deinit(graph.allocator);
        };
    }
    for (graph.trays.items) |*tray| {
        const right = tray.width + tray_padding;
        const bottom = tray.height + tray_padding;
        tray.x -= tray_padding;
        tray.y -= tray_padding + trayTopHeight(graph, code_font, tray.container);
        // Wide enough for its fields block too.
        tray.width = @max(right - tray.x, fieldColumns(graph, code_font, tray.container).width + 2 * tray_padding);
        tray.height = bottom - tray.y;
    }
    // Types added on their own, with none of their methods in: just the top.
    for (graph.pinned_trays.items) |pinned| {
        const has_methods = for (graph.trays.items) |tray| {
            if (tray.container == pinned.container) break true;
        } else false;
        if (has_methods) continue;
        graph.trays.append(graph.allocator, .{
            .container = pinned.container,
            .x = pinned.x,
            .y = pinned.y,
            .width = @max(min_pinned_tray_width, fieldColumns(graph, code_font, pinned.container).width + 2 * tray_padding),
            .height = tray_padding + trayTopHeight(graph, code_font, pinned.container),
        }) catch return;
    }
    // Their colours, the first time (for those just added).
    for (graph.trays.items) |tray| {
        if (graph.field_colours.contains(tray.container)) continue;
        const colours = FieldColours.of(graph.allocator, syntax.Language.forPath(index.files.items[index.containers.items[tray.container].file].path), index.containers.items[tray.container].fields.items) catch continue;
        graph.field_colours.put(graph.allocator, tray.container, colours) catch {
            var unused = colours;
            unused.deinit(graph.allocator);
        };
    }
}

/// How tall a tray's top is: its name, then its fields block.
pub fn trayTopHeight(graph: *const GraphView, code_font: *const core.Font, container: usize) f32 {
    const line_height = code_font.line_height_in_points;
    var height = tray_padding / 2 + line_height;
    const rows = fieldRowCount(graph, container);
    if (rows > 0) height += fields_block_gap + @as(f32, @floatFromInt(rows)) * line_height + 2 * fields_block_padding;
    return height;
}

/// How many rows a struct's fields block has: every field when there are few (or it's
/// opened up, then one more to close it again), otherwise the first few and "+N more".
fn fieldRowCount(graph: *const GraphView, container: usize) usize {
    const index = graph.index orelse return 0;
    const count = index.containers.items[container].fields.items.len;
    if (count <= max_field_rows) return count;
    if (graph.opened_fields.contains(container)) return count + 1;
    return max_field_rows;
}

/// The columns of a struct's fields block: how wide the names and types are, and the
/// whole block (up to `max_fields_block_width`).
pub fn fieldColumns(graph: *const GraphView, code_font: *const core.Font, container: usize) struct { name: f32, type: f32, width: f32 } {
    const index = graph.index orelse return .{ .name = 0, .type = 0, .width = 0 };
    const fields = index.containers.items[container].fields.items;
    const space = code_font.measureLineWidth(" ");
    var name_width: f32 = 0;
    var type_width: f32 = 0;
    var default_width: f32 = 0;
    for (fields) |field| {
        name_width = @max(name_width, code_font.measureLineWidth(field.name));
        if (field.type_text) |type_text| type_width = @max(type_width, code_font.measureLineWidth(type_text));
        if (field.default_value) |value| default_width = @max(default_width, code_font.measureLineWidth("= ") + code_font.measureLineWidth(value));
    }
    // A long type is cut short, so it doesn't push every default off the edge.
    type_width = @min(type_width, max_type_columns * space);
    const width = @ceil(2 * side_padding + name_width + 2 * space + type_width + (if (default_width > 0) 2 * space + default_width else 0) + 1);
    return .{ .name = name_width, .type = type_width, .width = @min(width, max_fields_block_width) };
}

/// A box that's just come in, whose struct already has a tray: it goes in at the
/// bottom, and anything below the tray moves down to make room.
pub fn joinTray(graph: *GraphView, node_index: usize, code_font: *const core.Font) bool {
    const node = &graph.nodes.items[node_index];
    const container = node.container orelse return false;
    var left: ?f32 = null;
    var bottom: f32 = 0;
    for (graph.nodes.items, 0..) |other, other_index| {
        if (other_index == node_index or !other.is_visible or other.container != container) continue;
        left = if (left) |x| @min(x, other.x) else other.x;
        bottom = @max(bottom, other.y + other.height);
    }
    if (left) |x| {
        node.x = x;
        node.y = bottom + tray_gap;
    } else {
        // The first of its methods in a tray added on its own: it goes in that.
        const pinned = for (graph.pinned_trays.items) |pinned| {
            if (pinned.container == container) break pinned;
        } else return false;
        node.x = pinned.x + tray_padding;
        node.y = pinned.y + tray_padding + trayTopHeight(graph, code_font, container);
    }
    const room: core.Rect = .{ .x = node.x - tray_padding - column_gap / 2, .y = node.y, .width = node.width + 2 * tray_padding + column_gap, .height = node.height + tray_padding + row_gap };
    for (graph.nodes.items, 0..) |*other, other_index| {
        if (other_index == node_index or !other.is_visible or other.container == container) continue;
        if (!overlaps(room, .{ .x = other.x, .y = other.y, .width = other.width, .height = other.height })) continue;
        other.y = room.y + room.height + tray_padding;
        graph.slideBelowBoxesInTheWay(other_index);
    }
    return true;
}

/// A type just added on its own: its tray moves down until it's clear of every box
/// and tray, and the view glides to it.
pub fn placePinnedTray(graph: *GraphView, container: usize) void {
    const pinned = for (graph.pinned_trays.items) |*pinned| {
        if (pinned.container == container) break pinned;
    } else return;
    const own = for (graph.trays.items) |tray| {
        if (tray.container == container) break tray;
    } else return;
    pinned.y = @round(graph.firstClearY(.{ .x = own.x, .y = own.y, .width = own.width, .height = own.height }, container));
    graph.pan_goal = .{ own.x + own.width / 2 - graph.last_area.width / 2 / graph.zoom, pinned.y - 40 / graph.zoom };
}


// ---- Selecting and moving trays ----

/// Whether a tray is part of the selection: it's selected itself (added on its own),
/// or one of its boxes is.
pub fn isTraySelected(graph: *const GraphView, container: usize) bool {
    for (graph.pinned_trays.items) |pinned| {
        if (pinned.container == container and pinned.is_selected) return true;
    }
    for (graph.nodes.items) |other| {
        if (other.is_visible and other.is_selected and other.container == container) return true;
    }
    return false;
}

/// Whether a tray is selected: added on its own and selected, or all its methods are.
fn trayIsSelected(graph: *const GraphView, container: usize) bool {
    for (graph.pinned_trays.items) |pinned| {
        if (pinned.container == container and pinned.is_selected) return true;
    }
    var any = false;
    for (graph.nodes.items) |node| {
        if (!node.is_visible or node.container != container) continue;
        if (!node.is_selected) return false;
        any = true;
    }
    return any;
}

/// Whether a box moves when the selection's dragged: it's selected, or its tray was
/// added on its own and is selected. A method moves on its own (its tray grows round
/// wherever it goes), so methods can be put in any order in their tray.
pub fn movesWithSelection(graph: *const GraphView, index: usize) bool {
    const node = &graph.nodes.items[index];
    if (node.is_selected) return true;
    const container = node.container orelse return false;
    for (graph.pinned_trays.items) |pinned| {
        if (pinned.container == container and pinned.is_selected) return true;
    }
    return false;
}

/// The tray whose top (name and fields) the mouse is on, by its struct.
pub fn trayTopAt(graph: *const GraphView, view: View, code_font: *const core.Font, mouse: core.Mouse) ?usize {
    if (!mouse.isOver(view.area)) return null;
    var found: ?usize = null;
    for (graph.trays.items) |tray| {
        if (mouse.isOver(view.rect(tray.x, tray.y, tray.width, tray_padding + trayTopHeight(graph, code_font, tray.container)))) found = tray.container;
    }
    return found;
}

/// The "+N more" (or "fewer") row of a tray's fields block under the mouse, by struct.
pub fn fieldsToggleAt(graph: *const GraphView, view: View, code_font: *const core.Font, mouse: core.Mouse) ?usize {
    const index = graph.index orelse return null;
    const line_height = code_font.line_height_in_points;
    for (graph.trays.items) |tray| {
        // Only a block with more fields than it shows at first has the row.
        if (index.containers.items[tray.container].fields.items.len <= max_field_rows) continue;
        const rows = fieldRowCount(graph, tray.container);
        const row_y = tray.y + tray_padding / 2 + line_height + fields_block_gap + fields_block_padding + @as(f32, @floatFromInt(rows - 1)) * line_height;
        if (mouse.isOver(view.rect(tray.x + tray_padding, row_y, tray.width - 2 * tray_padding, line_height))) return tray.container;
    }
    return null;
}

/// Shows all of a struct's fields, or just the first few again. Its methods move down
/// (or up) with the block, and boxes the tray now covers move down out of its way.
pub fn toggleFields(graph: *GraphView, code_font: *const core.Font, container: usize) void {
    const before = trayTopHeight(graph, code_font, container);
    if (graph.opened_fields.contains(container)) {
        _ = graph.opened_fields.remove(container);
    } else {
        graph.opened_fields.put(graph.allocator, container, {}) catch return;
    }
    const moved_by = trayTopHeight(graph, code_font, container) - before;
    for (graph.nodes.items, 0..) |*node, node_index| {
        if (!node.is_visible or node.container != container) continue;
        node.y += moved_by;
        for (graph.edges.items) |*edge| {
            if (edge.from == node_index or edge.to == node_index) edge.waypoint_count = 0;
        }
    }
    updateTrays(graph, code_font);
    const tray = for (graph.trays.items) |tray| {
        if (tray.container == container) break tray;
    } else return;
    const covered: core.Rect = .{ .x = tray.x - column_gap / 2, .y = tray.y, .width = tray.width + column_gap, .height = tray.height + row_gap };
    for (graph.nodes.items, 0..) |*other, other_index| {
        if (!other.is_visible or other.container == container) continue;
        if (!overlaps(covered, .{ .x = other.x, .y = other.y, .width = other.width, .height = other.height })) continue;
        other.y = covered.y + covered.height;
        graph.slideBelowBoxesInTheWay(other_index);
    }
}


// ---- Which boxes use a struct ----

/// Whether a box has anything to do with a struct: it's one of its methods, or its
/// function names it (a parameter, a local, what it returns).
pub fn usesStruct(graph: *const GraphView, node: *const Node, container: usize) bool {
    if (node.container == container) return true;
    const index = graph.index orelse return false;
    const name = index.containers.items[container].name;
    const lines = node.lines.items;
    if (lines.len == 0) return false;
    for (lines[@min(node.function.first_line, lines.len - 1)..@min(node.function.last_line + 1, lines.len)]) |line| {
        if (mentionsWord(line, name)) return true;
    }
    return false;
}

/// Whether any of a tray's methods (or its fields) use another struct.
fn trayUses(graph: *const GraphView, tray_container: usize, container: usize) bool {
    const index = graph.index orelse return false;
    const name = index.containers.items[container].name;
    for (index.containers.items[tray_container].fields.items) |field| {
        if (field.type_name) |type_name| if (std.mem.eql(u8, type_name, name)) return true;
    }
    for (graph.nodes.items) |*node| {
        if (node.is_visible and node.container == tray_container and usesStruct(graph, node, container)) return true;
    }
    return false;
}


// ---- Drawing ----

/// Which part of the trays to draw: their cards go behind the arrows; their tops (the
/// struct's name and fields) over them, so the arrows crossing a tray don't run through
/// its text.
pub const TrayPart = enum { cards, tops };

/// Each tray: a card like the boxes (`cards`), and over it (`tops`) the struct's name and
/// its fields block (name, type, default), veiled when another struct's tray is hovered
/// and nothing in it uses that one.
pub fn drawTrays(graph: *const GraphView, renderer: *core.Renderer, view: View, code_font: *const core.Font, focus: ?usize, part: TrayPart) void {
    const zone = core.profiler.zone(@src());
    defer zone.end();
    const index = graph.index orelse return;
    const zoom = view.zoom;
    const line_height = code_font.line_height_in_points;
    const corner_radii: [4]f32 = @splat(view.size(corner_radius));
    const space = code_font.measureLineWidth(" ");
    for (graph.trays.items) |tray| {
        const rect = view.rect(tray.x, tray.y, tray.width, tray.height);
        if (!overlaps(rect, view.area)) continue;
        if (part == .cards) {
            renderer.drawRect(rect, .{
                .fill_color = theme.graph_tray_background,
                .corner_radii = corner_radii,
                .border_width = 1,
                .border_color = if (trayIsSelected(graph, tray.container)) theme.graph_selected_border else if (focus == tray.container) theme.graph_edge_lit else theme.graph_node_border,
            });
            continue;
        }
        // The top (name and fields): its own background again, inside the border, so
        // the arrows passing under it don't show through.
        const top_height = tray_padding + trayTopHeight(graph, code_font, tray.container);
        renderer.drawRect(view.rect(tray.x + 1, tray.y + 1, tray.width - 2, top_height - tray_padding), .{ .fill_color = theme.graph_tray_background, .corner_radii = corner_radii });
        const container = index.containers.items[tray.container];
        const left = tray.x + tray_padding;
        const name_y = tray.y + tray_padding / 2;
        renderer.drawTextScaled(code_font, container.name, view.x(left), view.y(name_y), zoom, theme.syntax_type);

        // The fields: a row each, in columns.
        const rows = fieldRowCount(graph, tray.container);
        if (rows > 0) {
            const columns = fieldColumns(graph, code_font, tray.container);
            const block_y = name_y + line_height + fields_block_gap;
            const block_width = tray.width - 2 * tray_padding;
            const block_height = @as(f32, @floatFromInt(rows)) * line_height + 2 * fields_block_padding;
            const block = view.rect(left, block_y, block_width, block_height);
            renderer.drawRect(block, .{ .fill_color = theme.graph_node_background, .corner_radii = corner_radii, .border_width = 1, .border_color = theme.graph_node_border });
            renderer.setClip(intersect(block, view.area));
            defer renderer.setClip(view.area);
            const name_x = left + side_padding;
            const type_x = name_x + columns.name + 2 * space;
            const default_x = type_x + columns.type + 2 * space;
            const right = left + block_width - side_padding;
            const fields = container.fields.items;
            const is_cut_short = fields.len > rows;
            for (0..rows) |row| {
                const y = view.y(block_y + fields_block_padding + @as(f32, @floatFromInt(row)) * line_height);
                // The last row: "+N more" (or "fewer", when they're all shown).
                if (is_cut_short and row == rows - 1) {
                    var more_buffer: [24]u8 = undefined;
                    const more = std.fmt.bufPrint(&more_buffer, "+{d} more", .{fields.len - row}) catch "";
                    renderer.drawTextScaled(code_font, more, view.x(name_x), y, zoom, theme.title_text);
                    break;
                }
                if (row == fields.len) {
                    renderer.drawTextScaled(code_font, "fewer", view.x(name_x), y, zoom, theme.title_text);
                    break;
                }
                const field = fields[row];
                const colours: FieldColours.Field = if (graph.field_colours.get(tray.container)) |found| (if (row < found.fields.len) found.fields[row] else .{}) else .{};
                renderer.drawTextScaled(code_font, field.name, view.x(name_x), y, zoom, theme.text);
                if (field.type_text) |type_text| {
                    drawFittedCode(renderer, code_font, type_text, colours.type_kinds, view.x(type_x), y, zoom, columns.type + 0.5);
                }
                if (field.default_value) |value| if (default_x < right) {
                    const equals_width = code_font.measureLineWidth("= ");
                    renderer.drawTextScaled(code_font, "=", view.x(default_x), y, zoom, theme.title_text);
                    drawFittedCode(renderer, code_font, value, colours.default_kinds, view.x(default_x + equals_width), y, zoom, right - default_x - equals_width + 0.5);
                };
            }
        }
        const is_faded = if (focus) |focused| focused != tray.container and !trayUses(graph, tray.container, focused) else false;
        if (is_faded) renderer.drawRect(view.rect(tray.x, tray.y, tray.width, tray_padding + trayTopHeight(graph, code_font, tray.container)), .{ .fill_color = theme.graph_unfocused_veil, .corner_radii = corner_radii });
    }
}
