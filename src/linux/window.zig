//! Windows on Linux: a GtkWindow (GTK 4's, else GTK 3's) showing native UI
//! drawn by nanoui, or a page drawn by WebKitGTK (`page_webkitgtk.zig`). GTK 4
//! doesn't place windows (Wayland leaves that to the compositor): positions
//! are GTK 3's.
const std = @import("std");
const gtk = @import("gtk.zig");
const x11 = @import("x11.zig");
const titlebar = @import("titlebar.zig");
const App = @import("app.zig").App;
const Surface = @import("surface.zig").Surface;
const Page = @import("../page_webkitgtk.zig").Page;
const page_request = @import("../page_request.zig");
const window_types = @import("../window_types.zig");
const transparency = @import("transparent.zig");
const ui = @import("../ui/ui.zig");
const window_widget = @import("window_widget.zig");
const widget_place = @import("widget_place.zig");
const widget_model = @import("widget_model.zig");

pub const Asset = window_types.Asset;
pub const PageOptions = window_types.PageOptions;
pub const PageHeader = window_types.PageHeader;
pub const PageRequest = window_types.PageRequest;
pub const PageDropDecision = window_types.PageDropDecision;
pub const PageDropPhase = window_types.PageDropPhase;
pub const PageDropOffer = window_types.PageDropOffer;
pub const PageDropEvent = window_types.PageDropEvent;
pub const PageFileDrop = window_types.PageFileDrop;
pub const PageFileDrag = window_types.PageFileDrag;
pub const PageDownloadRequest = window_types.PageDownloadRequest;
pub const PageDownloadStatus = window_types.PageDownloadStatus;
pub const PageDownloadResult = window_types.PageDownloadResult;
pub const PageDownloadDestination = window_types.PageDownloadDestination;
pub const PageDownload = window_types.PageDownload;
pub const PageNavigationDecision = window_types.PageNavigationDecision;
pub const PageNavigationRequest = window_types.PageNavigationRequest;
pub const PageNavigationPolicy = window_types.PageNavigationPolicy;
pub const Content = window_types.Content;
pub const TitleBar = window_types.TitleBar;
pub const Callback = window_types.Callback(Window);
pub const ShouldClose = window_types.ShouldClose(Window);
pub const Options = window_types.Options(Window);

pub const NativeView = window_types.NativeView;

pub const Frame = struct { x: f64, y: f64, width: f64, height: f64 };

