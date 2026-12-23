//! The resize borders of a page's window that has no system frame.
//!
//! A window made for a material under a hidden title bar has no `WS_CAPTION`,
//! and its client is the whole window (`chrome.baseStyle`). A native view's
//! edges say themselves which border they are (`chrome.hitAt`). A page's are
//! never asked: WebView2's own window lies over them. So thin windows lie over
//! the page along each edge, one docked beside a native view too. They draw
//! nothing, answer the hit test for the window, and hand it the press that
//! starts the sizing.
const std = @import("std");
const w = @import("win32.zig");
const chrome = @import("chrome.zig");
const Window = @import("window.zig").Window;

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("NanoUIPageEdge");
const ws_child = 0x40000000;
const ws_clip_siblings = 0x04000000;
const swp_showwindow = 0x0040;
const swp_hidewindow = 0x0080;
const wm_stylechanged = 0x007d;
var registered = false;

/// Left, top, right and bottom.
pub const Edges = struct {
    hwnds: [4]w.HWND,

    /// Makes them once `win` needs them: a page over a client that is all of
    /// the window.
    pub fn update(win: *Window) void {
        const h = win.hwnd orelse return;
        if (win.edges != null or (win.page == null and win.docked.items.len == 0)) return;
        if (!chrome.chromeless(win) or !chrome.hasNoCaption(h)) return;
        attach(win) catch |err| std.log.warn("nanoui: no resize borders over the page ({t}, Win32 error {d})", .{ err, w.GetLastError() });
    }

    pub fn attach(win: *Window) !void {
        const inst = w.GetModuleHandleW(null);
        if (!registered) {
            const wc: w.WNDCLASSEXW = .{ .style = w.CS_DBLCLKS, .lpfnWndProc = proc, .hInstance = inst, .lpszClassName = class_name };
            if (w.RegisterClassExW(&wc) == 0) return error.RegisterClass;
            registered = true;
        }
        var edges: Edges = undefined;
        for (&edges.hwnds, 0..) |*h, i| h.* = create(win, inst) orelse {
            for (edges.hwnds[0..i]) |made| _ = w.DestroyWindow(made);
            return error.CreateEdge;
        };
        for (edges.hwnds) |h| _ = w.SetWindowLongPtrW(h, w.GWLP_USERDATA, @bitCast(@intFromPtr(win)));
        win.edges = edges;
        edges.layout(win);
    }

    /// Layered, or the page would be cut out below it. Opaque as a layer, or
    /// the mouse would go through it; without a surface there is nothing to
    /// see. A child is layered only where the app's manifest names Windows 8
    /// or later: without that, the borders still count for more than their
    /// few pixels of the page.
    fn create(win: *Window, inst: ?w.HINSTANCE) ?w.HWND {
        for ([_]u32{ w.WS_EX_LAYERED, 0 }) |layered| {
            const h = w.CreateWindowExW(layered | w.WS_EX_NOREDIRECTIONBITMAP, class_name, class_name, ws_child | ws_clip_siblings, 0, 0, 0, 0, win.hwnd, null, inst, null) orelse continue;
            if (layered != 0) _ = w.SetLayeredWindowAttributes(h, 0, 255, w.LWA_ALPHA);
            return h;
        }
        return null;
    }

    /// `WM_DESTROY` frees the window before its children are destroyed.
    pub fn detach(self: Edges) void {
        for (self.hwnds) |h| _ = w.SetWindowLongPtrW(h, w.GWLP_USERDATA, 0);
    }

    pub fn changed(self: Edges, win: *Window, msg: u32) void {
        switch (msg) {
            w.WM_SIZE, w.WM_DPICHANGED, wm_stylechanged => self.layout(win),
            else => {},
        }
    }

    /// Along the client's edges and above the page; away while the window
    /// can't be resized.
    pub fn layout(self: Edges, win: *Window) void {
        const parent = win.hwnd orelse return;
        var r: w.RECT = .{};
        if (w.IsIconic(parent) != 0 or w.GetClientRect(parent, &r) == 0) return;
        const show: u32 = if (chrome.sizable(parent) and !win.full_screen) swp_showwindow else swp_hidewindow;
        for (self.hwnds, strips(r.right, r.bottom, chrome.edgeWidth(w.GetDpiForWindow(parent)))) |h, s|
            _ = w.SetWindowPos(h, null, s.left, s.top, s.right - s.left, s.bottom - s.top, w.SWP_NOACTIVATE | show);
    }
};

/// Puts what lies over the page above the window WebView2 has just made.
pub fn raise(win: *Window) void {
    if (win.caption) |*bar| bar.layout(win);
    if (win.edges) |edges| edges.layout(win);
}

fn strips(width: i32, height: i32, thick: i32) [4]w.RECT {
    return .{
        .{ .right = thick, .bottom = height },
        .{ .right = width, .bottom = thick },
        .{ .left = width - thick, .right = width, .bottom = height },
        .{ .top = height - thick, .right = width, .bottom = height },
    };
}

/// The system's sizing cursor for a border's hit code.
fn cursorOf(hit: u32) ?usize {
    return switch (hit) {
        chrome.HTLEFT, chrome.HTRIGHT => 32644, // IDC_SIZEWE
        chrome.HTTOP, chrome.HTBOTTOM => 32645, // IDC_SIZENS
        chrome.HTTOPLEFT, chrome.HTBOTTOMRIGHT => 32642, // IDC_SIZENWSE
        chrome.HTTOPRIGHT, chrome.HTBOTTOMLEFT => 32643, // IDC_SIZENESW
        else => null,
    };
}

fn proc(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    const ptr = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
    if (ptr == 0) return w.DefWindowProcW(hwnd, msg, wp, lp);
    const win: *Window = @ptrFromInt(@as(usize, @bitCast(ptr)));
    const parent = win.hwnd orelse return w.DefWindowProcW(hwnd, msg, wp, lp);
    switch (msg) {
        chrome.WM_NCHITTEST => return @intCast(chrome.hitAt(win, parent, chrome.screenPoint(lp))),
        w.WM_SETCURSOR => if (cursorOf(@as(u16, @truncate(@as(usize, @bitCast(lp)))))) |id| {
            _ = w.SetCursor(w.LoadCursorW(null, id));
            return 1;
        },
        // Posted, as the page's own drag is (`Page.startDrag`): the sizing is
        // a loop of its own, and the window's.
        chrome.WM_NCLBUTTONDOWN, chrome.WM_NCLBUTTONDBLCLK => {
            _ = w.PostMessageW(parent, msg, wp, lp);
            return 0;
        },
        w.WM_ERASEBKGND => return 1,
        else => {},
    }
    return w.DefWindowProcW(hwnd, msg, wp, lp);
}

test "the strips lie along each edge, inside the client" {
    const s = strips(300, 200, 4);
    try std.testing.expectEqual(w.RECT{ .right = 4, .bottom = 200 }, s[0]);
    try std.testing.expectEqual(w.RECT{ .right = 300, .bottom = 4 }, s[1]);
    try std.testing.expectEqual(w.RECT{ .left = 296, .right = 300, .bottom = 200 }, s[2]);
    try std.testing.expectEqual(w.RECT{ .top = 196, .right = 300, .bottom = 200 }, s[3]);
}
