//! WebView2's callbacks: COM owns boxes with detachable page targets.
const std = @import("std");
const wv = @import("windows/webview2.zig");
const serve = @import("page_webview2_serve.zig");
const nav = @import("page_webview2_nav.zig");
const page = @import("page.zig");
const Page = @import("page_webview2.zig").Page;
const Window = @import("windows/window.zig").Window;
const App = @import("windows/app.zig").App;
const ipc = @import("ipc.zig").ipc(Window, App);
const Com = wv.Com;
const HRESULT = wv.HRESULT;

/// One handler object: the COM vtable first, so `Invoke` can find its page.
pub fn Box(comptime T: type) type {
    return struct {
        com: Com,
        target: *Page.Target,
        /// The references alive: 1 at birth (the maker's, released the
        /// moment the call that takes the handler returns), then WebView2's
        /// own. All calls on it are the UI thread's, where the runtime runs
        /// its callbacks.
        refs: u32 = 1,
        gpa: std.mem.Allocator,

        /// The vtable WebView2 keeps: `vtable_storage` is a container whose
        /// address is the compile-time constant itself, not a copy.
        pub const vtable_storage: [wv.handler_slots + 1]*const anyopaque = wv.HandlerVtable(@This(), invoke);

        const Arg = @typeInfo(@TypeOf(T.invoke)).@"fn".param_types[1].?;

        fn invoke(self: *@This(), a: Arg, b: ?*Com) callconv(.winapi) HRESULT {
            // Removing registrations during a reentrant close can release
            // the runtime's last reference to this very handler.
            _ = self.com.addRef();
            defer self.com.release();
            const p = self.target.page orelse {
                if (@hasDecl(T, "cancel")) T.cancel(a, b);
                return wv.S_OK;
            };
            if (!p.enter()) return wv.S_OK;
            defer p.leave();
            return T.invoke(p, a, b);
        }

        /// The last reference gone: free. Nothing of the page is touched —
        /// the page may already be gone (a window closed under a callback).
        pub fn release_free(self: *@This()) void {
            self.target.release();
            self.gpa.destroy(self);
        }
    };
}

/// `ICoreWebView2ExecuteScriptCompletedHandler`: `Invoke(HRESULT errorCode,
/// LPCWSTR result)` — the result is the JSON text itself, not an object.
pub const ScriptDone = struct {
    pub fn invoke(p: *Page, _: HRESULT, result: ?*Com) callconv(.winapi) HRESULT {
        // The second argument is the wide string, passed where a pointer goes.
        const wide: [*:0]const u16 = @ptrCast(@alignCast(result orelse return wv.S_OK));
        if (!p.queue.window.app.debug) return wv.S_OK;
        const units = std.mem.span(wide);
        var buf: [4096]u8 = undefined;
        const m = std.unicode.utf16LeToUtf8(&buf, units) catch 0;
        std.debug.print("nanoui: eval returned {s}\n", .{buf[0..m]});
        return wv.S_OK;
    }
};

// ---------------------------------------------------------------------------
// The three callbacks. Each is `Invoke` at slot 3 of its own interface.
// ---------------------------------------------------------------------------

pub const EnvCreated = struct {
    pub fn invoke(p: *Page, err: HRESULT, result: ?*Com) callconv(.winapi) HRESULT {
        if (p.queue.window.app.debug) std.debug.print("nanoui: webview2 environment callback 0x{x}\n", .{@as(u32, @bitCast(err))});
        if (err >= 0) {
            if (result) |env| p.environmentReady(env);
        } else {
            p.pending_req.close(p.queue.gpa);
            nav.reportError(p, p.queue.current_url, "WebView2 environment creation failed");
        }
        // `result` is WebView2's only for the length of this call: the page
        // took its own reference (`environmentReady`), so none is released here.
        return wv.S_OK;
    }
};

