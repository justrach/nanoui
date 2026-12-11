//! Real WebView2 download fixture. Opt in on a Windows machine with an
//! Evergreen Runtime and WebView2Loader.dll beside the test executable.
const std = @import("std");
const testing = std.testing;
const App = @import("app.zig").App;
const w = @import("win32.zig");
const wv = @import("webview2.zig");
const download_api = @import("webview2_download.zig");
const types = @import("../window_types.zig");
const clock = @import("../ui/clock.zig");
const runFor = @import("loop.zig").runFor;
const AttachmentServer = @import("../tests_page_download_server.zig").AttachmentServer;

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CloseHandle(?*anyopaque) callconv(.winapi) i32;

const Probe = struct {
    allow: bool = true,
    pending: ?types.PageDownloadDestination = null,
    synchronous_cancel: bool = false,
    close_on_decide: ?*@import("window.zig").Window = null,
    close_on_complete: ?*@import("window.zig").Window = null,
    metadata: bool = false,
    should_calls: usize = 0,
    decide_calls: usize = 0,
    status: ?types.PageDownloadStatus = null,
    last_filename: [128]u8 = undefined,
    last_filename_len: usize = 0,
    count: usize = 0,
    navigation_error: bool = false,
    engine_interrupted: bool = false,

    fn from(ctx: ?*anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn should(ctx: ?*anyopaque, _: types.PageDownloadRequest) bool {
        const self = from(ctx);
        self.should_calls += 1;
        return self.allow;
    }

    fn choose(ctx: ?*anyopaque, req: types.PageDownloadRequest, dest: *types.PageDownloadDestination) void {
        const self = from(ctx);
        self.decide_calls += 1;
        self.pending = dest.*;
        const n = @min(req.suggested_filename.len, self.last_filename.len);
        @memcpy(self.last_filename[0..n], req.suggested_filename[0..n]);
        self.last_filename_len = n;
        self.metadata = req.suggested_filename.len > 0 and req.expected_bytes >= 0;
        if (self.synchronous_cancel) dest.cancel();
        if (self.close_on_decide) |win| {
            self.close_on_decide = null;
            win.close();
        }
    }

    fn complete(ctx: ?*anyopaque, result: types.PageDownloadResult) void {
        const self = from(ctx);
        self.status = result.status;
        self.engine_interrupted = std.mem.eql(u8, result.error_message, "WebView2 interrupted the download");
        self.count += 1;
        if (self.close_on_complete) |win| {
            self.close_on_complete = null;
            win.close();
        }
    }

    fn onNavigationError(ctx: ?*anyopaque, _: []const u8, message: []const u8) void {
        if (!std.mem.eql(u8, message, "WebView2 download interception is unavailable")) return;
        from(ctx).navigation_error = true;
    }

    fn wait(self: *Probe, comptime for_choice: bool) !void {
        const deadline = clock.now() + 40;
        while (true) {
            if (self.navigation_error) return error.DownloadInterceptionUnavailable;
            if (if (for_choice) self.pending != null else self.status != null) return;
            if (for_choice and self.status != null) return error.DownloadFinishedWithoutChoice;
            if (clock.now() >= deadline) return error.Timeout;
            runFor(0.01);
        }
    }

    fn waitShould(self: *Probe) !void {
        const deadline = clock.now() + 40;
        while (self.should_calls == 0) {
            if (self.navigation_error) return error.DownloadInterceptionUnavailable;
            if (clock.now() >= deadline) return error.Timeout;
            runFor(0.01);
        }
    }

    fn resetOutcome(self: *Probe) void {
        self.pending = null;
        self.status = null;
    }
};

fn expectOnlyFile(io: std.Io, dir: std.Io.Dir, name: ?[]const u8) !void {
    const deadline = clock.now() + 2.5;
    while (true) {
        var d = try dir.openDir(io, ".", .{ .iterate = true });
        var unexpected_buf: [256]u8 = undefined;
        var unexpected_len: ?usize = null;
        {
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |entry| {
                if (std.mem.eql(u8, entry.name, "profile")) continue;
                if (name) |n| {
                    if (std.mem.eql(u8, entry.name, n)) continue;
                }
                const n = @min(entry.name.len, unexpected_buf.len);
                @memcpy(unexpected_buf[0..n], entry.name[0..n]);
                unexpected_len = n;
                break;
            }
        }
        const stray_len = unexpected_len orelse return;
        if (clock.now() >= deadline) {
            std.debug.print("unexpected entry remaining in WebView2 download dir: {s}\n", .{unexpected_buf[0..stray_len]});
            return error.TestUnexpectedResult;
        }
        runFor(0.02);
    }
}

fn lockFile(gpa: std.mem.Allocator, path: []const u8) !*anyopaque {
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, path);
    defer gpa.free(path_w);
    const handle = CreateFileW(path_w, 0x80000000, 1, null, 3, 0, null);
    if (handle == null or @intFromPtr(handle) == std.math.maxInt(usize)) return error.FixtureLockFailed;
    return handle.?;
}

