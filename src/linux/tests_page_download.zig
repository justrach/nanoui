//! `PageOptions.download` in WebKitGTK (`page_download.zig`), as
//! `tests_page_download.zig` tests WKWebView's: hidden windows (Xvfb in CI),
//! files only in temporary directories, a loopback server for HTTP
//! attachments. Downloads the page makes itself (a blob behind
//! `<a download>`) are started by script, not keys. They skip without a
//! display or a WebKitGTK; `NANOUI_GTK=3` tests 4.1 instead of 6.0.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const wk = @import("webkit.zig");
const wt = @import("../window_types.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const clock = @import("../ui/clock.zig");
const runFor = @import("../platform.zig").runFor;
const AttachmentServer = @import("../tests_page_download_server.zig").AttachmentServer;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// An app with GTK and a WebKitGTK that has the download APIs, or a skip.
pub fn makeApp(gpa: std.mem.Allocator) !*App {
    // A test's page is its own, and not every machine can start the sandbox.
    _ = setenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "1", 1);
    if (!gtk.ready()) return error.SkipZigTest;
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .name = "nanoui-tests", .quit_on_last_window_closed = false },
        // Hidden: no window on anyone's screen, and an ephemeral profile.
        .flags = .{ .hidden = true },
        .gui = true,
        .cpu_only = true,
    };
    if (!wk.load() or !wk.has_download_api) {
        app.destroy();
        return error.SkipZigTest;
    }
    return app;
}

/// Runs the loop until `done`, 60 seconds at most, as `tests_page.zig` does.
pub fn until(ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
    const end = clock.now() + 60;
    while (!done(ctx)) {
        if (clock.now() > end) return error.Timeout;
        runFor(0.01);
    }
}

pub fn waitCompletions(cap: *Capture, n: usize) !void {
    cap.want = n;
    try until(cap, struct {
        fn done(c: *Capture) bool {
            return c.completions >= c.want;
        }
    }.done);
}

pub fn waitPending(cap: *Capture) !void {
    try until(cap, struct {
        fn done(c: *Capture) bool {
            return c.pending != null;
        }
    }.done);
}

pub fn waitReady(win: *Window) !void {
    try until(win, struct {
        fn done(w: *Window) bool {
            return w.page.?.queue.dom_ready;
        }
    }.done);
}

pub const Capture = struct {
    gpa: std.mem.Allocator,
    allow_next: bool = true,
    defer_decision: bool = false,
    close_in_decide: ?*Window = null,
    target_path: []const u8 = "",
    want: usize = 0,

    should_calls: usize = 0,
    decide_calls: usize = 0,
    completions: usize = 0,
    last_status: ?wt.PageDownloadStatus = null,
    last_filename: []u8 = &.{},
    last_path: []u8 = &.{},
    last_expected: i64 = 0,
    last_main_frame: ?bool = null,
    /// Closed from `on_complete`, once.
    close_in_complete: ?*Window = null,
    pending: ?wt.PageDownloadDestination = null,

    pub fn deinit(self: *Capture) void {
        self.gpa.free(self.last_filename);
        self.gpa.free(self.last_path);
    }

    fn keep(self: *Capture, field: *[]u8, value: []const u8) void {
        self.gpa.free(field.*);
        field.* = self.gpa.dupe(u8, value) catch &.{};
    }

    fn onShould(ctx: ?*anyopaque, req: wt.PageDownloadRequest) bool {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.should_calls += 1;
        self.last_main_frame = req.is_main_frame;
        return self.allow_next;
    }

    fn onDecide(ctx: ?*anyopaque, req: wt.PageDownloadRequest, dest: *wt.PageDownloadDestination) void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.decide_calls += 1;
        self.last_expected = req.expected_bytes;
        self.last_main_frame = req.is_main_frame;
        self.keep(&self.last_filename, req.suggested_filename);
        if (self.close_in_decide) |w| {
            self.close_in_decide = null;
            self.pending = dest.*;
            if (self.target_path.len > 0) dest.choose(self.target_path);
            w.close();
            return;
        }
        if (self.defer_decision) {
            self.pending = dest.*;
            return;
        }
        if (self.target_path.len > 0) dest.choose(self.target_path) else dest.cancel();
    }

    fn onComplete(ctx: ?*anyopaque, res: wt.PageDownloadResult) void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.completions += 1;
        self.last_status = res.status;
        self.keep(&self.last_filename, res.suggested_filename);
        self.keep(&self.last_path, res.path);
        if (self.close_in_complete) |w| {
            self.close_in_complete = null;
            w.close();
        }
    }

    /// The destination asked for, answered as a prompt would be later.
    pub fn answer(self: *Capture, path: ?[]const u8) void {
        const dest = self.pending orelse return;
        self.pending = null;
        if (path) |p| dest.choose(p) else dest.cancel();
    }

    pub fn options(self: *Capture) wt.PageDownload {
        return .{
            .ctx = self,
            .should_download = onShould,
            .decide_destination = onDecide,
            .on_complete = onComplete,
        };
    }
};