test "the environment handler takes an HRESULT and a result" {
    // `invoke(box, errorCode, result)`: the three the shim calls it with.
    try std.testing.expectEqual(@as(usize, 3), @typeInfo(@TypeOf(EnvCreated.invoke)).@"fn".param_types.len);
}

pub const CtlCreated = struct {
    pub fn cancel(_: HRESULT, result: ?*Com) void {
        // Borrowed result: close it, but never release the runtime's reference.
        if (result) |ctl| _ = wv.Controller.close(ctl);
    }

    pub fn invoke(p: *Page, err: HRESULT, result: ?*Com) callconv(.winapi) HRESULT {
        p.endHiddenShow();
        if (p.queue.dead) {
            cancel(err, result);
            return wv.S_OK;
        }
        if (err >= 0) {
            if (result) |ctl| p.controllerReady(ctl);
        } else {
            p.pending_req.close(p.queue.gpa);
            nav.reportError(p, p.queue.current_url, "WebView2 controller creation failed");
        }
        return wv.S_OK;
    }
};

pub const CompCtlCreated = struct {
    pub fn cancel(_: HRESULT, result: ?*Com) void {
        const comp = result orelse return;
        const ctl = wv.query(comp, &wv.iid_controller) orelse return;
        defer ctl.release();
        _ = wv.Controller.close(ctl);
    }

    pub fn invoke(p: *Page, err: HRESULT, result: ?*Com) callconv(.winapi) HRESULT {
        p.endHiddenShow();
        if (p.queue.dead) {
            cancel(err, result);
            return wv.S_OK;
        }
        if (err >= 0) {
            if (result) |comp| {
                const host = p.drop_host orelse {
                    cancel(err, result);
                    blockFilteredPage(p, "WebView2 file drop interception is unavailable");
                    return wv.S_OK;
                };
                const base_ctl = host.attachController(comp) catch {
                    cancel(err, result);
                    blockFilteredPage(p, "WebView2 file drop interception is unavailable");
                    return wv.S_OK;
                };
                defer base_ctl.release();
                p.controllerReady(base_ctl);
                return wv.S_OK;
            }
        }
        p.pending_req.close(p.queue.gpa);
        blockFilteredPage(p, "WebView2 file drop interception is unavailable");
        return wv.S_OK;
    }
};

fn navUriPolicyAllowed(p: *Page, raw_res: HRESULT, raw: wv.PWSTR, is_main: bool, is_redir: bool, is_new_window: bool) bool {
    defer if (raw_res >= 0) wv.coTaskMemFree(raw);
    const policy = p.queue.options.navigation_policy orelse return !p.queue.dead;
    if (raw_res < 0 or raw == null) return false;
    const units = std.mem.span(raw.?);
    const gpa = p.queue.gpa;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const cap = std.math.mul(usize, units.len, 3) catch return false;
    buf.ensureTotalCapacity(gpa, cap) catch return false;
    const n = std.unicode.utf16LeToUtf8(buf.allocatedSlice(), units) catch return false;
    const url = buf.allocatedSlice()[0..n];
    if (url.len == 0 or page.ownUrl(url)) return !p.queue.dead;
    const decision = policy.decide(policy.ctx, .{
        .url = url,
        .is_main_frame = is_main,
        .is_redirect = is_redir,
        .is_new_window = is_new_window,
    });
    return decision == .allow and !p.queue.dead;
}

pub const NavigationStarting = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        if (args) |a| {
            var redirect: wv.BOOL = 0;
            const has_redir = wv.NavigationStartingArgs.isRedirected(a, &redirect) >= 0;
            if (has_redir and redirect == 0) {
                if (p.downloads.items.items.len != 0) p.downloads.cancelAll();
                if (p.drop_host) |d| d.onNavigate();
                p.invalidateFileDragGesture();
                nav.onNewNavigation(p, a);
            }
            if (p.queue.dead) {
                _ = wv.NavigationStartingArgs.setCancel(a, 1);
                return wv.S_OK;
            }
            if (p.queue.options.navigation_policy != null) {
                var raw: wv.PWSTR = null;
                const hr = wv.NavigationStartingArgs.uri(a, &raw);
                if (!navUriPolicyAllowed(p, hr, raw, true, has_redir and redirect != 0, false)) {
                    _ = wv.NavigationStartingArgs.setCancel(a, 1);
                    return wv.S_OK;
                }
            }
        }
        nav.onNavigationStarting(Page, p, args);
        return wv.S_OK;
    }
};

