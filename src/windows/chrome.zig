//! A window whose title bar the app draws (`TitleBar.hidden`): the view
//! reaches the window's top edge, and the system still owns everything a
//! frame does — the caption's drag, double-click, the window's shadow,
//! Windows 11's rounded corners and its snap layouts.
//!
//! What keeps those alive is the hit test, not the style. `WM_NCHITTEST`
//! answers `HTCAPTION` for the view's `window_drag` boxes and the empty band,
//! and `HTMAXBUTTON` for its maximize button. `HTCAPTION` is the whole
//! reason a captionless window still drags, still maximises on a
//! double-click, and still snaps to half a screen when dragged to an edge:
//! DefWindowProc runs the system move loop for it. `HTMAXBUTTON` is what
//! leaves the Win11 snap-layout flyout on the maximize button. Neither
//! depends on `WS_CAPTION` existing — which matters, because for a backdrop
//! window it does not (below).
//!
//! Two styles reach here, and they differ in one thing: whether the system
//! owns a caption at all.
//!
//! * An ordinary chromeless window keeps `WS_OVERLAPPEDWINDOW` (its resize
//!   frame, its verbs and the DWM's border and shadow come with it).
//!   `WM_NCCALCSIZE` gives the top band — caption and top frame — to the
//!   client, keeping the other three borders at the system's own metrics, so
//!   DefWindowProc still answers their resize grips.
//! * A window with a backdrop (`Options.backdrop`) is made as
//!   `WS_POPUP | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_SYSMENU`
//!   instead (`baseStyle`). It must never ask for `WS_CAPTION`:
//!   `WS_OVERLAPPEDWINDOW` implies it, the Window Styles docs say a style
//!   cannot be changed after creation, and a caption would leave the DWM
//!   painting its own buttons over the app's band. Its `WM_NCCALCSIZE`
//!   returns the whole window as the client, so the material is not left
//!   showing as a translucent rim around the content.
//!   Having no system frame, it answers all four resize edges itself
//!   (`Probe.all_edges` in `hitCode`): DefWindowProc cannot, since there is
//!   no frame for it to name.
//!
//! `WM_NCHITTEST` hands the reclaimed band's grips back, names
//! the view's `window_drag` boxes the caption and its maximize button
//! (`Style.window_maximize`) HTMAXBUTTON. That last answer diverts the
//! pointer over the button into non-client messages, which are projected
//! back onto the view as ordinary mouse input, so the button still hovers
//! and clicks like its neighbours. A middle press over the caption or the
//! button is the view's too, as on the Mac: the system does nothing with
//! it, and the view takes the capture, so its moves and release come as
//! client messages.
//!
//! The frame is never extended into the client (`DwmExtendFrameIntoClientArea`):
//! that call re-establishes the DWM's frame over the client area — caption
//! buttons and all — and per the `WM_NCCALCSIZE` docs, returning 0 "does not
//! affect frames that are extended into the client area". A backdrop window
//! would then show two sets of caption buttons.
//!
//! `WM_NCACTIVATE` is told not to repaint, or the inactive caption lands on
//! the view's top rows. `WM_NCPAINT` is left to DefWindowProc: answering it
//! turns the DWM's non-client rendering off, and then nothing paints the side
//! and bottom borders, which show white instead of the DWM's invisible resize
//! frame.
const std = @import("std");
const w = @import("win32.zig");
const Window = @import("window.zig").Window;
const page_dock = @import("../page_webview2_dock.zig");

pub const WM_NCCALCSIZE: u32 = 0x0083;
pub const WM_NCHITTEST: u32 = 0x0084;
pub const WM_NCACTIVATE: u32 = 0x0086;
pub const WM_NCMOUSEMOVE: u32 = 0x00A0;
pub const WM_NCLBUTTONDOWN: u32 = 0x00A1;
pub const WM_NCLBUTTONUP: u32 = 0x00A2;
pub const WM_NCLBUTTONDBLCLK: u32 = 0x00A3;
pub const WM_NCMBUTTONDOWN: u32 = 0x00A7;
pub const WM_NCMBUTTONUP: u32 = 0x00A8;
pub const WM_NCMBUTTONDBLCLK: u32 = 0x00A9;
pub const WM_NCMOUSELEAVE: u32 = 0x02A2;

