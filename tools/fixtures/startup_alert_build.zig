const std = @import("std");

pub fn compile(b: *std.Build, nanoui: *std.Build.Module, use_llvm: ?bool, new_linker: ?bool) *std.Build.Step {
    const alert = b.addExecutable(.{
        .name = "startup-alert",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fixtures/startup_alert.zig"),
            .target = nanoui.resolved_target,
            .optimize = nanoui.optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }),
        .use_llvm = use_llvm,
    });
    alert.use_new_linker = new_linker;
    b.step("startup-alert", "Build the interactive macOS startup alert fixture").dependOn(&b.addInstallArtifact(alert, .{}).step);
    return &alert.step;
}
