//! macOS WKDownload / WKNavigationDelegate integration tests for
//! `PageOptions.download` on hidden WKWebView instances (no visible windows,
//! no screen events).
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const nanoui = @import("nanoui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const runFor = @import("platform.zig").runFor;

fn makeHiddenApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    return app;
}

fn freeApp(app: *App) void {
    while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
    runFor(0.05);
    @import("ui/surface_wake.zig").sweep();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

fn keyEvent(code: u16, chars: []const u8) objc.Object {
    return objc.msg(objc.Object, objc.class("NSEvent"), "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:", .{
        @as(objc.NSUInteger, 10),
        objc.CGPoint{},
        @as(objc.NSUInteger, 0),
        @as(f64, 0),
        @as(objc.NSInteger, 0),
        @as(?objc.Object, null),
        objc.nsString(chars),
        objc.nsString(chars),
        objc.NO,
        code,
    });
}

fn waitUntil(cond: *const bool, timeout_s: f64) bool {
    var elapsed: f64 = 0;
    while (elapsed < timeout_s) {
        if (cond.*) return true;
        runFor(0.02);
        elapsed += 0.02;
    }
    return cond.*;
}

fn waitDownloads(cap: *const DownloadCapture, target: usize, timeout_s: f64) bool {
    var elapsed: f64 = 0;
    while (elapsed < timeout_s) {
        if (cap.completions >= target) return true;
        runFor(0.02);
        elapsed += 0.02;
    }
    return cap.completions >= target;
}

fn waitPending(cap: *const DownloadCapture, timeout_s: f64) bool {
    var elapsed: f64 = 0;
    while (elapsed < timeout_s) {
        if (cap.pending != null) return true;
        runFor(0.02);
        elapsed += 0.02;
    }
    return cap.pending != null;
}

fn sendReturnToWebView(win: *Window) void {
    const pg = win.page.?;
    _ = objc.msg(objc.BOOL, win.nswindow, "makeFirstResponder:", .{pg.webview});
    objc.msg(void, pg.webview, "keyDown:", .{keyEvent(36, "\r")});
}

fn dispatchPromptKey(cap: *DownloadCapture, ev: objc.Object, accept_path: []const u8) void {
    const dest = cap.pending orelse return;
    switch (objc.msg(u16, ev, "keyCode", .{})) {
        53 => {
            cap.pending = null;
            dest.cancel();
        },
        36 => {
            cap.pending = null;
            dest.choose(accept_path);
        },
        else => {},
    }
}

const DownloadCapture = struct {
    gpa: std.mem.Allocator,
    allow_next: bool = true,
    defer_decision: bool = false,
    close_in_decide: ?*Window = null,
    target_path: []const u8 = "",

    should_calls: usize = 0,
    decide_calls: usize = 0,
    completions: usize = 0,
    load_errors: usize = 0,
    last_status: ?nanoui.PageDownloadStatus = null,
    last_filename: []u8 = &.{},
    last_path: []u8 = &.{},
    pending: ?nanoui.PageDownloadDestination = null,

    fn deinit(self: *DownloadCapture) void {
        if (self.last_filename.len > 0) self.gpa.free(self.last_filename);
        if (self.last_path.len > 0) self.gpa.free(self.last_path);
    }

    fn onShould(ctx: ?*anyopaque, _: nanoui.PageDownloadRequest) bool {
        const self: *DownloadCapture = @ptrCast(@alignCast(ctx));
        self.should_calls += 1;
        return self.allow_next;
    }

    fn onDecide(ctx: ?*anyopaque, req: nanoui.PageDownloadRequest, dest: *nanoui.PageDownloadDestination) void {
        const self: *DownloadCapture = @ptrCast(@alignCast(ctx));
        self.decide_calls += 1;
        if (self.last_filename.len > 0) self.gpa.free(self.last_filename);
        self.last_filename = self.gpa.dupe(u8, req.suggested_filename) catch &.{};

        if (self.close_in_decide) |w| {
            self.close_in_decide = null;
            self.pending = dest.*;
            w.close();
            return;
        }
        if (self.defer_decision) {
            self.pending = dest.*;
            return;
        }
        if (self.target_path.len > 0) {
            dest.choose(self.target_path);
        } else {
            dest.cancel();
        }
    }

    fn onComplete(ctx: ?*anyopaque, res: nanoui.PageDownloadResult) void {
        const self: *DownloadCapture = @ptrCast(@alignCast(ctx));
        self.completions += 1;
        self.last_status = res.status;
        if (self.last_filename.len > 0) self.gpa.free(self.last_filename);
        self.last_filename = self.gpa.dupe(u8, res.suggested_filename) catch &.{};
        if (self.last_path.len > 0) self.gpa.free(self.last_path);
        self.last_path = self.gpa.dupe(u8, res.path) catch &.{};
    }

    fn onLoadError(ctx: ?*anyopaque, _: []const u8, _: []const u8) void {
        const self: *DownloadCapture = @ptrCast(@alignCast(ctx));
        self.load_errors += 1;
    }
};

const export_html =
    \\<!doctype html>
    \\<button id="export" autofocus>Export</button>
    \\<script>
    \\const btn = document.getElementById('export');
    \\function trigger() {
    \\  const bytes = new Uint8Array([0x4e, 0x41, 0x4e, 0x4f, 0x00, 0x55, 0x49, 0xff, 0x0a]);
    \\  const blob = new Blob([bytes], { type: 'application/octet-stream' });
    \\  const url = URL.createObjectURL(blob);
    \\  const a = document.createElement('a');
    \\  a.href = url;
    \\  a.download = 'report.bin';
    \\  document.body.appendChild(a);
    \\  a.click();
    \\}
    \\btn.addEventListener('click', trigger);
    \\btn.addEventListener('keydown', (e) => {
    \\  if (e.key === 'Enter') { e.preventDefault(); trigger(); }
    \\});
    \\window.addEventListener('DOMContentLoaded', () => btn.focus());
    \\</script>
;

const expected_bytes = [_]u8{ 0x4e, 0x41, 0x4e, 0x4f, 0x00, 0x55, 0x49, 0xff, 0x0a };

const export_assets = [_]nanoui.Asset{
    .{ .path = "/index.html", .data = export_html },
};

test "stock page without download option ignores in-memory blob export" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeHiddenApp(testing.allocator);
    defer freeApp(app);

    var errs: usize = 0;
    const Err = struct {
        fn cb(ctx: ?*anyopaque, _: []const u8, _: []const u8) void {
            const p: *usize = @ptrCast(@alignCast(ctx));
            p.* += 1;
        }
    };

    const win = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .content = .{ .page = .{
            .url = "/index.html",
            .assets = &export_assets,
            .private = true,
            .on_load_error = Err.cb,
            .on_load_error_ctx = &errs,
        } },
    });
    const pg = win.page.?;
    try testing.expect(waitUntil(&pg.queue.dom_ready, 5.0));

    // Return activates focused export button; without PageOptions.download
    // nothing saves to disk and no download handler exists.
    sendReturnToWebView(win);
    runFor(0.2);
    try testing.expectEqual(@as(usize, 0), errs);
}

