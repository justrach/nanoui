//! No HWNDs or WebView2 runtime: deliver real handler vtables against fake COM.
const std = @import("std");
const testing = std.testing;
const Page = @import("../page_webview2.zig").Page;
const target = @import("../page_webview2_target.zig");
const handlers = @import("../page_webview2_handlers.zig");
const page = @import("../page.zig");
const window = @import("window.zig");
const Window = window.Window;
const App = @import("app.zig").App;
const ipc = @import("../ipc.zig").ipc(Window, App);
const wv = @import("webview2.zig");
const dock = @import("../page_webview2_dock.zig");
const w = @import("win32.zig");
const Com = wv.Com;
const HRESULT = wv.HRESULT;
const gpa = testing.allocator;

const Host = struct {
    app: *App,
    win: *Window,

    fn init() !Host {
        const app = try gpa.create(App);
        errdefer gpa.destroy(app);
        app.* = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .options = .{ .quit_on_last_window_closed = false } };
        const win = try gpa.create(Window);
        errdefer gpa.destroy(win);
        win.* = .{ .app = app };
        try app.windows.append(gpa, win);
        return .{ .app = app, .win = win };
    }

    fn makePage(self: Host, docked: bool, parent: ?*anyopaque) !*Page {
        const p = try gpa.create(Page);
        errdefer gpa.destroy(p);
        const data_dir = try gpa.dupeSentinel(u16, &.{}, 0);
        errdefer gpa.free(data_dir);
        // These handles are inspected only, never passed to Win32.
        const handles = try target.Handles.init(@ptrFromInt(0x1000), parent);
        p.* = .{
            .queue = page.Queue(Window).init(self.win, .{}),
            .hwnd = handles.parent,
            .owner_hwnd = handles.owner,
            .target = try Page.Target.create(gpa, p),
            .data_dir = data_dir,
            .docked = docked,
        };
        errdefer p.destroy();
        if (docked) try self.win.docked.append(gpa, p) else self.win.page = p;
        return p;
    }
};

fn completion(h: *Com, err: HRESULT, result: ?*Com) HRESULT {
    return h.slot(*const fn (*Com, HRESULT, ?*Com) callconv(.winapi) HRESULT, 3)(h, err, result);
}

fn event(h: *Com, args: ?*Com) HRESULT {
    return h.slot(*const fn (*Com, ?*Com, ?*Com) callconv(.winapi) HRESULT, 3)(h, null, args);
}

