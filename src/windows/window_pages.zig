//! A window's pages: the one it shows and the ones docked in it. Apart from
//! `window.zig`, whose `Window` would otherwise carry them past the file
//! limit, and beside `window_place.zig` and `window_lights.zig` in the same
//! spirit: one concern per file.
const w = @import("win32.zig");
const Window = @import("window.zig").Window;
const page_edges = @import("page_edges.zig");
// Only `src/windows/` reaches this file, so only the WebView2 page exists here.
const Page = @import("../page_webview2.zig").Page;

/// The page a message is for, by the webview's id: the shown one or a docked
/// one. Null once the page is gone, so a message still in flight is dropped.
pub fn pageFor(win: *Window, wp: w.WPARAM) ?*Page {
    if (win.closed or wp == 0) return null;
    if (win.page) |p| if (p.target.id == wp and !p.queue.dead) return p;
    for (win.docked.items) |p| if (p.target.id == wp and !p.queue.dead) return p;
    return null;
}

/// Asks every page of the window to start, once the loop runs.
pub fn startPages(win: *Window) void {
    if (win.page) |p| p.start();
    for (win.docked.items) |p| p.start();
}

/// A page as a child window of the frame. It is `WS_CLIPCHILDREN` so the
/// frame's own painting leaves the page's pixels alone.
pub fn dockPage(win: *Window, options: @import("../window_types.zig").PageOptions) !*Page {
    const h = win.hwnd orelse return error.NoWindow;
    var o = options;
    if (o.parent == null) o.parent = @ptrCast(h);
    const style = w.GetWindowLongPtrW(h, w.GWL_STYLE);
    if (style & ws_clipchildren == 0) {
        _ = w.SetWindowLongPtrW(h, w.GWL_STYLE, style | ws_clipchildren);
        // A frame style is cached until the frame is worked out again.
        _ = w.SetWindowPos(h, null, 0, 0, 0, 0, w.SWP_NOMOVE | w.SWP_NOSIZE | w.SWP_NOZORDER | w.SWP_NOACTIVATE | w.SWP_FRAMECHANGED);
    }
    const p = try Page.create(win, o);
    errdefer p.destroy();
    try win.docked.append(win.app.gpa, p);
    page_edges.Edges.update(win);
    if (win.app.running) p.start();
    return p;
}

/// A docked page going away (`Page.destroy`): out of the list.
pub fn undock(win: *Window, p: *Page) void {
    for (win.docked.items, 0..) |item, i| if (item == p) {
        _ = win.docked.swapRemove(i);
        return;
    };
}

const ws_clipchildren: isize = 0x02000000;
