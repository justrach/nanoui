//! nanoui: desktop apps in Zig, with native UI drawn on the GPU or a web
//! frontend in the system webview, after mygo. Native UI runs on iOS and
//! Android too.
//!
//!     pub fn main(init: std.process.Init) !void {
//!         const app = try nanoui.App.create(init, .{ .name = "Hello" });
//!         defer app.destroy();
//!         _ = try app.newWindow(.{ .title = "Hello", .content = .{ .page = .{ .url = "/", .assets = &assets } } });
//!         try app.run();
//!     }
const std = @import("std");
const builtin = @import("builtin");
pub const host_contract = @import("host_contract.zig");

// Zig 0.17.0 and 0.17.1's std can't build for iOS as they ship (`tools/ios/zig-lib.sh`).
comptime {
    if ((builtin.os.tag == .ios or builtin.os.tag == .tvos) and std.process.can_replace) @compileError(
        \\Zig 0.17.0 and 0.17.1's std can't build programs for iOS or tvOS (std.process.can_replace).
        \\Build with the fixed copy tools/ios/zig-lib.sh makes:
        \\  zig build $(sh tools/ios/zig-lib.sh) -Dtarget=aarch64-ios-simulator
    );
}

/// The platform's implementations, chosen at compile time.
const mac = builtin.os.tag == .macos;
/// Android is Linux to Zig; nanoui's own there (`src/android/`).
const is_android = builtin.abi.isAndroid();
const plat = switch (builtin.os.tag) {
    .macos => struct {
        pub const app = @import("app.zig");
        pub const window = @import("window.zig");
        pub const menu = @import("menu.zig");
        pub const tray = @import("tray.zig");
        pub const dialog = @import("dialog.zig");
        pub const desktop = @import("desktop.zig");
        pub const fdwatch = @import("fdwatch.zig");
    },
    .linux => if (is_android) struct {
        pub const app = @import("android/app.zig");
        pub const window = @import("android/window.zig");
        pub const menu = @import("menu_accel.zig");
        pub const tray = @import("tray_none.zig");
        pub const dialog = @import("android/dialog.zig");
        pub const desktop = @import("android/desktop.zig");
        pub const fdwatch = @import("android/fdwatch.zig");
    } else struct {
        pub const app = @import("linux/app.zig");
        pub const window = @import("linux/window.zig");
        pub const menu = @import("menu_accel.zig");
        pub const tray = @import("linux/tray.zig");
        pub const dialog = @import("linux/dialog.zig");
        pub const desktop = @import("linux/desktop.zig");
        pub const fdwatch = @import("linux/fdwatch.zig");
    },
    // tvOS is UIKit too: the iOS backend, with the remote's focus (`ios/tv_remote.zig`).
    .ios, .tvos => struct {
        pub const app = @import("ios/app.zig");
        pub const window = @import("ios/window.zig");
        pub const menu = @import("menu_accel.zig");
        pub const tray = @import("tray_none.zig");
        pub const dialog = @import("ios/dialog.zig");
        pub const desktop = @import("ios/desktop.zig");
        pub const fdwatch = @import("fdwatch.zig");
    },
    .windows => struct {
        pub const app = @import("windows/app.zig");
        pub const window = @import("windows/window.zig");
        pub const menu = @import("menu_accel.zig");
        pub const tray = @import("windows/tray.zig");
        pub const dialog = @import("windows/dialog.zig");
        pub const desktop = @import("windows/desktop.zig");
        pub const fdwatch = @import("windows/fdwatch.zig");
    },
    else => @compileError("nanoui runs on macOS, iOS, tvOS, Android, Linux and Windows"),
};

/// Android's entry and panic handler, for an app's library's root
/// (`android.library` in build.zig makes it).
pub const web = if (builtin.os.tag == .wasi) @import("web/web.zig") else struct {};
pub const android = if (is_android) @import("android/main.zig") else struct {};

