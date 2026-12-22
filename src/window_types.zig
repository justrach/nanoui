//! What windows are made of, the same on every platform: their options,
//! a page's or a native view's content, and the files pages are served.
const ui = @import("ui/ui.zig");

pub const PageIpcPolicy = @import("page_ipc.zig").PageIpcPolicy;

/// A file served to pages at `nanoui://localhost<path>`.
pub const Asset = struct {
    path: []const u8,
    data: []const u8,
    mime: ?[]const u8 = null,
};

/// One HTTP header attached to an explicit `PageRequest` (`Window.loadPageRequest`).
pub const PageHeader = struct {
    name: []const u8,
    value: []const u8,
};

/// An HTTP(S) GET navigation (or asset path load) with per-navigation request
/// headers supplied by the application. Headers are scoped to this request and
/// stripped on cross-origin redirects; they never apply to subresources or later
/// unrelated navigations. On Windows WebView2, `Cookie` headers are restricted
/// by `NavigateWithWebResourceRequest`.
pub const PageRequest = struct {
    url: []const u8,
    headers: []const PageHeader = &.{},
};

pub const PageOptions = struct {
    /// Relative URLs resolve against `nanoui://localhost/`, served from
    /// `assets`; absolute URLs (`http://localhost:5173`) load as is.
    url: []const u8 = "/",
    assets: []const Asset = &.{},
    /// Leave the newly created page idle without automatically navigating to
    /// `url`; the application starts navigation later with `loadPageRequest` or
    /// `setPageUrl` / `Page.load`.
    defer_initial_load: bool = false,
    /// A name the app gives the page ("motion-code"), carried by every call
    /// it makes (`Call.label`) so a service can tell its pages apart.
    label: []const u8 = "",
    /// Web Inspector (right click > Inspect Element).
    inspectable: bool = true,
    /// Nothing the page stores outlives it: no cookies, storage or cache
    /// kept, or shared with the app's other pages. macOS: a non-persistent
    /// `WKWebsiteDataStore` (set before `configure`, which may change it);
    /// Linux: a per-page ephemeral `WebKitNetworkSession` (6.0) or ephemeral
    /// `WebKitWebsiteDataManager` + `WebKitWebContext` (4.x); Windows: an
    /// InPrivate controller (a runtime without `ICoreWebView2Environment10`
    /// makes none, and the page stays blank).
    private: bool = false,
    /// Pages the window can switch between, shown as a bar on every one of
    /// them (the app's own and every remote page): `{ "Local", "/" }`,
    /// `{ "Docs", "https://example.com/" }`. Empty: no bar.
    pages: []const PageEntry = &.{},
    /// Docked: the native view (an NSView on macOS) the webview goes in,
    /// instead of filling the window's content; the app places it with
    /// `Page.setFrame`. For `Window.dockPage` in a native-UI window.
    parent: ?*anyopaque = null,
    /// No background of its own: what is under the page (a docked page's
    /// native UI) shows where the page draws nothing. WebView2's default
    /// background alpha 0 (Windows); on macOS the app turns WKWebView's
    /// `drawsBackground` off itself.
    transparent: bool = false,
    /// Called with the platform's webview configuration (macOS: the
    /// WKWebViewConfiguration) before the webview is made: preferences,
    /// process pool, data store, extra script handlers.
    configure: ?*const fn (ctx: ?*anyopaque, config: *anyopaque) void = null,
    configure_ctx: ?*anyopaque = null,
    /// Asked before every request that is not for the app's own assets,
    /// from any frame (a sandboxed iframe's too): false answers it with a
    /// 403, so it never leaves the machine. Windows, through WebView2's
    /// `WebResourceRequested`, which is raised for no WebSocket; a runtime
    /// without `ICoreWebView2_22` (filters for every frame) does not load
    /// the page. Linux (WebKitGTK): filters every frame's navigations,
    /// redirects, and new-window actions via `decide-policy` (failing
    /// closed if the runtime lacks the policy API; subresource fetches
    /// such as `fetch`/`<img>`/`<script>` are not exposed to the UI
    /// process). macOS has no per-request hook: give the configuration a
    /// `WKContentRuleList` from `configure` instead.
    allow_request: ?*const fn (ctx: ?*anyopaque, url: []const u8) bool = null,
    allow_request_ctx: ?*anyopaque = null,
    /// Called on the UI thread if a page navigation fails (e.g. network error
    /// or unsupported custom-header runtime path). Not invoked for intentional
    /// cancellation caused by replacing a load or closing the window.
    on_load_error: ?*const fn (ctx: ?*anyopaque, url: []const u8, message: []const u8) void = null,
    on_load_error_ctx: ?*anyopaque = null,
    /// Opt-in host file-drop callbacks over webview content (`null` preserves
    /// default browser drag/drop behavior).
    file_drop: ?PageFileDrop = null,
    /// Track native gestures for app-initiated outbound file drags (macOS,
    /// Windows, Linux). iOS and Android have no prepared-file drag session.
    file_drag: bool = false,
    /// Opt-in download policy and destination callbacks for eligible page
    /// downloads on WKWebView, WebKitGTK, and WebView2 (`null` preserves the engine's
    /// default behavior). On WebKitGTK `should_download` is asked once the
    /// response is in (`is_main_frame` is false only for a subframe's
    /// attachment there: see docs/linux-pages.md), and a runtime
    /// without the download APIs does not load the page.
    download: ?PageDownload = null,
    /// Opt-in composed navigation policy callback consulted on navigations,
    /// redirects, subframes, and new-window actions across WKWebView, WebView2,
    /// and WebKitGTK while keeping NanoUI's scoped headers and downloads intact.
    navigation_policy: ?PageNavigationPolicy = null,
    /// Opt-in policy on which documents may call bound services: listed
    /// origins only, and the main frame only. Without one every call that
    /// reaches the app is served; WebView2 passes on a subframe's only with
    /// one. A refused subframe cannot act on the window either.
    ipc_policy: ?PageIpcPolicy = null,
};

