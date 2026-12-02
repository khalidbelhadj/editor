const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // SDL3, built from source into deps/sdl by scripts/build-sdl.sh (it has a resize fix
    // that's not in a release yet). For Homebrew's SDL: zig build -Dsdl-prefix=/opt/homebrew
    const sdl_prefix = b.option([]const u8, "sdl-prefix", "SDL3 install prefix") orelse b.pathFromRoot("deps/sdl");
    const sdl_include = b.pathJoin(&.{ sdl_prefix, "include" });
    const sdl_lib = b.pathJoin(&.{ sdl_prefix, "lib" });

    // The profiler (C-c p shows it): on in Debug builds, compiled out entirely otherwise.
    // zig build -Dprofiling=true (or false) to choose.
    const profiling = b.option(bool, "profiling", "Record timings for the profiler overlay (default: on in Debug)") orelse (optimize == .Debug);
    const build_options = b.addOptions();
    build_options.addOption(bool, "profiling", profiling);

    // Translate the SDL3 headers into a Zig module named "c".
    const c_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/core/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c_headers.addIncludePath(.{ .cwd_relative = sdl_include });
    // tree-sitter's core library, fetched into deps/tree-sitter by scripts/fetch-tree-sitter.sh.
    // Grammars aren't built in: they're installed at runtime (see src/editor/grammars.zig).
    const tree_sitter = "deps/tree-sitter/lib";
    c_headers.addIncludePath(b.path(tree_sitter ++ "/include"));

    // The reusable core: window, GPU, drawing, animation. Apps import it as "core".
    const core = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_headers.createModule() },
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    core.addLibraryPath(.{ .cwd_relative = sdl_lib });
    core.addRPath(.{ .cwd_relative = sdl_lib });
    // Not via pkg-config, which would find Homebrew's SDL instead of ours.
    core.linkSystemLibrary("SDL3", .{ .use_pkg_config = .no });
    // stb_truetype: turns .ttf fonts into letter images. Always optimized; it's not our code.
    core.addCSourceFile(.{
        .file = b.path("src/core/vendor/stb_truetype.c"),
        .flags = &.{ "-O2", "-fno-sanitize=undefined" },
    });
    // tree-sitter's core, as one C file. Always optimized; it's not our code.
    core.addIncludePath(b.path(tree_sitter ++ "/include"));
    core.addIncludePath(b.path(tree_sitter ++ "/src"));
    core.addCSourceFile(.{
        .file = b.path(tree_sitter ++ "/src/lib.c"),
        .flags = &.{ "-O2", "-std=c11", "-fno-sanitize=undefined" },
    });
    // A little Objective-C for window tweaks SDL doesn't offer (like the custom title bar).
    core.addCSourceFile(.{ .file = b.path("src/core/macos/title_bar.m") });
    core.addCSourceFile(.{ .file = b.path("src/core/macos/live_resize.m") });
    core.addCSourceFile(.{ .file = b.path("src/core/macos/menu.m") });
    core.addCSourceFile(.{ .file = b.path("src/core/macos/profiling.m") });
    core.linkFramework("Cocoa", .{});
    core.linkFramework("QuartzCore", .{});
    core.linkFramework("Metal", .{});

    // The demo app.
    const exe = b.addExecutable(.{
        .name = "editor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "core", .module = core },
            },
        }),
    });
    b.installArtifact(exe);

    // `zig build test`: the editor's tests (see src/editor/tests.zig), and the core's.
    const editor_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/editor/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "core", .module = core }},
        }),
    });
    // And the core's own (layout, so far: src/core/root.zig collects them).
    const core_tests = b.addTest(.{ .root_module = core });
    const test_step = b.step("test", "Run the editor's and the core's tests");
    test_step.dependOn(&b.addRunArtifact(editor_tests).step);
    test_step.dependOn(&b.addRunArtifact(core_tests).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the demo").dependOn(&run_cmd.step);
}