const Fake = struct {
    com: Com = .{ .vtable = &vtable },
    refs: u32 = 1,
    closes: usize = 0,
    visible_calls: usize = 0,
    removals: usize = 0,
    view: ?*Com = null,
    registered: ?*Com = null,
    close_on_view: ?*App = null,
    close_on_background: ?*App = null,
    background: ?dock.Color = null,
    close_on_register: ?*App = null,
    caption_script: [512]u8 = undefined,
    caption_len: usize = 0,

    const vtable = table();
    fn table() [58]*const anyopaque {
        var t: [58]*const anyopaque = @splat(&unexpected);
        t[1] = &addRef;
        t[2] = &release;
        t[3] = &settings;
        t[4] = &visible;
        t[6] = &bounds;
        t[24] = &close;
        t[25] = &webView;
        t[27] = &script;
        t[29] = &script;
        t[55] = &register;
        t[56] = &remove;
        t[35] = &remove;
        t[57] = &filter;
        return t;
    }
    fn self(c: *Com) *Fake {
        return @fieldParentPtr("com", c);
    }
    fn script(c: *Com, js: [*:0]const u16, _: ?*Com) callconv(.winapi) HRESULT {
        const f = self(c);
        f.caption_len = std.unicode.utf16LeToUtf8(&f.caption_script, std.mem.span(js)) catch return -1;
        return wv.S_OK;
    }
    fn unexpected() callconv(.winapi) void {
        @panic("unexpected COM call after cancellation");
    }
    fn addRef(c: *Com) callconv(.winapi) u32 {
        self(c).refs += 1;
        return self(c).refs;
    }
    fn release(c: *Com) callconv(.winapi) u32 {
        self(c).refs -= 1;
        return self(c).refs;
    }
    fn close(c: *Com) callconv(.winapi) HRESULT {
        self(c).closes += 1;
        return wv.S_OK;
    }
    fn visible(c: *Com, _: i32) callconv(.winapi) HRESULT {
        self(c).visible_calls += 1;
        return wv.S_OK;
    }
    fn bounds(_: *Com, _: wv.Rect) callconv(.winapi) HRESULT {
        return wv.S_OK;
    }
    fn webView(c: *Com, out: *?*Com) callconv(.winapi) HRESULT {
        const f = self(c);
        out.* = f.view;
        if (out.*) |v| _ = v.addRef();
        if (f.close_on_view) |app| {
            f.close_on_view = null;
            app.destroy();
        }
        return wv.S_OK;
    }
    fn settings(_: *Com, out: *?*Com) callconv(.winapi) HRESULT {
        out.* = null;
        return wv.S_OK;
    }
    fn controller2(c: *Com, iid: *const wv.Guid, out: *?*anyopaque) callconv(.winapi) HRESULT {
        if (!std.meta.eql(dock.iid_controller2, iid.*)) return -1;
        _ = c.addRef();
        out.* = c;
        return wv.S_OK;
    }
    fn setBackground(c: *Com, color: dock.Color) callconv(.winapi) HRESULT {
        const f = self(c);
        f.background = color;
        if (f.close_on_background) |app| app.destroy();
        return wv.S_OK;
    }
    fn filter(_: *Com, _: [*:0]const u16, _: u32) callconv(.winapi) HRESULT {
        return wv.S_OK;
    }
    fn register(c: *Com, h: *Com, token: ?*i64) callconv(.winapi) HRESULT {
        const f = self(c);
        _ = h.addRef();
        f.registered = h;
        if (f.close_on_register) |app| {
            f.close_on_register = null;
            app.destroy();
        }
        // The token can arrive after a nested callback destroyed the page.
        if (token) |t| t.* = 1;
        return wv.S_OK;
    }
    fn remove(c: *Com, _: i64) callconv(.winapi) HRESULT {
        const f = self(c);
        f.removals += 1;
        if (f.registered) |h| {
            f.registered = null;
            // Deliver once more during teardown, before releasing it.
            _ = event(h, @ptrFromInt(0x10));
            h.release();
        }
        return wv.S_OK;
    }
};

test "WebView2: pending environment completion after page/window/app destruction" {
    const host = try Host.init();
    const p = try host.makePage(false, null);
    const h = try p.makeHandler(handlers.EnvCreated);
    defer h.release();
    const lifetime = p.target;
    host.app.destroy();
    try testing.expect(lifetime.page == null);
    try testing.expectEqual(@as(usize, 1), lifetime.refs);
    var env: Fake = .{};
    try testing.expectEqual(wv.S_OK, completion(h, 0, &env.com));
    try testing.expectEqual(wv.S_OK, completion(h, -1, null));
    try testing.expectEqual(@as(u32, 1), env.refs);
    try testing.expectEqual(@as(usize, 0), env.closes);
}

test "WebView2: pending controller closes its borrowed result after destruction" {
    const host = try Host.init();
    const p = try host.makePage(true, null);
    var env: Fake = .{};
    _ = env.com.addRef();
    p.environment = &env.com;
    const h = try p.makeHandler(handlers.CtlCreated);
    defer h.release();
    const lifetime = p.target;
    host.app.destroy();
    try testing.expect(lifetime.page == null);
    try testing.expectEqual(@as(u32, 1), env.refs);
    var ctl: Fake = .{};
    try testing.expectEqual(wv.S_OK, completion(h, 0, &ctl.com));
    try testing.expectEqual(wv.S_OK, completion(h, -1, null));
    try testing.expectEqual(@as(usize, 1), ctl.closes);
    try testing.expectEqual(@as(u32, 1), ctl.refs);
}

