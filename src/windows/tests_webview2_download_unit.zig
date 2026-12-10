//! Mock-COM unit tests for WebView2 download interception (`page_webview2_download.zig`)
//! covering edge cases without requiring a live WebView2 Runtime.
const std = @import("std");
const testing = std.testing;
const wv = @import("webview2.zig");
const api = @import("webview2_download.zig");
const dl = @import("../page_webview2_download.zig");
const Page = @import("../page_webview2.zig").Page;
const target = @import("../page_webview2_target.zig");
const page = @import("../page.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const types = @import("../window_types.zig");
const Staging = @import("../page_download_staging.zig").Staging;
const Com = wv.Com;
const gpa = testing.allocator;

extern "ole32" fn CoTaskMemAlloc(cb: usize) callconv(.winapi) ?*anyopaque;

fn allocWide(text: []const u8) wv.PWSTR {
    const n = std.unicode.calcUtf16LeLen(text) catch unreachable;
    const raw = CoTaskMemAlloc((n + 1) * @sizeOf(u16)) orelse @panic("oom");
    const wide: [*]u16 = @ptrCast(@alignCast(raw));
    _ = std.unicode.utf8ToUtf16Le(wide[0..n], text) catch unreachable;
    wide[n] = 0;
    return @ptrCast(wide);
}

fn unexpected() callconv(.winapi) void {
    @panic("unexpected COM slot call");
}

const FakeDeferral = struct {
    com: Com = .{ .vtable = &vtable },
    refs: u32 = 1,
    completes: usize = 0,
    const vtable = initTable();
    fn initTable() [4]*const anyopaque {
        var t: [4]*const anyopaque = @splat(&unexpected);
        t[1] = &addRef;
        t[2] = &release;
        t[3] = &complete;
        return t;
    }
    fn self(c: *Com) *FakeDeferral {
        return @fieldParentPtr("com", c);
    }
    fn addRef(c: *Com) callconv(.winapi) u32 {
        self(c).refs += 1;
        return self(c).refs;
    }
    fn release(c: *Com) callconv(.winapi) u32 {
        self(c).refs -= 1;
        return self(c).refs;
    }
    fn complete(c: *Com) callconv(.winapi) wv.HRESULT {
        self(c).completes += 1;
        return wv.S_OK;
    }
};

const FakeOp = struct {
    com: Com = .{ .vtable = &vtable },
    refs: u32 = 1,
    state_val: api.Operation.State = .in_progress,
    reason_val: i32 = 0,
    received_val: i64 = -1,
    cancels: usize = 0,
    token_seq: i64 = 10,
    removed: usize = 0,
    const vtable = initTable();
    fn initTable() [20]*const anyopaque {
        var t: [20]*const anyopaque = @splat(&unexpected);
        t[1] = &addRef;
        t[2] = &release;
        t[7] = &addStateChanged;
        t[8] = &removeStateChanged;
        t[9] = &uri;
        t[11] = &mimeType;
        t[12] = &totalBytes;
        t[13] = &bytesReceived;
        t[16] = &state;
        t[17] = &interruptReason;
        t[18] = &cancel;
        return t;
    }
    fn self(c: *Com) *FakeOp {
        return @fieldParentPtr("com", c);
    }
    fn addRef(c: *Com) callconv(.winapi) u32 {
        self(c).refs += 1;
        return self(c).refs;
    }
    fn release(c: *Com) callconv(.winapi) u32 {
        self(c).refs -= 1;
        return self(c).refs;
    }
    fn addStateChanged(c: *Com, _: *Com, tok: *i64) callconv(.winapi) wv.HRESULT {
        self(c).token_seq += 1;
        tok.* = self(c).token_seq;
        return wv.S_OK;
    }
    fn removeStateChanged(c: *Com, _: i64) callconv(.winapi) wv.HRESULT {
        self(c).removed += 1;
        return wv.S_OK;
    }
    fn uri(_: *Com, out: *wv.PWSTR) callconv(.winapi) wv.HRESULT {
        out.* = allocWide("https://example.test/file.bin");
        return wv.S_OK;
    }
    fn mimeType(_: *Com, out: *wv.PWSTR) callconv(.winapi) wv.HRESULT {
        out.* = allocWide("application/octet-stream");
        return wv.S_OK;
    }
    fn totalBytes(_: *Com, out: *i64) callconv(.winapi) wv.HRESULT {
        out.* = 8;
        return wv.S_OK;
    }
    fn bytesReceived(c: *Com, out: *i64) callconv(.winapi) wv.HRESULT {
        out.* = self(c).received_val;
        return wv.S_OK;
    }
    fn state(c: *Com, out: *api.Operation.State) callconv(.winapi) wv.HRESULT {
        out.* = self(c).state_val;
        return wv.S_OK;
    }
    fn interruptReason(c: *Com, out: *i32) callconv(.winapi) wv.HRESULT {
        out.* = self(c).reason_val;
        return wv.S_OK;
    }
    fn cancel(c: *Com) callconv(.winapi) wv.HRESULT {
        self(c).cancels += 1;
        return wv.S_OK;
    }
};

const FakeArgs = struct {
    com: Com = .{ .vtable = &vtable },
    refs: u32 = 1,
    op: *FakeOp,
    def: *FakeDeferral,
    result_path_hr: wv.HRESULT = wv.S_OK,
    cancels: usize = 0,
    handled: usize = 0,
    const vtable = initTable();
    fn initTable() [11]*const anyopaque {
        var t: [11]*const anyopaque = @splat(&unexpected);
        t[1] = &addRef;
        t[2] = &release;
        t[3] = &operation;
        t[5] = &setCancel;
        t[6] = &resultPath;
        t[7] = &setResultPath;
        t[9] = &setHandled;
        t[10] = &deferral;
        return t;
    }
    fn self(c: *Com) *FakeArgs {
        return @fieldParentPtr("com", c);
    }
    fn addRef(c: *Com) callconv(.winapi) u32 {
        self(c).refs += 1;
        return self(c).refs;
    }
    fn release(c: *Com) callconv(.winapi) u32 {
        self(c).refs -= 1;
        return self(c).refs;
    }
    fn operation(c: *Com, out: *?*Com) callconv(.winapi) wv.HRESULT {
        const op = self(c).op;
        _ = op.com.addRef();
        out.* = &op.com;
        return wv.S_OK;
    }
    fn setCancel(c: *Com, _: wv.BOOL) callconv(.winapi) wv.HRESULT {
        self(c).cancels += 1;
        return wv.S_OK;
    }
    fn resultPath(_: *Com, out: *wv.PWSTR) callconv(.winapi) wv.HRESULT {
        out.* = allocWide("C:\\temp\\file.bin");
        return wv.S_OK;
    }
    fn setResultPath(c: *Com, _: [*:0]const u16) callconv(.winapi) wv.HRESULT {
        return self(c).result_path_hr;
    }
    fn setHandled(c: *Com, _: wv.BOOL) callconv(.winapi) wv.HRESULT {
        self(c).handled += 1;
        return wv.S_OK;
    }
    fn deferral(c: *Com, out: *?*Com) callconv(.winapi) wv.HRESULT {
        const d = self(c).def;
        _ = d.com.addRef();
        out.* = &d.com;
        return wv.S_OK;
    }
};

const Host = struct {
    app: *App,
    win: *Window,
    page: *Page,
    allow: bool = true,
    pending: ?types.PageDownloadDestination = null,
    completes: usize = 0,
    last_status: ?types.PageDownloadStatus = null,

    fn init() !*Host {
        const h = try gpa.create(Host);
        const app = try gpa.create(App);
        app.* = .{ .gpa = gpa, .io = std.Io.Threaded.global_single_threaded.io(), .options = .{ .quit_on_last_window_closed = false } };
        const win = try gpa.create(Window);
        win.* = .{ .app = app };
        try app.windows.append(gpa, win);
        const p = try gpa.create(Page);
        const data_dir = try gpa.dupeSentinel(u16, &.{}, 0);
        const handles = try target.Handles.init(@ptrFromInt(0x1000), null);
        h.* = .{ .app = app, .win = win, .page = p };
        p.* = .{
            .queue = page.Queue(Window).init(win, .{
                .url = "https://example.test/",
                .download = .{ .ctx = h, .should_download = onShould, .decide_destination = onDecide, .on_complete = onComplete },
            }),
            .hwnd = handles.parent,
            .owner_hwnd = handles.owner,
            .target = try Page.Target.create(gpa, p),
            .data_dir = data_dir,
        };
        win.page = p;
        return h;
    }

    fn deinit(h: *Host) void {
        h.app.destroy();
        gpa.destroy(h);
    }
    fn reset(h: *Host) void {
        h.pending = null;
        h.completes = 0;
        h.last_status = null;
    }
    fn onShould(ctx: ?*anyopaque, _: types.PageDownloadRequest) bool {
        return @as(*Host, @ptrCast(@alignCast(ctx.?))).allow;
    }
    fn onDecide(ctx: ?*anyopaque, _: types.PageDownloadRequest, d: *types.PageDownloadDestination) void {
        @as(*Host, @ptrCast(@alignCast(ctx.?))).pending = d.*;
    }
    fn onComplete(ctx: ?*anyopaque, res: types.PageDownloadResult) void {
        const h: *Host = @ptrCast(@alignCast(ctx.?));
        h.completes += 1;
        h.last_status = res.status;
    }
};

test "WebView2 download unit cases: decline, empty path, setResultPath error, interrupt reason, and byte mismatch" {
    const h = try Host.init();
    defer h.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dest.bin", .data = "keep-me" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base);
    const final = try std.fs.path.join(gpa, &.{ base, "dest.bin" });
    defer gpa.free(final);

    // 1. should_download == false cancels without calling decide_destination or on_complete.
    h.allow = false;
    var op1: FakeOp = .{};
    var def1: FakeDeferral = .{};
    var args1: FakeArgs = .{ .op = &op1, .def = &def1 };
    _ = dl.Started.invoke(h.page, null, &args1.com);
    try testing.expect(h.pending == null);
    try testing.expectEqual(@as(usize, 0), h.completes);
    try testing.expectEqual(@as(usize, 1), args1.cancels);
    try testing.expectEqual(@as(u32, 1), op1.refs);
    try testing.expectEqual(@as(u32, 1), def1.refs);
    try testing.expectEqual(@as(u32, 1), args1.refs);

    // 2. Empty path chooses cancellation and duplicate resolve is a no-op.
    h.allow = true;
    var op2: FakeOp = .{};
    var def2: FakeDeferral = .{};
    var args2: FakeArgs = .{ .op = &op2, .def = &def2 };
    _ = dl.Started.invoke(h.page, null, &args2.com);
    const d2 = h.pending.?;
    d2.choose("");
    d2.choose(final);
    try testing.expectEqual(@as(usize, 1), h.completes);
    try testing.expectEqual(@as(?types.PageDownloadStatus, .cancelled), h.last_status);
    try testing.expectEqual(@as(u32, 1), op2.refs);

    // 3. setResultPath failure settles .failed cleanly and cleans staging.
    h.reset();
    var op3: FakeOp = .{};
    var def3: FakeDeferral = .{};
    var args3: FakeArgs = .{ .op = &op3, .def = &def3, .result_path_hr = -1 };
    _ = dl.Started.invoke(h.page, null, &args3.com);
    h.pending.?.choose(final);
    try testing.expectEqual(@as(usize, 1), h.completes);
    try testing.expectEqual(@as(?types.PageDownloadStatus, .failed), h.last_status);
    try testing.expectEqual(@as(u32, 1), op3.refs);

    // 4. user_canceled maps to .cancelled; non-cancel interrupt maps to .failed.
    h.reset();
    var op4: FakeOp = .{ .state_val = .interrupted, .reason_val = api.Operation.user_canceled };
    var def4: FakeDeferral = .{};
    var args4: FakeArgs = .{ .op = &op4, .def = &def4 };
    _ = dl.Started.invoke(h.page, null, &args4.com);
    h.pending.?.choose(final);
    _ = dl.StateChanged.invoke(h.page, &op4.com, null);
    try testing.expectEqual(@as(?types.PageDownloadStatus, .cancelled), h.last_status);
    try testing.expectEqual(@as(usize, 0), op4.cancels);

    h.reset();
    var op5: FakeOp = .{ .state_val = .interrupted, .reason_val = 2 };
    var def5: FakeDeferral = .{};
    var args5: FakeArgs = .{ .op = &op5, .def = &def5 };
    _ = dl.Started.invoke(h.page, null, &args5.com);
    h.pending.?.choose(final);
    _ = dl.StateChanged.invoke(h.page, &op5.com, null);
    try testing.expectEqual(@as(?types.PageDownloadStatus, .failed), h.last_status);
    try testing.expectEqual(@as(usize, 1), op5.cancels);

    // 5. Completed size != bytesReceived rejects replacement and preserves dest.bin.
    h.reset();
    var op6: FakeOp = .{ .state_val = .completed, .received_val = 128 };
    var def6: FakeDeferral = .{};
    var args6: FakeArgs = .{ .op = &op6, .def = &def6 };
    _ = dl.Started.invoke(h.page, null, &args6.com);
    h.pending.?.choose(final);
    try h.page.downloads.items.items[0].staging.?.dir.writeFile(testing.io, .{ .sub_path = Staging.payload, .data = "short" });
    _ = dl.StateChanged.invoke(h.page, &op6.com, null);
    try testing.expectEqual(@as(?types.PageDownloadStatus, .failed), h.last_status);
    const kept = try tmp.dir.readFileAlloc(testing.io, "dest.bin", gpa, .limited(64));
    defer gpa.free(kept);
    try testing.expectEqualStrings("keep-me", kept);
}
