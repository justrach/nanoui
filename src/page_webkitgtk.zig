//! The page a Linux window shows: a WebKitWebView with the bridge injected
//! and assets served from the `nanoui://` scheme, as WKWebView's are. The
//! queue of messages and the asset table are `page.zig`'s; this is the view,
//! its two handlers, and the calls that reach them.
const std = @import("std");
const gtk = @import("linux/gtk.zig");
const wk = @import("linux/webkit.zig");
const page = @import("page.zig");
const page_drop = @import("page_drop.zig");
const page_request = @import("page_request.zig");
const linux_drop = @import("linux/page_drop.zig");
const file_drag = @import("page_webkitgtk_file_drag.zig");
const page_download = @import("linux/page_download.zig");
const window_mod = @import("linux/window.zig");
const app_mod = @import("linux/app.zig");
const ipc = @import("ipc.zig").ipc(window_mod.Window, app_mod.App);

const Window = window_mod.Window;
const App = app_mod.App;

pub const Page = struct {
    queue: page.Queue(Window),
    /// Our own reference: the window holds another while it shows the view.
    view: *gtk.Widget,
    manager: *anyopaque,
    message_signal: c_ulong = 0,
    crash_signal: c_ulong = 0,
    policy_signal: c_ulong = 0,
    load_changed_signal: c_ulong = 0,
    load_failed_signal: c_ulong = 0,
    scope: page_request.ActiveScope = .{},
    scope_started: bool = false,
    drop_session: page_drop.Session = .{},
    drop_gtk: linux_drop.State(Page) = .{},
    file_drag: file_drag.Host = .{},
    drop_busy: usize = 0,
    downloads: page_download.Tracker = .{},
    download_busy: usize = 0,
    nav_busy: usize = 0,
    /// The turn's flush, while one is waiting; a page closed under it
    /// cancels it, so it never fires into freed memory.
    flush_source: c_uint = 0,
    /// Hex token the top-frame wrap prepends to `postMessage`. WebKitGTK's
    /// script-message signal has no frame: a message without this came from
    /// a subframe (or a hand-rolled post) and is not the main document.
    ipc_token: [32]u8 = undefined,

    pub fn enterDrop(self: *Page) void {
        self.drop_busy += 1;
    }

    pub fn leaveDrop(self: *Page) void {
        self.drop_busy -= 1;
        self.maybeFree();
    }

    pub fn enterDownload(self: *Page) void {
        self.download_busy += 1;
    }

    pub fn leaveDownload(self: *Page) void {
        self.download_busy -= 1;
        self.maybeFree();
    }

    pub fn enterNav(self: *Page) void {
        self.nav_busy += 1;
    }

    pub fn leaveNav(self: *Page) void {
        self.nav_busy -= 1;
        self.maybeFree();
    }

    fn maybeFree(self: *Page) void {
        if (self.queue.dead and !self.queue.dispatching and self.drop_busy == 0 and self.download_busy == 0 and self.nav_busy == 0)
            self.queue.gpa.destroy(self);
    }

    pub fn create(window: *Window, options: window_mod.PageOptions) !*Page {
        if (!wk.load()) return error.WebKitMissing;
        if ((options.allow_request != null or options.navigation_policy != null) and !wk.has_request_api) {
            std.log.warn("nanoui: WebKitGTK lacks navigation policy APIs; page with navigation policy is not loaded", .{});
            return error.Unsupported;
        }
        if (options.download != null and !wk.has_download_api) {
            std.log.warn("nanoui: WebKitGTK lacks download APIs; page with download is not loaded", .{});
            return error.Unsupported;
        }
        const app = window.app;
        const gpa = app.gpa;
        const self = try gpa.create(Page);
        errdefer gpa.destroy(self);

        const view = try newView(app, options.private);
        const manager = wk.api.webkit_web_view_get_user_content_manager(view);
        self.* = .{
            .queue = page.Queue(Window).init(window, options),
            .view = view,
            .manager = manager,
            .drop_session = page_drop.Session.init(options.file_drop),
            .ipc_token = randomToken(app.io),
        };
        self.queue.send = &sendJs;
        self.queue.ctx = self;

        wk.api.webkit_settings_set_enable_developer_extras(wk.api.webkit_web_view_get_settings(view), @intFromBool(options.inspectable));
        const src = try std.fmt.allocPrintSentinel(gpa, "{s}{s}{s}{s}", .{ ipc_wrap_pre, &self.ipc_token, ipc_wrap_post, page.bridge_js }, 0);
        defer gpa.free(src);
        const script = wk.api.webkit_user_script_new(src, wk.top_frame, wk.document_start, null, null);
        defer wk.api.webkit_user_script_unref(script);
        wk.api.webkit_user_content_manager_add_script(manager, script);
        _ = wk.api.webkit_user_content_manager_register_script_message_handler(manager, "nanoui", null);
        self.message_signal = gtk.api.g_signal_connect_data(manager, "script-message-received::nanoui", @ptrCast(&onMessage), self, null, 0);
        self.crash_signal = gtk.api.g_signal_connect_data(view, "web-process-terminated", @ptrCast(&onTerminated), self, null, 0);
        self.policy_signal = gtk.api.g_signal_connect_data(view, "decide-policy", @ptrCast(&onDecidePolicy), self, null, 0);
        self.load_changed_signal = gtk.api.g_signal_connect_data(view, "load-changed", @ptrCast(&onLoadChanged), self, null, 0);
        self.load_failed_signal = gtk.api.g_signal_connect_data(view, "load-failed", @ptrCast(&onLoadFailed), self, null, 0);
        self.drop_gtk.attach(self, view);
        file_drag.attach(self);
        page_download.connect(self);

        if (!options.defer_initial_load) self.load(options.url);
        return self;
    }

    pub fn destroy(self: *Page) void {
        self.drop_session.onClose();
        self.drop_gtk.detach();
        file_drag.detach(self);
        page_download.close(self);
        if (self.flush_source != 0) _ = gtk.api.g_source_remove(self.flush_source);
        // The manager can outlive the view for a moment: it must not call
        // into a page that is gone.
        gtk.api.g_signal_handler_disconnect(self.manager, self.message_signal);
        gtk.api.g_signal_handler_disconnect(self.view, self.crash_signal);
        gtk.api.g_signal_handler_disconnect(self.view, self.policy_signal);
        gtk.api.g_signal_handler_disconnect(self.view, self.load_changed_signal);
        gtk.api.g_signal_handler_disconnect(self.view, self.load_failed_signal);
        gtk.api.g_object_unref(self.view);
        self.scope.clear(self.queue.gpa);
        self.queue.deinit();
        // Closed by a call, drop, download, or policy callback it is still answering:
        // `freeClosed`, `leaveDrop`, `leaveDownload`, or `leaveNav` frees it on return.
        if (self.queue.dispatching or self.drop_busy > 0 or self.download_busy > 0 or self.nav_busy > 0) return;
        self.queue.gpa.destroy(self);
    }

    /// After `destroy`, once the call that closed the page has returned
    /// (its flush source is already gone).
    pub fn freeClosed(self: *Page) void {
        if (self.drop_busy > 0 or self.download_busy > 0 or self.nav_busy > 0) return;
        self.queue.gpa.destroy(self);
    }

    pub fn enqueue(self: *Page, msg: []const u8, hold: bool) void {
        // Closed by the call being answered: nobody is left to read it.
        if (self.queue.dead) return;
        self.queue.enqueue(msg, hold);
        // One source a turn: only the call that scheduled the flush adds it.
        if (self.queue.schedule()) self.flush_source = gtk.api.g_timeout_add(0, onFlush, self);
    }

    pub fn domReady(self: *Page) void {
        self.queue.domReady();
        self.queue.sendPageBar();
        if (self.queue.outbox.items.len > 0 and self.queue.schedule())
            self.flush_source = gtk.api.g_timeout_add(0, onFlush, self);
    }

    /// `--app-region: drag`: the window follows the pointer. The press was
    /// seen by the web process, so where it is comes from the pointer now.
    pub fn startDrag(self: *Page) void {
        const win = self.queue.window.gtkwindow orelse return;
        const display = gtk.api.gdk_display_get_default() orelse return;
        const pointer = gtk.api.gdk_seat_get_pointer(gtk.api.gdk_display_get_default_seat(display)) orelse return;
        if (gtk.v4) {
            const surface = gtk.v4api.gtk_native_get_surface(win) orelse return;
            var x: f64 = 0;
            var y: f64 = 0;
            _ = gtk.v4api.gdk_surface_get_device_position(surface, pointer, &x, &y, null);
            gtk.v4api.gdk_toplevel_begin_move(surface, pointer, 1, x, y, 0);
        } else {
            var x: c_int = 0;
            var y: c_int = 0;
            gtk.v3.gdk_device_get_position(pointer, null, &x, &y);
            gtk.v3.gtk_window_begin_move_drag(win, 1, x, y, 0);
        }
    }

    pub const fileDragGesture = file_drag.gesture;
    pub const startFileDrag = file_drag.start;
    pub const invalidateFileDragGesture = file_drag.invalidate;

    /// Points the view at `url`: a path from the assets, or an absolute one.
    pub fn load(self: *Page, url: []const u8) void {
        self.drop_session.onNavigate();
        file_drag.invalidate(self);
        self.scope.clear(self.queue.gpa);
        self.scope_started = false;
        var buf: [2048]u8 = undefined;
        const full = page_request.resolveUrl(&buf, url);
        const gpa = self.queue.gpa;
        const z = gpa.dupeSentinel(u8, full, 0) catch return;
        defer gpa.free(z);
        self.queue.setCurrent(url);
        self.queue.dom_ready = false;
        wk.api.webkit_web_view_load_uri(self.view, z);
    }

    /// Starts a GET navigation with per-request HTTP headers scoped to `req.url`'s origin.
    pub fn loadRequest(self: *Page, req: window_mod.PageRequest) page_request.Error!void {
        try page_request.validate(req);
        if (req.headers.len == 0) {
            self.load(req.url);
            return;
        }
        if (!wk.has_request_api) return error.Unsupported;
        var buf: [2048]u8 = undefined;
        const full = page_request.resolveUrl(&buf, req.url);
        const gpa = self.queue.gpa;
        const z_url = try gpa.dupeSentinel(u8, full, 0);
        defer gpa.free(z_url);
        const uri_req = wk.req_api.webkit_uri_request_new(z_url);
        defer gtk.api.g_object_unref(uri_req);
        const hdrs = wk.req_api.webkit_uri_request_get_http_headers(uri_req) orelse return error.Unsupported;
        for (req.headers) |h| {
            const z_name = try gpa.dupeSentinel(u8, h.name, 0);
            defer gpa.free(z_name);
            const z_val = try gpa.dupeSentinel(u8, h.value, 0);
            defer gpa.free(z_val);
            wk.req_api.soup_message_headers_replace(hdrs, z_name, z_val);
        }
        self.drop_session.onNavigate();
        file_drag.invalidate(self);
        self.scope.set(gpa, full, req.headers);
        self.scope_started = false;
        self.queue.setCurrent(req.url);
        self.queue.dom_ready = false;
        wk.req_api.webkit_web_view_load_request(self.view, uri_req);
    }
};

