//! The object file hot reloading loads (`src/hot.zig`): an app's own code,
//! compiled again beside its program.
//!
//!     const hot = @import("nanoui").hot.object(b, exe);
//!     b.step("hot", "Build the object the app hot reloads from").dependOn(&hot.step);
//!
//!     zig build                                        # the app
//!     zig build hot --watch                            # its object, again on every save
//!     zig-out/bin/app --nanoui-hot=zig-out/hot/app.o   # meanwhile, in another terminal
const std = @import("std");

/// `exe`'s own Zig code compiled as an object, installed as
/// `<prefix>/hot/<name>.o`. The same modules, so the same code under the
/// same names: what the running program's variables are found by. Call it
/// once `exe` has all its imports: ones added later are not in the object.
/// The step builds the object alone, not `exe`: a watch on it leaves the
/// program that is running as it is.
pub fn object(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Step.InstallFile {
    var seen: Seen = .empty;
    const obj = b.addObject(.{
        .name = b.fmt("{s}-hot", .{exe.name}),
        .root_module = codeOnly(b, &seen, exe.root_module),
        .use_llvm = exe.use_llvm,
    });
    obj.use_new_linker = exe.use_new_linker;
    return b.addInstallFile(obj.getEmittedBin(), b.fmt("hot/{s}.o", .{exe.name}));
}

const Module = std.Build.Module;
const Seen = std.array_hash_map.Auto(*Module, *Module);

/// `m` and all it imports without what they link (C sources, libraries,
/// other objects): those are in the program already, and the object calls
/// the program's.
fn codeOnly(b: *std.Build, seen: *Seen, m: *Module) *Module {
    if (seen.get(m)) |copy| return copy;
    const arena = b.graph.arena;
    const copy = arena.create(Module) catch @panic("OOM");
    copy.* = m.*;
    copy.link_objects = .empty;
    copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
    copy.import_table = .empty;
    seen.putNoClobber(arena, m, copy) catch @panic("OOM");
    for (m.import_table.keys(), m.import_table.values()) |name, import| {
        copy.import_table.put(arena, name, codeOnly(b, seen, import)) catch @panic("OOM");
    }
    return copy;
}

/// The linker's own test, as a step that runs it: a program that loads
/// newer versions of one of its modules (`src/hot/fixture/`), one of which
/// it cannot take. Null where
/// hot reloading is not, or the program could not run here.
pub fn fixture(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?*std.Build.Step {
    const here = b.graph.host.result;
    const t = target.result;
    if (t.os.tag != .macos or t.cpu.arch != .aarch64 or here.os.tag != .macos or here.cpu.arch != .aarch64) return null;
    const hot = b.createModule(.{ .root_source_file = b.path("src/hot/reloader.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const run = b.addRunArtifact(b.addExecutable(.{ .name = "hot-fixture", .root_module = program(b, target, optimize, hot, "v1") }));
    inline for (.{ "v2", "v3", "v4" }) |version| {
        const obj = b.addObject(.{ .name = "hot-fixture-" ++ version, .root_module = program(b, target, optimize, hot, version) });
        run.addFileArg(obj.getEmittedBin());
    }
    return &run.step;
}

/// The fixture's program with one version of its `app` module.
fn program(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, hot: *Module, comptime version: []const u8) *Module {
    const app = b.createModule(.{ .root_source_file = b.path("src/hot/fixture/" ++ version ++ "/app.zig"), .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = b.path("src/hot/fixture/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "hot", .module = hot }, .{ .name = "app", .module = app } },
    });
}