test "WebView2: script and all registered events ignore late poisoned arguments" {
    const host = try Host.init();
    const p = try host.makePage(true, null);
    const script = try p.makeHandler(handlers.ScriptDone);
    defer script.release();
    const events = [_]*Com{
        try p.makeHandler(handlers.NavigationCompleted),
        try p.makeHandler(handlers.MessageReceived),
        try p.makeHandler(handlers.ResourceRequested),
    };
    defer for (events) |h| h.release();
    host.app.destroy();
    try testing.expectEqual(wv.S_OK, completion(script, 0, @ptrFromInt(0x10)));
    for (events) |h| try testing.expectEqual(wv.S_OK, event(h, @ptrFromInt(0x10)));
}

test "WebView2: reentrant close while getting the controller's view stops setup" {
    const host = try Host.init();
    const p = try host.makePage(true, null);
    const h = try p.makeHandler(handlers.CtlCreated);
    defer h.release();
    var view: Fake = .{};
    var ctl: Fake = .{ .view = &view.com, .close_on_view = host.app };
    try testing.expectEqual(wv.S_OK, completion(h, 0, &ctl.com));
    try testing.expectEqual(@as(usize, 0), ctl.visible_calls);
    try testing.expectEqual(@as(usize, 1), ctl.closes);
    try testing.expectEqual(@as(u32, 1), ctl.refs);
    try testing.expectEqual(@as(u32, 1), view.refs);
}

test "Backdrop: WebView2 sets a transparent base on main and docked pages before showing them" {
    var table = Fake.table();
    table[0] = &Fake.controller2;
    table[27] = &Fake.setBackground;
    for ([_]bool{ false, true }) |docked| {
        const host = try Host.init();
        const p = try host.makePage(docked, null);
        p.queue.options.transparent = true;
        // A docked page lies over native UI, with a material or without.
        if (!docked) host.win.backdrop = .mica;
        const h = try p.makeHandler(handlers.CtlCreated);
        defer h.release();
        var view: Fake = .{};
        // Close during the setter, before either kind of page can use a HWND.
        var ctl: Fake = .{ .com = .{ .vtable = &table }, .view = &view.com, .close_on_background = host.app };
        try testing.expectEqual(wv.S_OK, completion(h, 0, &ctl.com));
        try testing.expectEqual(dock.Color{ .a = 0, .r = 0, .g = 0, .b = 0 }, ctl.background.?);
        try testing.expectEqual(0, ctl.visible_calls);
        try testing.expectEqual(1, ctl.refs);
        try testing.expectEqual(1, view.refs);
    }
}

test "Backdrop: a page that fills its window is see-through only over a material" {
    const Theme = @import("../ui/theme.zig").Theme;
    var table = Fake.table();
    table[0] = &Fake.controller2;
    table[27] = &Fake.setBackground;
    const host = try Host.init();
    const win = host.win;
    const p = try host.makePage(false, null);
    var ctl: Fake = .{ .com = .{ .vtable = &table } };
    p.controller = &ctl.com;
    _ = ctl.com.addRef();
    defer testing.expectEqual(1, ctl.refs) catch @panic("the page kept its controller");
    defer host.app.destroy();

    // A page that isn't transparent keeps WebView2's own background.
    win.setTheme(Theme.dark_theme);
    try testing.expect(ctl.background == null);
    p.queue.options.transparent = true;
    var other = Theme.dark_theme;
    other.background = .{ .r = 1, .g = 0, .b = 0.2 };
    // As dark, and another colour: the page follows it.
    win.setTheme(other);
    const solid: dock.Color = .{ .a = 255, .r = 255, .g = 0, .b = 51 };
    try testing.expectEqual(solid, ctl.background.?);

    win.composition = true;
    const clear: dock.Color = .{ .a = 0, .r = 0, .g = 0, .b = 0 };
    for (0..2) |_| {
        win.setBackdrop(.auto, .{});
        try testing.expectEqual(if (@import("backdrop.zig").supported(.auto)) clear else solid, ctl.background.?);
        // Another system's material is none here.
        win.setBackdrop(.vibrancy, .{});
        try testing.expectEqual(solid, ctl.background.?);
    }
}

