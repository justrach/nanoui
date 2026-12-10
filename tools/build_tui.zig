//! The standalone terminal workspace: no dependencies on the desktop renderer.
const std = @import("std");

pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, test_step: *std.Build.Step) void {
    const os = target.result.os.tag;
    if (!(os == .macos or (os == .linux and !target.result.abi.isAndroid()))) return;

    const tui = b.addModule("nanoui_tui", .{
        .root_source_file = b.path("src/tui.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const images = b.addModule("nanoui_tui_images", .{
        .root_source_file = b.path("src/tui_images.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (os == .macos) {
        images.linkFramework("AppKit", .{});
        images.linkSystemLibrary("objc", .{});
        if (!target.query.isNative()) {
            if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
                images.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
                images.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
            }
        }
    }
    const app = b.createModule(.{
        .root_source_file = b.path("examples/graff-tui/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nanoui_tui", .module = tui },
            .{ .name = "nanoui_tui_images", .module = images },
        },
    });
    const exe = b.addExecutable(.{ .name = "graff-tui", .root_module = app });
    b.step("graff-tui", "Build zig-out/bin/graff-tui").dependOn(&b.addInstallArtifact(exe, .{}).step);

    // Never run a cross-built fixture, including through an emulator.
    if (!target.query.isNative()) return;
    const suite = b.step("test-tui", "Test the terminal workspace and its offscreen fixture");
    for ([_]*std.Build.Module{ tui, images, app }) |module| {
        suite.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    const fixture = b.addSystemCommand(&.{ "python3", "-I", "-B" });
    fixture.addFileArg(b.path("tools/test_graff_tui.py"));
    fixture.addArtifactArg(exe);
    suite.dependOn(&fixture.step);
    test_step.dependOn(suite);
}
