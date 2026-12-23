//! Helpers split out of `build.zig` for WebView2 SDK discovery and WASM browser steps.
const std = @import("std");
const web = @import("web/build.zig");

/// The WebView2 SDK's native folder for the target's architecture
/// (`.../build/native/x64`, `arm64` or `x86`), where its `WebView2Loader.dll`
/// is: `sdk` (`-Dwebview2-sdk=`) if given, else the newest in the NuGet
/// cache, else the one an installation (the MSI, a NuGet restore) put under
/// `CommonProgramFiles(x86)`. Null when there is none; `asked` (an option
/// passed for it) says so in a warning.
pub fn webview2Sdk(b: *std.Build, arch: std.Target.Cpu.Arch, sdk: ?[]const u8, asked: bool) ?[]const u8 {
    // The SDK names its folders as Windows does, not as Zig does.
    const dir_name: []const u8 = switch (arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        .x86 => "x86",
        else => {
            if (asked) std.log.warn("nanoui: the WebView2 SDK has no WebView2Loader.dll for {s}", .{@tagName(arch)});
            return null;
        },
    };
    if (sdk) |dir| {
        if (hasLoader(b, dir)) return dir;
        std.log.warn("nanoui: no WebView2Loader.dll in -Dwebview2-sdk={s}: pages won't open", .{dir});
        return null;
    }
    const env = &b.graph.environ_map;
    const candidates = [_][]const u8{ "USERPROFILE", "HOME" };
    for (candidates) |name| {
        const home = env.get(name) orelse continue;
        const cache = b.pathJoin(&.{ home, ".nuget", "packages", "microsoft.web.webview2" });
        var dir = std.Io.Dir.cwd().openDir(b.graph.io, cache, .{ .iterate = true }) catch continue;
        defer dir.close(b.graph.io);
        var it = dir.iterate();
        var best: ?[]const u8 = null;
        var best_version: ?[]const u8 = null;
        while (it.next(b.graph.io) catch null) |e| {
            if (e.kind != .directory) continue;
            const native = b.pathJoin(&.{ cache, b.dupe(e.name), "build", "native", dir_name });
            if (!hasLoader(b, native)) continue;
            if (best_version == null or versionNewer(e.name, best_version.?)) {
                best_version = b.dupe(e.name);
                best = b.dupe(native);
            }
        }
        if (best) |found| return found;
    }
    if (env.get("CommonProgramFiles(x86)")) |common| {
        const native = b.pathJoin(&.{ common, "Microsoft Shared", "WebView2", dir_name });
        if (hasLoader(b, native)) return native;
    }
    if (asked) std.log.warn("nanoui: no WebView2 SDK for {s}: pages won't open (pass -Dwebview2-sdk=<build/native/{s}> or -Dwebview2=<folder>)", .{ dir_name, dir_name });
    return null;
}

/// One dotted version after another ("1.0.4191.47"), numerically. A string
/// compare would put 1.0.99 ahead of 1.0.4191.
fn versionNewer(a: []const u8, b: []const u8) bool {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const x = ia.next() orelse return false; // a ended: not newer
        const y = ib.next() orelse return true; // b ended, a went on: newer
        const nx = std.fmt.parseInt(u32, x, 10) catch return false;
        const ny = std.fmt.parseInt(u32, y, 10) catch return false;
        if (nx != ny) return nx > ny;
    }
}

fn hasLoader(b: *std.Build, dir: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(b.graph.io, dir, .{}) catch return false;
    defer d.close(b.graph.io);
    _ = d.statFile(b.graph.io, "WebView2Loader.dll", .{}) catch return false;
    return true;
}

pub fn addWebCheck(b: *std.Build, version: []const u8) void {
    const step = b.step("web-check", "Compile the single-threaded wasm32-wasi UI probe (Debug and ReleaseSmall)");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const options = b.addOptions();
    options.addOption(bool, "portable", true);
    options.addOption(bool, "in_rt", false);
    options.addOption([]const u8, "version", version);
    var previous: ?*std.Build.Step = null;
    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSmall }) |mode| {
        const core = b.createModule(.{
            .root_source_file = b.path("src/nanoui.zig"),
            .target = target,
            .optimize = mode,
            .single_threaded = true,
            .link_libc = true,
        });
        core.addOptions("build_options", options);
        const probe = b.addExecutable(.{
            .name = b.fmt("nanoui-web-check-{s}", .{@tagName(mode)}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/web/check.zig"),
                .target = target,
                .optimize = mode,
                .single_threaded = true,
                .imports = &.{.{ .name = "nanoui", .module = core }},
            }),
        });
        probe.entry = .disabled;
        probe.rdynamic = true;
        probe.wasi_exec_model = .reactor;
        if (previous) |prev| probe.step.dependOn(prev);
        previous = &probe.step;
        step.dependOn(&b.addInstallArtifact(probe, .{ .dest_dir = .{ .override = .{ .custom = "web" } } }).step);
        const demo_root = b.createModule(.{
            .root_source_file = b.path("examples/counter/main.zig"),
            .target = target,
            .optimize = mode,
            .single_threaded = true,
            .imports = &.{.{ .name = "nanoui", .module = core }},
        });
        const demo = b.addExecutable(.{ .name = b.fmt("counter-check-{s}", .{@tagName(mode)}), .root_module = demo_root });
        demo.rdynamic = true;
        demo.step.dependOn(&probe.step);
        previous = &demo.step;
        step.dependOn(&demo.step);
        const parity_root = b.createModule(.{ .root_source_file = b.path("src/web_parity.zig"), .target = target, .optimize = mode, .single_threaded = true, .link_libc = true });
        parity_root.addOptions("build_options", options);
        const parity = b.addExecutable(.{ .name = b.fmt("parity-check-{s}", .{@tagName(mode)}), .root_module = parity_root });
        parity.entry = .disabled;
        parity.rdynamic = true;
        parity.wasi_exec_model = .reactor;
        parity.step.dependOn(&demo.step);
        previous = &parity.step;
        step.dependOn(&parity.step);
    }
}