/// A view in the app's shared profile, or an isolated ephemeral profile for `private` pages.
fn newView(app: *App, private: bool) !*gtk.Widget {
    const g = &gtk.api;
    const kind = wk.api.webkit_web_view_get_type();
    if (private) {
        if (wk.six) {
            const context = try contextOf(app);
            const session = wk.v6.webkit_network_session_new_ephemeral() orelse return error.WebViewFailed;
            defer g.g_object_unref(session);
            const made = g.g_object_new(kind, "web-context", context, "network-session", session, @as(?[*:0]const u8, null));
            return g.g_object_ref_sink(made orelse return error.WebViewFailed);
        }
        const manager = wk.v4x.webkit_website_data_manager_new_ephemeral() orelse return error.WebViewFailed;
        defer g.g_object_unref(manager);
        const context = wk.v4x.webkit_web_context_new_with_website_data_manager(manager) orelse return error.WebViewFailed;
        defer g.g_object_unref(context);
        registerScheme(context, app);
        const made = g.g_object_new(kind, "web-context", context, @as(?[*:0]const u8, null));
        return g.g_object_ref_sink(made orelse return error.WebViewFailed);
    }
    const context = try contextOf(app);
    const made = if (wk.six)
        g.g_object_new(kind, "web-context", context, "network-session", app.web_session.?, @as(?[*:0]const u8, null))
    else
        g.g_object_new(kind, "web-context", context, @as(?[*:0]const u8, null));
    return g.g_object_ref_sink(made orelse return error.WebViewFailed);
}