/// Host navigation decision returned from `PageNavigationPolicy.decide`.
pub const PageNavigationDecision = enum { allow, cancel };

/// Metadata describing a web page navigation or new-window request.
pub const PageNavigationRequest = struct {
    url: []const u8,
    is_main_frame: bool = true,
    is_redirect: bool = false,
    is_new_window: bool = false,
};

/// Opt-in composed navigation policy callback for `PageOptions.navigation_policy`.
pub const PageNavigationPolicy = struct {
    ctx: ?*anyopaque = null,
    decide: *const fn (ctx: ?*anyopaque, request: PageNavigationRequest) PageNavigationDecision,
};

/// Metadata describing an eligible download from a web page.
pub const PageDownloadRequest = struct {
    url: []const u8,
    suggested_filename: []const u8 = "",
    mime_type: []const u8 = "",
    expected_bytes: i64 = -1,
    /// True when the engine identifies a main-frame download.
    is_main_frame: bool = true,
};

/// Terminal outcome of an intercepted page download.
pub const PageDownloadStatus = enum { finished, cancelled, failed };

/// Result delivered to `PageDownload.on_complete`. Strings are valid only
/// until the callback returns; copy any values retained beyond return.
pub const PageDownloadResult = struct {
    status: PageDownloadStatus,
    url: []const u8,
    suggested_filename: []const u8,
    path: []const u8,
    error_message: []const u8 = "",
};

/// Asynchronous destination handle passed to `PageDownload.decide_destination`.
/// Call `choose(path)` to save to `path`. An existing file is replaced only
/// when the download finishes successfully. Call `cancel()` to decline. Calling either after the
/// download has already settled (including on window close) is a safe no-op.
pub const PageDownloadDestination = struct {
    id: u64 = 0,
    resolve_fn: *const fn (id: u64, path: ?[]const u8) void,

    pub fn choose(self: PageDownloadDestination, path: []const u8) void {
        self.resolve_fn(self.id, path);
    }

    pub fn cancel(self: PageDownloadDestination) void {
        self.resolve_fn(self.id, null);
    }
};