/// The Objective-C runtime (macOS and iOS).
pub const objc = if (mac or builtin.os.tag == .ios or builtin.os.tag == .tvos) @import("objc.zig") else struct {};
pub const ui = @import("ui/ui.zig");
/// HTTP requests answered on the main thread (http.zig).
pub const http = @import("http.zig");
/// Haptic taps: the Mac's Force Touch trackpad, iOS, Android; nothing
/// elsewhere. `haptics.Detents` says when a drag lands (docs/haptics.md).
pub const haptics = @import("basics/haptics.zig");
/// The device's location (iOS, Core Location).
pub const location = @import("basics/location.zig");
/// Small values kept between launches (NSUserDefaults on Apple platforms).
pub const kv = @import("basics/kv.zig");
/// A map: MapKit under the UI on iOS, a placeholder elsewhere.
pub const map = @import("basics/map.zig");
/// Walking directions (iOS, MapKit's MKDirections).
pub const directions = @import("basics/directions.zig");
/// Components after GPUI Kit: buttons, overlays, tabs, forms, toasts.
pub const kit = @import("kit/kit.zig");
pub const tsgen = @import("tsgen.zig");
/// A native-UI window's surface: macOS's NSView, Windows' HWND client
/// (`after_frame`, `nativeHandle`, `ctx`).
pub const Surface = if (mac) @import("ui/surface.zig").Surface else if (builtin.os.tag == .windows) @import("windows/surface.zig").Surface else void;
pub const a11y = if (mac) @import("ui/a11y.zig") else struct {};
/// Native UI in an SDL 2 window, for Linux devices with OpenGL ES 3 and no
/// GTK (set-top boxes, TVs, kiosks): `sdl/sdl.zig`. Not an `App` host.
pub const sdl = if (builtin.os.tag == .linux and !is_android) @import("sdl/sdl.zig") else struct {};

pub const App = if (builtin.os.tag == .wasi) opaque {} else plat.app.App;
pub const AppOptions = plat.app.Options;
comptime {
    if (builtin.os.tag != .wasi) {
        const host: host_contract.Host = switch (builtin.os.tag) {
            .macos => .macos,
            // tvOS runs the iOS backend, so its App is held to the iOS contract.
            .ios, .tvos => .ios,
            .windows => .windows,
            .linux => if (is_android) .android else .linux,
            else => unreachable,
        };
        host_contract.checkHost(plat.app.App, plat.app.Options, host);
    }
}
/// Foreground state reported by the iOS and Android App options.
pub const MobileActivity = @import("mobile_activity.zig").State;
pub const Window = if (builtin.os.tag == .wasi) opaque {} else plat.window.Window;
pub const WindowOptions = plat.window.Options;
/// Desktop window materials. Use `.auto` or `.blur` across platforms.
pub const Backdrop = @import("window_types.zig").Backdrop;
pub const BackdropTint = @import("window_types.zig").BackdropTint;
/// Windows' backdrop decisions (`supported`, `effective`): which materials
/// this build can draw. Empty on other systems.
pub const windows_backdrop = if (builtin.os.tag == .windows) @import("windows/backdrop.zig") else struct {};
/// Windows chrome helpers. Use Window.setBackdrop across platforms.
pub const windows_chrome = if (builtin.os.tag == .windows) @import("windows/chrome.zig") else struct {};
pub const PageOptions = @import("window_types.zig").PageOptions;
pub const PageHeader = @import("window_types.zig").PageHeader;
pub const PageRequest = @import("window_types.zig").PageRequest;
pub const page_request = @import("page_request.zig");
pub const PageDropDecision = @import("window_types.zig").PageDropDecision;
pub const PageDropPhase = @import("window_types.zig").PageDropPhase;
pub const PageDropOffer = @import("window_types.zig").PageDropOffer;
pub const PageDropEvent = @import("window_types.zig").PageDropEvent;
pub const PageFileDrop = @import("window_types.zig").PageFileDrop;
pub const PageFileDrag = @import("window_types.zig").PageFileDrag;
pub const PageDownloadRequest = @import("window_types.zig").PageDownloadRequest;
pub const PageDownloadStatus = @import("window_types.zig").PageDownloadStatus;
pub const PageDownloadResult = @import("window_types.zig").PageDownloadResult;
pub const PageDownloadDestination = @import("window_types.zig").PageDownloadDestination;
pub const PageDownload = @import("window_types.zig").PageDownload;
pub const PageNavigationDecision = @import("window_types.zig").PageNavigationDecision;
pub const PageNavigationRequest = @import("window_types.zig").PageNavigationRequest;
pub const PageNavigationPolicy = @import("window_types.zig").PageNavigationPolicy;
pub const PageIpcPolicy = @import("window_types.zig").PageIpcPolicy;
/// How high a window stacks (`WindowOptions.level`, `Window.setLevel`).
pub const WindowLevel = @import("window_types.zig").Level;
/// A connected screen (`App.screens`), the About panel's options
/// (`AppOptions.about`) and what full screen hides
/// (`App.setPresentationOptions`): macOS.
pub const Screen = if (mac) @import("screens.zig").Screen else void;
pub const screens = if (mac) @import("screens.zig") else struct {};
pub const About = if (mac) @import("app_extras.zig").About else void;
pub const Presentation = if (mac) @import("app_extras.zig").Presentation else void;
/// A page docked in a native-UI window (`Window.dockPage`): WKWebView on
/// macOS, WebView2 on Windows.
pub const Page = if (mac) @import("page_webkit.zig").Page else if (builtin.os.tag == .windows) @import("page_webview2.zig").Page else void;
pub const Asset = @import("window_types.zig").Asset;
/// Typed IPC for pages: wherever a webview draws them (macOS, iOS, Windows, Linux).
const has_pages = mac or builtin.os.tag == .ios or builtin.os.tag == .windows or (builtin.os.tag == .linux and !is_android);
const page_ipc = if (has_pages) @import("ipc.zig").ipc(plat.window.Window, plat.app.App) else struct {};
pub const Call = if (has_pages) page_ipc.Call else void;
pub const Event = if (has_pages) page_ipc.Event else void;

