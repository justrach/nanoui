const std = @import("std");
/// iOS app bundles, for nanoui's examples and for apps:
/// `@import("nanoui").ios.app(b, exe, .{ .name = "Notes", .id = "com.example.notes" })`.
pub const ios = @import("tools/ios/bundle.zig");
/// Android APKs, likewise: `@import("nanoui").android.apk(b, lib, .{ .name = "Notes", .id = "com.example.notes" })`.
pub const android = @import("tools/android/apk.zig");
pub const web = @import("tools/web/build.zig");
const helpers = @import("tools/build_helpers.zig");
/// The object hot reloading loads: `@import("nanoui").hot.object(b, exe)`.
pub const hot = @import("tools/hot/build.zig");

const examples = [_][]const u8{ "hello", "hello-cjk", "counter", "frameless", "gallery", "ruler", "duo", "board", "basics", "map", "turn", "access", "todo", "sgbus", "browser", "drop", "clipboard", "scenes", "page-auth", "page-drop", "page-drag", "menu", "collection-picker", "picker-async", "media-transport", "ios-url-result", "ios-open-urls", "document-input", "custom-editor", "pencil", "tv" };
const frameworks = [_][]const u8{ "AppKit", "Carbon", "WebKit", "Metal", "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation", "Foundation", "ImageIO", "UniformTypeIdentifiers", "CoreVideo" };
const ios_frameworks = [_][]const u8{ "UIKit", "CoreLocation", "MapKit", "Metal", "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation", "Foundation", "ImageIO", "UniformTypeIdentifiers", "CoreVideo" };
/// tvOS: UIKit without the map and the location, which nanoui has on iOS alone.
const tvos_frameworks = [_][]const u8{ "UIKit", "Metal", "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation", "Foundation", "ImageIO", "UniformTypeIdentifiers", "CoreVideo" };
/// The examples an Apple TV builds (`-Dtarget=aarch64-tvos-simulator`): native UI the remote moves through.
const tvos_examples = [_][]const u8{ "tv", "counter", "access" };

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
    const version = @import("build.zig.zon").version;
    options.addOption([]const u8, "version", version);
    // An app's tests lend every Tester one renderer and text system (`ui.TesterShared`).
    options.addOption(bool, "tester_shares_caches", b.option(bool, "tester-shares-caches", "Lend every Tester in a test binary one renderer and text system, kept warm (tests only)") orelse false);

    const os = target.result.os.tag;
    const desktop = os == .macos or os == .windows or (os == .linux and !target.result.abi.isAndroid());
    const nanoui = b.addModule("nanoui", .{
        .root_source_file = b.path("src/nanoui.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = if (os == .wasi) true else null,
        .link_libc = true,
    });
    nanoui.addOptions("build_options", options);
    helpers.addWebCheck(b, version);
    helpers.addWebParity(b, version);
    helpers.addWebDemo(b, version);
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
    } else if (os == .ios or os == .tvos) {
        // Never this machine: the SDK is Xcode's, the device's or the
        // Simulator's (`-Dtarget=aarch64-ios`, `aarch64-ios-simulator`, `aarch64-tvos-simulator`).
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
            nanoui.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
            nanoui.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
        for (if (os == .tvos) &tvos_frameworks else &ios_frameworks) |f| nanoui.linkFramework(f, .{});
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
        for ([_][]const u8{ "d3d11", "dxgi", "dwrite", "gdi32", "ole32", "dwmapi", "imm32", "uiautomationcore", "oleaut32", "user32", "shell32", "comdlg32", "shlwapi" }) |l| nanoui.linkSystemLibrary(l, .{});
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
                helpers.webview2Sdk(b, target.result.cpu.arch, webview2_sdk, webview2 != null or webview2_sdk != null)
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
    if (os != .macos and os != .ios and os != .tvos and os != .wasi) {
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
    if (os != .ios and os != .tvos and !target.result.abi.isAndroid()) b.installArtifact(nui);
    b.step("nui", "Build zig-out/bin/nui").dependOn(&b.addInstallArtifact(nui, .{}).step);
    const nui_tests = b.addTest(.{ .root_module = nui.root_module });
    b.step("test-nui", "Test nui").dependOn(&b.addRunArtifact(nui_tests).step);

    if (os == .ios) addIosExample(b, "mobile-activity", target, optimize, nanoui);
    // An Apple TV's apps are bundled as iOS's are (`tools/ios/bundle.zig` writes tvOS's plist).
    if (os == .tvos) for (tvos_examples) |name| addIosExample(b, name, target, optimize, nanoui);
    if (target.result.abi.isAndroid()) addAndroidExample(b, "mobile-activity", target, optimize, nanoui);
    // Windows requires a compatibility manifest for the layered child
    // window that carries the caption buttons over WebView2.
    const manifest = if (os == .windows) b.path("examples/windows.manifest") else null;
    if (os != .tvos) for (examples ++ .{"presentation-probe"}) |name| {
        if ((os == .ios or target.result.abi.isAndroid()) and std.mem.eql(u8, name, "frameless")) continue;
        if (os != .macos and std.mem.eql(u8, name, "presentation-probe")) continue;
        if (os != .ios and std.mem.startsWith(u8, name, "ios-")) continue;
        if (!desktop and (std.mem.eql(u8, name, "page-drag") or std.mem.eql(u8, name, "clipboard"))) continue;
        // Pages (the hello and browser examples) need a webview: WKWebView on
        // macOS and iOS, WebView2 on Windows, WebKitGTK on Linux.
        const has_pages = desktop or os == .ios;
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
            .win32_manifest = manifest,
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
        if (std.mem.eql(u8, name, "frameless"))
            b.step("frameless", "Build the desktop frameless example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "counter"))
            b.step("counter", "Build the native counter example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "clipboard"))
            b.step("clipboard", "Build the desktop clipboard example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "page-drop"))
            b.step("page-drop", "Build the inbound webview file drop example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        if (std.mem.eql(u8, name, "page-drag"))
            b.step("page-drag", "Build the prepared-file page drag example").dependOn(&b.addInstallArtifact(exe, .{}).step);
        // Hot reloading (docs/hot-reload.md): `zig build hot-gallery --watch`, and
        // `zig-out/bin/gallery --nanoui-hot=zig-out/hot/gallery.o`. `hot` is the counter's.
        if (os == .macos and target.result.cpu.arch == .aarch64) {
            const object = &hot.object(b, exe).step;
            b.step(b.fmt("hot-{s}", .{name}), b.fmt("Build the object the {s} example hot reloads from", .{name})).dependOn(object);
            if (std.mem.eql(u8, name, "counter")) b.step("hot", "Build the object the counter example hot reloads from").dependOn(object);
        }
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} example", .{name})).dependOn(&run.step);
        if (std.mem.eql(u8, name, "hello")) {
            const gen = b.addRunArtifact(exe);
            gen.addArg("--nanoui-generate=examples/hello/frontend");
            b.step("gen", "Write the hello example's generated client").dependOn(&gen.step);
        }
    };

    if (os == .ios) addIosExample(b, "ios-share-acceptance", target, optimize, nanoui);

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
    tests.win32_manifest = manifest;
    tests.use_new_linker = new_linker;
    // On Android, the tests are a program for a device (`adb push`, run in `adb shell`).
    if (target.result.abi.isAndroid()) if (android.Sdk.find(b)) |sdk| {
        _ = android.linkNdk(b, tests, sdk);
    };
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // Hot reloading's linker, on a program that reloads itself.
    if (hot.fixture(b, target, optimize)) |fixture| {
        test_step.dependOn(fixture);
        b.step("test-hot", "Test hot reloading's linker alone").dependOn(fixture);
    }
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

    if (!target.result.abi.isAndroid()) {
        for ([_][]const u8{ "access", "collection-picker", "picker-async", "document-input", "custom-editor", "clipboard" }) |name| {
            if (!desktop and std.mem.eql(u8, name, "clipboard")) continue;
            const example_test = b.addTest(.{ .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "nanoui", .module = nanoui }},
            }) });
            const run_example_test = b.addRunArtifact(example_test);
            test_step.dependOn(&run_example_test.step);
            if (std.mem.eql(u8, name, "clipboard"))
                b.step("test-clipboard", "Test the desktop clipboard example offscreen").dependOn(&run_example_test.step);
            if (std.mem.eql(u8, name, "custom-editor"))
                b.step("test-custom-editor", "Test the custom editor text services fixture").dependOn(&run_example_test.step);
            if (std.mem.eql(u8, name, "document-input"))
                b.step("test-document-input", "Test the offscreen document input fixture").dependOn(&run_example_test.step);
            if (std.mem.eql(u8, name, "picker-async"))
                b.step("test-picker-async", "Test the asynchronous kit.picker provider example").dependOn(&run_example_test.step);
        }
    }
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

    const headless_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/headless_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) });
    b.step("test-headless", "Run an offscreen client against the public NanoUI module").dependOn(&b.addRunArtifact(headless_test).step);
    // The Android tools' own tests (zip writing, versions, the manifest, the theme), on this machine.
    const tools_step = b.step("test-tools", "Test the Android build tools");
    for ([_][]const u8{ "tools/android/pack.zig", "tools/android/apk.zig", "tools/android/theme.zig" }) |path| {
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
    } else if (os == .ios or os == .tvos) {
        for (if (os == .tvos) &tvos_frameworks else &ios_frameworks) |f| font_bench.root_module.linkFramework(f, .{});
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

    const platform = b.addExecutable(.{
        .name = "check-platform",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check-platform.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "host_contract", .module = b.createModule(.{ .root_source_file = b.path("src/host_contract.zig"), .target = b.graph.host }) }},
        }),
    });
    const check_platform = b.addRunArtifact(platform);
    check_platform.setCwd(b.path("."));
    const platform_step = b.step("platform", "Check the platform feature matrix, App/Options parity, stubs, and GetProcAddress alignCast");
    platform_step.dependOn(&check_platform.step);
    platform_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = platform.root_module })).step);

    const new_feature = b.addExecutable(.{
        .name = "new-feature",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/new_feature.zig"),
            .target = b.graph.host,
        }),
    });
    const run_new_feature = b.addRunArtifact(new_feature);
    run_new_feature.setCwd(b.path("."));
    run_new_feature.addPassthruArgs();
    b.step("new-feature", "Scaffold a cross-host App feature (contract, stubs, headless test)").dependOn(&run_new_feature.step);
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
        // The scheme `on_open_urls` gets its links in.
        .info = if (std.mem.eql(u8, name, "ios-open-urls")) "<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key><array><string>nanoui-open-urls-fixture</string></array></dict></array>" else "",
    };
    const bundle = ios.app(b, exe, opts);
    const install = b.addInstallDirectory(.{ .source_dir = bundle, .install_dir = .prefix, .install_subdir = b.fmt("ios/{s}.app", .{title}) });
    b.getInstallStep().dependOn(&install.step);
    if (std.mem.eql(u8, name, "ios-provider-acceptance") or std.mem.eql(u8, name, "mobile-activity"))
        b.step(name, if (std.mem.eql(u8, name, "mobile-activity")) "Build the mobile activity example" else "Build the iOS provider acceptance fixture").dependOn(&install.step);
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
    const install = b.addInstallFileWithDir(apk, .prefix, b.fmt("android/{s}.apk", .{title}));
    b.getInstallStep().dependOn(&install.step);
    if (std.mem.eql(u8, name, "mobile-activity")) b.step(name, "Build the mobile activity example").dependOn(&install.step);
    const run = android.runOnDevice(b, apk, opts, b.path("."));
    run.addPassthruArgs();
    b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} example on the device adb sees", .{name})).dependOn(&run.step);
}