fn registerScheme(context: *anyopaque, app: *App) void {
    wk.api.webkit_web_context_register_uri_scheme(context, "nanoui", onRequest, app, null);
    // Secure, so pages have what https gives them (crypto.subtle, service
    // APIs); CORS-enabled, or `<script type=module>` and fetch refuse it.
    const security = wk.api.webkit_web_context_get_security_manager(context);
    wk.api.webkit_security_manager_register_uri_scheme_as_secure(security, "nanoui");
    wk.api.webkit_security_manager_register_uri_scheme_as_cors_enabled(security, "nanoui");
}

/// The app's context: its profile and its scheme, once. Without a profile
/// of its own, every nanoui app would share one origin's storage, since each
/// is `nanoui://localhost`. A hidden run keeps nothing, on any machine.
fn contextOf(app: *App) !*anyopaque {
    if (app.web_context) |c| return c;
    const gpa = app.gpa;
    const desktop = @import("linux/desktop.zig");
    const name = app.options.name;
    const hidden = app.flags.hidden;
    var data: ?[:0]u8 = null;
    var cache: ?[:0]u8 = null;
    defer if (data) |d| gpa.free(d);
    defer if (cache) |d| gpa.free(d);
    if (!hidden) {
        const d = try desktop.path(gpa, .data, name);
        defer gpa.free(d);
        data = try std.fmt.allocPrintSentinel(gpa, "{s}/webkit", .{d}, 0);
        const c = try desktop.path(gpa, .cache, name);
        defer gpa.free(c);
        cache = try std.fmt.allocPrintSentinel(gpa, "{s}/webkit", .{c}, 0);
    }
    const context = if (wk.six) blk: {
        app.web_session = (if (hidden) wk.v6.webkit_network_session_new_ephemeral() else wk.v6.webkit_network_session_new(data.?, cache.?)) orelse return error.WebViewFailed;
        break :blk wk.v6.webkit_web_context_new();
    } else blk: {
        const manager = (if (hidden)
            wk.v4x.webkit_website_data_manager_new_ephemeral()
        else
            gtk.api.g_object_new(wk.v4x.webkit_website_data_manager_get_type(), "base-data-directory", data.?.ptr, "base-cache-directory", cache.?.ptr, @as(?[*:0]const u8, null))) orelse return error.WebViewFailed;
        defer gtk.api.g_object_unref(manager);
        break :blk wk.v4x.webkit_web_context_new_with_website_data_manager(manager) orelse return error.WebViewFailed;
    };
    registerScheme(context, app);
    app.web_context = context;
    return context;
}

