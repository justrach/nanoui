//! Windows on iOS: a view controller showing native UI drawn by nanoui.
//! The first window fills the screen; windows shown after it cover it,
//! full screen too, until `close` or `hide` (`App.arrange`). Not page
//! sheets: their swipe to dismiss would take every drag down from the
//! view, which scrolls itself. What a desktop window has and a screen
//! hasn't (a position, a size, minimizing) is accepted and ignored. A window
//! shows a page (WKWebView, `page_webkit.zig`) or native UI.
const std = @import("std");
const objc = @import("../objc.zig");
const App = @import("app.zig").App;
const Surface = @import("surface.zig").Surface;
const window_types = @import("../window_types.zig");
const ui = @import("../ui/ui.zig");
const Page = @import("../page_webkit.zig").Page;
const page_request = @import("../page_request.zig");
const scenes = @import("scenes.zig");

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
pub const Options = window_types.Options(Window);
pub const NativeView = window_types.NativeView;

pub const Frame = struct { x: f64, y: f64, width: f64, height: f64 };

/// The class of windows' controllers: `App.arrange` knows its own by it.
pub fn controllerClass() objc.Class {
    return objc.defineClass(.{ .name = "NanoUIViewController", .superclass = "UIViewController", .methods = &.{} });
}

pub const Window = struct {
    pub const Timer = @import("../apple_window_timer.zig").Timer;
    pub const after = @import("../apple_window_timer.zig").after;

    app: *App,
    /// Made once UIKit runs (`realize`): before, the window is its options.
    controller: ?objc.Object = null,
    surface: ?*Surface = null,
    /// A window shows one or the other. Null `view`: a page, made with the
    /// controller, in `page_host`.
    view: ?ui.View = null,
    page_options: ?PageOptions = null,
    page: ?*Page = null,
    page_host: ?objc.Object = null,
    pending_req: page_request.PendingState = .{},
    scoped_document: ?*@import("document_read.zig").Request = null,
    theme: ?ui.Theme = null,
    full_bleed: bool = false,
    /// In a scene of its own on an iPad, beside the app's stack (`scenes.zig`).
    own_scene: bool = false,
    scene_window: ?objc.Object = null,
    /// What a snapshot draws when there is no screen: the size asked for.
    width: f64 = 0,
    height: f64 = 0,
    title_bar: TitleBar = .default,
    on_close: ?Callback = null,
    /// Shown when UIKit is up (`visible` in the options, then show/hide).
    wanted: bool = true,
    /// Where it stacks: windows shown later cover those shown before.
    order: u64 = 0,
    /// On screen: the root of the UIWindow, or presented over it.
    shown: bool = false,
    closed: bool = false,
    text_share: ?*@import("share_text.zig").Request = null,
    title: [256:0]u8 = @splat(0),

    pub fn create(app: *App, options: Options) !*Window {
        // tvOS has no WebKit: a TV's windows are native UI.
        if (@import("builtin").os.tag == .tvos and options.content == .page) return error.PagesUnsupported;
        const self = try app.gpa.create(Window);
        self.* = .{
            .app = app,
            .view = if (options.content == .view) options.content.view else null,
            .page_options = if (options.content == .page) options.content.page else null,
            .pending_req = page_request.PendingState.init(if (options.content == .page) options.content.page.defer_initial_load else false),
            .theme = options.theme,
            .full_bleed = options.full_bleed,
            .own_scene = options.own_scene,
            .width = options.width,
            .height = options.height,
            .title_bar = options.title_bar,
            .on_close = options.on_close,
            .wanted = options.visible and !app.flags.hidden,
            .order = app.nextOrder(),
        };
        self.setTitle(options.title);
        return self;
    }

    /// UIKit runs: make the controller and its view (`App.arrange` puts
    /// them on screen).
    pub fn realize(self: *Window) void {
        if (self.controller != null or self.closed) return;
        const vc = objc.msg(objc.Object, objc.msg(objc.Object, controllerClass(), "alloc", .{}), "init", .{});
        objc.setZig(vc, self);
        self.controller = vc;
        objc.msg(void, vc, "setModalPresentationStyle:", .{@as(objc.NSInteger, 0)}); // full screen
        objc.msg(void, vc, "setTitle:", .{objc.nsString(std.mem.sliceTo(&self.title, 0))});
        const view = self.view orelse return if (@import("builtin").os.tag == .tvos) {} else self.realizePage(vc);
        self.surface = Surface.create(self, view, self.theme, self.full_bleed) catch |err| {
            std.log.err("nanoui: window: {s}", .{@errorName(err)});
            return;
        };
        objc.msg(void, vc, "setView:", .{self.surface.?.uiview});
    }

    fn realizePage(self: *Window, vc: objc.Object) void {
        if (self.theme != null) self.applyPageTheme(vc);
        const screen = objc.msg(objc.Object, objc.class("UIScreen"), "mainScreen", .{});
        const host = objc.msg(objc.Object, objc.alloc("UIView"), "initWithFrame:", .{objc.msg(objc.CGRect, screen, "bounds", .{})});
        objc.msg(void, host, "setBackgroundColor:", .{objc.msg(objc.Object, objc.class("UIColor"), "systemBackgroundColor", .{})});
        self.page_host = host;
        var opts = self.page_options.?;
        // Drain pending/default startup request after creation so queued
        // requests before `realizePage` are never overwritten by `opts.url`.
        opts.defer_initial_load = true;
        self.page = Page.create(self, opts) catch |err| {
            std.log.err("nanoui: page: {s}", .{@errorName(err)});
            return;
        };
        const p = self.page.?;
        switch (self.pending_req.takeReadyAction(self.app.gpa, self.page_options.?.url)) {
            .none => {},
            .default_url => |url| p.load(url),
            .request => |owned_init| {
                var owned = owned_init;
                defer owned.deinit(self.app.gpa);
                const hdrs = owned.asRequest(self.app.gpa) catch null;
                defer if (hdrs) |h| self.app.gpa.free(h);
                if (hdrs) |h| p.loadRequest(.{ .url = owned.url, .headers = h }) catch |err| {
                    if (self.page_options.?.on_load_error) |cb| cb(self.page_options.?.on_load_error_ctx, owned.url, @errorName(err));
                };
            },
        }
        objc.msg(void, vc, "setView:", .{host});
    }

    /// Points a page's window at `url`: a path from the app's assets, or an
    /// absolute `http(s)://` one. No effect on a native-UI window.
    pub fn setPageUrl(self: *Window, url: []const u8) void {
        if (self.page) |p| {
            p.load(url);
        } else if (self.page_options != null) {
            self.pending_req.submitUrl(self.app.gpa, url) catch {};
        }
    }

    /// iOS has no prepared-file drag session; capture always returns null.
    pub fn pageFileDragGesture(_: *const Window) ?window_types.PageFileDrag.Gesture {
        return null;
    }

    /// iOS pages cannot start an AppKit-style file drag (`UIDragInteraction`
    /// file promises are a follow-up, as inbound drops are).
    pub fn startPageFileDrag(_: *Window, _: window_types.PageFileDrag) !void {
        return error.FileDragUnsupported;
    }

    /// Starts an explicit GET navigation with optional per-request headers.
    /// Queued if called before UIKit creates the underlying page view.
    pub fn loadPageRequest(self: *Window, req: PageRequest) page_request.Error!void {
        if (self.closed or self.page_options == null) return error.NoPage;
        if (self.page) |p| return p.loadRequest(req);
        return self.pending_req.submitRequest(self.app.gpa, req);
    }

    /// Shows entry `i` of `PageOptions.pages` (the bar's buttons).
    pub fn showPage(self: *Window, i: usize) void {
        const opts = self.page_options orelse return;
        if (i >= opts.pages.len) return;
        self.setPageUrl(opts.pages[i].url);
    }

    /// Queues an encoded message for the page and takes ownership of it.
    /// Safe from any thread.
    pub fn sendOwned(self: *Window, msg: []u8) void {
        if (objc.isMainThread()) {
            defer self.app.gpa.free(msg);
            if (self.page) |p| p.enqueue(msg, true);
            return;
        }
        const job = self.app.gpa.create(Job) catch return self.app.gpa.free(msg);
        job.* = .{ .window = self, .msg = msg };
        objc.dispatchMain(job, Job.run);
    }

    const Job = struct {
        window: *Window,
        msg: []u8,

        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const job: *Job = @ptrCast(@alignCast(ctx.?));
            const gpa = job.window.app.gpa;
            defer gpa.destroy(job);
            defer gpa.free(job.msg);
            // The window may have closed since: only those still open.
            for (job.window.app.windows.items) |w| if (w == job.window) {
                if (w.page) |p| p.enqueue(job.msg, true);
            };
        }
    };

    /// Off the screen, its owner told, and freed.
    pub fn close(self: *Window) void {
        if (self.closed) return;
        // Closed before the screen changes: a frame UIKit runs meanwhile
        // (of the window under it, showing again) may close it too.
        self.closed = true;
        @import("../apple_window_timer.zig").close(self);
        const share_completion = @import("share_text.zig").ownerClosed(self);
        self.wanted = false;
        scenes.closeOwn(self);
        for (self.app.pending_scenes.items, 0..) |w, i| if (w == self) {
            _ = self.app.pending_scenes.orderedRemove(i);
            break;
        };
        if (self.scoped_document) |request| request.closeOwner();
        self.app.arrange();
        if (self.on_close) |cb| cb.func(cb.ctx, self);
        if (self.surface) |s| s.destroy();
        self.surface = null;
        if (self.page) |p| p.destroy();
        self.page = null;
        self.pending_req.close(self.app.gpa);
        if (self.page_host) |h| objc.release(h);
        self.page_host = null;
        if (self.controller) |vc| {
            objc.setZig(vc, null);
            objc.release(vc);
        }
        const app = self.app;
        app.removeWindow(self);
        app.gpa.destroy(self);
        app.refocus();
        if (share_completion) |completion| completion.call();
    }

    /// On screen, over the windows shown before it (or as the screen's own,
    /// with none).
    pub fn show(self: *Window) void {
        if (self.own_scene) return scenes.activate(self);
        if (!self.wanted) {
            self.wanted = true;
            self.order = self.app.nextOrder();
        }
        self.app.arrange();
    }

    /// Off screen; the windows it covered show again.
    pub fn hide(self: *Window) void {
        self.wanted = false;
        self.app.arrange();
    }

    pub fn minimize(_: *Window) void {}
    pub fn zoom(_: *Window) void {}

    /// Whether the window is maximised. A phone's window is the screen: it is never a maximised window, and
    /// `zoom` does nothing there either.
    pub fn isMaximized(_: *Window) bool {
        return false;
    }

    pub fn frame(self: *Window) Frame {
        if (self.surface) |s| return .{ .x = 0, .y = 0, .width = s.size.w, .height = s.size.h };
        return .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
    }

    pub fn contentSize(self: *Window) [2]f64 {
        const f = self.frame();
        return .{ f.width, f.height };
    }

    // A screen's size and place are the system's.
    pub fn setSize(_: *Window, _: f64, _: f64) void {}
    pub fn setPosition(_: *Window, _: f64, _: f64) void {}
    pub fn center(_: *Window) void {}
    pub fn setMinSize(_: *Window, _: f64, _: f64) void {}
    /// Every pixel is drawn here (`Options.render_scale` is the Mac's).
    pub fn setRenderScale(_: *Window, _: f32) void {}
    pub fn renderScale(_: *Window) f32 {
        return 1;
    }
    pub fn setResizable(_: *Window, _: bool) void {}
    pub fn setAlwaysOnTop(_: *Window, _: bool) void {}
    pub fn setOpacity(_: *Window, _: f64) void {}
    /// No system material on a phone; accepted so a shared window
    /// description compiles (`Options.backdrop`).
    pub fn setBackdrop(_: *Window, _: window_types.Backdrop, _: window_types.BackdropTint) void {}

    pub fn supportsBackdrop(_: *const Window, b: window_types.Backdrop) bool {
        return b == .none;
    }

    pub fn effectiveBackdrop(_: *const Window) window_types.Backdrop {
        return .none;
    }

    /// The window is the screen.
    pub fn monitorSize(self: *Window) [2]f64 {
        return self.contentSize();
    }

    pub fn isFullScreen(_: *Window) bool {
        return true;
    }

    pub fn setFullScreen(_: *Window, _: bool) void {}

    pub fn justHidden(_: *Window) bool {
        return false;
    }

    /// On screen and still wanted there (a window hidden is not, though
    /// it may still be on its way out).
    pub fn isVisible(self: *Window) bool {
        return self.shown and self.wanted;
    }

    pub fn focus(self: *Window) void {
        self.show();
    }

    pub fn isFocused(self: *Window) bool {
        if (self.own_scene) return scenes.focused(self);
        if (!self.shown or !self.app.active) return false;
        return self.app.topController() == self.controller;
    }

    pub fn setTheme(self: *Window, theme: ?ui.Theme) void {
        if (@import("../ui/theme.zig").sameChoice(self.theme, theme)) return;
        self.theme = theme;
        if (self.surface) |s| {
            s.theme_override = theme;
            self.redraw();
        } else if (self.controller) |vc| self.applyPageTheme(vc);
    }

    fn applyPageTheme(self: *Window, vc: objc.Object) void {
        const style: objc.NSInteger = if (self.theme) |t| if (t.dark) 2 else 1 else 0;
        objc.msg(void, vc, "setOverrideUserInterfaceStyle:", .{style});
        objc.msg(void, vc, "setNeedsStatusBarAppearanceUpdate", .{});
    }

    pub fn redraw(self: *Window) void {
        if (self.surface) |s| s.requestFrame();
    }

    pub fn setTitle(self: *Window, title: []const u8) void {
        const n = @min(title.len, self.title.len - 1);
        @memcpy(self.title[0..n], title[0..n]);
        self.title[n] = 0;
        if (self.controller) |vc| objc.msg(void, vc, "setTitle:", .{objc.nsString(title)});
    }

    /// What `--nanoui-snapshot` draws of this window.
    pub fn nativeView(self: *Window) ?NativeView {
        const view = self.view orelse return null;
        if (self.surface) |s| if (s.size.w > 0) return .{ .view = view, .width = s.size.w, .height = s.size.h, .scale = s.scale, .theme = self.theme };
        return .{ .view = view, .width = @floatCast(self.width), .height = @floatCast(self.height), .scale = 3, .theme = self.theme };
    }

    pub fn logFrame(self: *Window) void {
        const f = self.frame();
        std.debug.print("nanoui: window {x} frame {d} {d} {d} {d}\n", .{ @intFromPtr(self), f.x, f.y, f.width, f.height });
    }
};