test "Backdrop: a window that closes while its page's background changes isn't used after it" {
    var table = Fake.table();
    table[0] = &Fake.controller2;
    table[27] = &Fake.setBackground;
    const host = try Host.init();
    const win = host.win;
    const p = try host.makePage(false, null);
    p.queue.options.transparent = true;
    win.composition = true;
    win.backdrop = .mica;
    var ctl: Fake = .{ .com = .{ .vtable = &table }, .close_on_background = host.app };
    p.controller = &ctl.com;
    _ = ctl.com.addRef();
    // The testing allocator faults on a window read after it is freed.
    win.setBackdrop(.none, .{});
    try testing.expect(ctl.background != null);
    try testing.expectEqual(1, ctl.refs);
}

test "WebView2: a registration completed after reentrant close is removed" {
    const host = try Host.init();
    const p = try host.makePage(true, null);
    const h = try p.makeHandler(handlers.CtlCreated);
    defer h.release();
    var view: Fake = .{ .close_on_register = host.app };
    var ctl: Fake = .{ .view = &view.com };
    try testing.expectEqual(wv.S_OK, completion(h, 0, &ctl.com));
    try testing.expectEqual(@as(usize, 1), view.removals);
    try testing.expect(view.registered == null);
    try testing.expectEqual(@as(u32, 1), ctl.refs);
    try testing.expectEqual(@as(u32, 1), view.refs);
}

extern "ole32" fn CoTaskMemAlloc(size: usize) callconv(.winapi) ?*anyopaque;

const Message = struct {
    com: Com = .{ .vtable = &vtable },
    close_on_source: ?*App = null,
    const vtable: [5]*const anyopaque = .{ &Fake.unexpected, &Fake.unexpected, &Fake.unexpected, &source, &json };

    fn json(_: *Com, out: *wv.PWSTR) callconv(.winapi) HRESULT {
        const text = wv.utf8LitZ("{\"t\":\"call\",\"id\":1,\"m\":\"Closing.close\",\"a\":[]}");
        const len = std.mem.span(text).len;
        const bytes = (len + 1) * @sizeOf(u16);
        const mem = CoTaskMemAlloc(bytes) orelse return -1;
        const wide: [*]u16 = @ptrCast(@alignCast(mem));
        @memcpy(wide[0 .. len + 1], text[0 .. len + 1]);
        out.* = @ptrCast(wide);
        return wv.S_OK;
    }
    fn source(c: *Com, out: *wv.PWSTR) callconv(.winapi) HRESULT {
        const m: *Message = @fieldParentPtr("com", c);
        out.* = null;
        if (m.close_on_source) |app| {
            m.close_on_source = null;
            app.destroy();
        }
        return wv.S_OK;
    }
};

const Closing = struct {
    called: bool = false,
    handler: *Com,

    pub fn close(self: *Closing, call: *ipc.Call) void {
        self.called = true;
        const p: *Page = @ptrCast(@alignCast(call.page.?));
        // Nested IPC resets its boolean dispatch flag before the outer call
        // finishes. The handler's stack pin must still protect this page.
        ipc.handlePageMessage(call.window, p, "{\"t\":\"log\"}", "", true);
        call.window.app.destroy();
        // The App and Window are gone, even though the outer call is live.
        _ = event(self.handler, @ptrFromInt(0x10));
    }
};

test "WebView2: nested IPC destroys the app and releases the executing handler" {
    const host = try Host.init();
    const p = try host.makePage(true, null);
    const h = try p.makeHandler(handlers.MessageReceived);
    var closing: Closing = .{ .handler = h };
    try host.app.bind(&closing);
    var view: Fake = .{ .registered = h };
    // Transfer the maker's handler reference and a view reference to Page.
    p.webview = &view.com;
    _ = view.com.addRef();
    p.token_message = 1;
    var args: Message = .{};
    try testing.expectEqual(wv.S_OK, event(h, &args.com));
    // Do not touch h: unregistering released its last reference on return.
    try testing.expect(closing.called);
    try testing.expectEqual(@as(usize, 1), view.removals);
    try testing.expectEqual(@as(u32, 1), view.refs);
    try testing.expect(view.registered == null);
}

