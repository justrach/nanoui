//! WKNavigationDelegate & authenticated `NSMutableURLRequest` helpers for
//! `page_webkit.zig` (macOS and iOS): scopes request headers to the target
//! origin on main-frame navigation, strips them on cross-origin redirects,
//! and routes load errors to `PageOptions.on_load_error`.
const std = @import("std");
const objc = @import("objc.zig");
const page_request = @import("page_request.zig");
const download = @import("page_webkit_download.zig");

const DecisionBlock = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (*const anyopaque, objc.NSInteger) callconv(.c) void,
};

const wk_policy_cancel: objc.NSInteger = 0;
const wk_policy_allow: objc.NSInteger = 1;
const ns_url_error_cancelled: objc.NSInteger = -999;

pub fn delegateClass() objc.Class {
    return objc.defineClass(.{
        .name = "NanoUINavDelegate",
        .superclass = "NSObject",
        .protocols = &.{"WKNavigationDelegate"},
        .methods = &.{
            .{ .name = "webView:decidePolicyForNavigationAction:decisionHandler:", .imp = &decidePolicy, .types = "v@:@@@" },
            .{ .name = "webView:didStartProvisionalNavigation:", .imp = &didStart, .types = "v@:@@" },
            .{ .name = "webView:decidePolicyForNavigationResponse:decisionHandler:", .imp = &decideResponsePolicy, .types = "v@:@@@" },
            .{ .name = "webView:navigationAction:didBecomeDownload:", .imp = &didBecomeDownloadAction, .types = "v@:@@@" },
            .{ .name = "webView:navigationResponse:didBecomeDownload:", .imp = &didBecomeDownloadResponse, .types = "v@:@@@" },
            .{ .name = "webView:didFinishNavigation:", .imp = &didFinish, .types = "v@:@@" },
            .{ .name = "webView:didFailProvisionalNavigation:withError:", .imp = &didFail, .types = "v@:@@@" },
            .{ .name = "webView:didFailNavigation:withError:", .imp = &didFail, .types = "v@:@@@" },
        },
    });
}

/// Builds and submits a GET `NSMutableURLRequest` with custom headers on
/// `PageType`, scoping the headers to `url`'s origin.
pub fn load(comptime PageType: type, self: *PageType, req: page_request.PageRequest) page_request.Error!void {
    try page_request.validate(req);
    const pool = objc.Pool.push();
    defer pool.pop();
    var buf: [2048]u8 = undefined;
    const full = page_request.resolveUrl(&buf, req.url);
    const nsurl = objc.msg(?objc.Object, objc.class("NSURL"), "URLWithString:", .{objc.nsString(full)}) orelse return error.InvalidUrl;
    const mreq = objc.msg(objc.Object, objc.class("NSMutableURLRequest"), "requestWithURL:", .{nsurl});
    for (req.headers) |h| {
        objc.msg(void, mreq, "setValue:forHTTPHeaderField:", .{ objc.nsString(h.value), objc.nsString(h.name) });
    }
    self.clearScope();
    self.provisional_nav = false;
    self.scope.set(self.queue.gpa, full, req.headers);
    self.queue.setCurrent(req.url);
    self.queue.dom_ready = false;
    if (objc.msg(?objc.Object, self.webview, "loadRequest:", .{mreq})) |nav_obj| {
        self.scope_nav = objc.retain(nav_obj);
    }
}

fn callDecision(handler: objc.Object, policy: objc.NSInteger) void {
    const b: *const DecisionBlock = @ptrCast(@alignCast(handler));
    b.invoke(b, policy);
}

fn pageFromDelegate(self_obj: objc.Object) ?*@import("page_webkit.zig").Page {
    const Page = @import("page_webkit.zig").Page;
    const p = objc.getZig(Page, self_obj) orelse return null;
    return if (p.queue.dead) null else p;
}

