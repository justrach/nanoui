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
extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: u32,
    share: u32,
    security: ?*anyopaque,
    disposition: u32,
    flags: u32,
    template: ?*anyopaque,
) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CloseHandle(?*anyopaque) callconv(.winapi) i32;

const Probe = struct {
    allow: bool = true,
    pending: ?types.PageDownloadDestination = null,
    synchronous_cancel: bool = false,
    metadata: bool = false,
    status: ?types.PageDownloadStatus = null,
    count: usize = 0,
    navigation_error: bool = false,
    engine_interrupted: bool = false,

    fn from(ctx: ?*anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn should(ctx: ?*anyopaque, _: types.PageDownloadRequest) bool {
        return from(ctx).allow;
    }

    fn choose(ctx: ?*anyopaque, req: types.PageDownloadRequest, dest: *types.PageDownloadDestination) void {
        const self = from(ctx);
        self.pending = dest.*;
        if (self.synchronous_cancel) dest.cancel();
        self.metadata = std.mem.endsWith(u8, req.suggested_filename, ".bin") and
            std.mem.eql(u8, req.mime_type, "application/octet-stream") and req.expected_bytes > 0;
    }

    fn complete(ctx: ?*anyopaque, result: types.PageDownloadResult) void {
        const self = from(ctx);
        self.status = result.status;
        self.engine_interrupted = std.mem.eql(u8, result.error_message, "WebView2 interrupted the download");
        self.count += 1;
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
};

test "WebView2 downloads choose, decline, fail, and cancel exactly once" {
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
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
        .webview_profile = profile,
    };
    defer app.destroy();

    const previous = "existing file";
    const payload: [8192]u8 = @splat('D');
    const server = try AttachmentServer.init(gpa, &payload);
    defer server.deinit();
    const cases = [_]enum { save, decline, sync_decline, deny, close, navigate, close_transfer, locked_destination, interrupted, network_interruption }{
        .save, .decline, .sync_decline, .deny, .close, .navigate, .close_transfer, .locked_destination, .interrupted, .network_interruption,
    };
    for (cases) |mode| {
        if (mode == .network_interruption and !test_network) continue;
        errdefer std.debug.print("WebView2 download case: {s}\n", .{@tagName(mode)});
        try tmp.dir.writeFile(io, .{ .sub_path = "export ü.bin", .data = previous });
        const locked = if (mode == .locked_destination) blk: {
            const path_w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, final);
            defer gpa.free(path_w);
            // Permit reads, but deny deletes and renames while replacing the file.
            const handle = CreateFileW(path_w, 0x80000000, 1, null, 3, 0, null);
            if (handle == null or @intFromPtr(handle) == std.math.maxInt(usize)) return error.FixtureLockFailed;
            break :blk handle;
        } else null;
        defer if (locked) |handle| {
            _ = CloseHandle(handle);
        };
        var probe: Probe = .{ .allow = mode != .deny, .synchronous_cancel = mode == .sync_decline };
        var url_buf: [128]u8 = undefined;
        const path = switch (mode) {
            .close_transfer, .interrupted => AttachmentServer.truncated_route,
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
                .download = .{
                    .ctx = &probe,
                    .should_download = Probe.should,
                    .decide_destination = Probe.choose,
                    .on_complete = Probe.complete,
                },
            } },
        });
        defer if (app.windows.items.len != 0) window.destroyNow();
        window.startPages();
        window.page.?.load(url);
        if (mode != .deny) {
            try probe.wait(true);
            try testing.expect(probe.metadata);
            const pending = probe.pending.?;
            switch (mode) {
                .save, .locked_destination => pending.choose(final),
                .decline => pending.cancel(),
                .sync_decline => {},
                .close => window.close(),
                .navigate => {
                    var next_buf: [128]u8 = undefined;
                    const next_url = try std.fmt.bufPrint(&next_buf, "http://127.0.0.1:{d}/next", .{server.port});
                    window.page.?.load(next_url);
                },
                .close_transfer => {
                    pending.choose(final);
                    window.close();
                },
                .interrupted, .network_interruption => {
                    pending.choose(final);
                    try testing.expect(probe.status == null);
                    const items = window.page.?.downloads.items.items;
                    try testing.expectEqual(@as(usize, 1), items.len);
                    const operation = items[0].operation;
                    _ = operation.addRef();
                    defer operation.release();
                    if (mode == .network_interruption) {
                        try interruptAtOrigin(server, operation, &probe);
                    } else {
                        // The loopback server is holding the body open. Pause
                        // moves the real engine to Interrupted without waiting
                        // for Chromium's network retry policy.
                        try testing.expect(download_api.Operation.pause(operation) >= 0);
                    }
                },
                .deny => unreachable,
            }
            try probe.wait(false);
            pending.choose(final);
        } else try probe.wait(false);
        runFor(0.05);
        try testing.expectEqual(@as(usize, 1), probe.count);
        if (mode == .interrupted) try testing.expect(probe.engine_interrupted);
        try testing.expectEqual(@as(?types.PageDownloadStatus, switch (mode) {
            .save, .network_interruption => .finished,
            .locked_destination, .interrupted => .failed,
            else => .cancelled,
        }), probe.status);
        const installed = try tmp.dir.readFileAlloc(io, "export ü.bin", gpa, .limited(payload.len * 2 + 1));
        defer gpa.free(installed);
        if (mode == .network_interruption) {
            const remainder: [payload.len]u8 = @splat('R');
            try testing.expectEqual(payload.len * 2, installed.len);
            try testing.expectEqualSlices(u8, &payload, installed[0..payload.len]);
            try testing.expectEqualSlices(u8, &remainder, installed[payload.len..]);
        } else try testing.expectEqualStrings(if (mode == .save) &payload else previous, installed);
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
    try testing.expect(probe.status == null);
    try testing.expectEqual(@as(u32, 1), server.interrupted_hits.load(.acquire));
    server.releaseInterrupted();
    defer {
        var state: download_api.Operation.State = .in_progress;
        var reason: i32 = 0;
        _ = download_api.Operation.state(operation, &state);
        _ = download_api.Operation.interruptReason(operation, &reason);
        std.debug.print("WebView2 origin interruption: bytes={d}, origin_closed={}, requests={d}, state={s}, reason={d}\n", .{
            received, server.interrupted_sent.load(.acquire), server.interrupted_hits.load(.acquire), @tagName(state), reason,
        });
    }
    try probe.wait(false);
    try testing.expect(server.interrupted_sent.load(.acquire));
    try testing.expect(server.interrupted_hits.load(.acquire) >= 2);
}
