const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // SDL3, compiled from vendor/sdl into a static library (see `addSdl`).
    const sdl = addSdl(b, target);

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
    c_headers.addIncludePath(b.path(sdl_folder ++ "/include"));
    c_headers.addIncludePath(b.path("vendor/stb"));
    // tree-sitter v0.27.2, the core library only (lib/ from its repository), in vendor/tree-sitter.
    // Grammars aren't built in: they're installed at runtime (see src/editor/grammars.zig).
    const tree_sitter = "vendor/tree-sitter";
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
    core.linkLibrary(sdl);
    // stb_truetype: turns .ttf fonts into letter images. Always optimized; it's not our code.
    core.addCSourceFile(.{
        .file = b.path("vendor/stb/stb_truetype.c"),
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
    // The tree-sitter grammars, compiled in (see `addGrammars`).
    core.linkLibrary(addGrammars(b, target));
    // Their functions and highlighting queries, for the editor.
    const vendored_grammars = b.createModule(.{ .root_source_file = b.path("vendor/grammars/grammars.zig") });

    // The demo app.
    const exe = b.addExecutable(.{
        .name = "editor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "core", .module = core },
                .{ .name = "vendored_grammars", .module = vendored_grammars },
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
            .imports = &.{
                .{ .name = "core", .module = core },
                .{ .name = "vendored_grammars", .module = vendored_grammars },
            },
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

/// Where SDL's sources were copied in: main as of 2026-11-25 (commit 3ebae2a704f9), for a
/// live-resize fix on macOS that isn't in a release yet. Folders for other platforms
/// (Windows, Linux, consoles, ...) and SDL's tests weren't copied.
const sdl_folder = "vendor/sdl";

/// SDL3 as a static library, compiled from `sdl_folder` with SDL's own macOS config
/// (include/build_config/SDL_build_config_macos.h), the same one its Xcode project uses.
/// The file list is in vendor/sdl/files.zig.
fn addSdl(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const sdl_files = @import("vendor/sdl/files.zig");
    const sdl = b.addLibrary(.{
        .name = "SDL3",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            // Always optimized; it's not our code.
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    const module = sdl.root_module;
    module.addIncludePath(b.path(sdl_folder ++ "/include"));
    module.addIncludePath(b.path(sdl_folder ++ "/include/build_config"));
    module.addIncludePath(b.path(sdl_folder ++ "/src"));
    module.addIncludePath(b.path(sdl_folder ++ "/src/video/khronos"));
    module.addCSourceFiles(.{
        .root = b.path(sdl_folder),
        .files = &sdl_files.c_files,
        .flags = &.{ "-fno-sanitize=undefined", "-fvisibility=hidden", "-Wno-deprecated-declarations" },
    });
    module.addCSourceFiles(.{
        .root = b.path(sdl_folder),
        .files = &sdl_files.objc_files,
        .flags = &.{ "-fobjc-arc", "-fno-sanitize=undefined", "-fvisibility=hidden", "-Wno-deprecated-declarations" },
    });
    for (sdl_frameworks) |framework| module.linkFramework(framework, .{});
    module.linkFramework("GameController", .{ .weak = true });
    module.linkFramework("CoreHaptics", .{ .weak = true });
    module.linkFramework("UniformTypeIdentifiers", .{ .weak = true });
    module.linkFramework("UserNotifications", .{ .weak = true });
    return sdl;
}

/// The macOS frameworks SDL's drivers call into.
const sdl_frameworks = [_][]const u8{
    "AudioToolbox",   "AVFoundation", "Carbon",     "Cocoa",         "CoreAudio",
    "CoreFoundation", "CoreMedia",    "CoreVideo",  "ForceFeedback", "Foundation",
    "IOKit",          "Metal",        "QuartzCore", "Security",
};

/// The tree-sitter grammars in vendor/grammars (listed in vendor/grammars/list.zig), as
/// a static library: each one's parser.c, and its scanner.c if it has one.
fn addGrammars(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const grammar_list = @import("vendor/grammars/list.zig");
    const grammars = b.addLibrary(.{
        .name = "grammars",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            // Always optimized; it's generated code, and it's what parses as you type.
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    for (grammar_list.sources) |source| {
        const folder = b.fmt("vendor/grammars/{s}/src", .{source.folder});
        // Its own src/ on the include path, for tree_sitter/parser.h: TypeScript's shared
        // scanner.h includes it from outside src/.
        const include_flag = b.fmt("-I{s}", .{b.pathFromRoot(folder)});
        const files: []const []const u8 = if (source.has_scanner) &.{ "parser.c", "scanner.c" } else &.{"parser.c"};
        grammars.root_module.addCSourceFiles(.{
            .root = b.path(folder),
            .files = files,
            .flags = &.{ "-std=c11", "-fno-sanitize=undefined", include_flag },
        });
    }
    return grammars;
}