const export_html =
    \\<!doctype html>
    \\<script>
    \\function trigger() {
    \\  const bytes = new Uint8Array([0x4e, 0x41, 0x4e, 0x4f, 0x00, 0x55, 0x49, 0xff, 0x0a]);
    \\  const url = URL.createObjectURL(new Blob([bytes], { type: 'application/octet-stream' }));
    \\  const a = document.createElement('a');
    \\  a.href = url;
    \\  a.download = 'report.bin';
    \\  document.body.appendChild(a);
    \\  a.click();
    \\}
    \\</script>
;

pub const expected_bytes = [_]u8{ 0x4e, 0x41, 0x4e, 0x4f, 0x00, 0x55, 0x49, 0xff, 0x0a };

pub const export_assets = [_]wt.Asset{.{ .path = "/index.html", .data = export_html }};

pub fn exportPage(app: *App, cap: *Capture) !*Window {
    const win = try app.newWindow(.{ .title = "export", .content = .{ .page = .{
        .url = "/index.html",
        .assets = &export_assets,
        .private = true,
        .download = cap.options(),
    } } });
    try waitReady(win);
    return win;
}

/// The page's export button, pressed by script.
pub fn trigger(win: *Window) void {
    const js = "trigger()";
    wk.api.webkit_web_view_evaluate_javascript(win.page.?.view, js.ptr, js.len, null, null, null, null, null);
}

pub fn tempBase(tmp: testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
}

pub fn join(base: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(testing.allocator, &.{ base, name });
}

pub fn expectOnlyFile(tmp: testing.TmpDir, name: ?[]const u8) !void {
    var dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    if (name) |n| try testing.expectEqualStrings(n, (try entries.next(testing.io)).?.name);
    try testing.expectEqual(null, try entries.next(testing.io));
}

test "a page without PageOptions.download connects nothing, so WebKitGTK's own downloads stay" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var cap: Capture = .{ .gpa = gpa };
    defer cap.deinit();
    const plain = try app.newWindow(.{ .title = "plain", .content = .{ .page = .{ .url = "/index.html", .assets = &export_assets, .private = true } } });
    try testing.expect(plain.page.?.downloads.source == null);
    const taking = try exportPage(app, &cap);
    try testing.expect(taking.page.?.downloads.source != null);
    taking.close();
    plain.close();
    try testing.expectEqual(@as(usize, 0), cap.completions);
}

test "a blob export respects the policy, waits for its destination, and replaces an existing file only when done" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try join(base, "report.bin");
    defer gpa.free(dest_path);
    const stale = "STALE-LONGER-PAYLOAD-THAT-MUST-BE-REPLACED-COMPLETELY";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "report.bin", .data = stale });

    var cap: Capture = .{ .gpa = gpa, .target_path = dest_path, .allow_next = false };
    defer cap.deinit();
    const win = try exportPage(app, &cap);

    // Refused by should_download: no destination asked, nothing reported.
    trigger(win);
    try until(&cap, struct {
        fn done(c: *Capture) bool {
            return c.should_calls >= 1;
        }
    }.done);
    runFor(0.25);
    try testing.expectEqual(@as(usize, 0), cap.decide_calls);
    try testing.expectEqual(@as(usize, 0), cap.completions);

    // Allowed, answered later. (The old file surviving a transfer that fails
    // or is closed on is the HTTP and close tests'.)
    cap.allow_next = true;
    cap.defer_decision = true;
    trigger(win);
    try waitPending(&cap);
    try testing.expectEqualStrings("report.bin", cap.last_filename);
    cap.answer(dest_path);
    try waitCompletions(&cap, 1);
    try testing.expectEqual(@as(usize, 2), cap.should_calls);
    try testing.expectEqual(@as(usize, 1), cap.decide_calls);
    try testing.expectEqual(wt.PageDownloadStatus.finished, cap.last_status.?);
    try testing.expectEqualStrings("report.bin", cap.last_filename);
    try testing.expectEqualStrings(dest_path, cap.last_path);
    const written = try tmp.dir.readFileAlloc(testing.io, "report.bin", gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);
    try expectOnlyFile(tmp, "report.bin");
}