fn sendJs(ctx: *anyopaque, js: []const u8) void {
    const self: *Page = @ptrCast(@alignCast(ctx));
    wk.api.webkit_web_view_evaluate_javascript(self.view, js.ptr, @intCast(js.len), null, null, null, null, null);
}

fn onFlush(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Page = @ptrCast(@alignCast(data));
    self.flush_source = 0;
    self.queue.flush();
    return 0;
}

/// 4.x wraps the value in a WebKitJavascriptResult; 6.0 sends the value.
fn onMessage(_: *anyopaque, value: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const self: *Page = @ptrCast(@alignCast(data));
    const js_value = if (wk.six) value else wk.v4x.webkit_javascript_result_get_js_value(value);
    const text = wk.api.jsc_value_to_string(js_value) orelse return;
    defer gtk.api.g_free(text);
    const tagged = taggedMessage(&self.ipc_token, std.mem.span(text));
    const uri = wk.api.webkit_web_view_get_uri(self.view);
    const origin: []const u8 = if (tagged.main) (if (uri) |u| std.mem.span(u) else "") else "";
    // The page may close its window here: `self` is not used after this.
    ipc.handlePageMessage(self.queue.window, self, tagged.body, origin, tagged.main);
}

/// Top-frame wrap: script-message-received has no FrameInfo (the JSCValue is
/// deserialized in a dummy context). Subframes cannot read this closure.
const ipc_wrap_pre =
    \\(function(t){try{var h=window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.nanoui;if(!h||h.__nanouiTok)return;var s=h.postMessage.bind(h);h.postMessage=function(m){s(t+"\n"+(typeof m==="string"?m:JSON.stringify(m)));};h.__nanouiTok=1;}catch(e){}})("
;
const ipc_wrap_post = "\");";

fn randomToken(io: std.Io) [32]u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn taggedMessage(token: []const u8, span: []const u8) struct { body: []const u8, main: bool } {
    if (span.len >= token.len + 1 and std.mem.eql(u8, span[0..token.len], token) and span[token.len] == '\n')
        return .{ .body = span[token.len + 1 ..], .main = true };
    return .{ .body = span, .main = false };
}

/// The web process died, by a crash (0) or out of memory (1), and the window
/// is blank: say so, where nothing else would. 2 is us, closing the view.
fn onTerminated(_: *anyopaque, reason: c_int, _: ?*anyopaque) callconv(.c) void {
    if (reason != 2) std.log.warn("nanoui: the page's web process stopped ({s})", .{if (reason == 1) "out of memory" else "crashed"});
}

const GError = extern struct { domain: u32, code: c_int, message: ?[*:0]const u8 };

fn onDecidePolicy(_: *anyopaque, decision: *anyopaque, decision_type: c_int, data: ?*anyopaque) callconv(.c) c_int {
    // 0 = WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION, 1 = NEW_WINDOW_ACTION, 2 = RESPONSE.
    const self: *Page = @ptrCast(@alignCast(data));
    if (decision_type == 2) return page_download.responsePolicy(self, decision);
    if ((decision_type != 0 and decision_type != 1) or !wk.has_request_api) return 0;
    self.enterNav();
    defer self.leaveNav();
    if (self.queue.dead) {
        wk.req_api.webkit_policy_decision_ignore(decision);
        return 1;
    }
    const nav_policy = self.queue.options.navigation_policy;
    const allow = self.queue.options.allow_request;
    const need_uri = nav_policy != null or allow != null or (decision_type == 0 and self.scope.origin_url != null);
    if (!need_uri) return 0;
    const action = wk.req_api.webkit_navigation_policy_decision_get_navigation_action(decision) orelse {
        if (nav_policy != null or allow != null) {
            wk.req_api.webkit_policy_decision_ignore(decision);
            return 1;
        }
        return 0;
    };
    const req = wk.req_api.webkit_navigation_action_get_request(action) orelse {
        if (nav_policy != null or allow != null) {
            wk.req_api.webkit_policy_decision_ignore(decision);
            return 1;
        }
        return 0;
    };
    const uri_z = wk.req_api.webkit_uri_request_get_uri(req) orelse {
        if (nav_policy != null or allow != null) {
            wk.req_api.webkit_policy_decision_ignore(decision);
            return 1;
        }
        return 0;
    };
    const uri = std.mem.span(uri_z);
    if (nav_policy) |policy| {
        if (!page.ownUrl(uri)) {
            const is_redir = if (wk.nav_is_redirect) |f| f(action) != 0 else false;
            const verdict = policy.decide(policy.ctx, .{
                .url = uri,
                .is_main_frame = decision_type == 0,
                .is_redirect = is_redir,
                .is_new_window = decision_type == 1,
            });
            if (verdict == .cancel or self.queue.dead) {
                wk.req_api.webkit_policy_decision_ignore(decision);
                return 1;
            }
        }
    }
    if (allow) |allow_cb| {
        if (!page.ownUrl(uri)) {
            const ok = allow_cb(self.queue.options.allow_request_ctx, uri);
            if (!ok or self.queue.dead) {
                wk.req_api.webkit_policy_decision_ignore(decision);
                return 1;
            }
        }
    }
    if (decision_type != 0 or self.queue.dead or self.scope.origin_url == null) return 0;
    if (self.scope.allowsHeadersFor(uri)) return 0;
    const gpa = self.queue.gpa;
    const copy = gpa.dupe(u8, uri) catch uri;
    defer if (copy.ptr != uri.ptr) gpa.free(copy);
    wk.req_api.webkit_policy_decision_ignore(decision);
    self.scope.clear(gpa);
    self.load(copy);
    return 1;
}

fn onLoadChanged(_: *anyopaque, load_event: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Page = @ptrCast(@alignCast(data));
    if (load_event == 0) {
        file_drag.invalidate(self);
        if (self.scope.origin_url != null) self.scope_started = true;
        return;
    }
    if (load_event == 3 and self.scope_started) {
        self.scope.clear(self.queue.gpa);
        self.scope_started = false;
    }
}

fn onLoadFailed(_: *anyopaque, _: c_int, failing_uri: ?[*:0]const u8, gerr: ?*const GError, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Page = @ptrCast(@alignCast(data));
    if (gerr) |e| if (e.code == 102 or e.code == 302) return 0;
    self.scope.clear(self.queue.gpa);
    if (self.queue.dead) return 0;
    const cb = self.queue.options.on_load_error orelse return 0;
    const url = if (failing_uri) |u| std.mem.span(u) else self.queue.current_url;
    const msg = if (gerr) |e| if (e.message) |m| std.mem.span(m) else "Navigation failed" else "Navigation failed";
    cb(self.queue.options.on_load_error_ctx, url, msg);
    return 0;
}

/// One context serves every window, so the view says whose page it is.
fn onRequest(request: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(data));
    const view = wk.api.webkit_uri_scheme_request_get_web_view(request);
    const path = std.mem.span(wk.api.webkit_uri_scheme_request_get_path(request));
    for (app.windows.items) |w| {
        const p = w.page orelse continue;
        if (@as(*anyopaque, p.view) != view) continue;
        return respond(request, p.queue.serve(path));
    }
    // No window has this view: its page is closing. WebKit waits for an answer.
    respond(request, .{ .data = "Not Found", .mime = "text/plain", .status = 404 });
}

