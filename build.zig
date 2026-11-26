const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // SDL3 from Homebrew (`brew install sdl3`).
    const sdl_prefix = b.option([]const u8, "sdl-prefix", "SDL3 install prefix") orelse "/opt/homebrew";
    const sdl_include = b.pathJoin(&.{ sdl_prefix, "include" });
    const sdl_lib = b.pathJoin(&.{ sdl_prefix, "lib" });

    // Translate the SDL3 headers into a Zig module named "c".
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(.{ .cwd_relative = sdl_include });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c.createModule() },
        },
    });
    exe_mod.addLibraryPath(.{ .cwd_relative = sdl_lib });
    exe_mod.addRPath(.{ .cwd_relative = sdl_lib });
    exe_mod.linkSystemLibrary("SDL3", .{});

    const exe = b.addExecutable(.{ .name = "kit", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the app").dependOn(&run_cmd.step);
}