test "cancelling the destination writes nothing, and a retry saves the exact bytes" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempBase(tmp);
    defer gpa.free(base);
    const retry_path = try join(base, "retry.bin");
    defer gpa.free(retry_path);

    var cap: Capture = .{ .gpa = gpa, .defer_decision = true };
    defer cap.deinit();
    const win = try exportPage(app, &cap);

    trigger(win);
    try waitPending(&cap);
    cap.answer(null);
    try waitCompletions(&cap, 1);
    try testing.expectEqual(wt.PageDownloadStatus.cancelled, cap.last_status.?);
    try testing.expectEqualStrings("", cap.last_path);
    try expectOnlyFile(tmp, null);

    trigger(win);
    try waitPending(&cap);
    cap.answer(retry_path);
    try waitCompletions(&cap, 2);
    try testing.expectEqual(wt.PageDownloadStatus.finished, cap.last_status.?);
    const written = try tmp.dir.readFileAlloc(testing.io, "retry.bin", gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);
    runFor(0.2);
    try testing.expectEqual(@as(usize, 2), cap.completions);
}

test "closing the window settles a pending choice, and one closed from inside the choice, once each" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempBase(tmp);
    defer gpa.free(base);
    const stale_path = try join(base, "never-written.bin");
    defer gpa.free(stale_path);

    // 1) Closed while the destination is still being chosen.
    var cap1: Capture = .{ .gpa = gpa, .defer_decision = true };
    defer cap1.deinit();
    const win1 = try exportPage(app, &cap1);
    trigger(win1);
    try waitPending(&cap1);
    const orphaned = cap1.pending.?;
    cap1.pending = null;
    win1.close();
    try testing.expectEqual(@as(usize, 1), cap1.completions);
    try testing.expectEqual(wt.PageDownloadStatus.cancelled, cap1.last_status.?);
    // Answers after the close do nothing.
    orphaned.choose(stale_path);
    orphaned.cancel();
    runFor(0.2);
    try testing.expectEqual(@as(usize, 1), cap1.completions);
    try expectOnlyFile(tmp, null);

    // 2) Closed by the app right after choosing an existing destination.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "never-written.bin", .data = "previous export" });
    var cap2: Capture = .{ .gpa = gpa, .target_path = stale_path };
    defer cap2.deinit();
    const win2 = try exportPage(app, &cap2);
    cap2.close_in_decide = win2;
    trigger(win2);
    try waitCompletions(&cap2, 1);
    try testing.expectEqual(wt.PageDownloadStatus.cancelled, cap2.last_status.?);
    if (cap2.pending) |p| p.cancel();
    runFor(0.2);
    try testing.expectEqual(@as(usize, 1), cap2.completions);
    try testing.expectEqualStrings(stale_path, cap2.last_path);
    const saved = try tmp.dir.readFileAlloc(testing.io, "never-written.bin", gpa, .limited(4096));
    defer gpa.free(saved);
    try testing.expectEqualStrings("previous export", saved);
    try expectOnlyFile(tmp, "never-written.bin");
}

pub fn serverUrl(buf: []u8, srv: *AttachmentServer, route: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ srv.port, route });
}