fn respond(request: *anyopaque, served: page.Served) void {
    const g = &gtk.api;
    // The body outlives the stream, as `Served` promises: nothing is copied.
    const stream = g.g_memory_input_stream_new_from_data(served.data.ptr, @intCast(served.data.len), null);
    defer g.g_object_unref(stream);
    const response = wk.api.webkit_uri_scheme_response_new(stream, @intCast(served.data.len));
    defer g.g_object_unref(response);
    var buf: [128]u8 = undefined;
    const mime = std.fmt.bufPrintSentinel(&buf, "{s}", .{served.mime}, 0) catch "application/octet-stream";
    wk.api.webkit_uri_scheme_response_set_content_type(response, mime);
    wk.api.webkit_uri_scheme_response_set_status(response, served.status, null);
    wk.api.webkit_uri_scheme_request_finish_with_response(request, response);
}

const testing = std.testing;

test "a tagged WebKitGTK message is the main frame" {
    const tok = "0123456789abcdef0123456789abcdef";
    const t = taggedMessage(tok, tok ++ "\n{\"t\":\"call\"}");
    try testing.expect(t.main);
    try testing.expectEqualStrings("{\"t\":\"call\"}", t.body);
}

test "an untagged WebKitGTK message is a subframe" {
    const tok = "0123456789abcdef0123456789abcdef";
    try testing.expect(!taggedMessage(tok, "{\"t\":\"call\"}").main);
    try testing.expect(!taggedMessage(tok, tok).main);
    try testing.expect(!taggedMessage(tok, "").main);
    const empty = taggedMessage(tok, tok ++ "\n");
    try testing.expect(empty.main);
    try testing.expectEqualStrings("", empty.body);
}
