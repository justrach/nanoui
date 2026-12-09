const std = @import("std");
/// iOS app bundles, for nanoui's examples and for apps:
/// `@import("nanoui").ios.app(b, exe, .{ .name = "Notes", .id = "com.example.notes" })`.
pub const ios = @import("tools/ios/bundle.zig");
/// Android APKs, likewise: `@import("nanoui").android.apk(b, lib, .{ .name = "Notes", .id = "com.example.notes" })`.
pub const android = @import("tools/android/apk.zig");
pub const web = @import("tools/web/build.zig");

const examples = [_][]const u8{ "hello", "hello-cjk", "counter", "gallery", "ruler", "duo", "board", "basics", "map", "turn", "access", "todo", "sgbus", "browser", "drop", "scenes", "page-auth", "page-drop", "page-drag", "menu", "collection-picker", "media-transport" };
const frameworks = [_][]const u8{ "AppKit", "WebKit", "Metal", "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation", "Foundation", "ImageIO", "UniformTypeIdentifiers", "CoreVideo" };
const ios_frameworks = [_][]const u8{ "UIKit", "CoreLocation", "MapKit", "Metal", "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation", "Foundation", "ImageIO", "UniformTypeIdentifiers", "CoreVideo" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const portable = b.option(bool, "portable", "Use portable text and CPU rendering instead of native rasterization (for tests)") orelse false;
    // `-Dllvm=false -Dnew-linker=false`: built as zorg builds apps (the
    // self-hosted backend, the old MachO linker). The runtime library takes
    // them as well as the tests: under `-fincremental` an artifact left to
    // the default gets the new MachO linker, which cannot load objects yet.
    const use_llvm = b.option(bool, "llvm", "Build the tests and the runtime library with the LLVM backend (false = self-hosted)");
    const new_linker = b.option(bool, "new-linker", "Link the tests and the runtime library with Zig's new linker");
    const options = b.addOptions();
    options.addOption(bool, "portable", portable);
    options.addOption(bool, "in_rt", false);
    // The one place the version is kept: build.zig.zon (tools/version.sh).
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    // An app's tests lend every Tester one renderer and text system (`ui.TesterShared`).
    options.addOption(bool, "tester_shares_caches", b.option(bool, "tester-shares-caches", "Lend every Tester in a test binary one renderer and text system, kept warm (tests only)") orelse false);

    const os = target.result.os.tag;
    const nanoui = b.addModule("nanoui", .{
        .root_source_file = b.path("src/nanoui.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = if (os == .wasi) true else null,
        .link_libc = true,
    });
    nanoui.addOptions("build_options", options);
    addWebCheck(b);
    addWebParity(b);
    addWebDemo(b);
    if (os == .macos) {
        const rt_options = b.addOptions();
        rt_options.addOption(bool, "portable", portable);
        rt_options.addOption(bool, "in_rt", true);
        rt_options.addOption([]const u8, "version", @import("build.zig.zon").version);
        const rt_mod = b.createModule(.{
            .root_source_file = b.path("src/rt.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        rt_mod.addOptions("build_options", rt_options);
        if (!target.query.isNative()) {
            if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
                rt_mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
                rt_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
            }
        }
        const rt_lib = b.addLibrary(.{ .linkage = .static, .name = "nanoui-rt", .root_module = rt_mod, .use_llvm = use_llvm });
        rt_lib.use_new_linker = new_linker;
        nanoui.linkLibrary(rt_lib);
    }
    if (os == .macos) {
        // A target other than this Mac's (an older macOS for a release,
        // `-Dtarget=aarch64-macos.13.0`) gets no SDK from Zig: use Xcode's.
        if (!target.query.isNative()) {
            if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
                nanoui.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
                nanoui.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
            }
        }
        for (frameworks) |f| nanoui.linkFramework(f, .{});
        nanoui.linkSystemLibrary("objc", .{});
    } else if (os == .ios) {
        // Never this machine: the SDK is Xcode's, the device's or the
        // Simulator's (`-Dtarget=aarch64-ios`, `aarch64-ios-simulator`).
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
            nanoui.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
            nanoui.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
        for (ios_frameworks) |f| nanoui.linkFramework(f, .{});
        nanoui.linkSystemLibrary("objc", .{});
    }
    if (target.result.abi.isAndroid()) {
        // The NDK's libraries; OpenGL ES is loaded with dlopen. Where the
        // host is Windows they are named as files, `-L` finding none there
        // (apk.zig's `libFile` says why).
        if (android.Sdk.find(b)) |sdk| {
            if (sdk.libDir(b, target.result)) |dir| nanoui.addLibraryPath(.{ .cwd_relative = dir });
            for ([_][]const u8{ "android", "log", "EGL" }) |l| {
                if (sdk.libFile(b, target.result, l)) |file| {
                    nanoui.addObjectFile(.{ .cwd_relative = file });
                } else nanoui.linkSystemLibrary(l, .{});
            }
        }
    }
    if (os == .windows) {
        // The D3D11 renderer (`ui/d3d11.zig`): d3d11 and dxgi are the
        // system's; d3dcompiler_47 turns the HLSL into shaders at startup,
        // and the Windows SDK has no import library for it (only the DLL),
        // so `ui/d3d11_glue.zig` loads it when it first compiles one.
        for ([_][]const u8{ "d3d11", "dxgi", "dwrite", "gdi32", "ole32", "dwmapi", "imm32", "user32", "shell32", "comdlg32", "shlwapi" }) |l| nanoui.linkSystemLibrary(l, .{});
    }
    // WebView2 (pages on Windows) is linked the way `d3dcompiler_47` is: at
    // no link time at all. `windows/webview2.zig` loads `WebView2Loader.dll`
    // with `LoadLibraryW`, and every COM call is a vtable slot. That is what
    // keeps the gnu ABI — Zig's default on Windows — building as well as the
    // MSVC one: the SDK's static loader is MSVC's C++ and its static CRT, and
    // would drag both into a `-gnu` binary.
    //
    // So the runtime dependency is that one DLL, and the build installs it
    // beside the executable, from the SDK for the target's architecture
    // when one is found. Left at the default, a build without the SDK
    // installs nothing and says nothing: an app without pages doesn't need
    // it, and a page shown without it says the runtime is missing.
    // `-Dwebview2=sdk`, asked for, warns when no SDK is found;
    // `-Dwebview2=none` builds without it; `-Dwebview2=<folder>` uses a copy
    // of your own instead of the SDK's.
    if (os == .windows) {
        const webview2 = b.option([]const u8, "webview2", "WebView2's WebView2Loader.dll: 'sdk' (from the SDK when found, the default; asked for, it warns when none is), 'none', or a folder holding it");
        const webview2_sdk = b.option([]const u8, "webview2-sdk", "The WebView2 SDK's build/native/<arch> folder (x64, arm64 or x86)");
        const webview2_dir = webview2 orelse "sdk";
        if (!std.mem.eql(u8, webview2_dir, "none")) {
            const dir = if (std.mem.eql(u8, webview2_dir, "sdk"))
                webview2Sdk(b, target.result.cpu.arch, webview2_sdk, webview2 != null or webview2_sdk != null)
            else
                webview2_dir;
            if (dir) |d| {
                const dll_path = b.pathJoin(&.{ d, "WebView2Loader.dll" });
                // Installed beside every executable the build installs.
                const dll = b.addInstallFile(.{ .cwd_relative = dll_path }, "bin/WebView2Loader.dll");
                b.getInstallStep().dependOn(&dll.step);
            }
        }
    }
    // Elsewhere GTK is loaded when the app starts (dlopen): nothing to link.
    // HTTP there is http-zig's (nanoui.http), fetched only for those targets.
    if (os != .macos and os != .ios and os != .wasi) {
        if (b.lazyDependency("http_zig", .{ .target = target, .optimize = optimize })) |d| nanoui.addImport("http_zig", d.module("http_zig"));
    }

    // nui: the command that makes and checks apps (tools/nui).
    const nui_options = b.addOptions();
    nui_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const nui = b.addExecutable(.{ .name = "nui", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/nui/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = nui_options.createModule() }},
    }) });
    // A command for desktops: not part of a phone's build.
    if (os != .ios and !target.result.abi.isAndroid()) b.installArtifact(nui);
    b.step("nui", "Build zig-out/bin/nui").dependOn(&b.addInstallArtifact(nui, .{}).step);
    const nui_tests = b.addTest(.{ .root_module = nui.root_module });
    b.step("test-nui", "Test nui").dependOn(&b.addRunArtifact(nui_tests).step);

    for (examples) |name| {
        if (os != .macos and std.mem.eql(u8, name, "page-drag")) continue;
        // Pages (the hello and browser examples) need a webview: WKWebView on
        // macOS and iOS, WebView2 on Windows, WebKitGTK on Linux.
        const has_pages = os == .macos or os == .ios or os == .windows or (os == .linux and !target.result.abi.isAndroid());
        if (!has_pages and (std.mem.eql(u8, name, "hello") or std.mem.eql(u8, name, "browser") or std.mem.eql(u8, name, "page-auth") or std.mem.eql(u8, name, "page-drop"))) continue;
        if (os == .ios) {
            addIosExample(b, name, target, optimize, nanoui);
            continue;
        }
        if (target.result.abi.isAndroid()) {
            addAndroidExample(b, name, target, optimize, nanoui);
            continue;
        }
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "nanoui", .module = nanoui }},
            }),
        });
        b.installArtifact(exe);
        if (std.mem.eql(u8, name, "ruler"))
            b.step("ruler", "Build the native ruler example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "counter"))
            b.step("counter", "Build the native counter example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "page-drag"))
            b.step("page-drag", "Build the Finder file drag example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} example", .{name})).dependOn(&run.step);

        if (std.mem.eql(u8, name, "hello")) {
            const gen = b.addRunArtifact(exe);
            gen.addArg("--nanoui-generate=examples/hello/frontend");
            b.step("gen", "Write the hello example's generated client").dependOn(&gen.step);
        }
    }

    // The 30-second reel of ui.motion (tools/reel.sh adds the sound).
    const reel = b.addExecutable(.{
        .name = "nanoui-reel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/reel/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }),
    });
    b.step("reel", "Build the motion reel (zig-out/bin/nanoui-reel)").dependOn(&b.addInstallArtifact(reel, .{}).step);

    // Deterministic input replay through the same native view and CPU renderer.
    const ruler_replay = b.addExecutable(.{
        .name = "ruler-replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/ruler/replay.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }),
    });
    b.step("ruler-replay", "Build the offscreen ruler replay").dependOn(&b.addInstallArtifact(ruler_replay, .{}).step);

    if (os == .ios) addIosExample(b, "ios-provider-acceptance", target, optimize, nanoui);

    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    const tests = b.addTest(.{ .root_module = nanoui, .use_llvm = use_llvm, .filters = filters });
    tests.use_new_linker = new_linker;
    // On Android, the tests are a program for a device (`adb push`, run in `adb shell`).
    if (target.result.abi.isAndroid()) if (android.Sdk.find(b)) |sdk| {
        _ = android.linkNdk(b, tests, sdk);
    };
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    if (os == .macos) {
        const fixture = b.addExecutable(.{
            .name = "runtime-signal-policy",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/fixtures/runtime_signal_policy.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "nanoui", .module = nanoui }},
            }),
            .use_llvm = use_llvm,
        });
        fixture.use_new_linker = new_linker;
        const signal_tests = b.step("test-runtime-signals", "Check macOS runtime signal handler ownership");
        for ([_][]const u8{ "minimal", "full", "default" }) |entry| {
            const run_signal = b.addRunArtifact(fixture);
            run_signal.addArgs(&.{ "--nanoui-hidden", entry });
            signal_tests.dependOn(&run_signal.step);
        }
        test_step.dependOn(signal_tests);
        test_step.dependOn(@import("tools/fixtures/startup_alert_build.zig").compile(b, nanoui, use_llvm, new_linker));
    }

    // The accessibility demo, as VoiceOver reads it.
    if (!target.result.abi.isAndroid()) test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/access/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) })).step);
    // The collection picker's search, keyboard choice and focus return.
    if (!target.result.abi.isAndroid()) test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/collection-picker/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) })).step);
    // The gallery's pages, command palette, dock studio, and phone layout.
    if (!target.result.abi.isAndroid()) {
        const gallery_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("examples/gallery/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }), .filters = filters });
        const run_gallery_tests = b.addRunArtifact(gallery_tests);
        test_step.dependOn(&run_gallery_tests.step);
        b.step("test-gallery", "Run the offscreen Gallery tests").dependOn(&run_gallery_tests.step);
    }
    // The SG bus example's planner, on its real stop lists (prints what it plans).
    const sg_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/sgbus/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) });
    b.step("test-sgbus", "Test the SG bus example's journey planner").dependOn(&b.addRunArtifact(sg_tests).step);
    // The tests as a program, for another machine (Linux in a container).
    const test_bin = b.addInstallArtifact(tests, .{ .dest_sub_path = if (os == .windows) "nanoui-tests.exe" else "nanoui-tests" });
    b.step("test-bin", "Install the unit tests as zig-out/bin/nanoui-tests").dependOn(&test_bin.step);

    // The Android tools' own tests (zip writing, versions, the manifest), on this machine.
    const tools_step = b.step("test-tools", "Test the Android build tools");
    for ([_][]const u8{ "tools/android/pack.zig", "tools/android/apk.zig" }) |path| {
        const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(path), .target = b.graph.host }) });
        tools_step.dependOn(&b.addRunArtifact(t).step);
    }

    const font_bench = b.addExecutable(.{
        .name = "font-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/font_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "build_options", .module = options.createModule() }},
        }),
    });
    if (os == .windows) {
        font_bench.root_module.linkSystemLibrary("dwrite", .{});
        font_bench.root_module.linkSystemLibrary("psapi", .{});
    } else if (os == .macos) {
        for (frameworks) |f| font_bench.root_module.linkFramework(f, .{});
        font_bench.root_module.linkSystemLibrary("objc", .{});
    } else if (os == .ios) {
        for (ios_frameworks) |f| font_bench.root_module.linkFramework(f, .{});
        font_bench.root_module.linkSystemLibrary("objc", .{});
    }
    const run_font_bench = b.addRunArtifact(font_bench);
    run_font_bench.addPassthruArgs();
    b.step("font-bench", "Measure font scanning and private memory headlessly").dependOn(&run_font_bench.step);

    const lines = b.addExecutable(.{
        .name = "lines",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/lines.zig"),
            .target = b.graph.host,
        }),
    });
    const check = b.addRunArtifact(lines);
    check.setCwd(b.path("."));
    b.step("lines", "Check that every file is at most 600 lines").dependOn(&check.step);
}