test "download activates on Return, respects policy filter, overwrites existing file, and writes exact bytes" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const gpa = testing.allocator;
    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base);
    const dest_path = try std.fs.path.join(gpa, &.{ base, "report.bin" });
    defer gpa.free(dest_path);

    // Pre-populate destination with longer stale bytes to prove replace-existing works cleanly.
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = dest_path,
        .data = "STALE-LONGER-PAYLOAD-THAT-MUST-BE-REPLACED-COMPLETELY",
    });

    var cap: DownloadCapture = .{ .gpa = gpa, .target_path = dest_path, .allow_next = false };
    defer cap.deinit();

    const win = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .content = .{ .page = .{
            .url = "/index.html",
            .assets = &export_assets,
            .private = true,
            .on_load_error = DownloadCapture.onLoadError,
            .on_load_error_ctx = &cap,
            .download = .{
                .ctx = &cap,
                .should_download = DownloadCapture.onShould,
                .decide_destination = DownloadCapture.onDecide,
                .on_complete = DownloadCapture.onComplete,
            },
        } },
    });
    const pg = win.page.?;
    try testing.expect(waitUntil(&pg.queue.dom_ready, 5.0));

    // Rejected by should_download: destination chooser must not run, stale file stays untouched.
    sendReturnToWebView(win);
    runFor(0.25);
    try testing.expectEqual(@as(usize, 1), cap.should_calls);
    try testing.expectEqual(@as(usize, 0), cap.decide_calls);
    try testing.expectEqual(@as(usize, 0), cap.completions);

    // Allowed: Return triggers in-memory blob export and overwrites existing file with exact bytes.
    cap.allow_next = true;
    sendReturnToWebView(win);
    try testing.expect(waitDownloads(&cap, 1, 5.0));
    try testing.expectEqual(@as(usize, 2), cap.should_calls);
    try testing.expectEqual(@as(usize, 1), cap.decide_calls);
    try testing.expectEqual(nanoui.PageDownloadStatus.finished, cap.last_status.?);
    try testing.expectEqualStrings("report.bin", cap.last_filename);
    try testing.expectEqualStrings(dest_path, cap.last_path);
    try testing.expectEqual(@as(usize, 0), cap.load_errors);

    const written = try std.Io.Dir.cwd().readFileAlloc(testing.io, dest_path, gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);
}

