//! Live Evergreen WebView2 file-drop interception acceptance test. Opt in on
//! Windows with `NANOUI_TEST_WEBVIEW2_DROP` and `WebView2Loader.dll`.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const wv = @import("webview2.zig");
const wd = @import("webview2_drop.zig");
const dock = @import("../page_webview2_dock.zig");
const Page = @import("../page_webview2.zig").Page;
const App = @import("app.zig").App;
const types = @import("../window_types.zig");
const clock = @import("../ui/clock.zig");
const runFor = @import("loop.zig").runFor;
const u = @import("tests_webview2_drop_unit.zig");

const BrowserDrops = struct {
    drops: usize = 0,
    last_count: usize = 0,
    last_name: [128]u8 = undefined,
    last_name_len: usize = 0,

    pub fn record(self: *@This(), count: usize, name: []const u8) void {
        self.drops += 1;
        self.last_count = count;
        const n = @min(name.len, self.last_name.len);
        @memcpy(self.last_name[0..n], name[0..n]);
        self.last_name_len = n;
    }
};

const drop_html =
    \\<!doctype html><style>html,body{width:100%;height:100%;margin:0}</style><body>drop
    \\<script>
    \\window.addEventListener("dragover", e => { if (e.dataTransfer.types.includes("Files")) e.preventDefault(); });
    \\window.addEventListener("drop", e => {
    \\  e.preventDefault();
    \\  if (e.dataTransfer.files.length && window.nanoui) window.nanoui.call("BrowserDrops.record", e.dataTransfer.files.length, e.dataTransfer.files[0].name || "");
    \\});
    \\</script></body>
;

fn waitReady(p: *Page) !void {
    const deadline = clock.now() + 30;
    while (!p.queue.dom_ready and clock.now() < deadline) runFor(0.01);
    try testing.expect(p.queue.dom_ready);
}