pub const HTCLIENT: u32 = 1;
pub const HTCAPTION: u32 = 2;
pub const HTMAXBUTTON: u32 = 9;
pub const HTLEFT: u32 = 10;
pub const HTRIGHT: u32 = 11;
pub const HTTOP: u32 = 12;
pub const HTTOPLEFT: u32 = 13;
pub const HTTOPRIGHT: u32 = 14;
pub const HTBOTTOM: u32 = 15;
pub const HTBOTTOMLEFT: u32 = 16;
pub const HTBOTTOMRIGHT: u32 = 17;

const SM_CXSIZEFRAME: i32 = 32;
const SM_CYSIZEFRAME: i32 = 33;
const SM_CXPADDEDBORDER: i32 = 92;
const TME_LEAVE: u32 = 0x2;
const TME_NONCLIENT: u32 = 0x10;
const DWMWA_WINDOW_CORNER_PREFERENCE: u32 = 33;
const DWMWCP_ROUND: u32 = 2;

pub const NCCALCSIZE_PARAMS = extern struct { rgrc: [3]w.RECT, pos: ?*anyopaque };

extern "user32" fn GetSystemMetricsForDpi(index: i32, dpi: u32) callconv(.winapi) i32;
extern "dwmapi" fn DwmSetWindowAttribute(hwnd: w.HWND, attr: u32, value: *const anyopaque, size: u32) callconv(.winapi) i32;

/// The title bar's height a view under a hidden one starts with on
/// Windows: the system caption's (the real app's `window_chrome_height`).
pub const title_bar_height: f32 = 32;

/// Whether the window is maximised, so a caption button can show restore.
pub fn maximized(win: *const Window) bool {
    const h = win.hwnd orelse return false;
    return w.IsZoomed(h) != 0;
}

/// The style a window is created with. A backdrop window is a `WS_POPUP`
/// carrying the frame's verbs and resize border: `WS_CAPTION` is implied by
/// `WS_OVERLAPPEDWINDOW`, cannot be removed after creation (the Window
/// Styles docs say so), and the DWM would then paint its caption buttons over
/// the app's band.
///
/// `WS_SYSMENU` is asked for without a `WS_CAPTION`, which the Window Styles
/// docs describe as a "must" the other way round. The style is what gives the
/// window Alt+F4 and its system menu, and a captionless window has no title
/// bar for that menu to hang from — so in practice the pair is a no-op on the
/// menu and keeps the close verb. Borderless windows everywhere are built this
/// way; it is the one place this style set is narrower than the documentation.
pub fn baseStyle(decorations: bool, title_bar: @import("../window_types.zig").TitleBar, b: @import("../window_types.zig").Backdrop) u32 {
    if (!decorations) return w.WS_POPUP;
    // A material only takes the caption away when the app draws the title bar
    // itself. With `TitleBar.default` the system keeps its caption and the DWM
    // draws the material behind it: Microsoft's own Win32 Mica sample does
    // exactly that, and it is the only combination that keeps the system menu,
    // the shadow and the caption buttons the system already draws.
    if (title_bar == .hidden and @import("backdrop.zig").effective(b).isMaterial())
        return w.WS_POPUP | w.WS_THICKFRAME | w.WS_MINIMIZEBOX | w.WS_MAXIMIZEBOX | w.WS_SYSMENU;
    return w.WS_OVERLAPPEDWINDOW;
}

/// Whether the window was made without `WS_CAPTION` — the style, not the
/// material: a window keeps the style it was created with for its whole life.
pub fn hasNoCaption(hwnd: w.HWND) bool {
    return styleOf(hwnd) & w.WS_CAPTION == 0;
}

fn styleOf(hwnd: w.HWND) u32 {
    return @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(hwnd, w.GWL_STYLE))));
}

/// Whether the window's borders can size it now.
pub fn sizable(hwnd: w.HWND) bool {
    return styleOf(hwnd) & w.WS_THICKFRAME != 0 and w.IsZoomed(hwnd) == 0;
}

/// Whether `win` draws its own title bar here: a window with decorations
/// that asked for `TitleBar.hidden`. A backdrop window qualifies too, since
/// `baseStyle` gives it no `WS_CAPTION` to draw one.
pub fn chromeless(win: *const Window) bool {
    // `baseStyle` takes the caption away for a material only when the app
    // asked to draw the bar itself, so `TitleBar.hidden` is the whole rule: a
    // material window with the system caption keeps `WS_OVERLAPPEDWINDOW`, and
    // its frame handling is the system's.
    return win.decorations and win.title_bar == .hidden;
}