pub const Window = struct {
    pub const Timer = @import("window_timer.zig").Timer;
    pub const after = @import("window_timer.zig").after;

    app: *App,
    main_thread: ?std.Thread.Id = null,
    /// Null when headless (snapshots without a display).
    gtkwindow: ?*gtk.Widget,
    surface: ?*Surface = null,
    /// The page, when the window shows one instead of native UI.
    page: ?*Page = null,
    /// `Options.transparent`, as the screen allowed it (`transparent.zig`).
    transparent: transparency.Mode = .none,
    /// The content widget can add a GTK 4.24+ background blur node.
    snapshot_blur: bool = false,
    backdrop: window_types.Backdrop = .none,
    backdrop_tint: window_types.BackdropTint = .{},
    /// What a snapshot draws: the view, the window's size, its colors.
    view: ?ui.View = null,
    width: f64 = 0,
    height: f64 = 0,
    theme: ?ui.Theme = null,
    title_bar: TitleBar = .default,
    /// Empty space in the app's title bar also moves the decorated window.
    title_band: bool = false,
    controls: ?titlebar.Controls = null,
    drag: @import("window_drag.zig").Drag = .{},
    on_close: ?Callback = null,
    should_close: ?ShouldClose = null,
    closed: bool = false,
    file_chooser: ?*@import("dialog.zig").ChooserWait = null,
    full_screen: bool = false,
    title: [256:0]u8 = @splat(0),
    /// The layer-shell namespace, kept alive for the surface's lifetime.
    layer_namespace: [128:0]u8 = @splat(0),
    /// Above others, on every workspace, letting clicks through.
    widget: window_widget.Widget = .{},
    /// `notify::is-active`, told to the app (`App.activeNoticed`).
    active_signal: c_ulong = 0,

    pub fn create(app: *App, options: Options) !*Window {
        const g = &gtk.api;
        const self = try app.gpa.create(Window);
        errdefer app.gpa.destroy(self);
        self.* = .{ .app = app, .main_thread = std.Thread.getCurrentId(), .gtkwindow = null, .title_bar = options.title_bar, .on_close = options.on_close, .should_close = options.should_close, .width = options.width, .height = options.height, .theme = options.theme };
        var page_options: ?PageOptions = null;
        switch (options.content) {
            .page => |p| page_options = p,
            .view => |v| self.view = v,
        }
        // A layer surface's library must be in the global scope before GTK 4
        // is loaded (`gtk.layerShellLib`), so say it before GTK comes up. An
        // overlay may become one on Wayland (`widget_model.wantsLayer`).
        if (options.layer_shell != null or widget_model.wantsLayer(.of(options))) gtk.wants_layer_shell = true;
        if (widget_model.wantsLayer(.of(options))) @import("layer_probe.zig").overlay = true;
        try app.startGtk(page_options != null);
        if (!app.gui) return self;
        const win = if (gtk.v4) gtk.v4api.gtk_window_new() else gtk.v3.gtk_window_new(0);
        self.gtkwindow = win;
        self.setTitle(options.title);
        // The window icon its manager draws. GTK 4 dropped window icons, and
        // on Wayland the shell takes it from the .desktop file anyway.
        if (options.icon) |icon| {
            if (!gtk.v4) {
                if (gtk.v3.gdk_pixbuf_loader_new()) |loader| {
                    _ = gtk.v3.gdk_pixbuf_loader_write(loader, icon.ptr, icon.len, null);
                    _ = gtk.v3.gdk_pixbuf_loader_close(loader, null);
                    if (gtk.v3.gdk_pixbuf_loader_get_pixbuf(loader)) |pixbuf| gtk.v3.gtk_window_set_icon(win, pixbuf);
                }
            }
        }
        g.gtk_window_set_default_size(win, @intFromFloat(options.width), @intFromFloat(options.height));
        g.gtk_window_set_resizable(win, @intFromBool(options.resizable));
        if (!options.decorations) g.gtk_window_set_decorated(win, 0);
        // Before it is realized: the visual can't change after.
        if (options.transparent and !options.decorations) self.transparent = transparency.setup(win);
        // Before it is realized too, and only then: the surface is a layer
        // of the desktop, and can't become one after it's on screen.
        if (options.layer_shell) |ls| self.widget.layer = self.setupLayerShell(win, ls, false);
        // Above others, on every workspace, out of the taskbar, letting
        // clicks through (`window_widget.zig`): before it is realized too.
        window_widget.setup(self, win, options);
        gtk.connect(win, "destroy", @ptrCast(&onDestroy), self);
        // The app's activity follows its windows' focus (`App.Options.on_active`).
        self.active_signal = g.g_signal_connect_data(win, "notify::is-active", @ptrCast(&onActive), app, null, 0);
        if (gtk.v4) {
            gtk.connect(win, "close-request", @ptrCast(&onCloseRequest), self);
        } else {
            gtk.connect(win, "delete-event", @ptrCast(&onDeleteEvent), self);
        }
        // Choose the widget type before creating either kind of content.
        // A window opened with .none can enable blur later without replacing it.
        self.snapshot_blur = transparency.canBlur() and @import("backdrop.zig").load();
        // The page fills the window. Without a WebKitGTK the app still opens,
        // and says what is missing where the page would have been.
        if (page_options) |p| {
            if (Page.create(self, p)) |made| {
                self.page = made;
            } else |err| switch (err) {
                error.WebKitMissing => {
                    std.log.warn("nanoui: no WebKitGTK for this window: showing a notice instead", .{});
                    self.view = @import("page_notice.zig").view();
                },
                else => return err,
            }
        }
        self.setBackdrop(options.backdrop, options.backdrop_tint);
        if (self.view) |v| self.surface = try Surface.create(self, titlebar.wrap(self, v), options.theme);
        const child = if (self.page) |p| p.view else self.surface.?.area;
        self.drag.attach(self, child);
        self.title_band = options.decorations and options.title_bar == .hidden and options.layer_shell == null;
        if (self.title_band) titlebar.hide(win);
        if (self.title_band and !options.hide_caption_buttons) {
            self.controls = .{};
            self.controls.?.attach(self, child);
        } else if (gtk.v4) {
            gtk.v4api.gtk_window_set_child(win, child);
        } else gtk.v3.gtk_container_add(win, child);
        if (options.x != null and options.y != null) self.setPosition(options.x.?, options.y.?) else self.center();
        if (options.opacity < 1) self.setOpacity(options.opacity);
        if (!app.flags.hidden and options.visible) self.show();
        return self;
    }

    /// Turns `win` into a Wayland layer surface, before anything realizes it:
    /// a panel or launcher of the desktop rather than a window among windows.
    /// Only where gtk4-layer-shell and the protocol are there; else the
    /// window stays ordinary, and a warning says what was missing (unless
    /// `quiet`: an overlay that would have been one, which says it itself).
    /// Whether it became one.
    pub fn setupLayerShell(self: *Window, win: *gtk.Widget, ls: window_types.LayerShell, quiet: bool) bool {
        if (!gtk.v4) {
            if (!quiet) std.log.warn("nanoui: layer_shell needs GTK 4 and gtk4-layer-shell; this window is ordinary", .{});
            return false;
        }
        if (!gtk.loadLayerShell()) {
            if (!quiet) std.log.warn("nanoui: no gtk4-layer-shell here; this window is ordinary", .{});
            return false;
        }
        const l = &gtk.layer_shell;
        // Asked on X11, the library complains, as a critical warning.
        if (x11.isX11() or l.gtk_layer_is_supported() == 0) {
            if (!quiet) std.log.warn("nanoui: no layer-shell protocol on this session (Wayland only); this window is ordinary", .{});
            return false;
        }
        // The library says yes even where GTK never calls it.
        if (!gtk.layer_shell_ahead) {
            if (!quiet) std.log.warn("nanoui: GTK was loaded before gtk4-layer-shell, so this window is ordinary: call App.wantLayerShell before a timer or a watch, and start an app whose first window is a page with LD_PRELOAD=libgtk4-layer-shell.so.0", .{});
            return false;
        }
        const n = @min(ls.namespace.len, self.layer_namespace.len - 1);
        @memcpy(self.layer_namespace[0..n], ls.namespace[0..n]);
        self.layer_namespace[n] = 0;
        l.gtk_layer_init_for_window(win);
        l.gtk_layer_set_namespace(win, &self.layer_namespace);
        l.gtk_layer_set_layer(win, switch (ls.layer) {
            .background => gtk.layer_background,
            .bottom => gtk.layer_bottom,
            .top => gtk.layer_top,
            .overlay => gtk.layer_overlay,
        });
        if (ls.anchor_left) l.gtk_layer_set_anchor(win, gtk.edge_left, 1);
        if (ls.anchor_right) l.gtk_layer_set_anchor(win, gtk.edge_right, 1);
        if (ls.anchor_top) l.gtk_layer_set_anchor(win, gtk.edge_top, 1);
        if (ls.anchor_bottom) l.gtk_layer_set_anchor(win, gtk.edge_bottom, 1);
        if (ls.margin_left != 0) l.gtk_layer_set_margin(win, gtk.edge_left, ls.margin_left);
        if (ls.margin_right != 0) l.gtk_layer_set_margin(win, gtk.edge_right, ls.margin_right);
        if (ls.margin_top != 0) l.gtk_layer_set_margin(win, gtk.edge_top, ls.margin_top);
        if (ls.margin_bottom != 0) l.gtk_layer_set_margin(win, gtk.edge_bottom, ls.margin_bottom);
        if (ls.exclusive_zone) |zone| {
            l.gtk_layer_set_exclusive_zone(win, zone);
        } else if (ls.exclusive) l.gtk_layer_auto_exclusive_zone_enable(win);
        l.gtk_layer_set_keyboard_mode(win, switch (ls.keyboard) {
            .none => gtk.keyboard_none,
            .exclusive => gtk.keyboard_exclusive,
            .on_demand => gtk.keyboard_on_demand,
        });
        return true;
    }

    fn onCloseRequest(_: *gtk.Widget, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(data));
        // Before the app is asked: it may close the window itself, and under
        // GTK 3 that frees it at once.
        widget_place.keep(self);
        return @intFromBool(!self.canClose());
    }

    fn onDeleteEvent(win: *gtk.Widget, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        return onCloseRequest(win, data);
    }

    fn canClose(self: *Window) bool {
        // Clipboard reads and dialogs may run a nested GTK loop. Keep the
        // view and its context alive until the frame has returned.
        if (self.surface) |s| if (s.in_frame) {
            s.close_pending = true;
            return false;
        };
        if (self.should_close) |callback| return callback.func(callback.ctx, self);
        return true;
    }

    fn onActive(_: *gtk.Widget, _: *anyopaque, data: ?*anyopaque) callconv(.c) void {
        const app: *App = @ptrCast(@alignCast(data));
        app.activeNoticed();
    }

    fn onDestroy(_: *gtk.Widget, data: ?*anyopaque) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data));
        self.finish();
    }

    /// The window is gone: tell its owner, free what it showed.
    fn finish(self: *Window) void {
        if (self.closed) return;
        self.closed = true;
        // Nothing more of this window's focus reaches the app.
        if (self.active_signal != 0) if (self.gtkwindow) |win| gtk.api.g_signal_handler_disconnect(win, self.active_signal);
        self.active_signal = 0;
        self.drag.detach();
        window_widget.detach(self);
        // GTK 4 has already let go of the buttons: `on_close` may still call
        // `setResizable` or `setFullScreen`, which must not reach them.
        if (self.controls) |*controls| controls.stop();
        self.controls = null;
        @import("window_timer.zig").close(self);
        self.cancelFileChooser();
        if (self.on_close) |cb| cb.func(cb.ctx, self);
        if (self.page) |p| p.destroy();
        self.page = null;
        if (self.surface) |s| s.destroy();
        self.surface = null;
        const app = self.app;
        app.removeWindow(self);
        app.gpa.destroy(self);
    }

    pub fn close(self: *Window) void {
        if (!self.canClose()) return;
        self.destroyNow();
    }

    fn cancelFileChooser(self: *Window) void {
        const waiter = self.file_chooser orelse return;
        self.file_chooser = null;
        waiter.ownerClosed();
    }

    /// Final App teardown has already resolved pending close decisions.
    pub fn destroyNow(self: *Window) void {
        self.cancelFileChooser();
        widget_place.keep(self);
        // Destroying it calls `finish`, which frees it.
        if (self.gtkwindow) |win| {
            if (gtk.v4) gtk.v4api.gtk_window_destroy(win) else gtk.v3.gtk_widget_destroy(win);
        } else self.finish();
    }

    pub fn minimize(self: *Window) void {
        const win = self.gtkwindow orelse return;
        if (gtk.v4) gtk.v4api.gtk_window_minimize(win) else gtk.v3.gtk_window_iconify(win);
    }

    pub fn zoom(self: *Window) void {
        const g = &gtk.api;
        const win = self.gtkwindow orelse return;
        if (g.gtk_window_is_maximized(win) != 0) g.gtk_window_unmaximize(win) else g.gtk_window_maximize(win);
    }

    /// Whether the window is maximised: GTK keeps the state.
    pub fn isMaximized(self: *Window) bool {
        const win = self.gtkwindow orelse return false;
        return gtk.api.gtk_window_is_maximized(win) != 0;
    }

    pub fn frame(self: *Window) Frame {
        var x: c_int = 0;
        var y: c_int = 0;
        var w: c_int = 0;
        var h: c_int = 0;
        const win = self.gtkwindow orelse return .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
        if (gtk.v4) {
            w = gtk.api.gtk_widget_get_allocated_width(win);
            h = gtk.api.gtk_widget_get_allocated_height(win);
            if (w <= 0 or h <= 0) gtk.v4api.gtk_window_get_default_size(win, &w, &h);
            if (widget_place.where(self, win)) |at| return .{ .x = at[0], .y = at[1], .width = @floatFromInt(w), .height = @floatFromInt(h) };
        } else {
            gtk.v3.gtk_window_get_position(win, &x, &y);
            gtk.v3.gtk_window_get_size(win, &w, &h);
        }
        return .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .width = @floatFromInt(w), .height = @floatFromInt(h) };
    }

    pub fn contentSize(self: *Window) [2]f64 {
        const f = self.frame();
        return .{ f.width, f.height };
    }

    pub fn setSize(self: *Window, width: f64, height: f64) void {
        const win = self.gtkwindow orelse return;
        if (gtk.v4) gtk.api.gtk_window_set_default_size(win, @intFromFloat(width), @intFromFloat(height)) else gtk.v3.gtk_window_resize(win, @intFromFloat(width), @intFromFloat(height));
    }

    pub fn setPosition(self: *Window, x: f64, y: f64) void {
        const win = self.gtkwindow orelse return;
        if (gtk.v4) return widget_place.ask(self, win, .{ .points = .{ x, y } });
        gtk.v3.gtk_window_move(win, @intFromFloat(x), @intFromFloat(y));
    }

    pub fn center(self: *Window) void {
        const win = self.gtkwindow orelse return;
        if (gtk.v4) return widget_place.ask(self, win, .centered);
        gtk.v3.gtk_window_set_position(win, 1);
    }

    /// Every pixel is drawn here (`Options.render_scale` is the Mac's).
    pub fn setRenderScale(_: *Window, _: f32) void {}
    pub fn renderScale(_: *Window) f32 {
        return 1;
    }

    pub fn setMinSize(self: *Window, width: f64, height: f64) void {
        const win = self.gtkwindow orelse return;
        gtk.api.gtk_widget_set_size_request(win, @intFromFloat(width), @intFromFloat(height));
    }

    pub fn setResizable(self: *Window, on: bool) void {
        const win = self.gtkwindow orelse return;
        gtk.api.gtk_window_set_resizable(win, @intFromBool(on));
        if (self.controls) |*controls| controls.update(self);
    }

    /// Kept above other windows: GTK 3's keep-above, or on X11 under GTK 4
    /// the EWMH state GTK 4 dropped (`window_widget.zig`). Wayland can't
    /// ask, except as a layer surface, which is above already.
    pub fn setAlwaysOnTop(self: *Window, on: bool) void {
        window_widget.setAbove(self, on);
    }

    /// Clicks and the pointer pass through the window to what is behind
    /// it (an empty input region), on X11 and Wayland alike.
    pub fn setIgnoresMouse(self: *Window, on: bool) void {
        window_widget.setClickThrough(self, on);
    }

    /// GTK 4.24+ on Wayland can request blur via ext-background-effect-v1.
    /// The compositor controls whether it is drawn.
    pub fn supportsBackdrop(self: *const Window, b: window_types.Backdrop) bool {
        return switch (b) {
            .none => true,
            .auto, .blur, .background_effect => self.gtkwindow != null and self.snapshot_blur and transparency.canBlur(),
            else => false,
        };
    }

    pub fn effectiveBackdrop(self: *const Window) window_types.Backdrop {
        return self.backdrop;
    }

    pub fn setBackdrop(self: *Window, b: window_types.Backdrop, tint: window_types.BackdropTint) void {
        const win = self.gtkwindow orelse return;
        const on = b.isMaterial() and self.supportsBackdrop(b);
        const tint_changed = on and self.backdrop_tint.opacity != tint.opacity;
        self.backdrop_tint = tint;
        if (on != self.backdrop.isMaterial()) {
            self.backdrop = if (on) .background_effect else .none;
            transparency.setBlur(win, on);
            // Invalidate the cached snapshot even when the content hasn't changed.
            if (self.surface) |s| gtk.api.gtk_widget_queue_draw(s.area);
            if (self.page) |p| gtk.api.gtk_widget_queue_draw(p.view);
        } else if (!tint_changed) return;
        if (self.surface) |s| {
            s.updateBackground();
            s.requestFrame();
        }
    }

    /// The window's opacity, 0 to 1; it shows where a compositor runs.
    pub fn setOpacity(self: *Window, opacity: f64) void {
        const win = self.gtkwindow orelse return;
        gtk.api.gtk_widget_set_opacity(win, std.math.clamp(opacity, 0, 1));
    }

    /// The screen's size in points. GTK 4 doesn't say (nor, there, where a
    /// window is), so it is the window's own size.
    pub fn monitorSize(self: *Window) [2]f64 {
        if (!gtk.v4) if (gtk.v3.gdk_screen_get_default()) |s| {
            return .{ @floatFromInt(gtk.v3.gdk_screen_get_width(s)), @floatFromInt(gtk.v3.gdk_screen_get_height(s)) };
        };
        return self.contentSize();
    }

    pub fn isFullScreen(self: *Window) bool {
        return self.full_screen;
    }

    pub fn setFullScreen(self: *Window, on: bool) void {
        self.full_screen = on;
        const win = self.gtkwindow orelse return;
        if (self.controls) |*controls| controls.update(self);
        if (on) gtk.api.gtk_window_fullscreen(win) else gtk.api.gtk_window_unfullscreen(win);
    }

    pub fn show(self: *Window) void {
        const win = self.gtkwindow orelse return;
        if (gtk.v4) gtk.api.gtk_widget_set_visible(win, 1) else gtk.v3.gtk_widget_show_all(win);
        gtk.api.gtk_window_present(win);
        if (self.surface) |s| gtk.api.gtk_widget_grab_focus(s.area);
        if (self.page) |p| gtk.api.gtk_widget_grab_focus(p.view);
    }

    pub fn hide(self: *Window) void {
        const win = self.gtkwindow orelse return;
        widget_place.keep(self);
        gtk.api.gtk_widget_set_visible(win, 0);
    }

    /// Popovers are macOS's: none hides itself here.
    pub fn justHidden(_: *Window) bool {
        return false;
    }

    pub fn isVisible(self: *Window) bool {
        const win = self.gtkwindow orelse return false;
        return gtk.api.gtk_widget_is_visible(win) != 0;
    }

    pub fn focus(self: *Window) void {
        const win = self.gtkwindow orelse return;
        gtk.api.gtk_window_present(win);
    }

    pub fn isFocused(self: *Window) bool {
        const win = self.gtkwindow orelse return false;
        return gtk.api.gtk_window_is_active(win) != 0;
    }

    /// GTK 3/4 share a chrome preference. Only force it when all windows agree.
    pub fn setTheme(self: *Window, theme: ?ui.Theme) void {
        if (@import("../ui/theme.zig").sameChoice(self.theme, theme)) return;
        self.theme = theme;
        if (self.surface) |s| s.theme_override = theme;
        self.app.updateChrome();
        self.redraw();
    }

    pub fn redraw(self: *Window) void {
        if (self.surface) |s| s.requestFrame();
    }

    pub fn setTitle(self: *Window, title: []const u8) void {
        const n = @min(title.len, self.title.len - 1);
        @memcpy(self.title[0..n], title[0..n]);
        self.title[n] = 0;
        const win = self.gtkwindow orelse return;
        gtk.api.gtk_window_set_title(win, &self.title);
    }

    /// Points a page's window at `url`: a path from the app's assets, or an
    /// absolute `http(s)://` one. No effect on a native-UI window.
    pub fn setPageUrl(self: *Window, url: []const u8) void {
        if (self.page) |p| p.load(url);
    }

    /// Starts an explicit GET navigation with optional per-request headers.
    pub fn loadPageRequest(self: *Window, req: PageRequest) page_request.Error!void {
        const p = self.page orelse return error.NoPage;
        return p.loadRequest(req);
    }

    /// The current press of this window's opted-in page. UI thread only.
    pub fn pageFileDragGesture(self: *const Window) ?window_types.PageFileDrag.Gesture {
        const p = self.page orelse return null;
        return p.fileDragGesture();
    }

    /// Starts a copy-only page file drag. UI thread only.
    pub fn startPageFileDrag(self: *Window, offer: window_types.PageFileDrag) !void {
        const p = self.page orelse return error.NoPage;
        try p.startFileDrag(offer);
    }

    /// Shows entry `i` of `PageOptions.pages` (the bar's buttons).
    pub fn showPage(self: *Window, i: usize) void {
        const p = self.page orelse return;
        if (i >= p.queue.options.pages.len) return;
        p.load(p.queue.options.pages[i].url);
    }

    /// Queues an encoded message for the page and takes ownership of it.
    /// Safe from any thread: the outbox is only touched on the main thread,
    /// and a window closed in between is seen there.
    pub fn sendOwned(self: *Window, msg: []u8) void {
        const job = self.app.gpa.create(SendJob) catch return self.app.gpa.free(msg);
        job.* = .{ .window = self, .app = self.app, .msg = msg };
        // Never queued (the app is gone): nothing will run the job.
        if (!App.onMain(job, SendJob.run)) {
            self.app.gpa.free(msg);
            self.app.gpa.destroy(job);
        }
    }

    const SendJob = struct {
        window: *Window,
        app: *App,
        msg: []u8,

        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const job: *SendJob = @ptrCast(@alignCast(ctx));
            const gpa = job.app.gpa;
            defer gpa.destroy(job);
            defer gpa.free(job.msg);
            for (job.app.windows.items) |live| if (live == job.window) {
                if (live.page) |p| p.enqueue(job.msg, true);
                return;
            };
        }
    };

    /// What `--nanoui-snapshot` draws of this window, if it shows native UI.
    pub fn nativeView(self: *Window) ?NativeView {
        const v = self.view orelse return null;
        if (self.surface) |s| if (s.size.w > 0) return .{ .view = v, .width = s.size.w, .height = s.size.h, .scale = @max(2, s.scale), .theme = self.theme };
        return .{ .view = v, .width = @floatCast(self.width), .height = @floatCast(self.height), .scale = 2, .theme = self.theme };
    }

    pub fn logFrame(self: *Window) void {
        const f = self.frame();
        std.debug.print("nanoui: window {x} frame {d} {d} {d} {d}\n", .{ @intFromPtr(self), f.x, f.y, f.width, f.height });
    }
};