/// Host download interception configuration for `PageOptions.download`.
pub const PageDownload = struct {
    ctx: ?*anyopaque = null,
    /// Optional policy filter called when the webview detects an eligible
    /// download. Returning `false` cancels it before `decide_destination` and
    /// without calling `on_complete` (`null` allows all eligible).
    should_download: ?*const fn (ctx: ?*anyopaque, request: PageDownloadRequest) bool = null,
    /// Required destination chooser. Invoke `dest.choose(path)` or
    /// `dest.cancel()` synchronously or asynchronously on the main thread.
    decide_destination: *const fn (ctx: ?*anyopaque, request: PageDownloadRequest, dest: *PageDownloadDestination) void,
    /// Optional completion callback invoked once on the main thread for every
    /// accepted download, including cancellation when the window closes.
    on_complete: ?*const fn (ctx: ?*anyopaque, result: PageDownloadResult) void = null,
};

/// Host routing decision returned from `PageFileDrop.on_offer`.
pub const PageDropDecision = enum { webview, host, reject };

/// Hover phase reported to `PageFileDrop.on_offer`.
pub const PageDropPhase = enum { enter, update };

/// Hover offer passed to `PageFileDrop.on_offer`. `urls` is valid only until
/// the callback returns and contains normalized `file://` URLs.
pub const PageDropOffer = struct {
    phase: PageDropPhase,
    x: f64,
    y: f64,
    urls: []const []const u8,
};

/// Committed file drop delivered to `PageFileDrop.on_drop`. `urls` is valid only
/// until the callback returns; copy any strings retained beyond return.
pub const PageDropEvent = struct {
    x: f64,
    y: f64,
    urls: []const []const u8,
};

/// Host file-drop interception configuration for `PageOptions.file_drop`.
pub const PageFileDrop = struct {
    ctx: ?*anyopaque = null,
    on_offer: ?*const fn (ctx: ?*anyopaque, offer: PageDropOffer) PageDropDecision = null,
    on_drop: *const fn (ctx: ?*anyopaque, event: PageDropEvent) bool,
    on_cancel: ?*const fn (ctx: ?*anyopaque) void = null,
};

/// A copy-only offer of prepared files. One pending offer per page.
pub const PageFileDrag = struct {
    /// 1 to 64 absolute UTF-8 paths. The array and strings are borrowed for
    /// the start call. Keep the file bytes around after the drag ends.
    paths: []const []const u8,
    /// Capture from the initiating page press before any deferred work.
    gesture: Gesture,
    token: u64,
    ctx: ?*anyopaque = null,
    on_end: End,

    pub const Gesture = enum(u64) { _ };
    pub const Result = enum { copied, cancelled };
    /// Called once on the UI thread for a started drag while its page lives.
    /// "copied" means accepted by the receiver, which may read the files later.
    pub const End = *const fn (ctx: ?*anyopaque, token: u64, result: Result) void;
};

/// One entry of `PageOptions.pages`.
pub const PageEntry = struct {
    title: []const u8,
    /// A path from the app's assets, or an absolute `http(s)://` URL.
    url: []const u8,
};

pub const Content = union(enum) {
    page: PageOptions,
    view: ui.View,
};

pub const TitleBar = enum {
    /// The system's title bar and window buttons.
    default,
    /// Content reaches the top of the window, under its buttons. macOS
    /// keeps its traffic lights, GTK places its buttons where the desktop
    /// wants them, and on Windows nanoui draws them. See `hide_caption_buttons`.
    hidden,
    /// No frame at all: a panel with rounded corners and a shadow, above
    /// other windows, that takes keys without bringing its app forward and
    /// hides when it loses them (a menu bar extra's popover). macOS.
    popover,
};