test "an HTTP attachment downloads after a page loaded with headers; early close and a failed replace keep the old file" {
    const gpa = testing.allocator;
    const srv = try AttachmentServer.init(gpa, &expected_bytes);
    defer srv.deinit();
    const app = try makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try join(base, "server-export.bin");
    defer gpa.free(dest_path);

    var cap: Capture = .{ .gpa = gpa, .target_path = dest_path };
    defer cap.deinit();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    const page_url = try serverUrl(&b1, srv, "/page");
    const dl_url = try serverUrl(&b2, srv, "/dl");
    const win = try app.newWindow(.{ .title = "server", .content = .{ .page = .{
        .url = page_url,
        .private = true,
        .defer_initial_load = true,
        .download = cap.options(),
    } } });
    try win.loadPageRequest(.{ .url = page_url, .headers = &.{.{ .name = "X-Nano-Test", .value = "ok" }} });
    try until(srv, struct {
        fn done(s: *AttachmentServer) bool {
            return s.saw_auth_header.load(.acquire);
        }
    }.done);

    win.setPageUrl(dl_url);
    try waitCompletions(&cap, 1);
    try testing.expectEqual(wt.PageDownloadStatus.finished, cap.last_status.?);
    try testing.expectEqualStrings("server-export.bin", cap.last_filename);
    try testing.expectEqual(@as(i64, expected_bytes.len), cap.last_expected);
    const written = try tmp.dir.readFileAlloc(testing.io, "server-export.bin", gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);

    // A server that closes early leaves the previous export intact.
    cap.defer_decision = true;
    win.setPageUrl(try serverUrl(&b3, srv, AttachmentServer.truncated_route));
    try waitPending(&cap);
    cap.answer(dest_path);
    srv.releaseTruncated();
    try waitCompletions(&cap, 2);
    try testing.expectEqual(wt.PageDownloadStatus.failed, cap.last_status.?);
    try testing.expectEqualStrings(dest_path, cap.last_path);
    const saved = try tmp.dir.readFileAlloc(testing.io, "server-export.bin", gpa, .limited(4096));
    defer gpa.free(saved);
    try testing.expectEqualSlices(u8, &expected_bytes, saved);
    try expectOnlyFile(tmp, "server-export.bin");

    // A completed transfer still fails if its final rename does.
    try tmp.dir.createDir(testing.io, "occupied", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "occupied/marker", .data = "keep" });
    const occupied = try join(base, "occupied");
    defer gpa.free(occupied);
    win.setPageUrl(dl_url);
    try waitPending(&cap);
    cap.answer(occupied);
    try waitCompletions(&cap, 3);
    try testing.expectEqual(wt.PageDownloadStatus.failed, cap.last_status.?);
    try testing.expectEqualStrings(occupied, cap.last_path);
    const marker = try tmp.dir.readFileAlloc(testing.io, "occupied/marker", gpa, .limited(128));
    defer gpa.free(marker);
    try testing.expectEqualStrings("keep", marker);
    try tmp.dir.deleteTree(testing.io, "occupied");
    try expectOnlyFile(tmp, "server-export.bin");
}

test "navigating keeps a pending download, bytes the view can't show are saved, and a close mid-transfer keeps the old file" {
    const gpa = testing.allocator;
    const srv = try AttachmentServer.init(gpa, &expected_bytes);
    defer srv.deinit();
    const app = try makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try join(base, "export.bin");
    defer gpa.free(dest_path);

    var cap: Capture = .{ .gpa = gpa, .defer_decision = true };
    defer cap.deinit();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const win = try exportPage(app, &cap);

    // Unrenderable, no attachment header: saved, as WKWebView would.
    win.setPageUrl(try serverUrl(&b1, srv, AttachmentServer.raw_route));
    try waitPending(&cap);
    try testing.expect(std.mem.indexOf(u8, cap.last_filename, "raw") != null);
    // The page goes elsewhere while the app still decides.
    win.setPageUrl("/index.html");
    try waitReady(win);
    runFor(0.2);
    try testing.expectEqual(@as(usize, 0), cap.completions);
    cap.answer(dest_path);
    try waitCompletions(&cap, 1);
    try testing.expectEqual(wt.PageDownloadStatus.finished, cap.last_status.?);
    const written = try tmp.dir.readFileAlloc(testing.io, "export.bin", gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);
    runFor(0.2);
    try testing.expectEqual(@as(usize, 1), cap.completions);

    // Chosen, then the window closes before the last byte arrives.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "export.bin", .data = "previous export" });
    win.setPageUrl(try serverUrl(&b2, srv, AttachmentServer.truncated_route));
    try waitPending(&cap);
    cap.answer(dest_path);
    runFor(0.3);
    try testing.expectEqual(@as(usize, 1), cap.completions);
    win.close();
    try testing.expectEqual(@as(usize, 2), cap.completions);
    try testing.expectEqual(wt.PageDownloadStatus.cancelled, cap.last_status.?);
    srv.releaseTruncated();
    runFor(0.3);
    try testing.expectEqual(@as(usize, 2), cap.completions);
    const kept = try tmp.dir.readFileAlloc(testing.io, "export.bin", gpa, .limited(4096));
    defer gpa.free(kept);
    try testing.expectEqualStrings("previous export", kept);
    try expectOnlyFile(tmp, "export.bin");
}
