//! Native views draw the Kit buttons in the same frame as their content.
//! WebView2 fills the client area, so its buttons have a child HWND.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const kit = @import("../kit/caption.zig");
const w = @import("win32.zig");
const chrome = @import("chrome.zig");
const Window = @import("window.zig").Window;
const Page = @import("../page_webview2.zig").Page;
const pixels = @import("caption_pixels.zig");
const Button = pixels.Button;
const Presenter = @import("d3d.zig").Presenter;

pub fn nativeView(win: *Window) ui.View {
    const view = win.view.?;
    if (!win.auto_caption) return view;
    var wrapped = ui.View.init(win, build);
    wrapped.font_defaults = view.font_defaults;
    if (view.after_frame != null) wrapped.after_frame = afterFrame;
    return wrapped;
}

fn afterFrame(ptr: *anyopaque, c: *ui.Context) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    const view = win.view.?;
    view.after_frame.?(view.ptr, c);
}

fn insets(win: *Window) ui.Edges {
    if (win.full_screen) return .{};
    const count: f32 = @floatFromInt(pixels.buttons(win.resizable).len);
    return .{ .right = count * kit.width, .top = kit.height };
}

fn build(win: *Window, c: *ui.Context) void {
    const view = win.view.?;
    const room = insets(win);
    c.title_bar_insets = room;
    view.build(view.ptr, c);
    if (room.right == 0) return;

    const width = room.right;
    const height = std.math.clamp(c.title_bar_height, kit.height, @max(kit.height, c.size.h));
    ui.key(c, "nanoui-caption");
    const bar = ui.div(c).row().fixed().offset(c.size.w - width, 0).w(width).h(height).itemsStretch().layer(1);
    defer bar.end();
    kit.captionButtons(c, NativeButtons{ .win = win, .ctx = c }, .{ .height = height, .maximizable = win.resizable });
}

const NativeButtons = struct {
    win: *Window,
    ctx: *ui.Context,

    pub fn minimize(self: NativeButtons) void {
        self.win.minimize();
    }

    pub fn isMaximized(self: NativeButtons) bool {
        return self.win.isMaximized();
    }

    pub fn zoom(self: NativeButtons) void {
        self.win.zoom();
    }

    pub fn close(self: NativeButtons) void {
        // The surface closes after the frame. A snapshot has no HWND, so
        // Window.close would free the window while the Tester still draws it.
        self.ctx.requestClose();
    }
};

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("NanoUICaption");
const ws_child = 0x40000000;
const ws_clip_siblings = 0x04000000;
const swp_showwindow = 0x0040;
const wm_syscommand = 0x0112;
const wm_stylechanged = 0x007d;
const ht_transparent = -1;
const ht_minbutton = 8;
const ht_close = 20;
var registered = false;