fn decidePolicy(self_obj: objc.Object, _: objc.SEL, _: objc.Object, action: objc.Object, handler: objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse return callDecision(handler, wk_policy_cancel);
    p.enterNav();
    defer p.leaveNav();
    const pool = objc.Pool.push();
    defer pool.pop();
    const tf = objc.msg(?objc.Object, action, "targetFrame", .{});
    const is_new_window = tf == null;
    const is_main = if (tf) |f| objc.msg(objc.BOOL, f, "isMainFrame", .{}) != objc.NO else true;
    const is_redirect = is_main and !is_new_window and p.provisional_nav;
    const nsurl = if (objc.msg(?objc.Object, action, "request", .{})) |nsreq|
        objc.msg(?objc.Object, nsreq, "URL", .{})
    else
        null;
    const url_str = if (nsurl) |u| objc.fromNSString(objc.msg(?objc.Object, u, "absoluteString", .{})) else "";
    if (p.queue.options.navigation_policy) |policy| {
        if (url_str.len > 0 and !@import("page.zig").ownUrl(url_str)) {
            const decision = policy.decide(policy.ctx, .{
                .url = url_str,
                .is_main_frame = is_main,
                .is_redirect = is_redirect,
                .is_new_window = is_new_window,
            });
            if (decision == .cancel or p.queue.dead) {
                if (is_main and !is_new_window) p.provisional_nav = false;
                callDecision(handler, wk_policy_cancel);
                return;
            }
        }
    }
    if (p.scope.origin_url != null and is_main and nsurl != null and url_str.len > 0 and !p.scope.allowsHeadersFor(url_str)) {
        // Cross-origin redirect: cancel the request carrying custom headers
        // and re-issue a clean URL-only request to avoid forwarding creds.
        const plain = objc.msg(objc.Object, objc.class("NSURLRequest"), "requestWithURL:", .{nsurl.?});
        p.clearScope();
        p.provisional_nav = false;
        callDecision(handler, wk_policy_cancel);
        _ = objc.msg(?objc.Object, p.webview, "loadRequest:", .{plain});
        return;
    }
    if (download.actionPolicy(p, action)) |policy| {
        if (policy == wk_policy_cancel and is_main) p.provisional_nav = false;
        callDecision(handler, policy);
        return;
    }
    callDecision(handler, wk_policy_allow);
}

fn decideResponsePolicy(self_obj: objc.Object, _: objc.SEL, _: objc.Object, nav_response: objc.Object, handler: objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse return callDecision(handler, wk_policy_cancel);
    if (download.responsePolicy(p, nav_response)) |policy| {
        callDecision(handler, policy);
        return;
    }
    callDecision(handler, wk_policy_allow);
}

fn didBecomeDownloadAction(self_obj: objc.Object, _: objc.SEL, _: objc.Object, _: objc.Object, dl: objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse {
        objc.msg(void, dl, "cancel:", .{@as(?objc.Object, null)});
        return;
    };
    p.provisional_nav = false;
    download.attach(p, dl);
}

fn didBecomeDownloadResponse(self_obj: objc.Object, _: objc.SEL, _: objc.Object, _: objc.Object, dl: objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse {
        objc.msg(void, dl, "cancel:", .{@as(?objc.Object, null)});
        return;
    };
    p.provisional_nav = false;
    download.attach(p, dl);
}

fn sameNav(p: anytype, nav_obj: ?objc.Object) bool {
    const active = p.scope_nav orelse return false;
    const cur = nav_obj orelse return false;
    return @intFromPtr(cur) == @intFromPtr(active);
}

fn didStart(self_obj: objc.Object, _: objc.SEL, _: objc.Object, _: objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse return;
    p.provisional_nav = true;
    p.invalidateFileDragGesture();
}

fn didFinish(self_obj: objc.Object, _: objc.SEL, _: objc.Object, nav_obj: ?objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse return;
    p.provisional_nav = false;
    if (sameNav(p, nav_obj)) p.clearScope();
}

fn didFail(self_obj: objc.Object, _: objc.SEL, _: objc.Object, nav_obj: ?objc.Object, err_obj: objc.Object) callconv(.c) void {
    const p = pageFromDelegate(self_obj) orelse return;
    p.provisional_nav = false;
    const code = objc.msg(objc.NSInteger, err_obj, "code", .{});
    if (code == ns_url_error_cancelled) return;
    if (sameNav(p, nav_obj)) p.clearScope();
    const cb = p.queue.options.on_load_error orelse return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const desc = objc.fromNSString(objc.msg(?objc.Object, err_obj, "localizedDescription", .{}));
    cb(p.queue.options.on_load_error_ctx, p.queue.current_url, if (desc.len > 0) desc else "Navigation failed");
}