test "WebView2: close while reading message source never dispatches into a freed app" {
    const host = try Host.init();
    const p = try host.makePage(true, null);
    const h = try p.makeHandler(handlers.MessageReceived);
    defer h.release();
    var args: Message = .{ .close_on_source = host.app };
    try testing.expectEqual(wv.S_OK, event(h, &args.com));
}

test "WebView2: destroying the main page detaches its route before the window closes" {
    const host = try Host.init();
    defer host.app.destroy();
    const p = try host.makePage(false, null);
    const id = p.target.id;
    p.destroy();
    try testing.expect(host.win.page == null);
    try testing.expect(host.win.pageFor(id) == null);
    const replacement = try host.makePage(false, null);
    try testing.expect(host.win.pageFor(id) == null);
    try testing.expectEqual(replacement, host.win.pageFor(replacement.target.id).?);
}

const Post = struct {
    var hwnd: ?w.HWND = null;
    var id: usize = 0;
    var kind: u32 = 0;
    fn send(h: w.HWND, msg: u32, wp: w.WPARAM, _: w.LPARAM) callconv(.winapi) w.BOOL {
        hwnd = h;
        id = wp;
        kind = msg;
        return 1;
    }
};

test "WebView2: custom parent keeps internal messages on the owner and drops stale ids" {
    const host = try Host.init();
    defer host.app.destroy();
    const p = try host.makePage(true, @ptrFromInt(0x2000));
    try testing.expect(p.hwnd != p.owner_hwnd);
    const old_id = p.target.id;
    for ([_]u32{ window.WM_NANOUI_FLUSH, window.WM_NANOUI_CONTROLLER }) |kind| {
        target.post(p, kind, Post.send);
        try testing.expectEqual(@as(?w.HWND, p.owner_hwnd), Post.hwnd);
        try testing.expectEqual(kind, Post.kind);
        try testing.expectEqual(old_id, Post.id);
        try testing.expectEqual(p, host.win.pageFor(Post.id).?);
    }
    p.destroy();
    try testing.expect(host.win.pageFor(old_id) == null);
    const replacement = try host.makePage(true, null);
    try testing.expect(replacement.target.id != old_id);
    try testing.expect(host.win.pageFor(old_id) == null);
    try testing.expect(host.win.pageFor(0) == null);
    try testing.expectEqual(replacement, host.win.pageFor(replacement.target.id).?);
    try testing.expectEqual(replacement.owner_hwnd, replacement.hwnd);
}

test "WebView2 caption overlay publishes CSS room at document start and clears it in full screen" {
    const host = try Host.init();
    defer host.app.destroy();
    const p = try host.makePage(false, null);
    var view: Fake = .{};
    p.webview = &view.com;
    host.win.title_bar = .hidden;
    host.win.caption = .{ .hwnd = @ptrFromInt(0x2000) };
    defer host.win.caption = null;
    const caption = @import("caption.zig");
    caption.installInsets(p);
    try testing.expect(std.mem.indexOf(u8, view.caption_script[0..view.caption_len], "titlebar-right','138px'") != null);
    try testing.expect(std.mem.indexOf(u8, view.caption_script[0..view.caption_len], "titlebar-height','32px'") != null);
    host.win.resizable = false;
    caption.sendInsets(p);
    try testing.expect(std.mem.indexOf(u8, view.caption_script[0..view.caption_len], "titlebar-right','92px'") != null);
    host.win.full_screen = true;
    caption.sendInsets(p);
    try testing.expect(std.mem.indexOf(u8, view.caption_script[0..view.caption_len], "titlebar-right','0px'") != null);
    host.win.full_screen = false;
    host.win.caption = null;
    caption.installInsets(p);
    try testing.expect(std.mem.indexOf(u8, view.caption_script[0..view.caption_len], "titlebar-height','0px'") != null);
}