/// A material the system draws behind the window's client area, as Windows
/// 11's Settings does. Only Windows draws these; the field is accepted
/// everywhere and does nothing elsewhere, so a shared window description
/// compiles on every platform.
///
/// What each is, as Windows names them:
///
/// - `mica`: the desktop wallpaper, blurred and tinted by the theme. The
///   default look of a Windows 11 window, and the cheapest — the system
///   redraws it only when the wallpaper or the theme changes.
/// - `acrylic`: what is *behind* the window, blurred and tinted, updated as
///   that content moves. Translucent and the most expensive: it samples the
///   desktop under the window on every frame.
/// - `mica_alt`: Mica with the wallpaper's hue over the whole surface
///   instead of only the title bar — Windows 11's "Tabbed" backdrop, for a
///   window whose top band is its own tab strip.
/// - `tabbed`: Windows 11's name for the same thing as `mica_alt`; both are
///   `DWMWA_SYSTEMBACKDROP_TYPE = 4`, and either name may be used.
pub const Backdrop = enum {
    none,
    mica,
    acrylic,
    mica_alt,
    tabbed,

    /// This backdrop's value for Windows' own `DWMWA_SYSTEMBACKDROP_TYPE`,
    /// or null for `none`.
    pub fn dwmSystemBackdropType(b: Backdrop) ?u32 {
        return switch (b) {
            .none => null,
            .mica => 2, // DWMSBT_MAINWINDOW
            .acrylic => 3, // DWMSBT_TRANSIENTWINDOW
            .mica_alt, .tabbed => 4, // DWMSBT_TABBEDWINDOW
        };
    }

    /// Whether the system draws a material at all.
    pub fn isMaterial(b: Backdrop) bool {
        return b != .none;
    }
};

/// What a backdrop lets through of the window's own background. Windows 11's
/// `DWMWA_SYSTEMBACKDROP_TYPE` has no tint of its own — the material takes its
/// colour from the theme and the wallpaper, and there is no API to change that
/// from a Win32 app (the WinUI `MicaController`'s `TintColor` needs the Windows
/// App SDK). So the adjustable part is the view's own layer: how much of its
/// background covers the material.
pub const BackdropTint = struct {
    /// How much of the window's own background shows over the material: 0
    /// lets the material through everywhere, 1 draws the view's background
    /// as it would without one. Between the two the view's background is
    /// drawn at this alpha, so a card can sit on Mica without hiding it.
    opacity: f32 = 0,
};

pub fn Callback(comptime Window: type) type {
    return struct {
        ctx: *anyopaque,
        func: *const fn (ctx: *anyopaque, window: *Window) void,
    };
}

/// Asked before the window closes (its close button, ⌘W): false keeps it.
pub fn ShouldClose(comptime Window: type) type {
    return struct {
        ctx: *anyopaque,
        func: *const fn (ctx: *anyopaque, window: *Window) bool,
    };
}

/// A window, or a panel (`NSPanel`: a floating palette, a popover's window).
pub const Kind = enum { window, panel };

/// Which layer of the desktop a layer-shell window sits in, in the
/// compositor's stacking: above ordinary windows (a launcher), above
/// everything the shell draws (`overlay`), under windows, or behind them.
pub const LayerShellLayer = enum { background, bottom, top, overlay };

/// Whether a layer-shell window takes the keyboard: `none` never, `exclusive`
/// whenever it is shown (a launcher: you can type as it appears), `on_demand`
/// when the compositor gives it the focus (a click).
pub const KeyboardMode = enum { none, exclusive, on_demand };