test "WebView2 downloads choose, decline, fail, retry, export blob, and leave unset pages alone" {
    if (w.GetEnvironmentVariableW(wv.utf8LitZ("NANOUI_TEST_WEBVIEW2_DOWNLOAD"), null, 0) == 0) return error.SkipZigTest;
    const test_network = w.GetEnvironmentVariableW(wv.utf8LitZ("NANOUI_TEST_WEBVIEW2_NETWORK_INTERRUPTION"), null, 0) != 0;
    const gpa = testing.allocator;
    const io = testing.io;
    const loader = wv.Loader.get() orelse return error.WebView2LoaderMissing;
    const version = loader.runtimeVersion(gpa) orelse return error.WebView2RuntimeMissing;
    defer gpa.free(version);
    if (CoInitializeEx(null, 2) < 0) return error.ComInitFailed;
    defer CoUninitialize();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const profile = try std.fs.path.join(gpa, &.{ base, "profile" });
    defer gpa.free(profile);
    const final = try std.fs.path.join(gpa, &.{ base, "export ü.bin" });
    defer gpa.free(final);
    const blob_final = try std.fs.path.join(gpa, &.{ base, "note.txt" });
    defer gpa.free(blob_final);
    const app = try gpa.create(App);
    app.* = .{ .gpa = gpa, .io = io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true, .webview_profile = profile };
    defer app.destroy();

    const previous = "existing file";
    const payload: [8192]u8 = @splat('D');
    const server = try AttachmentServer.init(gpa, &payload);
    defer server.deinit();

    // Unset PageOptions.download attaches no ICoreWebView2_4 download hook.
    {
        var url_buf: [128]u8 = undefined;
        const ok_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/ok", .{server.port});
        const plain = try app.newWindowImpl(.{ .title = "plain", .visible = false, .content = .{ .page = .{ .url = ok_url } } });
        defer plain.destroyNow();
        plain.startPages();
        const deadline = clock.now() + 30;
        while (!plain.page.?.queue.dom_ready and clock.now() < deadline) runFor(0.01);
        try testing.expect(plain.page.?.queue.dom_ready);
        try testing.expect(plain.page.?.webview != null);
        try testing.expect(plain.page.?.downloads.view4 == null);
    }

    const cases = [_]enum { save, decline, sync_decline, deny, close, navigate, navigate_transfer, close_transfer, close_in_decide, close_in_complete, locked_destination, decline_then_retry, fail_then_retry, interrupted, network_fail, network_interruption }{
        .save, .decline, .sync_decline, .deny, .close, .navigate, .navigate_transfer, .close_transfer, .close_in_decide, .close_in_complete, .locked_destination, .decline_then_retry, .fail_then_retry, .interrupted, .network_fail, .network_interruption,
    };
    for (cases) |mode| {
        if (mode == .network_interruption and !test_network) continue;
        errdefer std.debug.print("WebView2 download case: {s}\n", .{@tagName(mode)});
        try tmp.dir.writeFile(io, .{ .sub_path = "export ü.bin", .data = previous });
        var locked: ?*anyopaque = if (mode == .locked_destination or mode == .fail_then_retry) try lockFile(gpa, final) else null;
        defer if (locked) |h| {
            _ = CloseHandle(h);
        };
        var probe: Probe = .{ .allow = mode != .deny and mode != .decline_then_retry, .synchronous_cancel = mode == .sync_decline };
        var url_buf: [128]u8 = undefined;
        const path = switch (mode) {
            .close_transfer, .interrupted, .navigate_transfer => AttachmentServer.truncated_route,
            .network_fail => AttachmentServer.network_fail_route,
            .network_interruption => AttachmentServer.interrupted_route,
            else => "/dl",
        };
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}{s}", .{ server.port, path });
        const window = try app.newWindowImpl(.{
            .title = "WebView2 download fixture",
            .visible = false,
            .content = .{ .page = .{
                .url = url,
                .defer_initial_load = true,
                .on_load_error_ctx = &probe,
                .on_load_error = Probe.onNavigationError,
                .download = .{ .ctx = &probe, .should_download = Probe.should, .decide_destination = Probe.choose, .on_complete = Probe.complete },
            } },
        });
        defer if (app.windows.items.len != 0) window.destroyNow();
        if (mode == .close_in_decide) probe.close_on_decide = window;
        if (mode == .close_in_complete) probe.close_on_complete = window;
        window.startPages();
        window.page.?.load(url);

        var dl_buf: [128]u8 = undefined;
        const dl_url = try std.fmt.bufPrint(&dl_buf, "http://127.0.0.1:{d}/dl", .{server.port});
        if (mode == .deny) {
            try probe.waitShould();
            runFor(0.25);
            try testing.expectEqual(@as(usize, 0), probe.decide_calls);
            try testing.expectEqual(@as(usize, 0), probe.count);
        } else if (mode == .decline_then_retry) {
            try probe.waitShould();
            runFor(0.15);
            try testing.expectEqual(@as(usize, 0), probe.count);
            probe.allow = true;
            window.page.?.load(dl_url);
            try probe.wait(true);
            probe.pending.?.choose(final);
            try probe.wait(false);
        } else {
            try probe.wait(true);
            try testing.expect(probe.metadata);
            const pending = probe.pending.?;
            switch (mode) {
                .save, .locked_destination, .close_in_complete => pending.choose(final),
                .fail_then_retry => {
                    pending.choose(final);
                    try probe.wait(false);
                    try testing.expectEqual(@as(?types.PageDownloadStatus, .failed), probe.status);
                    _ = CloseHandle(locked.?);
                    locked = null;
                    probe.resetOutcome();
                    window.page.?.load(dl_url);
                    try probe.wait(true);
                    probe.pending.?.choose(final);
                },
                .network_fail => {
                    pending.choose(final);
                    server.releaseNetworkFail();
                    try probe.wait(false);
                    try testing.expectEqual(@as(?types.PageDownloadStatus, .failed), probe.status);
                    try testing.expect(server.network_fail_hits.load(.acquire) >= 1);
                    const kept = try tmp.dir.readFileAlloc(io, "export ü.bin", gpa, .limited(64));
                    defer gpa.free(kept);
                    try testing.expectEqualStrings(previous, kept);
                    probe.resetOutcome();
                    window.page.?.load(dl_url);
                    try probe.wait(true);
                    probe.pending.?.choose(final);
                },
                .decline => pending.cancel(),
                .sync_decline, .close_in_decide => {},
                .close => window.close(),
                .navigate => {
                    var next_buf: [128]u8 = undefined;
                    window.page.?.load(try std.fmt.bufPrint(&next_buf, "http://127.0.0.1:{d}/next", .{server.port}));
                },
                .navigate_transfer => {
                    pending.choose(final);
                    const items = window.page.?.downloads.items.items;
                    try testing.expectEqual(@as(usize, 1), items.len);
                    var got: i64 = 0;
                    const dl_deadline = clock.now() + 10;
                    while (got <= 0 and clock.now() < dl_deadline) {
                        runFor(0.01);
                        _ = download_api.Operation.bytesReceived(items[0].operation, &got);
                    }
                    try testing.expect(got > 0);
                    var next_buf: [128]u8 = undefined;
                    window.page.?.load(try std.fmt.bufPrint(&next_buf, "http://127.0.0.1:{d}/next", .{server.port}));
                },
                .close_transfer => {
                    pending.choose(final);
                    window.close();
                },
                .interrupted, .network_interruption => {
                    pending.choose(final);
                    const items = window.page.?.downloads.items.items;
                    const op = items[0].operation;
                    _ = op.addRef();
                    defer op.release();
                    if (mode == .network_interruption) {
                        try interruptAtOrigin(server, op, &probe);
                    } else {
                        var got: i64 = 0;
                        const dl_deadline = clock.now() + 10;
                        while (got <= 0 and clock.now() < dl_deadline) {
                            runFor(0.01);
                            _ = download_api.Operation.bytesReceived(op, &got);
                        }
                        try testing.expect(got > 0);
                        try testing.expect(download_api.Operation.pause(op) >= 0);
                    }
                },
                .deny, .decline_then_retry => unreachable,
            }
            try probe.wait(false);
            pending.choose(final);
        }
        try expectOnlyFile(io, tmp.dir, "export ü.bin");
        if (mode == .interrupted) try testing.expect(probe.engine_interrupted);
        const want_count: usize = switch (mode) {
            .deny => 0,
            .fail_then_retry, .network_fail => 2,
            else => 1,
        };
        try testing.expectEqual(want_count, probe.count);
        const want_status: ?types.PageDownloadStatus = switch (mode) {
            .deny => null,
            .save, .network_interruption, .decline_then_retry, .fail_then_retry, .network_fail, .close_in_complete => .finished,
            .locked_destination, .interrupted => .failed,
            else => .cancelled,
        };
        try testing.expectEqual(want_status, probe.status);
        const installed = try tmp.dir.readFileAlloc(io, "export ü.bin", gpa, .limited(payload.len * 2 + 1));
        defer gpa.free(installed);
        if (mode == .network_interruption) {
            const rem: [payload.len]u8 = @splat('R');
            try testing.expectEqualSlices(u8, &payload, installed[0..payload.len]);
            try testing.expectEqualSlices(u8, &rem, installed[payload.len..]);
        } else {
            const wrote_payload = switch (mode) {
                .save, .decline_then_retry, .fail_then_retry, .network_fail, .close_in_complete => true,
                else => false,
            };
            try testing.expectEqualStrings(if (wrote_payload) &payload else previous, installed);
        }
        if (locked) |h| {
            _ = CloseHandle(h);
            locked = null;
        }
        try tmp.dir.deleteFile(io, "export ü.bin");
    }

    // Blob <a download="note.txt"> export through PageOptions.download.
    {
        const blob_html =
            \\<!doctype html><script>
            \\window.onload = () => {
            \\  const url = URL.createObjectURL(new Blob(["blob-export-ok"], { type: "text/plain" }));
            \\  const a = document.createElement("a"); a.href = url; a.download = "note.txt";
            \\  document.body.appendChild(a); a.click();
            \\};
            \\</script>
        ;
        const assets = [_]types.Asset{.{ .path = "/index.html", .data = blob_html }};
        var probe: Probe = .{};
        const window = try app.newWindowImpl(.{
            .title = "blob export",
            .visible = false,
            .content = .{ .page = .{
                .url = "/index.html",
                .assets = &assets,
                .download = .{ .ctx = &probe, .should_download = Probe.should, .decide_destination = Probe.choose, .on_complete = Probe.complete },
            } },
        });
        defer window.destroyNow();
        window.startPages();
        try probe.wait(true);
        probe.pending.?.choose(blob_final);
        try probe.wait(false);
        try testing.expectEqual(@as(?types.PageDownloadStatus, .finished), probe.status);
        try testing.expectEqualStrings("note.txt", probe.last_filename[0..probe.last_filename_len]);
        const got = try tmp.dir.readFileAlloc(io, "note.txt", gpa, .limited(64));
        defer gpa.free(got);
        try testing.expectEqualStrings("blob-export-ok", got);
        try expectOnlyFile(io, tmp.dir, "note.txt");
    }
}

fn interruptAtOrigin(server: *AttachmentServer, operation: *wv.Com, probe: *Probe) !void {
    const deadline = clock.now() + 10;
    var received: i64 = 0;
    while (received <= 0 and probe.status == null and clock.now() < deadline) {
        runFor(0.01);
        try testing.expect(download_api.Operation.bytesReceived(operation, &received) >= 0);
    }
    try testing.expect(received > 0);
    server.releaseInterrupted();
    try probe.wait(false);
    try testing.expect(server.interrupted_sent.load(.acquire));
    try testing.expect(server.interrupted_hits.load(.acquire) >= 2);
}