test "download async Escape cancellation creates no file and retry with Return writes exact bytes" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const gpa = testing.allocator;
    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base);
    const retry_path = try std.fs.path.join(gpa, &.{ base, "retry.bin" });
    defer gpa.free(retry_path);

    var cap: DownloadCapture = .{ .gpa = gpa, .defer_decision = true };
    defer cap.deinit();

    const win = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .content = .{ .page = .{
            .url = "/index.html",
            .assets = &export_assets,
            .private = true,
            .download = .{
                .ctx = &cap,
                .decide_destination = DownloadCapture.onDecide,
                .on_complete = DownloadCapture.onComplete,
            },
        } },
    });
    const pg = win.page.?;
    try testing.expect(waitUntil(&pg.queue.dom_ready, 5.0));

    // Attempt 1: keyboard Return activates export; Escape cancels pending Save destination.
    sendReturnToWebView(win);
    try testing.expect(waitPending(&cap, 5.0));
    dispatchPromptKey(&cap, keyEvent(53, "\x1b"), retry_path);
    try testing.expect(waitDownloads(&cap, 1, 5.0));
    try testing.expectEqual(nanoui.PageDownloadStatus.cancelled, cap.last_status.?);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, retry_path, .{}));

    // Attempt 2: retry via Return and resolve destination asynchronously via Return -> exact bytes saved.
    sendReturnToWebView(win);
    try testing.expect(waitPending(&cap, 5.0));
    dispatchPromptKey(&cap, keyEvent(36, "\r"), retry_path);
    try testing.expect(waitDownloads(&cap, 2, 5.0));
    try testing.expectEqual(nanoui.PageDownloadStatus.finished, cap.last_status.?);

    const written = try std.Io.Dir.cwd().readFileAlloc(testing.io, retry_path, gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);
}