/// How a window presents, as the extended style says it: a material presents
/// through DirectComposition and has no redirection surface, so it takes
/// `WS_EX_NOREDIRECTIONBITMAP`; anything translucent presents through
/// `UpdateLayeredWindow`, which needs `WS_EX_LAYERED`. The two are exclusive --
/// a layered window's GDI surface is exactly what a composition window does
/// not have.
///
/// Applied once, when the window is created, and never again: `setBackdrop`
/// changes the material, and the material is not what the style says. What the
/// style says is how the window presents, which `Window.composition` records
/// so nothing has to ask the platform what it already decided.
pub fn backdropExStyle(ex: u32, material: bool, translucent: bool) u32 {
    var out = ex & ~@as(u32, w.WS_EX_NOREDIRECTIONBITMAP | w.WS_EX_LAYERED);
    if (material) out |= w.WS_EX_NOREDIRECTIONBITMAP else if (translucent) out |= w.WS_EX_LAYERED;
    return out;
}

/// The frame's thickness at the top, in pixels at `dpi`: what a maximized
/// window's outer rect overhangs the monitor by, and the reclaimed band's
/// resize grip.
pub fn frameTop(dpi: u32) i32 {
    const d = if (dpi > 0) dpi else 96;
    return GetSystemMetricsForDpi(SM_CYSIZEFRAME, d) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, d);
}

/// The diagonal grips' reach along the top: the side frame's width.
fn cornerWidth(dpi: u32) i32 {
    const d = if (dpi > 0) dpi else 96;
    return GetSystemMetricsForDpi(SM_CXSIZEFRAME, d) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, d);
}

/// A border laid over a page (`page_edges.zig`), in pixels at `dpi`: the side
/// frame without its padding, which leaves the page most of its scroll bar.
pub fn edgeWidth(dpi: u32) i32 {
    return GetSystemMetricsForDpi(SM_CXSIZEFRAME, if (dpi > 0) dpi else 96);
}

/// The client's top once DefWindowProc has taken its borders: back at the
/// window's own top, except that a maximized window's rect overhangs the
/// monitor by one frame thickness, which would push the view's first rows
/// off the screen.
pub fn reclaimedTop(original_top: i32, zoomed: bool, frame_top: i32) i32 {
    return if (zoomed) original_top + frame_top else original_top;
}

/// What the view's part of the window is to the system, at a client point
/// (pixels): the reclaimed band's resize grips first (an app caption that
/// starts at the top overlaps them, and a window that cannot be resized
/// from its top is the worse failure), then what the view says is there.
pub const Probe = struct {
    x: i32,
    y: i32,
    client_width: i32,
    resizable: bool,
    zoomed: bool,
    maximizable: bool,
    frame_top: i32,
    corner: i32,
    part: @import("../ui/context_hooks.zig").FramePart,
    /// The client's height, for the bottom edge.
    client_height: i32 = 0,
    /// The app owns all four edges (a backdrop window, whose client is the
    /// whole window), so `WM_NCHITTEST` answers every border itself.
    all_edges: bool = false,
};

pub fn hitCode(p: Probe) u32 {
    if (p.resizable and !p.zoomed) {
        const top = p.y >= 0 and p.y < p.frame_top;
        // The top band is the app's on every chromeless window, so its grips
        // are answered from it alone. The other three edges belong to the app
        // only when the window has no system frame at all (`all_edges`).
        if (top) {
            if (p.x < p.corner) return HTTOPLEFT;
            if (p.x >= p.client_width - p.corner) return HTTOPRIGHT;
            return HTTOP;
        }
        if (p.all_edges) {
            const bottom = p.y < p.client_height and p.y >= p.client_height - p.corner;
            const left = p.x < p.corner;
            const right = p.x >= p.client_width - p.corner;
            if (bottom and left) return HTBOTTOMLEFT;
            if (bottom and right) return HTBOTTOMRIGHT;
            if (bottom) return HTBOTTOM;
            if (left) return HTLEFT;
            if (right) return HTRIGHT;
        }
    }
    return switch (p.part) {
        .maximize => if (p.maximizable) HTMAXBUTTON else HTCLIENT,
        .caption => HTCAPTION,
        .client => HTCLIENT,
    };
}

/// Made chromeless: Windows 11's rounded corners, and the frame worked out
/// again, so the first `WM_NCCALCSIZE` reclaims the band.
pub fn apply(hwnd: w.HWND) void {
    const round: u32 = DWMWCP_ROUND;
    _ = DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &round, 4);
    _ = w.SetWindowPos(hwnd, null, 0, 0, 0, 0, w.SWP_NOMOVE | w.SWP_NOSIZE | w.SWP_NOZORDER | w.SWP_NOACTIVATE | w.SWP_FRAMECHANGED);
}