/// An example as an iOS app: `zig-out/ios/<Name>.app`, and `run-<name>`
/// in the booted Simulator (a device installs it signed, from Xcode or
/// `xcrun devicectl`).
fn addIosExample(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, nanoui: *std.Build.Module) void {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }),
    });
    const title = b.fmt("{c}{s}", .{ std.ascii.toUpper(name[0]), name[1..] });
    const opts: ios.Options = .{
        .name = title,
        .id = b.fmt("dev.nanoui.{s}", .{name}),
        .multiple_windows = std.mem.eql(u8, name, "scenes"),
        .location_usage = if (std.mem.eql(u8, name, "basics") or std.mem.eql(u8, name, "map") or std.mem.eql(u8, name, "sgbus")) "The example shows where you are." else null,
    };
    const bundle = ios.app(b, exe, opts);
    const install = b.addInstallDirectory(.{ .source_dir = bundle, .install_dir = .prefix, .install_subdir = b.fmt("ios/{s}.app", .{title}) });
    b.getInstallStep().dependOn(&install.step);
    if (std.mem.eql(u8, name, "ios-provider-acceptance"))
        b.step(name, "Build the iOS provider acceptance fixture").dependOn(&install.step);
    const step = b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} example in the booted Simulator", .{name}));
    if (target.result.abi == .simulator) {
        const run = ios.runInSimulator(b, bundle, opts, b.path("."));
        run.addPassthruArgs();
        step.dependOn(&run.step);
    } else step.dependOn(&b.addFail("run-* runs in the Simulator (-Dtarget=aarch64-ios-simulator); install on a device from Xcode or with xcrun devicectl").step);
    if (std.mem.eql(u8, name, "counter")) {
        // Every option `ios.app` takes, checked once they've gone through Xcode's tools.
        const f = "tools/ios/fixture/";
        const full = ios.app(b, exe, .{
            .name = "Fixture",
            .id = "dev.nanoui.fixture",
            .info = "  <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key><array><string>fixture</string></array></dict></array>",
            .assets = b.path(f ++ "Assets.xcassets"),
            .resources = &.{.{ .path = b.path(f ++ "resource.txt"), .name = "resource.txt" }},
            .extensions = &.{.{ .path = b.path(f ++ "Widgets.appex"), .name = "Widgets.appex" }},
            .watch = .{ .path = b.path(f ++ "Fixture Watch.app"), .name = "Fixture Watch.app" },
            .entitlements = b.path(f ++ "fixture.entitlements"),
        });
        const check = b.addSystemCommand(&.{"sh"});
        check.addFileArg(b.path("tools/ios/check-bundle.sh"));
        check.addDirectoryArg(full);
        b.step("test-bundle", "Check an iOS bundle with every option (-Dtarget=aarch64-ios-simulator)").dependOn(&check.step);

        const symbols = b.step("test-ios-symbols", "Check the iOS executable and its dSYM in a release build");
        if (optimize == .debug) {
            symbols.dependOn(&b.addFail("test-ios-symbols requires a release optimize mode").step);
        } else {
            const with_symbols = ios.appWithSymbols(b, exe, opts);
            const verify = b.addSystemCommand(&.{"sh"});
            verify.addFileArg(b.path("tools/ios/check-symbols.sh"));
            verify.addFileArg(with_symbols.bundle.path(b, name));
            verify.addDirectoryArg(with_symbols.dsym.?);
            symbols.dependOn(&verify.step);
        }
    }
}