/// Wayland: the window is a layer-shell surface rather than a window among
/// windows: a panel, a bar or a launcher, in a layer of its own above (or
/// below) ordinary windows, positioned and sized by its anchors. It needs
/// GTK 4 with `gtk4-layer-shell` installed, on a Wayland session; elsewhere
/// the window stays ordinary and a warning says so.
///
/// A launcher is typically `transparent` with `decorations = false` and no
/// anchors at all: the compositor centers it, and the view draws its own
/// rounded panel over what is behind.
pub const LayerShell = struct {
    layer: LayerShellLayer = .top,
    /// The name the compositor knows it by: what `hyprctl layers` shows, and
    /// what a compositor's own rules match (`layerrule = …, name:…`).
    namespace: []const u8 = "nanoui",
    /// Anchored edges: what the surface is pinned to, and so what it
    /// stretches along (or keeps its size against, with margins). None
    /// anchored: centered.
    anchor_left: bool = false,
    anchor_right: bool = false,
    anchor_top: bool = false,
    anchor_bottom: bool = false,
    /// Gaps from the anchored edges, in points.
    margin_left: i32 = 0,
    margin_right: i32 = 0,
    margin_top: i32 = 0,
    margin_bottom: i32 = 0,
    /// Asks for a place of its own, the size of the surface along its
    /// anchored edges (a bar's), that other windows are kept out of.
    exclusive: bool = false,
    /// The exclusive zone in points, where `exclusive`'s automatic one is
    /// not wanted; null uses the automatic one.
    exclusive_zone: ?i32 = null,
    keyboard: KeyboardMode = .on_demand,
};

/// How high a window stacks (NSWindowLevel on macOS): above the menu bar
/// at `status`, over the notch / menu bar as a Dynamic Island at `island`,
/// over everything at `screen_saver`. Any other level is a value of its own
/// (`@enumFromInt`).
pub const Level = enum(i32) {
    normal = 0,
    floating = 3,
    modal_panel = 8,
    main_menu = 24,
    status = 25,
    island = 26,
    pop_up_menu = 101,
    screen_saver = 1000,
    _,
};