test "closing owning window settles pending and reentrant download cancellation cleanly" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const gpa = testing.allocator;
    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base);
    const stale_path = try std.fs.path.join(gpa, &.{ base, "never-written.bin" });
    defer gpa.free(stale_path);

    // 1) Window closed externally while destination chooser is still pending.
    var cap1: DownloadCapture = .{ .gpa = gpa, .defer_decision = true };
    defer cap1.deinit();
    const win1 = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .content = .{ .page = .{
            .url = "/index.html",
            .assets = &export_assets,
            .private = true,
            .download = .{
                .ctx = &cap1,
                .decide_destination = DownloadCapture.onDecide,
                .on_complete = DownloadCapture.onComplete,
            },
        } },
    });
    try testing.expect(waitUntil(&win1.page.?.queue.dom_ready, 5.0));
    sendReturnToWebView(win1);
    try testing.expect(waitPending(&cap1, 5.0));
    const orphaned = cap1.pending.?;
    cap1.pending = null;

    win1.close();
    try testing.expectEqual(@as(usize, 1), cap1.completions);
    try testing.expectEqual(nanoui.PageDownloadStatus.cancelled, cap1.last_status.?);

    // Late resolution after window close must be a safe no-op.
    orphaned.choose(stale_path);
    orphaned.cancel();
    runFor(0.05);
    try testing.expectEqual(@as(usize, 1), cap1.completions);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, stale_path, .{}));

    // 2) Window closed reentrantly inside decide_destination.
    var cap2: DownloadCapture = .{ .gpa = gpa };
    defer cap2.deinit();
    const win2 = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .content = .{ .page = .{
            .url = "/index.html",
            .assets = &export_assets,
            .private = true,
            .download = .{
                .ctx = &cap2,
                .decide_destination = DownloadCapture.onDecide,
                .on_complete = DownloadCapture.onComplete,
            },
        } },
    });
    cap2.close_in_decide = win2;
    try testing.expect(waitUntil(&win2.page.?.queue.dom_ready, 5.0));
    sendReturnToWebView(win2);
    try testing.expect(waitDownloads(&cap2, 1, 5.0));
    try testing.expectEqual(nanoui.PageDownloadStatus.cancelled, cap2.last_status.?);
    if (cap2.pending) |p| p.cancel();
}