pub const Bar = struct {
    hwnd: w.HWND,
    bitmap: @import("layered.zig").Layered = .{},
    presenter: ?Presenter = null,
    state: pixels.State = .{ .button_px = 0, .height_px = 0 },
    tracking: bool = false,

    pub fn attach(win: *Window) !void {
        const inst = w.GetModuleHandleW(null);
        if (!registered) {
            const wc: w.WNDCLASSEXW = .{ .style = w.CS_DBLCLKS, .lpfnWndProc = proc, .hInstance = inst, .hCursor = w.LoadCursorW(null, 32512), .lpszClassName = class_name };
            if (w.RegisterClassExW(&wc) == 0) return error.RegisterClass;
            registered = true;
        }
        var ex: u32 = w.WS_EX_LAYERED;
        if (win.composition) ex |= w.WS_EX_NOREDIRECTIONBITMAP;
        const hwnd = w.CreateWindowExW(ex, class_name, class_name, ws_child | ws_clip_siblings, 0, 0, 0, 0, win.hwnd, null, inst, null) orelse return error.CreateCaption;
        if (win.composition) _ = w.SetLayeredWindowAttributes(hwnd, 0, 255, w.LWA_ALPHA);
        win.caption = .{ .hwnd = hwnd };
        _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, @bitCast(@intFromPtr(win)));
        const bar = &win.caption.?;
        bar.layout(win);
    }

    pub fn detach(bar: *Bar) void {
        // WM_DESTROY frees the owner before its children are destroyed.
        _ = w.SetWindowLongPtrW(bar.hwnd, w.GWLP_USERDATA, 0);
        if (bar.presenter) |*p| p.deinit();
        bar.bitmap.deinit();
    }

    pub fn changed(bar: *Bar, win: *Window, msg: u32) void {
        switch (msg) {
            w.WM_SIZE, w.WM_DPICHANGED, wm_stylechanged => bar.layout(win),
            else => {},
        }
    }

    pub fn layout(bar: *Bar, win: *Window) void {
        const parent = win.hwnd orelse return;
        if (win.full_screen) {
            bar.state.hot = null;
            bar.state.down = null;
            bar.state.button_px = 0; // Repaint on return, even at the same size.
            _ = w.ShowWindow(bar.hwnd, 0);
            return;
        }
        if (w.IsIconic(parent) != 0) return;
        var rect: w.RECT = .{};
        if (w.GetClientRect(parent, &rect) == 0) return;
        const scale = win.dpiScale();
        const old = bar.state;
        bar.state.button_px = @intFromFloat(@round(pixels.width * scale));
        bar.state.height_px = @intFromFloat(@round(pixels.height * scale));
        bar.state.zoomed = win.isMaximized();
        bar.state.maximizable = win.resizable;
        const width: i32 = @intCast(bar.state.stride());
        const height: i32 = @intCast(bar.state.height_px);
        // WebView2 may have created a child since the previous layout.
        _ = w.SetWindowPos(bar.hwnd, null, rect.right - width, 0, width, height, w.SWP_NOACTIVATE | swp_showwindow);
        if (!std.meta.eql(old, bar.state)) bar.paint(win);
        if (old.maximizable != bar.state.maximizable) {
            if (win.page) |p| if (p.queue.dom_ready) sendInsets(p);
        }
    }

    pub fn paint(bar: *Bar, win: *Window) void {
        if (win.full_screen or bar.state.button_px == 0) return;
        bar.render(win) catch |err| std.log.warn("nanoui: drawing caption buttons failed ({t})", .{err});
    }

    fn render(bar: *Bar, win: *Window) !void {
        const gpa = win.app.gpa;
        const theme = win.theme orelse if (win.title_bar_dark orelse false) ui.Theme.dark_theme else ui.Theme.light;
        const data = try pixels.draw(gpa, bar.state, theme.text);
        defer gpa.free(data);
        const bytes = std.mem.sliceAsBytes(data);
        const width: u32 = @intCast(bar.state.stride());
        const height: u32 = @intCast(bar.state.height_px);
        if (win.composition) {
            if (bar.presenter == null) bar.presenter = try Presenter.initAlpha(bar.hwnd, width, height, true);
            const p = &bar.presenter.?;
            errdefer {
                p.deinit();
                bar.presenter = null;
            }
            p.vsync = false;
            try p.upload(bytes, width, height);
            if (!p.present()) return error.Present;
        } else if (!bar.bitmap.present(bar.hwnd, bytes, width, height, 1)) return error.Present;
    }

    fn hover(bar: *Bar, win: *Window, button: ?Button) void {
        if (bar.state.hot == button) return;
        bar.state.hot = button;
        bar.paint(win);
    }

    fn point(bar: *Bar, lp: w.LPARAM, screen: bool) w.POINT {
        var p = w.POINT{ .x = @as(i16, @truncate(lp)), .y = @as(i16, @truncate(lp >> 16)) };
        if (screen) _ = w.ScreenToClient(bar.hwnd, &p);
        return p;
    }

    fn proc(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
        const ptr = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
        if (ptr == 0) return w.DefWindowProcW(hwnd, msg, wp, lp);
        const win: *Window = @ptrFromInt(@as(usize, @bitCast(ptr)));
        const bar = &win.caption.?;
        switch (msg) {
            chrome.WM_NCHITTEST => {
                const p = bar.point(lp, true);
                const parent = win.hwnd.?;
                if (!bar.state.zoomed and p.y < chrome.frameTop(w.GetDpiForWindow(parent)) and
                    w.GetWindowLongPtrW(parent, w.GWL_STYLE) & w.WS_THICKFRAME != 0) return ht_transparent;
                const b = bar.state.at(p.x, p.y) orelse return chrome.HTCLIENT;
                return switch (b) {
                    .minimize => ht_minbutton,
                    .maximize => chrome.HTMAXBUTTON,
                    .close => ht_close,
                };
            },
            chrome.WM_NCMOUSEMOVE, w.WM_MOUSEMOVE => {
                const nc = msg == chrome.WM_NCMOUSEMOVE;
                const p = bar.point(lp, nc);
                bar.hover(win, bar.state.at(p.x, p.y));
                if (nc and !bar.tracking) {
                    var track: w.TRACKMOUSEEVENT = .{ .dwFlags = 0x12, .hwndTrack = hwnd }; // LEAVE | NONCLIENT
                    bar.tracking = w.TrackMouseEvent(&track) != 0;
                }
                // DefWindowProc handles the Windows 11 snap flyout.
            },
            chrome.WM_NCMOUSELEAVE, w.WM_MOUSELEAVE => {
                bar.tracking = false;
                if (bar.state.down == null) bar.hover(win, null);
            },
            chrome.WM_NCLBUTTONDOWN, chrome.WM_NCLBUTTONDBLCLK => {
                const p = bar.point(lp, true);
                const b = bar.state.at(p.x, p.y) orelse return 0;
                bar.state.down = b;
                bar.state.hot = b;
                _ = w.SetCapture(hwnd);
                bar.paint(win);
                return 0;
            },
            w.WM_CANCELMODE, w.WM_CAPTURECHANGED => {
                if (bar.state.down != null) {
                    bar.state.down = null;
                    bar.state.hot = null;
                    bar.paint(win);
                }
            },
            w.WM_LBUTTONUP, chrome.WM_NCLBUTTONUP => {
                const b = bar.state.down orelse return 0;
                const p = bar.point(lp, msg == chrome.WM_NCLBUTTONUP);
                bar.state.down = null;
                bar.state.hot = bar.state.at(p.x, p.y);
                if (w.GetCapture() == hwnd) _ = w.ReleaseCapture();
                bar.paint(win);
                if (bar.state.hot == b) switch (b) {
                    .minimize => _ = w.SendMessageW(win.hwnd.?, wm_syscommand, 0xf020, 0),
                    .maximize => _ = w.SendMessageW(win.hwnd.?, wm_syscommand, if (win.isMaximized()) 0xf120 else 0xf030, 0),
                    // Native buttons use `requestClose` so the surface is not
                    // freed under this WndProc. A page has no surface: `close`
                    // posts `WM_CLOSE` and returns before the window goes.
                    .close => if (win.surface) |s| s.ctx.requestClose() else win.close(),
                };
                return 0;
            },
            else => {},
        }
        return w.DefWindowProcW(hwnd, msg, wp, lp);
    }
};