pub fn Options(comptime Window: type) type {
    return struct {
        title: []const u8 = "",
        /// The window's icon, in the platform's own container: ICO on
        /// Windows, ICNS or PNG on macOS, PNG on GTK 3. Windows draws it in
        /// the title bar and the taskbar; macOS sets the Dock icon (a
        /// bundled .app's own `CFBundleIconFile` wins); GTK 3 sets the window
        /// icon its window manager draws (GTK 4 dropped window icons, and on
        /// Wayland the shell takes it from the .desktop file).
        icon: ?[]const u8 = null,
        width: f64 = 800,
        height: f64 = 600,
        min_width: f64 = 200,
        min_height: f64 = 150,
        resizable: bool = true,
        title_bar: TitleBar = .default,
        /// Whether to leave the buttons off a title bar the app draws
        /// (`title_bar = .hidden`). The frame and resize edges stay. The app
        /// can draw its own buttons with `kit.captionButtons` or have none.
        /// An app that draws its own must set this, or it shows two sets;
        /// one that doesn't keeps clear of `ui.Context.title_bar_insets`.
        hide_caption_buttons: bool = false,
        /// With `title_bar = .hidden`, macOS: where the close button's center
        /// goes, from the window's top left, the title bar grown to twice
        /// `y` to hold it; the other two follow at AppKit's spacing. Native
        /// views also center the lights automatically in `ui.Context.title_bar_height`
        /// (or place them explicitly with `ui.Context.traffic_lights`). When
        /// both are left default, AppKit keeps its standard placement; other
        /// systems have none to move. Ignored with `hide_caption_buttons`.
        traffic_lights: ?ui.Point = null,
        /// Whether the window has a title bar and a resizable frame at all.
        /// `false` is a borderless window: no title bar, no border and no
        /// drag-to-resize — the application draws or moves it,
        /// `ui.Context.window_drag` moves one. On Windows that is `WS_POPUP`
        /// (no system shadow either); on macOS a borderless NSWindow that
        /// still takes keys; on GTK an undecorated window (on X11, Motif
        /// hints asking the window manager for no frame; a tiling one may
        /// still draw its own border, see docs/desktop-parity.md).
        ///
        /// Independent of `title_bar`, which is about what the title bar looks
        /// like when there is one.
        decorations: bool = true,
        /// Window opacity, 0 to 1. 1 is opaque and the normal path. macOS
        /// and GTK set the window's alpha; on Windows, below 1 the window is
        /// translucent, and that costs the GPU renderer there:
        /// `SetLayeredWindowAttributes` has no effect on a DXGI flip-model
        /// swap chain, so the frame is drawn by GDI while the
        /// window is translucent and the GPU is picked up again at 1. One CPU
        /// copy per frame while translucent is the price; see
        /// `src/windows/surface_gpu.zig`.
        ///
        /// At 0 the window is invisible, which is a way to fade one out
        /// (`setOpacity`) but not a way to hide it — use `show`/`hide`.
        opacity: f64 = 1,
        /// A material the system draws behind the client area (Windows 11's
        /// Mica, Acrylic and Tabbed backdrops). `.none` is an ordinary opaque
        /// window. Only Windows draws one; elsewhere this changes nothing,
        /// and the window stays opaque.
        ///
        /// A material needs the client area to be transparent, so the system
        /// can draw through it: the window then presents with premultiplied
        /// alpha rather than as an opaque frame. That is the same thing
        /// `transparent` asks for, but reached differently — a backdrop window
        /// keeps its decorations, where `transparent` needs them off.
        /// `backdrop_tint` then says how much of the view's own background
        /// shows over it.
        backdrop: Backdrop = .none,
        /// How the backdrop is tinted; ignored without one.
        backdrop_tint: BackdropTint = .{},
        /// Present through DirectComposition from the start, whether or not a
        /// material is set yet.
        ///
        /// A window's presentation cannot change after creation, so a window
        /// made `.none` can never show a material it is given later — the DWM
        /// has already allocated its redirection surface. Setting this makes
        /// the window composition-ready up front, which is what a control panel
        /// that switches materials at runtime needs.
        ///
        /// Costs a window its redirection surface: GDI cannot draw into it, so
        /// the window depends on DirectComposition for its whole life. On a
        /// session where that cannot be made — some RDP sessions, some VMs —
        /// the window is empty and the log says so once. Ignored when
        /// `transparent` is set: a transparent window presents through
        /// `UpdateLayeredWindow` and cannot be a composition one as well.
        composition_ready: bool = false,
        /// No background: only what the view draws shows, antialiased
        /// against what is behind the window (a launcher's rounded panel,
        /// with nothing square behind its corners). For a borderless window
        /// (`decorations = false`); ignored on one with a frame. Windows:
        /// per-pixel alpha (`UpdateLayeredWindow`, the CPU renderer), and
        /// clicks on what isn't drawn fall through. Linux (GTK 3): an RGBA
        /// window where a compositor runs; where none does, the window is
        /// cut to what is more than half opaque. Elsewhere it changes nothing.
        transparent: bool = false,
        /// Keeps the window out of the taskbar and out of Alt-Tab
        /// (`WS_EX_TOOLWINDOW` on Windows; the skip-taskbar and skip-pager
        /// states on X11, GTK 3's or, GTK 4 having dropped them, nanoui's;
        /// Wayland lets no window ask). The Mac lists apps,
        /// not windows, so there the window leaves Command-` and the Window
        /// menu. For a sidebar or a utility window that belongs to another
        /// application.
        skip_taskbar: bool = false,
        /// Native UI, macOS: the drawable's share of the display's pixels,
        /// each way, from 0.25 to 1. Below 1 the view is drawn with fewer
        /// pixels and the system scales it up as it shows it: less for the
        /// GPU to fill on a large or high-density display, at the cost of
        /// sharpness. A window that is full screen and opaque is scaled by
        /// the display itself. `Window.setRenderScale` changes it later;
        /// other systems draw every pixel.
        render_scale: f32 = 1,
        /// Window appearance and native UI colors. A fixed theme takes precedence
        /// over the view's theme_chosen. Null lets the view or system choose.
        /// Window.setTheme changes this later. Pages keep their own CSS.
        theme: ?ui.Theme = null,
        /// Where the window opens, in screen points from the primary screen's
        /// top left; centered when null.
        x: ?f64 = null,
        y: ?f64 = null,
        /// The screen it opens on (`App.screens`' `id`): `x` and `y` are
        /// then from that screen's top left, and without them it is
        /// centered there. A screen not connected is ignored. macOS.
        screen: ?u32 = null,
        /// Above other windows (`Window.setAlwaysOnTop` changes it): the
        /// floating level on macOS, `WS_EX_TOPMOST` on Windows, the EWMH's
        /// above state on X11 (GTK 3's, or nanoui's under GTK 4). Wayland
        /// lets no window ask; an undecorated one that also wants
        /// `all_spaces` is a layer surface there instead, where
        /// gtk4-layer-shell and the compositor allow, and otherwise, made
        /// before GTK starts, puts the app on XWayland (docs/desktop-parity.md).
        always_on_top: bool = false,
        /// Its stacking level (`Window.setLevel`), over `always_on_top`
        /// and `floating`. macOS.
        level: ?Level = null,
        /// Clicks and the pointer pass through it to what is behind (a
        /// clean feed on a second display, an overlay;
        /// `Window.setIgnoresMouse` changes it). macOS, and Linux (an empty
        /// input region: X11 and Wayland alike). Not Windows yet.
        ignores_mouse: bool = false,
        /// Shown at once; otherwise call `show`.
        visible: bool = true,
        /// iOS: the view spans the whole screen, under the status bar and
        /// the home indicator, and keeps clear of them itself
        /// (`ui.Context.safe_area`); without it, the view is laid out
        /// inside the safe area. Elsewhere it changes nothing.
        full_bleed: bool = false,
        /// iPad: a window of its own beside the app's, which the person can
        /// move and close as any other (needs `ios.Options.multiple_windows`).
        /// On a phone it covers the screen like any other window. Elsewhere
        /// it changes nothing: every window has its own place.
        own_scene: bool = false,
        /// Called as the window closes, before it is freed.
        on_close: ?Callback(Window) = null,
        /// Called after the window resized.
        on_resize: ?Callback(Window) = null,
        /// Called after the window moved: read `frame()`. macOS.
        on_move: ?Callback(Window) = null,
        /// Called as it enters or leaves full screen: read `isFullScreen()`.
        on_fullscreen: ?Callback(Window) = null,
        /// Called as it becomes or stops being the key window: read `isFocused()`.
        on_key: ?Callback(Window) = null,
        should_close: ?ShouldClose(Window) = null,
        /// Its frame is kept in the defaults under this name, and restored.
        frame_autosave: ?[]const u8 = null,
        kind: Kind = .window,
        /// Above other windows (a floating panel's level).
        floating: bool = false,
        /// On every Space, and beside full-screen windows. On X11 on every
        /// desktop (sticky, `_NET_WM_DESKTOP` all); on Wayland only as the
        /// layer surface `always_on_top` describes. Not Windows.
        all_spaces: bool = false,
        /// Unaffected by Exposé / Mission Control (`NSWindowCollectionBehaviorStationary`),
        /// for a notch island or desktop overlay. macOS.
        stationary: bool = false,
        /// A panel that takes clicks without making its app active.
        non_activating: bool = false,
        /// A panel with the small utility title bar (an inspector, a palette). macOS.
        utility: bool = false,
        /// A panel that hides while its app is inactive (AppKit's default for
        /// panels); false keeps a floating inspector up. macOS.
        hides_on_deactivate: bool = true,
        /// Never merged into another window's tabs.
        tabbing_disallowed: bool = true,
        /// Wayland: a layer-shell surface, a panel of the desktop rather
        /// than a window among windows. Null (the default) is an ordinary
        /// window; on other platforms it changes nothing.
        layer_shell: ?LayerShell = null,
        // Where a platform has none of these (Linux, Windows), they are ignored.
        content: Content,
    };
}

/// A window's native UI as `--nanoui-snapshot` draws it.
pub const NativeView = struct {
    view: ui.View,
    width: f32,
    height: f32,
    scale: f32,
    theme: ?ui.Theme,
};
