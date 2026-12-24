const std = @import("std");

pub fn run(b: *std.Build, nanoui: *std.Build.Module, use_llvm: ?bool, new_linker: ?bool) *std.Build.Step {
    const fixture = b.addExecutable(.{
        .name = "runtime-state",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fixtures/runtime_state.zig"),
            .target = nanoui.resolved_target,
            .optimize = nanoui.optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }),
        .use_llvm = use_llvm,
    });
    fixture.use_new_linker = new_linker;
    const run_fixture = b.addRunArtifact(fixture);
    run_fixture.addArg("--nanoui-hidden");
    const step = b.step("test-runtime-state", "Check what a macOS app and the runtime library share");
    step.dependOn(&run_fixture.step);
    return step;
}