/// The window's backdrop, as the DWM draws it: the material and its tint
/// (`backdrop.zig`). Called once the window exists, and again whenever the
/// theme changes, since the DWM tints a backdrop from the theme.
pub fn applyBackdrop(win: *const Window) void {
    const h = win.hwnd orelse return;
    @import("backdrop.zig").apply(h, win.backdrop);
}

/// The outer size whose client is `cw` × `ch` pixels once the band is
/// reclaimed: the side and bottom borders the style gives, no top. Without a
/// caption there are none: the client is the window (`WM_NCCALCSIZE` below).
pub fn outerSize(style: u32, cw: i32, ch: i32) [2]i32 {
    if (style & w.WS_CAPTION == 0) return .{ cw, ch };
    var r: w.RECT = .{ .right = cw, .bottom = ch };
    _ = w.AdjustWindowRectEx(&r, style, 0, 0);
    return .{ r.right - r.left, r.bottom };
}

/// Switches the window's backdrop, live: the material the DWM draws behind
/// the client area, and the tint over it (`backdrop.zig`). `.none` takes it
/// away. Nothing is remade: the material is the DWM's and the clear colour
/// is the frame's, so the next frame is the whole change.
pub fn setBackdrop(win: *Window, b: @import("../window_types.zig").Backdrop, tint: @import("../window_types.zig").BackdropTint) void {
    // Only the DWM's layer changes. How the window *presents* was decided once,
    // when it was made, and stays: `WS_EX_NOREDIRECTIONBITMAP` makes the DWM
    // allocate no redirection surface at creation, and it does not undo that
    // when the style is cleared afterwards — nor redo it when the style is set
    // again. So a window that gave the style up never got its composition
    // visual back, and a material switched off and on stayed off for good.
    //
    // The fix is not to reorder that: it is to never ask for it. A window made
    // to present through DirectComposition keeps doing so for its whole life;
    // without a material its frames are simply cleared opaque instead of
    // transparent, which is what `.none` means. Nothing is released, nothing
    // is remade, and there is no state left to get wrong.
    if (!win.composition) return;
    const backdrop = @import("backdrop.zig");
    const previous = win.backdrop;
    win.backdrop = backdrop.effective(b);
    const tint_changed = win.backdrop.isMaterial() and win.backdrop_tint.opacity != tint.opacity;
    win.backdrop_tint = tint;
    // Tabbed and Mica Alt name the same DWM material.
    const changed = backdrop.dwmSystemBackdropType(previous) != backdrop.dwmSystemBackdropType(win.backdrop);
    if (!changed and !tint_changed) return;
    if (changed) applyBackdrop(win);
    // The root's own background follows the material: with one it is the tint
    // over the DWM's layer, without one the theme's. A window that is not
    // presenting through composition has no use for either — its frames are
    // opaque and the root paints the theme's background anyway.
    if (win.surface) |s| s.requestFrame();
    // A page is see-through only over a material. Last: a call into WebView2
    // can run messages, and one of them can close the window.
    if (changed) page_dock.refreshBackground(win);
}