pub const menu = if (builtin.os.tag == .wasi) @import("menu_accel.zig") else plat.menu;
pub const MenuItem = menu.MenuItem;
pub const MenuRole = menu.Role;
pub const Menu = menu.Menu;
pub const MenuClick = menu.Click;
pub const Tray = plat.tray.Tray;
pub const TrayOptions = plat.tray.Options;
pub const TrayClick = plat.tray.Click;
pub const TrayAnchor = plat.tray.Anchor;
pub const dialog_types = @import("dialog_types.zig");
pub const dialog_session = @import("dialog_session.zig");
pub const dialog = if (builtin.os.tag == .wasi) @import("dialog_types.zig") else plat.dialog;
pub const file_picker = @import("file_picker.zig");
pub const fdwatch = plat.fdwatch;
pub const clipboard = plat.desktop.clipboard;
pub const shell = plat.desktop.shell;
pub const Directory = plat.desktop.Directory;
pub const path = plat.desktop.path;
pub const isDark = plat.desktop.isDark;
pub const accentColor = plat.desktop.accentColor;
/// Updates from GitHub's releases for a signed app bundle (macOS).
pub const update = @import("update.zig");
pub const Updater = update.Updater;
pub const UpdateOptions = update.Options;
/// Restarting into an update unseen (`Updater.autoRestart`).
pub const UpdateAuto = update.Auto;
/// Runs the event loop for a while (headless tests: replies, processes, timers).
pub const runFor = @import("platform.zig").runFor;

/// nanoui's version, from build.zig.zon (set with tools/version.sh).
pub const version = @import("build_options").version;

/// Minimal process entry (`main(init: nanoui.Init)`), with `panic` and
/// `std_options` delegated to `libnanoui-rt.a` so rebuilds after an edit
/// skip recompiling DWARF unwinding in the app's unit. `App.create` makes
/// the rest of a `std.process.Init`: the app's `gpa` and `io`.
pub const Init = if (@import("rt.zig").desktop) std.process.Init.Minimal else std.process.Init;
pub const std_options: std.Options = .{
    .enable_segfault_handler = !@import("rt.zig").enabled and std.debug.default_enable_segfault_handler,
    .allow_stack_tracing = !@import("rt.zig").enabled,
    .unexpected_error_tracing = !@import("rt.zig").enabled,
};
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = std.Io.Threaded.global_single_threaded;
pub const panic = if (@import("rt.zig").enabled) std.debug.FullPanic(rtPanic) else std.debug.FullPanic(std.debug.defaultPanic);

fn rtPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    const Ext = struct {
        extern fn nanoui_rt_panic(ptr: [*]const u8, len: usize, addr: usize, has_addr: u8) callconv(.c) noreturn;
    };
    Ext.nanoui_rt_panic(msg.ptr, msg.len, first_trace_addr orelse 0, if (first_trace_addr != null) 1 else 0);
}