// The creation script covers first paint. DOM ready resyncs a navigation after a
// change to the buttons, and a live page gets each change directly.
fn insetScript(win: *Window, buf: []u8) []const u8 {
    const room = if (win.caption != null) insets(win) else ui.Edges{};
    return std.fmt.bufPrint(buf,
        \\(()=>{{if(window!==top)return;const apply=()=>{{const s=document.documentElement.style;
        \\s.setProperty('--nanoui-titlebar-left','0px');
        \\s.setProperty('--nanoui-titlebar-right','{d}px');
        \\s.setProperty('--nanoui-titlebar-height','{d}px')}};
        \\if(document.documentElement)apply();else document.addEventListener('DOMContentLoaded',apply,{{once:true}})}})()
    , .{ room.right, room.top }) catch unreachable;
}

pub fn installInsets(page: *Page) void {
    const win = page.queue.window;
    if (!chrome.chromeless(win)) return;
    var buf: [512]u8 = undefined;
    var wide: [512]u16 = undefined;
    _ = @import("webview2.zig").WebView.addScript(page.webview.?, w.wide(&wide, insetScript(win, &buf)), null);
}

pub fn sendInsets(page: *Page) void {
    const win = page.queue.window;
    if (!chrome.chromeless(win)) return;
    var buf: [512]u8 = undefined;
    page.runScript(insetScript(win, &buf));
}
