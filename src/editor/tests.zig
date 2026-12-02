//! Collects the editor's tests for `zig build test`.

test {
    _ = @import("gap_buffer.zig");
    _ = @import("buffer.zig");
    _ = @import("keys.zig");
    _ = @import("fuzzy.zig");
    _ = @import("text_view.zig");
    _ = @import("diff.zig");
    _ = @import("git.zig");
    _ = @import("pattern.zig");
    _ = @import("line_search.zig");
    _ = @import("project_search.zig");
    _ = @import("buffer_list.zig");
    _ = @import("grammars.zig");
    _ = @import("syntax.zig");
    _ = @import("status_view.zig");
    _ = @import("code_index.zig");
    _ = @import("session.zig");
    _ = @import("graph_view.zig");
    _ = @import("editor.zig");
    _ = @import("panes.zig");
    _ = @import("file_buffer.zig");
    _ = @import("definitions.zig");
    _ = @import("definition_list.zig");
    _ = @import("structure.zig");
    _ = @import("symbol_list.zig");
    _ = @import("profiler_overlay.zig");
    _ = @import("project_index.zig");
    _ = @import("project.zig");
    _ = @import("variables.zig");
    _ = @import("diff_view.zig");
    _ = @import("git_gutter.zig");
    _ = @import("command_list.zig");
    _ = @import("variable_list.zig");
    _ = @import("features.zig");
    _ = @import("project_list.zig");
    _ = @import("call_links.zig");
    _ = @import("graph_layout.zig");
    _ = @import("graph_history.zig");
    _ = @import("code_reader_zig.zig");
    _ = @import("code_reader_java.zig");
}