/// An example as an Android app: `zig-out/android/<Name>.apk`, and
/// `run-<name>` on the device adb sees (an emulator, a phone).
fn addAndroidExample(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, nanoui: *std.Build.Module) void {
    const lib = android.library(b, .{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui }},
        }),
        .nanoui = nanoui,
    });
    const title = b.fmt("{c}{s}", .{ std.ascii.toUpper(name[0]), name[1..] });
    // Android package names allow letters, digits and underscores per segment.
    const id = b.allocator.dupe(u8, name) catch @panic("OOM");
    std.mem.replaceScalar(u8, id, '-', '_');
    const opts: android.Options = .{ .name = title, .id = b.fmt("dev.nanoui.{s}", .{id}) };
    const apk = android.apk(b, lib, opts);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(apk, .prefix, b.fmt("android/{s}.apk", .{title})).step);
    const run = android.runOnDevice(b, apk, opts, b.path("."));
    run.addPassthruArgs();
    b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} example on the device adb sees", .{name})).dependOn(&run.step);
}

/// The WebView2 SDK's native folder for the target's architecture
/// (`.../build/native/x64`, `arm64` or `x86`), where its `WebView2Loader.dll`
/// is: `sdk` (`-Dwebview2-sdk=`) if given, else the newest in the NuGet
/// cache, else the one an installation (the MSI, a NuGet restore) put under
/// `CommonProgramFiles(x86)`. Null when there is none; `asked` (an option
/// passed for it) says so in a warning.
fn webview2Sdk(b: *std.Build, arch: std.Target.Cpu.Arch, sdk: ?[]const u8, asked: bool) ?[]const u8 {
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

fn addWebCheck(b: *std.Build) void {
    const step = b.step("web-check", "Compile the single-threaded wasm32-wasi UI probe (Debug and ReleaseSmall)");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const options = b.addOptions();
    options.addOption(bool, "portable", true);
    options.addOption(bool, "in_rt", false);
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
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

fn addWebParity(b: *std.Build) void {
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
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    root.addOptions("build_options", options);
    step.dependOn(&b.addInstallFile(b.path("tools/web/fixtures.js"), "web/fixtures.js").step);
    step.dependOn(&b.addInstallFile(b.path("tools/web/codecs.js"), "web/codecs.js").step);
    const exe = b.addExecutable(.{ .name = "nanoui-web-parity", .root_module = root });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.wasi_exec_model = .reactor;
    step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "web" } } }).step);
    for ([_][]const u8{ "gpu.js", "gpu_timing.js", "external.js", "wasi.js", "nanoui.js", "host.js", "input.js", "semantics.js", "files.js" }) |file| {
        step.dependOn(&b.addInstallFile(b.path(b.fmt("src/web/{s}", .{file})), b.fmt("web/{s}", .{file})).step);
    }
}

fn addWebDemo(b: *std.Build) void {
    const step = b.step("web-demo", "Build the counter canvas demo");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const core = b.createModule(.{ .root_source_file = b.path("src/nanoui.zig"), .target = target, .optimize = .ReleaseSmall, .single_threaded = true, .link_libc = true });
    const options = b.addOptions();
    options.addOption(bool, "portable", true);
    options.addOption(bool, "in_rt", false);
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    core.addOptions("build_options", options);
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
    for ([_][]const u8{ "gpu.js", "gpu_timing.js", "external.js", "wasi.js", "nanoui.js", "host.js", "index.html", "worker.js" }) |file| {
        step.dependOn(&b.addInstallFile(b.path(b.fmt("src/web/{s}", .{file})), b.fmt("web/{s}", .{file})).step);
    }
}