test "WebView2 file drop intercepts host, delegates webview, rejects, cancels, and supports docked pages" {
    if (w.GetEnvironmentVariableW(wv.utf8LitZ("NANOUI_TEST_WEBVIEW2_DROP"), null, 0) == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const loader = wv.Loader.get() orelse return error.WebView2LoaderMissing;
    const version = loader.runtimeVersion(gpa) orelse return error.WebView2RuntimeMissing;
    defer gpa.free(version);
    const ole_init = wd.OleInitialize(null) >= 0;
    defer if (ole_init) wd.OleUninitialize();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "profile", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "drop café.txt", .data = "drop-payload" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const profile = try std.fs.path.join(gpa, &.{ base, "profile" });
    defer gpa.free(profile);
    const file_path = try std.fs.path.join(gpa, &.{ base, "drop café.txt" });
    defer gpa.free(file_path);

    const app = try gpa.create(App);
    app.* = .{ .gpa = gpa, .io = io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true, .webview_profile = profile };
    defer app.destroy();

    var browser: BrowserDrops = .{};
    try app.bind(&browser);

    const assets = [_]types.Asset{
        .{ .path = "/index.html", .data = drop_html },
        .{ .path = "/next.html", .data = drop_html },
    };

    // 1. Unset file_drop keeps default windowed controller without a DropHost.
    {
        const plain = try app.newWindowImpl(.{ .title = "plain-drop", .width = 400, .height = 300, .visible = false, .content = .{ .page = .{ .url = "/index.html", .assets = &assets } } });
        defer plain.destroyNow();
        plain.startPages();
        try waitReady(plain.page.?);
        try testing.expect(plain.page.?.drop_host == null);
    }

    {
        const obj = try u.FileDataObject.create(gpa, &.{file_path});
        defer obj.com.release();

        // 2-6. Whole-window opted-in page across .host, .webview, .reject, DragLeave, navigate, close.
        {
            var cap: u.DropCapture = .{ .gpa = gpa };
            defer cap.deinit();
            const win = try app.newWindowImpl(.{
                .title = "webview2-drop",
                .width = 480,
                .height = 360,
                .visible = false,
                .content = .{ .page = .{
                    .url = "/index.html",
                    .assets = &assets,
                    .file_drop = .{ .ctx = &cap, .on_offer = u.DropCapture.onOffer, .on_drop = u.DropCapture.onDrop, .on_cancel = u.DropCapture.onCancel },
                } },
            });
            var freed = false;
            defer if (!freed and app.windows.items.len != 0) win.destroyNow();
            win.startPages();
            const pg = win.page.?;
            try waitReady(pg);
            const host = pg.drop_host.?;
            const dt = host.dropTarget();
            const spt = u.screenPointOf(host.host_hwnd, 120, 120);

            // .host consumes drop without reaching page JS.
            cap.mode = .host;
            var eff: u32 = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_COPY, eff);
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtOver(dt, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_COPY, eff);
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtDrop(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_COPY, eff);
            runFor(0.15);
            try testing.expectEqual(@as(usize, 1), cap.drops);
            try testing.expectEqual(@as(usize, 0), browser.drops);
            try testing.expect(std.mem.endsWith(u8, cap.copied_urls.items[0], "/drop%20caf%C3%A9.txt"));

            // .webview forwards to live WebView2 and triggers DOM drop -> IPC BrowserDrops.record.
            cap.mode = .webview;
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(dt, &obj.com, spt, &eff));
            const over_dl = clock.now() + 2.0;
            while (clock.now() < over_dl) {
                runFor(0.02);
                eff = wd.DROPEFFECT_COPY;
                try testing.expectEqual(wd.S_OK, u.dtOver(dt, spt, &eff));
                if (eff != wd.DROPEFFECT_NONE) break;
            }
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtDrop(dt, &obj.com, spt, &eff));
            const dl = clock.now() + 15;
            while (browser.drops == 0 and clock.now() < dl) runFor(0.01);
            try testing.expectEqual(@as(usize, 1), browser.drops);
            try testing.expectEqual(@as(usize, 1), browser.last_count);
            try testing.expect(std.mem.indexOf(u8, browser.last_name[0..browser.last_name_len], "drop") != null);
            try testing.expectEqual(@as(usize, 1), cap.drops);

            // .reject refuses both host and browser.
            cap.mode = .reject;
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtDrop(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
            runFor(0.10);
            try testing.expectEqual(@as(usize, 1), browser.drops);
            try testing.expectEqual(@as(usize, 1), cap.drops);

            // DragLeave cancels active host offer.
            cap.mode = .host;
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.S_OK, u.dtLeave(dt));
            try testing.expectEqual(@as(usize, 2), cap.cancels);

            // Navigation while hovering cancels and blocks late release.
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(dt, &obj.com, spt, &eff));
            win.setPageUrl("/next.html");
            try testing.expectEqual(@as(usize, 3), cap.cancels);
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtDrop(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
            try testing.expectEqual(@as(usize, 1), cap.drops);

            // Close while hovering cancels cleanly and leaves late IDropTarget calls safe.
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(dt, &obj.com, spt, &eff));
            _ = dt.addRef();
            defer _ = dt.release();
            win.destroyNow();
            freed = true;
            try testing.expectEqual(@as(usize, 4), cap.cancels);
            eff = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtDrop(dt, &obj.com, spt, &eff));
            try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
        }

        // 7. Docked page reports view-local coordinates relative to docked rect, not outer window.
        {
            var cap: u.DropCapture = .{ .gpa = gpa };
            defer cap.deinit();
            var dummy: u8 = 0;
            const win = try app.newWindowImpl(.{ .title = "docked-drop", .width = 500, .height = 320, .visible = false, .content = .{ .view = .init(&dummy, u.emptyView) } });
            defer win.destroyNow();
            const pg = try win.dockPage(.{
                .url = "/index.html",
                .assets = &assets,
                .file_drop = .{ .ctx = &cap, .on_offer = u.DropCapture.onOffer, .on_drop = u.DropCapture.onDrop },
            });
            pg.setFrame(100, 50, 300, 200);
            win.startPages();
            try waitReady(pg);
            const host = pg.drop_host.?;
            const s = dock.scaleOf(host.host_hwnd);
            const spt = u.screenPointOf(host.host_hwnd, @intFromFloat(@round(40.0 * s)), @intFromFloat(@round(60.0 * s)));
            var eff: u32 = wd.DROPEFFECT_COPY;
            try testing.expectEqual(wd.S_OK, u.dtEnter(host.dropTarget(), &obj.com, spt, &eff));
            try testing.expectEqual(wd.S_OK, u.dtDrop(host.dropTarget(), &obj.com, spt, &eff));
            try testing.expectEqual(@as(usize, 1), cap.drops);
            try testing.expectApproxEqAbs(40.0, cap.last_x, 1.0);
            try testing.expectApproxEqAbs(60.0, cap.last_y, 1.0);
        }
    }
    runFor(0.15);
}
