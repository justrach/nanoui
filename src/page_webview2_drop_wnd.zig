//! Dedicated child HWND and mouse/cursor forwarding for WebView2 composition
//! file-drop hosts (`page_webview2_drop.zig`).
const std = @import("std");
const w = @import("windows/win32.zig");
const wv = @import("windows/webview2.zig");
const wd = @import("windows/webview2_drop.zig");
const drop_mod = @import("page_webview2_drop.zig");
const page_wv = @import("page_webview2.zig");

const Page = page_wv.Page;
const DropHost = drop_mod.DropHost;

extern "user32" fn IsWindow(hwnd: w.HWND) callconv(.winapi) w.BOOL;

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("NanoUIWebView2DropHost");
var class_registered = false;

pub fn initialRect(p: *Page) wv.Rect {
    if (p.docked) return p.frame_px orelse .{ .left = 0, .top = 0, .right = 1, .bottom = 1 };
    var r: w.RECT = undefined;
    if (w.GetClientRect(p.hwnd, &r) == 0) return .{ .left = 0, .top = 0, .right = 1, .bottom = 1 };
    return .{ .left = 0, .top = 0, .right = @max(1, r.right - r.left), .bottom = @max(1, r.bottom - r.top) };
}

pub fn createWindow(p: *Page, r: wv.Rect) !w.HWND {
    try ensureClass();
    const ws_child: u32 = 0x40000000;
    const ws_clipchildren: u32 = 0x02000000;
    const ws_clipsiblings: u32 = 0x04000000;
    var style: u32 = ws_child | ws_clipchildren | ws_clipsiblings;
    if (p.shown) style |= w.WS_VISIBLE;
    return w.CreateWindowExW(
        0,
        class_name,
        wv.utf8LitZ(""),
        style,
        r.left,
        r.top,
        @max(1, r.right - r.left),
        @max(1, r.bottom - r.top),
        p.hwnd,
        null,
        w.GetModuleHandleW(null),
        null,
    ) orelse error.DropHostWindowFailed;
}

pub fn attachUserData(hwnd: w.HWND, host: *DropHost) void {
    _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, @bitCast(@intFromPtr(host)));
}

pub fn destroyWindow(hwnd: w.HWND) void {
    if (IsWindow(hwnd) == 0) return;
    _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, 0);
    _ = w.DestroyWindow(hwnd);
}

fn ensureClass() !void {
    if (class_registered) return;
    const wc: w.WNDCLASSEXW = .{
        .style = w.CS_DBLCLKS,
        .lpfnWndProc = wndProc,
        .hInstance = w.GetModuleHandleW(null),
        .hCursor = w.LoadCursorW(null, 32512),
        .lpszClassName = class_name,
    };
    if (w.RegisterClassExW(&wc) == 0) return error.RegisterClass;
    class_registered = true;
}

fn hostOf(hwnd: w.HWND) ?*DropHost {
    const raw = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
    if (raw == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(raw)));
}

fn clientPoint(lp: w.LPARAM) w.POINT {
    return .{ .x = @as(i16, @truncate(lp)), .y = @as(i16, @truncate(lp >> 16)) };
}

fn sendMouse(host: *DropHost, kind: u32, wp: w.WPARAM, data: u32, pt: w.POINT) void {
    const cc = host.comp_ctl orelse return;
    const keys: u32 = @as(u32, @truncate(wp)) & 0x7f;
    _ = wd.CompositionController.sendMouseInput(cc, kind, keys, data, pt);
}

fn wndProc(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    const host = hostOf(hwnd) orelse return w.DefWindowProcW(hwnd, msg, wp, lp);
    if (msg == w.WM_DESTROY) {
        host.revokeDropTarget();
        _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, 0);
        return 0;
    }
    if (msg == w.WM_ERASEBKGND) return 1;
    const p = host.target.page orelse return w.DefWindowProcW(hwnd, msg, wp, lp);
    if (!p.enter()) return w.DefWindowProcW(hwnd, msg, wp, lp);
    defer p.leave();

    switch (msg) {
        w.WM_SETCURSOR => {
            if (lp & 0xffff != 1) return w.DefWindowProcW(hwnd, msg, wp, lp);
            if (host.comp_ctl) |cc| {
                var cur: ?w.HCURSOR = null;
                if (wd.CompositionController.getCursor(cc, &cur) >= 0 and cur != null) {
                    _ = w.SetCursor(cur);
                    return 1;
                }
            }
            return w.DefWindowProcW(hwnd, msg, wp, lp);
        },
        w.WM_MOUSEMOVE => {
            if (!host.tracking_leave) {
                var t: w.TRACKMOUSEEVENT = .{ .dwFlags = 2, .hwndTrack = hwnd };
                if (w.TrackMouseEvent(&t) != 0) host.tracking_leave = true;
            }
            sendMouse(host, wd.mouse_kind.move, wp, 0, clientPoint(lp));
            return 0;
        },
        w.WM_MOUSELEAVE => {
            host.tracking_leave = false;
            sendMouse(host, wd.mouse_kind.leave, 0, 0, .{});
            return 0;
        },
        w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_RBUTTONDOWN, w.WM_RBUTTONDBLCLK, w.WM_MBUTTONDOWN, w.WM_MBUTTONDBLCLK => {
            _ = w.SetFocus(hwnd);
            if (p.queue.dead or host.target.page == null) return 0;
            if (p.controller) |ctl| _ = wd.ControllerExtra.moveFocus(ctl, 0);
            if (p.queue.dead or host.target.page == null) return 0;
            const kind: u32 = switch (msg) {
                w.WM_LBUTTONDOWN => wd.mouse_kind.ldown,
                w.WM_LBUTTONDBLCLK => wd.mouse_kind.ldbl,
                w.WM_RBUTTONDOWN => wd.mouse_kind.rdown,
                w.WM_RBUTTONDBLCLK => wd.mouse_kind.rdbl,
                w.WM_MBUTTONDOWN => wd.mouse_kind.mdown,
                else => wd.mouse_kind.mdbl,
            };
            sendMouse(host, kind, wp, 0, clientPoint(lp));
            return 0;
        },
        w.WM_LBUTTONUP, w.WM_RBUTTONUP, w.WM_MBUTTONUP => {
            const kind: u32 = switch (msg) {
                w.WM_LBUTTONUP => wd.mouse_kind.lup,
                w.WM_RBUTTONUP => wd.mouse_kind.rup,
                else => wd.mouse_kind.mup,
            };
            sendMouse(host, kind, wp, 0, clientPoint(lp));
            return 0;
        },
        w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
            var pt = clientPoint(lp);
            _ = w.ScreenToClient(hwnd, &pt);
            const delta: i16 = @truncate(@as(isize, @bitCast(wp)) >> 16);
            const data: u32 = @bitCast(@as(i32, delta));
            const kind: u32 = if (msg == w.WM_MOUSEWHEEL) wd.mouse_kind.wheel else wd.mouse_kind.hwheel;
            sendMouse(host, kind, wp, data, pt);
            return 0;
        },
        else => return w.DefWindowProcW(hwnd, msg, wp, lp),
    }
}