/// The window procedure's part for a chromeless window; null for messages
/// it leaves to the rest.
pub fn handle(win: *Window, hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
    switch (msg) {
        WM_NCCALCSIZE => {
            if (wp == 0) return null;
            // A window made without `WS_CAPTION` has no frame to give back, so
            // the client is the whole window: answering 0 without
            // `DefWindowProc` leaves `rgrc[0]` exactly as it arrived — the
            // proposed window rect, which is the new one on a maximise — and
            // no `reclaimedTop`: that raises the top for a caption band this
            // window does not have.
            //
            // This asks the style, not the material. `baseStyle` decided the
            // style once, when the window was made: a window created with a
            // material and later switched to `.none` is still a captionless
            // `WS_POPUP`, so asking `isMaterial()` here would hand it a frame
            // it does not have — a black band at the top and a transparent
            // ring on the other three sides.
            if (hasNoCaption(hwnd)) return 0;
            const params: *NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lp)));
            const original_top = params.rgrc[0].top;
            const def = w.DefWindowProcW(hwnd, msg, wp, lp);
            if (def != 0) return def;
            params.rgrc[0].top = reclaimedTop(original_top, w.IsZoomed(hwnd) != 0, frameTop(w.GetDpiForWindow(hwnd)));
            return 0;
        },
        // lParam -1 is WM_NCACTIVATE's "do not repaint the non-client area".
        // WM_NCPAINT is left to DefWindowProc: see the top of this file.
        WM_NCACTIVATE => return w.DefWindowProcW(hwnd, msg, wp, -1),
        WM_NCHITTEST => {
            // The side and bottom borders are still the system's.
            const def = w.DefWindowProcW(hwnd, msg, wp, lp);
            if (def != HTCLIENT) return def;
            const mine = hitAt(win, hwnd, screenPoint(lp));
            // The DWM only gets a say where the shell cares about its answer:
            // the maximize button, whose hover is what raises the Win11 snap
            // flyout. Letting it answer everything would take the resize
            // edges away from `hitCode`, since a captionless window has no
            // frame for DefWindowProc to have answered them with.
            if (mine == HTMAXBUTTON) {
                var dwm_result: w.LRESULT = 0;
                if (w.DwmDefWindowProc(hwnd, msg, wp, lp, &dwm_result) != 0) return dwm_result;
            }
            return @intCast(mine);
        },
        WM_NCMOUSEMOVE, WM_NCLBUTTONDOWN, WM_NCLBUTTONDBLCLK, WM_NCLBUTTONUP => {
            if (wp != HTMAXBUTTON) return null;
            forward(win, hwnd, msg, lp);
            return 0;
        },
        // A middle press over a `window_drag` box or the empty band (the
        // caption) or the maximize button: the view's, as on the Mac.
        WM_NCMBUTTONDOWN, WM_NCMBUTTONDBLCLK, WM_NCMBUTTONUP => {
            if (wp != HTCAPTION and wp != HTMAXBUTTON) return null;
            forward(win, hwnd, msg, lp);
            return 0;
        },
        WM_NCMOUSELEAVE => {
            // The DWM keeps a hovered caption button lit until it is told the
            // pointer left; its docs pair this message with the hit test above.
            var dwm_result: w.LRESULT = 0;
            _ = w.DwmDefWindowProc(hwnd, msg, wp, lp, &dwm_result);
            if (win.max_hover) {
                win.max_hover = false;
                if (win.surface) |s| {
                    s.tracking = false;
                    _ = s.handle(hwnd, w.WM_MOUSELEAVE, 0, 0);
                }
            }
            return null;
        },
        else => return null,
    }
}

pub fn screenPoint(lp: w.LPARAM) w.POINT {
    return .{ .x = @as(i16, @truncate(lp)), .y = @as(i16, @truncate(lp >> 16)) };
}

/// The hit code at screen point `sp`, for the part DefWindowProc called
/// client.
pub fn hitAt(win: *Window, hwnd: w.HWND, sp: w.POINT) u32 {
    var p = sp;
    _ = w.ScreenToClient(hwnd, &p);
    var rect: w.RECT = .{};
    _ = w.GetClientRect(hwnd, &rect);
    const dpi = w.GetDpiForWindow(hwnd);
    const style = styleOf(hwnd);
    var part: @import("../ui/context_hooks.zig").FramePart = .client;
    if (win.surface) |s| {
        const pt: @import("../ui/types.zig").Point = .{ .x = @as(f32, @floatFromInt(p.x)) / s.scale, .y = @as(f32, @floatFromInt(p.y)) / s.scale };
        part = s.ctx.framePartAt(pt, true);
    }
    return hitCode(.{
        .x = p.x,
        .y = p.y,
        .client_width = rect.right - rect.left,
        .client_height = rect.bottom - rect.top,
        // The style again, not the material: a window that lost its material
        // is still captionless, so nothing else answers its edges either.
        .all_edges = hasNoCaption(hwnd),
        .resizable = style & w.WS_THICKFRAME != 0,
        .zoomed = w.IsZoomed(hwnd) != 0,
        .maximizable = style & w.WS_MAXIMIZEBOX != 0,
        .frame_top = frameTop(dpi),
        .corner = cornerWidth(dpi),
        .part = part,
    });
}

/// The buttons held as a message is handled (its MK_ flags, which a
/// non-client message's wParam does not carry).
fn heldFlags() w.WPARAM {
    var f: w.WPARAM = 0;
    // VK_LBUTTON, VK_RBUTTON, VK_MBUTTON: the high bit is "down".
    if (w.GetKeyState(0x01) < 0) f |= w.MK_LBUTTON;
    if (w.GetKeyState(0x02) < 0) f |= w.MK_RBUTTON;
    if (w.GetKeyState(0x04) < 0) f |= w.MK_MBUTTON;
    return f;
}