const AttachmentServer = struct {
    gpa: std.mem.Allocator,
    srv: std.Io.net.Server,
    port: u16,
    stop: std.atomic.Value(bool) = .init(false),
    saw_auth_header: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    conns: std.ArrayList(std.Io.net.Stream) = .empty,
    workers: std.ArrayList(std.Thread) = .empty,
    thread: ?std.Thread = null,

    fn init(gpa: std.mem.Allocator) !*AttachmentServer {
        const s = try gpa.create(AttachmentServer);
        errdefer gpa.destroy(s);
        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try addr.listen(testing.io, .{ .reuse_address = true });
        errdefer srv.deinit(testing.io);
        s.* = .{ .gpa = gpa, .srv = srv, .port = srv.socket.address.getPort() };
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    fn deinit(self: *AttachmentServer) void {
        self.stop.store(true, .release);
        var addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (addr.connect(testing.io, .{ .mode = .stream })) |st| st.close(testing.io) else |_| {}
        if (self.thread) |t| t.join();
        self.mu.lockUncancelable(testing.io);
        for (self.conns.items) |st| st.shutdown(testing.io, .both) catch {};
        self.mu.unlock(testing.io);
        for (self.workers.items) |t| t.join();
        self.conns.deinit(self.gpa);
        self.workers.deinit(self.gpa);
        self.srv.deinit(testing.io);
        self.gpa.destroy(self);
    }

    fn removeConn(self: *AttachmentServer, st: std.Io.net.Stream) void {
        self.mu.lockUncancelable(testing.io);
        defer self.mu.unlock(testing.io);
        for (self.conns.items, 0..) |c, i| {
            if (c.socket.handle == st.socket.handle) {
                _ = self.conns.swapRemove(i);
                break;
            }
        }
    }

    fn run(self: *AttachmentServer) void {
        while (!self.stop.load(.acquire)) {
            const st = self.srv.accept(testing.io) catch break;
            if (self.stop.load(.acquire)) {
                st.close(testing.io);
                break;
            }
            self.mu.lockUncancelable(testing.io);
            self.conns.append(self.gpa, st) catch {
                self.mu.unlock(testing.io);
                st.close(testing.io);
                continue;
            };
            self.mu.unlock(testing.io);
            const t = std.Thread.spawn(.{}, handleConn, .{ self, st }) catch {
                self.removeConn(st);
                st.close(testing.io);
                continue;
            };
            self.workers.append(self.gpa, t) catch t.detach();
        }
    }

    fn handleConn(self: *AttachmentServer, st: std.Io.net.Stream) void {
        defer {
            self.removeConn(st);
            st.close(testing.io);
        }
        var rbuf: [2048]u8 = undefined;
        var used: usize = 0;
        while (used < rbuf.len and !self.stop.load(.acquire)) {
            var vecs = [1][]u8{rbuf[used..]};
            const res = st.readWithControl(testing.io, &vecs, &.{}) catch break;
            if (res.data_len == 0) break;
            used += res.data_len;
            if (std.mem.indexOf(u8, rbuf[0..used], "\r\n\r\n") != null) break;
        }
        const req = rbuf[0..used];
        if (req.len == 0 or self.stop.load(.acquire)) return;
        if (std.mem.indexOf(u8, req, "GET /dl ") != null) {
            var wbuf: [1024]u8 = undefined;
            var wr = st.writer(testing.io, &wbuf);
            wr.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Disposition: attachment; filename=\"server-export.bin\"\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{expected_bytes.len}) catch return;
            wr.interface.writeAll(&expected_bytes) catch return;
            wr.interface.flush() catch {};
        } else {
            if (std.mem.indexOf(u8, req, "X-Nano-Test: ok") != null) self.saw_auth_header.store(true, .release);
            const body = "<!doctype html><p>ok</p>";
            var wbuf: [1024]u8 = undefined;
            var wr = st.writer(testing.io, &wbuf);
            wr.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
            wr.interface.flush() catch {};
        }
    }
};

test "HTTP Content-Disposition attachment triggers download and composes with loadPageRequest headers" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const gpa = testing.allocator;
    const srv = try AttachmentServer.init(gpa);
    defer srv.deinit();

    const app = try makeHiddenApp(gpa);
    defer freeApp(app);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base);
    const dest_path = try std.fs.path.join(gpa, &.{ base, "server-export.bin" });
    defer gpa.free(dest_path);

    var cap: DownloadCapture = .{ .gpa = gpa, .target_path = dest_path };
    defer cap.deinit();

    var page_buf: [128]u8 = undefined;
    var dl_buf: [128]u8 = undefined;
    const page_url = try std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/page", .{srv.port});
    const dl_url = try std.fmt.bufPrint(&dl_buf, "http://127.0.0.1:{d}/dl", .{srv.port});

    const win = try app.newWindow(.{
        .width = 400,
        .height = 300,
        .visible = false,
        .content = .{ .page = .{
            .url = page_url,
            .private = true,
            .defer_initial_load = true,
            .download = .{
                .ctx = &cap,
                .decide_destination = DownloadCapture.onDecide,
                .on_complete = DownloadCapture.onComplete,
            },
        } },
    });

    try win.loadPageRequest(.{
        .url = page_url,
        .headers = &.{.{ .name = "X-Nano-Test", .value = "ok" }},
    });
    var waited: f64 = 0;
    while (!srv.saw_auth_header.load(.acquire) and waited < 5.0) : (waited += 0.02) runFor(0.02);
    try testing.expect(srv.saw_auth_header.load(.acquire));

    win.setPageUrl(dl_url);
    try testing.expect(waitDownloads(&cap, 1, 5.0));
    try testing.expectEqual(nanoui.PageDownloadStatus.finished, cap.last_status.?);
    try testing.expectEqualStrings("server-export.bin", cap.last_filename);

    const written = try std.Io.Dir.cwd().readFileAlloc(testing.io, dest_path, gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &expected_bytes, written);
}
