//! Colours and spacing for the whole editor, in one place so they're easy to tweak.
//! The colours come from Emacs's Wombat theme, with your own background, modeline and prompt.

const core = @import("core");

fn hex(comptime rgb: u24) core.Color {
    return .{
        @as(f32, @floatFromInt((rgb >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((rgb >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(rgb & 0xff)) / 255.0,
        1,
    };
}

// Surfaces
pub const background = hex(0x171717);
pub const modeline_background = hex(0x272727);
/// The modelines of the panes that aren't selected.
pub const modeline_inactive_background = hex(0x1e1e1e);
/// Line numbers, and the cursor's line's number.
pub const line_number = hex(0x4a4a4a);
pub const line_number_current = hex(0x9a9a9a);
/// The graph view (M-x graph-view): its boxes, and the arrows between them (brighter
/// for the box under the mouse).
pub const graph_node_background = hex(0x1f1f1f);
pub const graph_node_border = hex(0x333333);
pub const graph_edge = hex(0x404040);
/// Calls linked to a graph beside the file (call_links.zig): the circle beside a line
/// with calls, and, once a call is linked, its circle and the line to its box.
pub const call_circle = hex(0x555555);
pub const call_link = hex(0xd9a35b);
pub const graph_edge_lit = hex(0x8a8a8a);
/// An arrow to one of a few functions sharing the called name (the index can't tell which).
pub const graph_edge_uncertain = hex(0x2c2c2c);
pub const graph_edge_in_tray = hex(0x333333); // a call between methods in one tray: fainter than graph_edge, clear of the tray's background
/// The code around a box's function, greyed out; the lines making calls, marked (more
/// when their arrow is lit).
pub const graph_context_text = hex(0x4e4e4e);
pub const graph_call_line = hex(0x252525);
pub const graph_call_line_lit = hex(0x333333);
/// The ports on a box's edge, where calls leave from (filled once followed).
pub const graph_port = hex(0x6e6e6e);
/// Selected boxes' borders, and the region dragged out with Shift to select them.
pub const graph_selected_border = hex(0x7fa7d4);
/// Over the graph while the ring of callers is out, so the ring stands out.
/// A struct's tray in the graph, behind its methods: a shade lighter than the canvas.
pub const graph_tray_background = hex(0x1b1b1b);
/// Over a box that doesn't use the struct whose tray is hovered.
pub const graph_unfocused_veil = core.Color{ 0.09, 0.09, 0.09, 0.7 };
pub const graph_ring_backdrop = core.Color{ 0.07, 0.07, 0.07, 0.6 };
pub const graph_region_fill = core.Color{ 0.498, 0.655, 0.831, 0.08 }; // the border colour, faint
/// The line between two panes.
pub const pane_divider = hex(0x272727);
/// The line between two panes while it's under the mouse or being dragged.
pub const pane_divider_active = hex(0x4a4a4a);
/// Behind the selected candidate in the minibuffer, the current line in dired, and the
/// minibuffer's path when it names something that exists.
pub const selection_background = hex(0x444444);
/// Behind the row under the mouse in lists (dired, git status): fainter than the selection.
pub const hover_background = core.Color{ 1, 1, 1, 0.06 };
/// How strong text outside the focus is in M-x toggle-focus-mode: its own colour, this opaque.
pub const focus_dimmed_opacity = 0.45;
/// A folded line's row, with M-x toggle-highlight-folded-lines: a faint blue.
pub const folded_line = core.Color{ 0.36, 0.6, 0.76, 0.12 };
/// A folded line in the minimap: the same faint blue as in the text.
pub const minimap_folded_line = folded_line;
/// A folded line's count of hidden lines: a faint pill.
pub const fold_marker_background = core.Color{ 1, 1, 1, 0.08 };
/// The line under the lines pinned along the top while scrolling.
pub const sticky_divider = core.Color{ 1, 1, 1, 0.08 };
/// The line M-. lands on, lit up for a moment (fading from this).
pub const definition_flash = core.Color{ 0.36, 0.6, 0.76, 0.35 };
pub const scrollbar = core.Color{ 1, 1, 1, 0.18 };
/// The scrollbar while you're dragging it.
pub const scrollbar_dragging = core.Color{ 1, 1, 1, 0.32 };

// Text
pub const text = hex(0xf6f3e8);
pub const dim_text = hex(0x635770); // the dashes in "-rw-r--r--"
pub const title_text = hex(0x999999);

// Accents
pub const blue = hex(0x8ac6f2);
pub const yellow = hex(0xe0d063);
pub const red = hex(0xe2434c);
pub const green = hex(0x58c858);
pub const pink = hex(0xbf93c3);

/// What each accent is used for.
pub const prompt = blue; // "Find file:" and the "3/11" count
pub const cursor = blue;
pub const warning = hex(0xccaa8f); // messages shown inside the minibuffer (Wombat's warning)
pub const annotation = hex(0x99968b); // the descriptions next to M-x's commands
pub const match = blue; // the characters in a candidate that matched what you typed
pub const region = hex(0x444444); // the text between the cursor and the mark (Wombat's region)
pub const minibuffer_region = hex(0x606060); // the same in the minibuffer, brighter so it shows over the path's highlight
pub const search_current_match = hex(0x5b98c2); // the match C-s is on
pub const search_other_match = hex(0x384048); // every other match on screen (Wombat's lazy-highlight)
pub const gutter_added = hex(0x5cb46c); // the git gutter's mark beside lines added since the staged copy
pub const gutter_changed = hex(0x4f8cc9); // ...beside changed lines
pub const gutter_deleted = hex(0xb4545c); // ...where lines were removed
pub const indent_guide = hex(0x262626); // indent guides: a step above the background
pub const indent_guide_active = hex(0x4a4a4a); // the guide of the block the cursor's in (like line_number)
pub const whitespace_mark = hex(0x3a3a3a); // whitespace-mode's dots, arrows and line-end marks
pub const whitespace_mark_selected = hex(0x6a6a6a); // the same inside the region, to show over its background
pub const selection_occurrence = hex(0x34393e); // the selected text's other copies on screen (fainter than search_other_match)
pub const directory_name = blue; // directory names in dired
pub const time = blue; // "3 days ago", "Nov 22 10:15"
pub const size = pink; // "3.7k"
pub const permission_read = yellow; // the r's in "drwxr-xr-x"
pub const permission_write = red; // the w's
pub const permission_execute = green; // the x's
pub const permission_directory = blue; // the leading d

// Syntax highlighting, measured from your Emacs (Wombat, with its Zig mode's own colours).
pub const syntax_keyword = hex(0x8ac6f2); // const, pub, fn, if, error, ...
pub const syntax_type = hex(0xc7b299); // u8, void, bool, ...
pub const syntax_string = hex(0x86b187);
pub const syntax_comment = hex(0x656868);
pub const syntax_builtin = hex(0xf28b86); // @import, ...
pub const syntax_constant = hex(0xf28b86); // true, false, null, undefined
pub const syntax_function_name = hex(0xea9847); // the name after `fn`
pub const syntax_variable_name = hex(0xbf93c3); // the name after `const` or `var`

// Diffs: backgrounds for changed lines (and the ribbons joining them), and the thin lines
// marking where lines are missing on one side.
pub const diff_deleted = hex(0x362325);
pub const diff_inserted = hex(0x233327);
pub const diff_changed = hex(0x232d3c);
pub const diff_deleted_marker = hex(0xb4545c);
pub const diff_header = hex(0x272727); // the bar above each side, naming its file
pub const diff_gutter = hex(0x1c1c1c); // the strip between the sides, where the ribbons run
pub const diff_divider = hex(0x333333); // the lines at the gutter's edges
pub const diff_inserted_marker = hex(0x5cb46c);

// Minimap: laid over the right edge of the view, in place of the scrollbar.
pub const minimap_width: f32 = 110; // the text view's
pub const minimap_background = core.Color{ 0.09, 0.09, 0.09, 0.92 }; // the editor's background, nearly solid
pub const minimap_visible_box = core.Color{ 0.47, 0.47, 0.47, 0.18 }; // over the part that's on screen (like VS Code's slider)
pub const minimap_visible_box_dragging = core.Color{ 0.6, 0.6, 0.6, 0.28 };
pub const minimap_text_alpha = 0.75; // how faint the map's text is

// The diff view's scrollbar: a lane per file, with its changes marked (like VS Code's).
pub const lane_width: f32 = 10;
pub const lane_track = core.Color{ 1, 1, 1, 0.03 };
pub const lane_removed = core.Color{ 0.61, 0.25, 0.29, 0.9 };
pub const lane_added = core.Color{ 0.31, 0.56, 0.36, 0.9 };
pub const lane_scrollbar_box = core.Color{ 0.47, 0.47, 0.47, 0.3 }; // over the part on screen
pub const lane_scrollbar_box_dragging = core.Color{ 0.6, 0.6, 0.6, 0.45 };

// The syntax tree panel (C-c t), a little darker than the file beside it.
pub const tree_panel_background = hex(0x141414);

// Search results: the bar naming each file.
pub const results_header = hex(0x222222);

// Git status
pub const git_added = hex(0x6cbf7a); // the "+12" after a file's name
pub const git_removed = hex(0xd9666f); // the "-3"

// Cursor blinking, like Emacs's blink-cursor-mode.
/// Half a blink: the cursor is shown for this long, then hidden for this long.
pub const cursor_blink_interval_seconds = 0.5;
/// After this many blinks without a key press, the cursor stops blinking and stays shown.
pub const cursor_blinks_before_stopping = 10;
/// How thick the cursor's outline is while the window isn't focused.
pub const cursor_outline_width = 1;

// Spacing, in points
/// Space between the window's left edge and the text, everywhere (like Emacs's fringe).
pub const side_padding = 12;
/// Space above the first line and below the last line of a file or directory.
pub const top_padding = 4;
pub const modeline_vertical_padding = 1;
pub const scrollbar_width = 8;
pub const scrollbar_min_height = 32;

/// The profiler overlay (C-c p): its see-through square cards, and its chart lines.
pub const profiler_card_background = core.Color{ 0.06, 0.06, 0.06, 0.92 };
pub const profiler_card_border = core.Color{ 1, 1, 1, 0.1 };
/// The frame chart's line for all the work done in a frame.
pub const profiler_work_line = hex(0xd8d8d8);
/// The dashed line at one display refresh: frames above it are late.
pub const profiler_budget_line = hex(0xa85a5a);
/// Each section's line on the frame chart, in turn, and the other charts' lines.
pub const profiler_series = [_]core.Color{
    hex(0x7aa2c7), // blue
    hex(0x9b8ec4), // purple
    hex(0xc49a6c), // orange
    hex(0x8fbf7a), // green
    hex(0xc47a9b), // pink
    hex(0x6cbfb0), // teal
    hex(0xc4b56c), // yellow
    hex(0xc46c6c), // red
};
/// Memory going up over the chart's span, or down.
pub const profiler_increase = hex(0xc47a6c);
pub const profiler_decrease = hex(0x8fbf7a);