/// The pointer over the maximize button (or a middle press over the
/// caption), as the view's own mouse input.
fn forward(win: *Window, hwnd: w.HWND, msg: u32, lp: w.LPARAM) void {
    const s = win.surface orelse return;
    var p = screenPoint(lp);
    _ = w.ScreenToClient(hwnd, &p);
    const client: w.LPARAM = @bitCast(@as(usize, @as(u16, @bitCast(@as(i16, @truncate(p.x))))) | (@as(usize, @as(u16, @bitCast(@as(i16, @truncate(p.y))))) << 16));
    if (msg == WM_NCMOUSEMOVE and !win.max_hover) {
        // The leave edge, once a hover: TME_NONCLIENT is what makes it a
        // WM_NCMOUSELEAVE.
        var t: w.TRACKMOUSEEVENT = .{ .dwFlags = TME_LEAVE | TME_NONCLIENT, .hwndTrack = hwnd };
        if (w.TrackMouseEvent(&t) != 0) win.max_hover = true;
    }
    // The client's own leave tracking would fire at once: the pointer is
    // outside the client as Windows counts it.
    s.tracking = true;
    // A press's own button is held as it arrives, a release's no longer.
    const held = heldFlags();
    const as: u32 = switch (msg) {
        WM_NCMOUSEMOVE => w.WM_MOUSEMOVE,
        WM_NCLBUTTONDOWN, WM_NCLBUTTONDBLCLK => w.WM_LBUTTONDOWN,
        WM_NCMBUTTONDOWN => w.WM_MBUTTONDOWN,
        WM_NCMBUTTONDBLCLK => w.WM_MBUTTONDBLCLK,
        WM_NCMBUTTONUP => w.WM_MBUTTONUP,
        else => w.WM_LBUTTONUP,
    };
    const flags: w.WPARAM = switch (as) {
        w.WM_LBUTTONDOWN => held | w.MK_LBUTTON,
        w.WM_MBUTTONDOWN, w.WM_MBUTTONDBLCLK => held | w.MK_MBUTTON,
        w.WM_LBUTTONUP => held & ~w.MK_LBUTTON,
        w.WM_MBUTTONUP => held & ~w.MK_MBUTTON,
        else => held,
    };
    _ = s.handle(hwnd, as, flags, client);
}

test "the reclaimed top: the window's own, a frame lower when maximized" {
    try std.testing.expectEqual(@as(i32, 100), reclaimedTop(100, false, 8));
    try std.testing.expectEqual(@as(i32, 108), reclaimedTop(100, true, 8));
}

test "the outer size adds the side and bottom borders, and none without a caption" {
    const framed = outerSize(w.WS_OVERLAPPEDWINDOW, 400, 300);
    try std.testing.expect(framed[0] > 400 and framed[1] > 300);
    // `baseStyle`'s for a material under a title bar the app draws.
    const bare = outerSize(w.WS_POPUP | w.WS_THICKFRAME | w.WS_MINIMIZEBOX | w.WS_MAXIMIZEBOX | w.WS_SYSMENU, 400, 300);
    try std.testing.expectEqual([2]i32{ 400, 300 }, bare);
}

test "hit codes: the top band's grips, then the caption and the maximize button" {
    var p: Probe = .{ .x = 300, .y = 2, .client_width = 800, .resizable = true, .zoomed = false, .maximizable = true, .frame_top = 8, .corner = 8, .part = .caption };
    try std.testing.expectEqual(HTTOP, hitCode(p));
    p.x = 3;
    try std.testing.expectEqual(HTTOPLEFT, hitCode(p));
    p.x = 795;
    try std.testing.expectEqual(HTTOPRIGHT, hitCode(p));
    // Below the band: what the view says.
    p.y = 20;
    try std.testing.expectEqual(HTCAPTION, hitCode(p));
    p.part = .maximize;
    try std.testing.expectEqual(HTMAXBUTTON, hitCode(p));
    p.maximizable = false;
    try std.testing.expectEqual(HTCLIENT, hitCode(p));
    p.part = .client;
    try std.testing.expectEqual(HTCLIENT, hitCode(p));
    // Maximized, or not resizable: no top grip, the caption reaches the top.
    p.y = 2;
    p.part = .caption;
    p.zoomed = true;
    try std.testing.expectEqual(HTCAPTION, hitCode(p));
    p.zoomed = false;
    p.resizable = false;
    try std.testing.expectEqual(HTCAPTION, hitCode(p));
}
