const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // SDL3 from Homebrew (`brew install sdl3`).
    const sdl_prefix = b.option([]const u8, "sdl-prefix", "SDL3 install prefix") orelse "/opt/homebrew";
    const sdl_include = b.pathJoin(&.{ sdl_prefix, "include" });
    const sdl_lib = b.pathJoin(&.{ sdl_prefix, "lib" });

    // Translate the SDL3 headers into a Zig module named "c".
    const c_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/kit/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c_headers.addIncludePath(.{ .cwd_relative = sdl_include });

    // The reusable kit: window, GPU, drawing, animation. Apps import it as "kit".
    const kit = b.addModule("kit", .{
        .root_source_file = b.path("src/kit/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_headers.createModule() },
        },
    });
    kit.addLibraryPath(.{ .cwd_relative = sdl_lib });
    kit.addRPath(.{ .cwd_relative = sdl_lib });
    kit.linkSystemLibrary("SDL3", .{});
    // stb_truetype: turns .ttf fonts into letter images. Always optimized; it's not our code.
    kit.addCSourceFile(.{
        .file = b.path("src/kit/vendor/stb_truetype.c"),
        .flags = &.{ "-O2", "-fno-sanitize=undefined" },
    });

    // The demo app.
    const exe = b.addExecutable(.{
        .name = "kit-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "kit", .module = kit },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the demo").dependOn(&run_cmd.step);
}