pub const FrameNavigationStarting = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        const a = args orelse return wv.S_OK;
        if (p.queue.dead) {
            _ = wv.NavigationStartingArgs.setCancel(a, 1);
            return wv.S_OK;
        }
        var redirect: wv.BOOL = 0;
        const is_redir = wv.NavigationStartingArgs.isRedirected(a, &redirect) >= 0 and redirect != 0;
        var raw: wv.PWSTR = null;
        const hr = wv.NavigationStartingArgs.uri(a, &raw);
        if (!navUriPolicyAllowed(p, hr, raw, false, is_redir, false)) {
            _ = wv.NavigationStartingArgs.setCancel(a, 1);
        }
        return wv.S_OK;
    }
};

pub const NewWindowRequested = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        const a = args orelse return wv.S_OK;
        if (p.queue.dead) {
            _ = wv.NewWindowRequestedArgs.setHandled(a, 1);
            return wv.S_OK;
        }
        var raw: wv.PWSTR = null;
        const hr = wv.NewWindowRequestedArgs.uri(a, &raw);
        if (!navUriPolicyAllowed(p, hr, raw, false, false, true)) {
            _ = wv.NewWindowRequestedArgs.setHandled(a, 1);
        }
        return wv.S_OK;
    }
};

pub fn installNavigationPolicy(self: *Page, v: *Com) void {
    if (self.queue.options.navigation_policy == null) return;
    if (self.makeHandler(FrameNavigationStarting)) |h| {
        var token: i64 = 0;
        if (wv.WebView.addFrameNavigationStarting(v, h, &token) >= 0) self.token_frame_nav = token;
        _ = wv.Com.release(h);
    } else |_| {}
    if (self.queue.dead) return;
    if (self.makeHandler(NewWindowRequested)) |h| {
        var token: i64 = 0;
        if (wv.WebView.addNewWindowRequested(v, h, &token) >= 0) self.token_new_window = token;
        _ = wv.Com.release(h);
    } else |_| {}
}

pub const NavigationCompleted = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        if (p.queue.window.app.debug) {
            // What the view is showing, and what is in it: a document that
            // is not the app's page shows here as `about:blank` or an error.
            var src: wv.PWSTR = null;
            if (p.webview) |v| if (wv.WebView.source(v, &src) >= 0) {
                defer wv.coTaskMemFree(src);
                if (src) |s| {
                    var buf: [1024]u8 = undefined;
                    const units = std.mem.span(s);
                    buf[0] = 0;
                    const n = std.unicode.utf16LeToUtf8(&buf, units) catch 0;
                    std.debug.print("nanoui: navigation completed, source={s}\n", .{buf[0..n]});
                }
            };
        }
        if (p.queue.dead) return wv.S_OK;
        nav.onNavigationCompleted(Page, p, args);
        if (p.queue.dead) return wv.S_OK;
        // With a document to run in, the app's `--nanoui-eval` goes now:
        // `dom-ready` (the bridge's) comes before the document is there.
        if (p.pending_eval) |js| {
            p.pending_eval = null;
            p.queue.eval(js);
        }
        return wv.S_OK;
    }
};

pub const MessageReceived = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        return dispatchMessage(p, args, true);
    }
};

/// A subframe's `window.chrome.webview.postMessage` (ICoreWebView2Frame2).
pub const FrameMessageReceived = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        return dispatchMessage(p, args, false);
    }
};