test {
    _ = dialog_types;
    _ = dialog_session;
    _ = file_picker;
    _ = tsgen;
    _ = ui;
    _ = kit;
    // A page's platform-free parts: the asset table, the origin, the bridge.
    _ = @import("tests_page.zig");
    _ = @import("page_request.zig");
    _ = @import("page_drop.zig");
    // Where an intercepted page download waits before it replaces anything.
    if (mac or builtin.os.tag == .windows or (builtin.os.tag == .linux and !is_android)) _ = @import("page_download_staging.zig");
    std.testing.refAllDecls(kit);
    _ = @import("menu_types.zig");
    _ = @import("update.zig");
    _ = @import("update_auto.zig");
    // Pure, and tested on every platform: the rest of src/ios only compiles for iOS.
    _ = @import("ios/key_repeat.zig");
    _ = @import("basics/kv_file.zig");
    _ = @import("http.zig");
    // `shell.openUrlResult`'s answer, handed over once.
    _ = @import("open_url.zig");
    _ = @import("mobile_activity.zig");
    // Linux's and Windows' launch URLs (hostile ones too) and app activity.
    _ = @import("app_hooks.zig");
    _ = @import("document_read_model.zig");
    _ = haptics;
    _ = location;
    _ = map;
    _ = directions;
    _ = kv;
    // The updater is for desktop apps; iOS updates through the App Store.
    if (builtin.os.tag != .ios) _ = @import("update_portable.zig");
    // The Windows tray's menu model and callback decoding, platform-free.
    if (builtin.os.tag != .ios) _ = @import("windows/tray_model.zig");
    if (builtin.os.tag != .ios) _ = @import("windows/automation_model.zig");
    // The Linux tray's menu tree and its pixels, platform-free too.
    if (builtin.os.tag != .ios) _ = @import("linux/tray_menu.zig");
    // Linux global shortcuts: the session's path, X11 keysyms, portal triggers.
    _ = @import("linux/global_shortcuts_model.zig");
    // The SDL surface: its keys, and (where SDL 2 is installed) its loop, offscreen.
    if (builtin.os.tag == .linux and !is_android) _ = @import("sdl/sdl.zig");
    // Whose headers a WebKitGTK page's redirect carries, from its events alone.
    _ = @import("linux/page_scope.zig");
    // Windows' virtual keys as nanoui names them: key-ups, the repeat bit.
    if (builtin.os.tag != .ios) _ = @import("windows/key_names.zig");
    // System material selection and version fallbacks, without a native window.
    _ = @import("windows/tests_backdrop.zig");
    _ = @import("backdrop_mac.zig");
    // An HDR output's display info, worked out on any host.
    if (builtin.os.tag != .ios) _ = @import("windows/hdr_output.zig");
    // Linux renderer selection policy, platform-free model & tests.
    _ = @import("linux/renderer.zig");
    // Linux widget-style windows (above, every workspace, click-through):
    // what each toolkit and session is asked, platform-free.
    _ = @import("linux/widget_model.zig");
    _ = @import("linux/place_model.zig");
    _ = @import("android/bars_model.zig");
    _ = @import("android/haptics_model.zig");
    _ = @import("android/ui_jobs.zig");
    _ = @import("android/lifecycle_model.zig");
    _ = @import("android/share_text_model.zig");
    _ = @import("android/ime_sync_model.zig");
    _ = @import("android/glyphs_model.zig");
    _ = @import("android/ime_mode.zig");
    _ = @import("android/access_text.zig");
    _ = @import("ui/access_selection.zig");
    _ = @import("ui/text_services.zig");
    _ = @import("ios/access_model.zig");
    if (is_android) {
        inline for (.{ plat.app, plat.window, plat.dialog, plat.desktop, plat.fdwatch, @import("android/window_timer.zig"), @import("android/document_read.zig"), @import("android/surface.zig"), @import("android/keys.zig"), @import("android/touch.zig"), @import("android/activity.zig"), @import("android/bars.zig"), @import("android/access.zig"), @import("android/egl.zig"), @import("android/jni.zig"), @import("android/glyphs.zig") }) |m| std.testing.refAllDecls(m);
        inline for (.{ plat.app.App, plat.window.Window, plat.desktop.clipboard, plat.desktop.shell, @import("android/surface.zig").Surface }) |T| std.testing.refAllDecls(T);
        return;
    }
    if (builtin.os.tag == .ios or builtin.os.tag == .tvos) {
        inline for (.{ plat.app, plat.window, plat.dialog, plat.desktop, plat.fdwatch, @import("ios/surface.zig"), @import("ios/surface_display.zig"), @import("ios/keys.zig"), @import("ios/touch.zig"), @import("ios/access.zig") }) |m| std.testing.refAllDecls(m);
        _ = @import("ios/access.zig");
        inline for (.{ plat.app.App, plat.window.Window, plat.desktop.clipboard, plat.desktop.shell, @import("ios/surface.zig").Surface }) |T| std.testing.refAllDecls(T);
        return;
    }
    if (!mac) {
        inline for (.{
            plat.app,
            plat.window,
            plat.menu,
            plat.dialog,
            plat.desktop,
            plat.fdwatch,
        }) |m| std.testing.refAllDecls(m);
        std.testing.refAllDecls(plat.desktop.shell);
        if (builtin.os.tag == .windows) {
            _ = @import("windows/d3d.zig");
            _ = @import("windows/tests_surface.zig");
            // Key messages: key-ups, the repeat bit, Alt's system keys.
            _ = @import("windows/tests_keys.zig");
            _ = @import("windows/global_shortcuts.zig");
            // Mouse buttons: the middle one, one press at a time, capture lost.
            _ = @import("windows/tests_mouse.zig");
            // A pen's POINTER_PEN_INFO read into `Input.pen`.
            _ = @import("windows/surface_win_pen.zig");
            // The window's own: styles, sizes, the close veto, the timers.
            _ = @import("windows/tests_window.zig");
            // Frames on the display's beat, gathered input, the frame log.
            _ = @import("windows/tests_pace.zig");
            // A title bar the app draws, frames kept between launches,
            // the icon, cursors and launch URLs.
            _ = @import("windows/chrome.zig");
            _ = @import("windows/window_place.zig");
            _ = @import("windows/tests_chrome.zig");
            // How a window with a material presents: its extended style, its
            // clear colour, and what happens when no chain can be made.
            _ = @import("windows/tests_backdrop_present.zig");
            // A page's resize borders where the window has no system frame.
            _ = @import("windows/tests_page_edges.zig");
            _ = @import("windows/cursor.zig");
            _ = @import("page_webview2_dock.zig");
            _ = @import("windows/tests_webview2_lifetime.zig");
            _ = @import("windows/tests_webview2_security.zig");
            _ = @import("windows/tests_webview2_request.zig");
            _ = @import("windows/tests_webview2_download.zig");
            _ = @import("windows/tests_webview2_download_unit.zig");
            _ = @import("windows/tests_webview2_drop.zig");
            _ = @import("windows/tests_webview2_drop_unit.zig");
            _ = @import("page_file_drag.zig");
            _ = @import("page_webview2_file_drag.zig");
            _ = @import("page_webview2_file_drag_ole.zig");
            _ = @import("windows/tests_webview2_frame.zig");
            _ = @import("windows/app.zig");
            // The notification area's icon: the shell calls and the popup.
            std.testing.refAllDecls(@import("windows/tray.zig").Tray);
            std.testing.refAllDecls(@import("windows/app.zig").App);
            // File drops: path/URL conversion and one HDROP as one event.
            _ = @import("windows/drop_files.zig");
            _ = @import("windows/tests_drop_files.zig");
            _ = @import("windows/tests_clipboard.zig");
            // The input method: its own tests, and the file itself for the
            // decode/mapping units.
            _ = @import("windows/ime.zig");
            _ = @import("windows/tests_ime.zig");
            // The open dialog, made and asked what it is, never shown.
            _ = @import("windows/tests_dialog.zig");
            // Message boxes: the task dialog asked for, and one driven on a
            // desktop of its own.
            _ = @import("windows/task_dialog.zig");
            _ = @import("windows/tests_task_dialog.zig");
            _ = @import("windows/automation.zig");
            _ = @import("windows/tests_automation.zig");
            _ = @import("windows/tests_automation_caret.zig");
            _ = @import("windows/tests_automation_spelling.zig");
            _ = @import("windows/tests_automation_runs.zig");
        }
        // The GTK window's: decorations, the taskbar hint, opacity.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_window.zig");
        // The IM context in password fields.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_ime.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_backdrop.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_gl.zig");
        // `on_open_urls` from the launch, `on_active` from the windows' focus.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_app_hooks.zig");
        // Above, every desktop, click-through: read back from the X server.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_widget_window.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_widget_place.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/load_order.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/child_environ.zig");
        _ = @import("windows/caption_pixels.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_drop_files.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_pace.zig");
        _ = @import("windows/clipboard_image.zig");
        _ = @import("ui/clipboard.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/surface_keys.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_clipboard.zig");
        // A tray on a private session bus, when the suite has one.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_tray.zig");
        // X11 grabs: collisions, once per press, release on teardown (Xvfb in CI).
        if (builtin.os.tag == .linux) _ = @import("linux/global_shortcuts.zig");
        // Wayland GlobalShortcuts portal: a D-Bus fixture answers CreateSession
        // and BindShortcuts and emits Activated; GNOME's portal is introspected.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_global_shortcuts_portal.zig");
        // A page in WebKitGTK, end to end, where one is installed.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_page.zig");
        if (builtin.os.tag == .linux) _ = @import("page_file_drag.zig");
        if (builtin.os.tag == .linux) _ = @import("page_webkitgtk_file_drag.zig");
        // `PageOptions.download` in WebKitGTK, end to end.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_page_download.zig");
        if (builtin.os.tag == .linux) _ = @import("linux/tests_page_download_more.zig");
        // What a page's `prefers-color-scheme` says of its window's theme.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_page_theme.zig");
        if (builtin.os.tag == .linux) _ = @import("tests_page_request.zig");
        // Its headers where one load replaces another, in WebKitGTK's own order.
        if (builtin.os.tag == .linux) _ = @import("linux/tests_page_request.zig");
        if (builtin.os.tag == .linux) _ = @import("tests_page_nav_policy.zig");
        // `requestIdleCallback`, which the bridge supplies.
        if (builtin.os.tag == .linux) _ = @import("tests_page_idle.zig");
        return;
    }
    // Analyze every declaration, used by an example or not.
    inline for (.{ @import("menu.zig"), @import("dialog.zig"), @import("desktop.zig"), @import("tray.zig"), @import("window.zig"), @import("app.zig"), @import("ui/textinput.zig"), @import("fdwatch.zig") }) |m| {
        std.testing.refAllDecls(m);
    }
    std.testing.refAllDecls(@import("desktop.zig").clipboard);
    std.testing.refAllDecls(@import("desktop.zig").shell);
    std.testing.refAllDecls(@import("window.zig").Window);
    std.testing.refAllDecls(@import("app.zig").App);
    std.testing.refAllDecls(@import("menu.zig").Menu);
    std.testing.refAllDecls(@import("menu.zig").Item);
    std.testing.refAllDecls(@import("tray.zig").Tray);
    // The window's own: borderless, out of the window cycle, its alpha.
    _ = @import("tests_window.zig");
    _ = @import("tests_backdrop_mac.zig");
    // Screens, the About panel's options, recent documents.
    _ = @import("screens.zig");
    _ = @import("app_extras.zig");
    // Windows opened while running and closed by the app, keys, and timers.
    _ = @import("tests_window_more.zig");
    _ = @import("apple_window_timer.zig");
    _ = @import("tests_mac_keys.zig");
    _ = @import("tests_mac_layout.zig");
    _ = @import("tests_mac_spin.zig");
    _ = @import("tests_mac_a11y.zig");
    // AppKit's launch finished before `App.run`, by a dialog, once.
    _ = @import("tests_app_launch.zig");
    // The drawable with fewer pixels than the display (`Options.render_scale`).
    _ = @import("tests_window_scale.zig");
    // The mouse buttons: the middle one, one press at a time.
    _ = @import("tests_window_mouse.zig");
    // Deferred page loading, custom headers, and cross-origin redirect stripping.
    _ = @import("tests_page_request.zig");
    // Opt-in native file-drop callbacks over webview content.
    _ = @import("tests_page_drop.zig");
    // Opt-in WKDownload destination, policy, and cancellation lifecycle.
    _ = @import("tests_page_download.zig");
    // Composed page navigation policy and trusted IPC provenance.
    _ = @import("tests_page_nav_policy.zig");
    // `requestIdleCallback`, which the bridge supplies.
    _ = @import("tests_page_idle.zig");
}

test {
    if (builtin.os.tag == .macos) _ = @import("page_webkit_file_drag.zig");
    if (builtin.os.tag == .macos) _ = @import("page_file_drag.zig");
}
