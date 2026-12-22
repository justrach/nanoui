//! Mock-COM: a FrameCreated subframe's web message is not a main-frame call.
const std = @import("std");
const testing = std.testing;
const wv = @import("webview2.zig");
const api = @import("webview2_frame.zig");
const frames = @import("../page_webview2_frames.zig");
const handlers = @import("../page_webview2_handlers.zig");
const Page = @import("../page_webview2.zig").Page;
const target = @import("../page_webview2_target.zig");
const page = @import("../page.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const ipc = @import("../ipc.zig").ipc(Window, App);
const Com = wv.Com;
const HRESULT = wv.HRESULT;
const gpa = testing.allocator;

extern "ole32" fn CoTaskMemAlloc(cb: usize) callconv(.winapi) ?*anyopaque;

fn unexpected() callconv(.winapi) void {
    @panic("unexpected COM slot call");
}

fn event(h: *Com, args: ?*Com) HRESULT {
    return h.slot(*const fn (*Com, ?*Com, ?*Com) callconv(.winapi) HRESULT, 3)(h, null, args);
}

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

    fn makePage(self: Host) !*Page {
        const p = try gpa.create(Page);
        errdefer gpa.destroy(p);
        const data_dir = try gpa.dupeSentinel(u16, &.{}, 0);
        errdefer gpa.free(data_dir);
        const handles = try target.Handles.init(@ptrFromInt(0x1000), null);
        p.* = .{
            .queue = page.Queue(Window).init(self.win, .{ .ipc_policy = .{ .main_frame_only = true } }),
            .hwnd = handles.parent,
            .owner_hwnd = handles.owner,
            .target = try Page.Target.create(gpa, p),
            .data_dir = data_dir,
        };
        self.win.page = p;
        return p;
    }
};

const FakeFrame = struct {
    com: Com = .{ .vtable = &vtable },
    refs: u32 = 1,
    msg: ?*Com = null,
    dest: ?*Com = null,
    const vtable = initTable();
    fn initTable() [24]*const anyopaque {
        var t: [24]*const anyopaque = @splat(&unexpected);
        t[0] = &query;
        t[1] = &addRef;
        t[2] = &release;
        t[8] = &addDestroyed;
        t[9] = &removeDestroyed;
        t[22] = &addMessage;
        t[23] = &removeMessage;
        return t;
    }
    fn self(c: *Com) *FakeFrame {
        return @fieldParentPtr("com", c);
    }
    fn query(c: *Com, iid: *const wv.Guid, out: *?*anyopaque) callconv(.winapi) HRESULT {
        _ = iid;
        _ = addRef(c);
        out.* = @ptrCast(c);
        return wv.S_OK;
    }
    fn addRef(c: *Com) callconv(.winapi) u32 {
        self(c).refs += 1;
        return self(c).refs;
    }
    fn release(c: *Com) callconv(.winapi) u32 {
        self(c).refs -= 1;
        return self(c).refs;
    }
    fn addMessage(c: *Com, h: *Com, token: *i64) callconv(.winapi) HRESULT {
        _ = h.addRef();
        self(c).msg = h;
        token.* = 1;
        return wv.S_OK;
    }
    fn removeMessage(c: *Com, _: i64) callconv(.winapi) HRESULT {
        if (self(c).msg) |h| {
            self(c).msg = null;
            h.release();
        }
        return wv.S_OK;
    }
    fn addDestroyed(c: *Com, h: *Com, token: *i64) callconv(.winapi) HRESULT {
        _ = h.addRef();
        self(c).dest = h;
        token.* = 2;
        return wv.S_OK;
    }
    fn removeDestroyed(c: *Com, _: i64) callconv(.winapi) HRESULT {
        if (self(c).dest) |h| {
            self(c).dest = null;
            h.release();
        }
        return wv.S_OK;
    }
};

const Created = struct {
    com: Com = .{ .vtable = &vtable },
    frame: *Com,
    const vtable: [4]*const anyopaque = .{ &unexpected, &unexpected, &unexpected, &getFrame };
    fn getFrame(c: *Com, out: *?*Com) callconv(.winapi) HRESULT {
        const s: *Created = @fieldParentPtr("com", c);
        out.* = s.frame;
        _ = s.frame.addRef();
        return wv.S_OK;
    }
};

const Message = struct {
    com: Com = .{ .vtable = &vtable },
    const vtable: [5]*const anyopaque = .{ &unexpected, &unexpected, &unexpected, &source, &json };
    fn json(_: *Com, out: *wv.PWSTR) callconv(.winapi) HRESULT {
        const text = wv.utf8LitZ("{\"t\":\"call\",\"id\":1,\"m\":\"Gate.ping\",\"a\":[]}");
        const len = std.mem.span(text).len;
        const mem = CoTaskMemAlloc((len + 1) * @sizeOf(u16)) orelse return -1;
        const wide: [*]u16 = @ptrCast(@alignCast(mem));
        @memcpy(wide[0 .. len + 1], text[0 .. len + 1]);
        out.* = @ptrCast(wide);
        return wv.S_OK;
    }
    fn source(_: *Com, out: *wv.PWSTR) callconv(.winapi) HRESULT {
        const text = wv.utf8LitZ("http://127.0.0.1:9/child");
        const len = std.mem.span(text).len;
        const mem = CoTaskMemAlloc((len + 1) * @sizeOf(u16)) orelse return -1;
        const wide: [*]u16 = @ptrCast(@alignCast(mem));
        @memcpy(wide[0 .. len + 1], text[0 .. len + 1]);
        out.* = @ptrCast(wide);
        return wv.S_OK;
    }
};

const Gate = struct {
    hits: usize = 0,
    pub fn ping(self: *@This(), _: *ipc.Call) void {
        self.hits += 1;
    }
};

test "WebView2 FrameCreated posts are not main-frame calls (PageIpcPolicy ipc_policy)" {
    const host = try Host.init();
    const p = try host.makePage();
    var gate: Gate = .{};
    try host.app.bind(&gate);
    var frame: FakeFrame = .{};
    var created: Created = .{ .frame = &frame.com };
    try testing.expectEqual(wv.S_OK, frames.FrameCreated.invoke(p, null, &created.com));
    try testing.expect(frame.msg != null);
    var msg: Message = .{};
    try testing.expectEqual(wv.S_OK, event(frame.msg.?, &msg.com));
    try testing.expectEqual(@as(usize, 0), gate.hits);
    const main_h = try p.makeHandler(handlers.MessageReceived);
    defer main_h.release();
    try testing.expectEqual(wv.S_OK, event(main_h, &msg.com));
    try testing.expectEqual(@as(usize, 1), gate.hits);
    host.app.destroy();
}

test "WebView2 subframes are not listened to without a policy" {
    const host = try Host.init();
    defer host.app.destroy();
    const p = try host.makePage();
    p.queue.options.ipc_policy = null;
    // Any COM call on this view, `QueryInterface` first, panics.
    const vtable: [4]*const anyopaque = @splat(&unexpected);
    var view: Com = .{ .vtable = &vtable };
    p.frames.attach(p, &view);
    try testing.expectEqual(@as(?*Com, null), p.frames.view4);
}