fn dispatchMessage(p: *Page, args: ?*Com, is_main_frame: bool) HRESULT {
    const a = args orelse return wv.S_OK;
    const gpa = p.queue.gpa;
    var raw: wv.PWSTR = null;
    if (wv.MessageArgs.getWebMessageAsJson(a, &raw) < 0) return wv.S_OK;
    defer wv.coTaskMemFree(raw);
    if (p.queue.dead) return wv.S_OK;
    const wide = raw orelse return wv.S_OK;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    // UTF-16 is at most as long as UTF-8 in bytes, never longer.
    const units = std.mem.span(wide);
    buf.ensureTotalCapacity(gpa, units.len * 3) catch return wv.S_OK;
    const n = std.unicode.utf16LeToUtf8(buf.allocatedSlice(), units) catch return wv.S_OK;
    // The document that posted it: where the frame is now, which may not
    // be where it was last sent.
    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(gpa);
    const source = wv.MessageArgs.sourceUtf8(a, gpa, &src_buf);
    if (p.queue.dead) return wv.S_OK;
    if (p.queue.window.app.debug)
        std.debug.print("nanoui: page said: {s}\n", .{buf.allocatedSlice()[0..n]});
    ipc.handlePageMessage(p.queue.window, p, buf.allocatedSlice()[0..n], source, is_main_frame);
    return wv.S_OK;
}

pub fn blockFilteredPage(self: *Page, msg: []const u8) void {
    self.filter_blocked = true;
    var pending_url_copy: ?[]u8 = null;
    defer if (pending_url_copy) |u| self.queue.gpa.free(u);
    const fail_url = if (self.queue.current_url.len > 0)
        self.queue.current_url
    else if (self.pending_req.pending) |req| blk: {
        pending_url_copy = self.queue.gpa.dupe(u8, req.url) catch null;
        break :blk pending_url_copy orelse self.queue.options.url;
    } else self.queue.options.url;
    self.pending_req.close(self.queue.gpa);
    if (self.drop_host) |d| {
        d.onClose();
        d.detachController();
    }
    const ctl = self.controller;
    self.controller = null;
    const view = self.webview;
    self.webview = null;
    if (ctl) |c| {
        _ = wv.Controller.setIsVisible(c, 0);
        _ = wv.Controller.close(c);
        c.release();
    }
    if (view) |v| v.release();
    if (self.queue.dead) return;
    nav.reportError(self, fail_url, msg);
}

/// Installs all-frame resource filtering and `ResourceRequested`; returns false
/// (after blocking the page) if `allow_request` is active and setup fails.
pub fn installResourceFilter(self: *Page, v: *Com) bool {
    const filtered = self.queue.options.allow_request != null;
    if (filtered) {
        const v22 = wv.query(v, &wv.iid_webview2_22) orelse {
            std.log.warn("nanoui: this WebView2 runtime cannot filter every frame's requests; the page is not loaded", .{});
            blockFilteredPage(self, "WebView2 runtime cannot filter every frame");
            return false;
        };
        const fh = wv.WebView22.addResourceFilterKinds(v22, wv.utf8LitZ("*"), wv.resource_context_all, wv.request_source_kinds_all);
        v22.release();
        if (fh < 0) {
            std.log.warn("nanoui: AddWebResourceRequestedFilterWithRequestSourceKinds failed (0x{x}); the page is not loaded", .{@as(u32, @bitCast(fh))});
            blockFilteredPage(self, "WebView2 resource filter setup failed");
            return false;
        }
        if (self.queue.dead) return false;
    }
    if (self.makeHandler(ResourceRequested)) |h| {
        const rr = wv.WebView.addWebResourceRequested(v, h, &self.token_resource);
        _ = wv.Com.release(h);
        if (rr < 0) {
            self.token_resource = 0;
            if (filtered) {
                std.log.warn("nanoui: add_WebResourceRequested failed (0x{x}); the page is not loaded", .{@as(u32, @bitCast(rr))});
                blockFilteredPage(self, "WebView2 resource filter handler registration failed");
                return false;
            }
        }
    } else |_| {
        if (filtered) {
            blockFilteredPage(self, "WebView2 resource filter handler allocation failed");
            return false;
        }
    }
    return true;
}