pub fn addWebParity(b: *std.Build, version: []const u8) void {
    const step = b.step("web-parity", "Build the browser WebGPU/CPU parity reactor and JavaScript host");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const root = b.createModule(.{
        .root_source_file = b.path("src/web_parity.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .link_libc = true,
    });
    const options = b.addOptions();
    options.addOption(bool, "portable", true);
    options.addOption(bool, "in_rt", false);
    options.addOption([]const u8, "version", version);
    root.addOptions("build_options", options);
    step.dependOn(&b.addInstallFile(b.path("tools/web/fixtures.js"), "web/fixtures.js").step);
    step.dependOn(&b.addInstallFile(b.path("tools/web/codecs.js"), "web/codecs.js").step);
    const exe = b.addExecutable(.{ .name = "nanoui-web-parity", .root_module = root });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.wasi_exec_model = .reactor;
    step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "web" } } }).step);
    for ([_][]const u8{ "gpu.js", "gpu_timing.js", "webgl.js", "external.js", "wasi.js", "nanoui.js", "host.js", "input.js", "semantics.js", "files.js" }) |file| {
        step.dependOn(&b.addInstallFile(b.path(b.fmt("src/web/{s}", .{file})), b.fmt("web/{s}", .{file})).step);
    }
}

fn webCore(b: *std.Build, target: std.Build.ResolvedTarget, version: []const u8, webgl: bool) *std.Build.Module {
    const core = b.createModule(.{ .root_source_file = b.path("src/nanoui.zig"), .target = target, .optimize = .ReleaseSmall, .single_threaded = true, .link_libc = true });
    const options = b.addOptions();
    options.addOption(bool, "portable", true);
    options.addOption(bool, "in_rt", false);
    options.addOption([]const u8, "version", version);
    options.addOption(bool, "webgl", webgl);
    core.addOptions("build_options", options);
    return core;
}

pub fn addWebDemo(b: *std.Build, version: []const u8) void {
    const step = b.step("web-demo", "Build the counter canvas demo");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const core = webCore(b, target, version, false);
    const webgl_core = webCore(b, target, version, true);
    for ([_][]const u8{ "counter", "gallery" }) |name| {
        const root = b.createModule(.{ .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})), .target = target, .optimize = .ReleaseSmall, .single_threaded = true, .imports = &.{.{ .name = "nanoui", .module = webgl_core }} });
        const exe = b.addExecutable(.{ .name = b.fmt("{s}-webgl", .{name}), .root_module = root });
        step.dependOn(web.install(b, exe, b.path(".")));
    }
    for ([_][]const u8{ "counter", "gallery", "collection-picker" }) |name| {
        const root = b.createModule(.{ .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})), .target = target, .optimize = .ReleaseSmall, .single_threaded = true, .imports = &.{.{ .name = "nanoui", .module = core }} });
        const exe = b.addExecutable(.{ .name = name, .root_module = root });
        step.dependOn(web.install(b, exe, b.path(".")));
    }
    const appearance = b.addExecutable(.{
        .name = "appearance-probe",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/web/appearance_probe.zig"), .target = target, .optimize = .ReleaseSmall, .single_threaded = true, .imports = &.{.{ .name = "nanoui", .module = core }} }),
    });
    step.dependOn(web.install(b, appearance, b.path(".")));
    const cap_probe = b.addExecutable(.{
        .name = "capabilities-probe",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/web/capabilities_probe.zig"), .target = target, .optimize = .ReleaseSmall, .single_threaded = true, .imports = &.{.{ .name = "nanoui", .module = core }} }),
    });
    cap_probe.rdynamic = true;
    step.dependOn(&b.addInstallArtifact(cap_probe, .{ .dest_dir = .{ .override = .{ .custom = "web" } } }).step);
    step.dependOn(&b.addInstallFile(b.path("tools/web/capabilities.html"), "web/capabilities.html").step);
    for ([_][]const u8{ "gpu.js", "gpu_timing.js", "webgl.js", "external.js", "wasi.js", "nanoui.js", "host.js", "capabilities.js", "index.html", "worker.js" }) |file| {
        step.dependOn(&b.addInstallFile(b.path(b.fmt("src/web/{s}", .{file})), b.fmt("web/{s}", .{file})).step);
    }
}
