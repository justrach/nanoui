//! Showing, hiding, focusing, and the page a Windows window holds: the
//! methods that are not creation, the message loop, or placement.
const std = @import("std");
const w = @import("win32.zig");
const Window = @import("window.zig").Window;
const buttons = @import("caption.zig");
const page_request = @import("../page_request.zig");
const NativeView = @import("../window_types.zig").NativeView;
const PageRequest = @import("../window_types.zig").PageRequest;

pub fn minimize(self: *Window) void {
    if (self.hwnd) |h| _ = w.ShowWindow(h, 6);
}

pub fn zoom(self: *Window) void {
    const h = self.hwnd orelse return;
    // Full screen is a maximized window here: restoring it leaves both.
    if (self.full_screen) return self.setFullScreen(false);
    _ = w.ShowWindow(h, if (w.IsZoomed(h) != 0) 9 else 3);
    self.onFullscreen();
}

pub fn contentSize(self: *Window) [2]f64 {
    const s = self.surface orelse return .{ self.width, self.height };
    return .{ s.size.w, s.size.h };
}

/// Every pixel is drawn here (`Options.render_scale` is the Mac's).
pub fn setRenderScale(_: *Window, _: f32) void {}
pub fn renderScale(_: *Window) f32 {
    return 1;
}

pub fn setMinSize(self: *Window, width: f64, height: f64) void {
    self.min_width = width;
    self.min_height = height;
}

pub fn isFullScreen(self: *Window) bool {
    return self.full_screen;
}

pub fn setFullScreen(self: *Window, on: bool) void {
    self.full_screen = on;
    captionRoom(self);
    if (self.hwnd) |h| _ = w.ShowWindow(h, if (on) 3 else 9);
    self.onFullscreen();
}

/// The window buttons go in full screen and come back after it, and the
/// view or the page hears how much room they take.
fn captionRoom(self: *Window) void {
    if (self.caption) |*bar| {
        bar.layout(self);
        if (self.page) |p| if (p.queue.dom_ready) buttons.sendInsets(p);
    }
    if (self.auto_caption) self.redraw();
}

/// A WM_SIZE: the user can restore a full-screen window too (a double click
/// on the title bar, Win+Down, dragging it off the top), and then it has
/// left full screen as surely as by `setFullScreen(false)`.
pub fn sized(self: *Window, kind: w.WPARAM) void {
    const size_restored = 0;
    if (!self.full_screen or kind != size_restored) return;
    self.full_screen = false;
    captionRoom(self);
    self.onFullscreen();
}

pub fn show(self: *Window) void {
    const h = self.hwnd orelse return;
    // Maximized, if the kept placement was (`window_place.restore`).
    _ = w.ShowWindow(h, if (self.restore_maximized) 3 else 5);
    self.restore_maximized = false;
    _ = w.SetForegroundWindow(h);
    _ = w.SetFocus(h);
}

pub fn hide(self: *Window) void {
    if (self.hwnd) |h| _ = w.ShowWindow(h, 0);
}

/// Popovers are macOS's: none hides itself here.
pub fn justHidden(_: *Window) bool {
    return false;
}

pub fn isVisible(self: *Window) bool {
    const h = self.hwnd orelse return false;
    return w.IsWindowVisible(h) != 0;
}

pub fn focus(self: *Window) void {
    if (self.hwnd) |h| _ = w.SetForegroundWindow(h);
}

pub fn isFocused(self: *Window) bool {
    const h = self.hwnd orelse return false;
    return w.GetForegroundWindow() == h;
}

pub fn redraw(self: *Window) void {
    if (self.surface) |s| s.requestFrame();
}

pub fn setTitle(self: *Window, title: []const u8) void {
    const h = self.hwnd orelse return;
    var buf: [512]u16 = undefined;
    _ = w.SetWindowTextW(h, w.wide(&buf, title));
}

/// Points a page's window at `url`: a path from the app's assets, or an
/// absolute `http(s)://` one. No effect on a native-UI window.
pub fn setPageUrl(self: *Window, url: []const u8) void {
    if (self.page) |p| p.load(url);
}

/// Starts an explicit GET navigation with optional per-request headers.
pub fn loadPageRequest(self: *Window, req: PageRequest) page_request.Error!void {
    if (self.closed) return error.NoPage;
    const p = self.page orelse return error.NoPage;
    return p.loadRequest(req);
}

/// Shows entry `i` of `PageOptions.pages` (the bar's buttons).
pub fn showPage(self: *Window, i: usize) void {
    const p = self.page orelse return;
    if (i >= p.queue.options.pages.len) return;
    p.load(p.queue.options.pages[i].url);
}

pub fn nativeView(self: *Window) ?NativeView {
    if (self.view == null) return null;
    const v = buttons.nativeView(self);
    if (self.surface) |s| if (s.size.w > 0) return .{ .view = v, .width = s.size.w, .height = s.size.h, .scale = s.scale, .theme = self.theme };
    return .{ .view = v, .width = @floatCast(self.width), .height = @floatCast(self.height), .scale = @floatCast(self.dpiScale()), .theme = self.theme };
}

pub fn logFrame(self: *Window) void {
    const f = self.frame();
    std.debug.print("nanoui: window {x} frame {d} {d} {d} {d}\n", .{ @intFromPtr(self), f.x, f.y, f.width, f.height });
}