pub const ResourceRequested = struct {
    fn denyIfFiltered(p: *Page, a: *Com) HRESULT {
        if (p.queue.dead or p.queue.options.allow_request == null) return wv.S_OK;
        const env = p.environment orelse return wv.S_OK;
        var resp: ?*Com = null;
        const cr = serve.makeForbiddenResponse(env, &resp);
        if (cr < 0 or resp == null) {
            if (cr < 0) std.log.warn("nanoui: CreateWebResourceResponse failed (0x{x})", .{@as(u32, @bitCast(cr))});
            return wv.S_OK;
        }
        defer resp.?.release();
        if (p.queue.dead) return wv.S_OK;
        const pr = wv.ResourceArgs.setResponse(a, resp.?);
        if (pr < 0) std.log.warn("nanoui: put_Response failed (0x{x})", .{@as(u32, @bitCast(pr))});
        return wv.S_OK;
    }

    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) HRESULT {
        _ = sender;
        const a = args orelse return wv.S_OK;
        const page_self = p;

        var req: ?*Com = null;
        if (wv.ResourceArgs.request(a, &req) < 0) return denyIfFiltered(p, a);
        const r = req orelse return denyIfFiltered(p, a);
        defer r.release();
        if (p.queue.dead) return wv.S_OK;

        var uri: wv.PWSTR = null;
        if (wv.ResourceRequest.uri(r, &uri) < 0) return denyIfFiltered(p, a);
        defer wv.coTaskMemFree(uri);
        if (p.queue.dead) return wv.S_OK;
        const wide = uri orelse return denyIfFiltered(p, a);

        const gpa = page_self.queue.gpa;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        const units = std.mem.span(wide);
        const cap = std.math.mul(usize, units.len, 3) catch return denyIfFiltered(p, a);
        buf.ensureTotalCapacity(gpa, cap) catch return denyIfFiltered(p, a);
        const n = std.unicode.utf16LeToUtf8(buf.allocatedSlice(), units) catch return denyIfFiltered(p, a);

        const url = buf.allocatedSlice()[0..n];
        // Not ours (only an `allow_request` page filters every URL): the
        // app's yes lets it go to the network, its no answers it here.
        const served: page.Served = if (page.ownUrl(url)) page_self.queue.serve(page.pathOf(url)) else blk: {
            const allow = page_self.queue.options.allow_request orelse return wv.S_OK;
            if (allow(page_self.queue.options.allow_request_ctx, url)) return wv.S_OK;
            if (p.queue.dead) return wv.S_OK;
            break :blk .{ .data = "", .mime = "text/plain", .status = 403 };
        };
        if (p.queue.window.app.debug)
            std.debug.print("nanoui: resource {s} -> {d} {s} ({d} bytes)\n", .{ url, served.status, served.mime, served.data.len });
        const env = page_self.environment orelse return wv.S_OK;
        var resp: ?*Com = null;
        const cr = serve.makeResponse(env, served, gpa, &resp);
        if (cr < 0 or resp == null) {
            if (served.status == 403 and p.queue.options.allow_request != null) return denyIfFiltered(p, a);
            if (cr < 0) std.log.warn("nanoui: CreateWebResourceResponse failed (0x{x})", .{@as(u32, @bitCast(cr))});
            return wv.S_OK;
        }
        defer resp.?.release();
        if (p.queue.dead) return wv.S_OK;
        const pr = wv.ResourceArgs.setResponse(a, resp.?);
        if (pr < 0) std.log.warn("nanoui: put_Response failed (0x{x})", .{@as(u32, @bitCast(pr))});
        return wv.S_OK;
    }
};
