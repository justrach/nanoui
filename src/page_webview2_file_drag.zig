//! A WebView2 source for a page's copy-only offers of prepared file paths.
//! OLE and this module's state are used on the UI thread.
const std = @import("std");
const w = @import("windows/win32.zig");
const wd = @import("windows/webview2_drop.zig");
const ole = @import("page_webview2_file_drag_ole.zig");
const shared = @import("page_file_drag.zig");
const drag = @import("window_types.zig").PageFileDrag;
const Page = @import("page_webview2.zig").Page;

pub const nextGesture = shared.nextGesture;
pub const validatePaths = shared.validatePaths;

extern "user32" fn GetAsyncKeyState(vk: i32) callconv(.winapi) i16;
extern "user32" fn IsChild(parent: w.HWND, child: w.HWND) callconv(.winapi) w.BOOL;
extern "user32" fn SetWindowsHookExW(id: i32, proc: HOOKPROC, mod: ?w.HINSTANCE, thread: u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn UnhookWindowsHookEx(hhk: *anyopaque) callconv(.winapi) w.BOOL;
extern "user32" fn CallNextHookEx(hhk: ?*anyopaque, code: i32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT;

const HOOKPROC = *const fn (code: i32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT;
const WH_MOUSE: i32 = 7;
const VK_LBUTTON: i32 = 0x01;
const HC_ACTION: i32 = 0;

const MouseHook = extern struct {
    pt: w.POINT,
    hwnd: ?w.HWND,
    hit: u32,
    extra: usize,
};

var hook: ?*anyopaque = null;
var hook_count: usize = 0;
var hook_head: ?*Page = null;
var global_releases: u32 = 0;

pub const Host = struct {
    slot: Slot = .{},
    gesture: ?drag.Gesture = null,
    releases: u32 = 0,
    hook_next: ?*Page = null,
    hooked: bool = false,
};

pub const Slot = struct {
    active: ?*Session = null,

    pub fn detach(slot: *Slot) void {
        if (slot.active) |session| session.owner = null;
        slot.active = null;
    }
};

pub const Session = struct {
    owner: ?*Slot,
    token: u64,
    ctx: ?*anyopaque,
    on_end: drag.End,
    gpa: std.mem.Allocator,
    data: *ole.DropObject,
    source: *ole.DropSource,
    finished: bool = false,

    fn complete(state: *Session) bool {
        const owner = state.owner orelse return false;
        owner.active = null;
        state.owner = null;
        return true;
    }

    fn finish(state: *Session, copied: bool) void {
        if (state.finished) return;
        state.finished = true;
        const gpa = state.gpa;
        const data = &state.data.com;
        const source = &state.source.com;
        defer gpa.destroy(state);
        defer data.release();
        defer source.release();
        if (state.complete()) state.on_end(state.ctx, state.token, if (copied) .copied else .cancelled);
    }
};

pub fn gesture(page: *const Page) ?drag.Gesture {
    if (page.queue.dead) return null;
    const id = page.file_drag.gesture orelse return null;
    return if (page.file_drag.releases == global_releases) id else null;
}

pub fn invalidate(page: *Page) void {
    page.file_drag.gesture = null;
}

pub fn monitor(page: *Page) void {
    if (page.file_drag.hooked) return;
    if (hook == null) {
        hook = SetWindowsHookExW(WH_MOUSE, mouseHook, null, w.GetCurrentThreadId()) orelse return;
    }
    page.file_drag.hooked = true;
    page.file_drag.hook_next = hook_head;
    hook_head = page;
    hook_count += 1;
}

pub fn unmonitor(page: *Page) void {
    page.file_drag.slot.detach();
    invalidate(page);
    if (!page.file_drag.hooked) return;
    page.file_drag.hooked = false;
    var prev: ?*Page = null;
    var cur = hook_head;
    while (cur) |p| {
        if (p == page) {
            if (prev) |before| before.file_drag.hook_next = p.file_drag.hook_next else hook_head = p.file_drag.hook_next;
            break;
        }
        prev = p;
        cur = p.file_drag.hook_next;
    }
    page.file_drag.hook_next = null;
    if (hook_count > 0) hook_count -= 1;
    if (hook_count == 0) if (hook) |h| {
        _ = UnhookWindowsHookEx(h);
        hook = null;
    };
}

pub fn start(page: *Page, offer: drag) !void {
    if (gesture(page) != offer.gesture) return error.NoFileDragGesture;
    if (page.file_drag.slot.active != null) return error.FileDragBusy;
    if (!pressIsLive(page)) return error.NoFileDragGesture;
    try validatePaths(page.queue.window.app.io, offer.paths);
    if (gesture(page) != offer.gesture or !pressIsLive(page)) return error.NoFileDragGesture;

    const gpa = page.queue.gpa;
    const data = try ole.DropObject.create(gpa, offer.paths);
    errdefer _ = data.com.release();
    const source = try ole.DropSource.create(gpa);
    errdefer _ = source.com.release();
    const helper = try ole.helperWindow();
    const state = try gpa.create(Session);
    state.* = .{
        .owner = &page.file_drag.slot,
        .token = offer.token,
        .ctx = offer.ctx,
        .on_end = offer.on_end,
        .gpa = gpa,
        .data = data,
        .source = source,
    };
    page.file_drag.slot.active = state;
    page.file_drag.gesture = null;
    if (w.PostMessageW(helper, ole.WM_RUN, @intFromPtr(&runPosted), @bitCast(@intFromPtr(state))) == 0) {
        page.file_drag.slot.active = null;
        _ = data.com.release();
        _ = source.com.release();
        gpa.destroy(state);
        return error.FileDragNotStarted;
    }
}

fn runPosted(ctx: *anyopaque) void {
    const state: *Session = @ptrCast(@alignCast(ctx));
    var effect: u32 = 0;
    const hr = ole.DoDragDrop(&state.data.com, &state.source.com, wd.DROPEFFECT_COPY, &effect);
    const copied = hr == ole.DRAGDROP_S_DROP and effect & wd.DROPEFFECT_COPY != 0;
    state.finish(copied);
}

fn pressIsLive(page: *Page) bool {
    if (!buttonDown()) return false;
    const foreground = w.GetForegroundWindow() orelse return false;
    return ownsHwnd(page, foreground) or IsChild(foreground, page.hwnd) != 0;
}

fn buttonDown() bool {
    return GetAsyncKeyState(VK_LBUTTON) < 0;
}

fn ownsHwnd(page: *Page, hwnd: w.HWND) bool {
    if (page.hwnd == hwnd or IsChild(page.hwnd, hwnd) != 0) return true;
    if (page.drop_host) |d| {
        if (d.host_hwnd == hwnd or IsChild(d.host_hwnd, hwnd) != 0) return true;
    }
    return false;
}

fn mouseHook(code: i32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    if (code == HC_ACTION) {
        const info: *const MouseHook = @ptrFromInt(@as(usize, @bitCast(lp)));
        if (info.hwnd) |hwnd| noteMouse(wp, hwnd);
    }
    return CallNextHookEx(hook, code, wp, lp);
}

fn noteMouse(msg: w.WPARAM, hwnd: w.HWND) void {
    var cur = hook_head;
    while (cur) |page| {
        if (ownsHwnd(page, hwnd)) {
            if (msg == w.WM_LBUTTONDOWN or msg == w.WM_LBUTTONDBLCLK) {
                page.file_drag.releases = global_releases;
                page.file_drag.gesture = nextGesture();
            } else if (msg == w.WM_LBUTTONUP) {
                global_releases +%= 1;
                page.file_drag.gesture = null;
            }
        } else if (msg == w.WM_LBUTTONDOWN or msg == w.WM_LBUTTONDBLCLK) {
            page.file_drag.gesture = null;
        }
        cur = page.file_drag.hook_next;
    }
}

test "outbound page file drag delivers the native result once while its owner lives" {
    const Probe = struct {
        calls: usize = 0,
        token: u64 = 0,
        result: ?drag.Result = null,

        fn done(ctx: ?*anyopaque, token: u64, result: drag.Result) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            probe.calls += 1;
            probe.token = token;
            probe.result = result;
        }
    };
    const gpa = std.testing.allocator;
    var probe: Probe = .{};
    var slot: Slot = .{};
    for ([_]bool{ true, false, true }, 0..) |copied, i| {
        const data = try ole.DropObject.create(gpa, &.{"C:\\tmp\\prepared.epub"});
        const source = try ole.DropSource.create(gpa);
        const state = try gpa.create(Session);
        state.* = .{
            .owner = &slot,
            .ctx = &probe,
            .token = 42 + @as(u64, @intCast(i)),
            .on_end = Probe.done,
            .gpa = gpa,
            .data = data,
            .source = source,
        };
        slot.active = state;
        if (i == 2) slot.detach();
        state.finish(copied);
        try std.testing.expectEqual(null, slot.active);
        try std.testing.expectEqual(@min(i + 1, 2), probe.calls);
        try std.testing.expectEqual(if (i == 0) @as(u64, 42) else 43, probe.token);
        try std.testing.expectEqual(if (i == 0) drag.Result.copied else .cancelled, probe.result);
    }
}

test "outbound page file drag rejects a captured previous press" {
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag = .{};
    page.file_drag.releases = global_releases;
    page.file_drag.gesture = nextGesture();
    const stale = page.file_drag.gesture.?;
    page.file_drag.gesture = nextGesture();
    const current = gesture(&page).?;
    try std.testing.expectError(error.NoFileDragGesture, start(&page, .{
        .paths = &.{"C:\\tmp\\prepared.epub"},
        .gesture = stale,
        .token = 1,
        .on_end = struct {
            fn done(_: ?*anyopaque, _: u64, _: drag.Result) void {
                unreachable;
            }
        }.done,
    }));
    try std.testing.expectEqual(current, gesture(&page));
    invalidate(&page);
    try std.testing.expectEqual(null, gesture(&page));
}

test "outbound page file drag does not expose a press that has been released" {
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag = .{};
    page.file_drag.releases = global_releases -% 1;
    page.file_drag.gesture = nextGesture();
    try std.testing.expectEqual(null, gesture(&page));
}
