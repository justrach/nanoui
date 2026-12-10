//! More of `PageOptions.download` in WebKitGTK, with `tests_page_download.zig`'s
//! fixtures: whose downloads a page takes (subframes, views sharing a web
//! context or network session), a window closed from `on_complete`, and the
//! adapter's pure decisions.
const std = @import("std");
const testing = std.testing;
const gtk = @import("gtk.zig");
const wk = @import("webkit.zig");
const t = @import("tests_page_download.zig");
const page_download = @import("page_download.zig");
const wt = @import("../window_types.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const runFor = @import("../platform.zig").runFor;
const AttachmentServer = @import("../tests_page_download_server.zig").AttachmentServer;

test "a short body fails only against a length the server gave for the bytes themselves" {
    const unknown: u64 = @bitCast(@as(i64, -1));
    try testing.expect(page_download.endsShort(10, "", 9));
    try testing.expect(page_download.endsShort(10, "identity", 9));
    try testing.expect(page_download.endsShort(10, "", null));
    try testing.expect(!page_download.endsShort(10, "", 10));
    // No length: 0 from libsoup, or -1 through a guint64.
    try testing.expect(!page_download.endsShort(0, "", 9));
    try testing.expect(!page_download.endsShort(unknown, "", 9));
    try testing.expect(!page_download.endsShort(unknown, "", null));
    // An encoded body's length is not the file's.
    try testing.expect(!page_download.endsShort(10, "gzip", 4));
}

test "Content-Disposition reads as WebKit reads an attachment" {
    try testing.expect(page_download.isAttachment("attachment"));
    try testing.expect(page_download.isAttachment(" Attachment; filename=\"a.bin\""));
    try testing.expect(page_download.isAttachment("attachment ;filename=a"));
    try testing.expect(!page_download.isAttachment("inline; filename=a"));
    try testing.expect(!page_download.isAttachment("attachments"));
    try testing.expect(!page_download.isAttachment(""));
}

fn hits(srv: *AttachmentServer) bool {
    return srv.raw_hits.load(.acquire) >= 1 and srv.dl_hits.load(.acquire) >= 1;
}

test "a subframe's bytes are not forced into a download, and its attachment is not the main frame's" {
    const gpa = testing.allocator;
    const srv = try AttachmentServer.init(gpa, &t.expected_bytes);
    defer srv.deinit();
    const app = try t.makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try t.tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try t.join(base, "frame.bin");
    defer gpa.free(dest_path);

    // A host that takes main-frame downloads only.
    var cap: t.Capture = .{ .gpa = gpa, .target_path = dest_path, .allow_next = false };
    defer cap.deinit();
    var b1: [128]u8 = undefined;
    const win = try app.newWindow(.{ .title = "frames", .content = .{ .page = .{
        .url = try t.serverUrl(&b1, srv, AttachmentServer.frames_route),
        .private = true,
        .download = cap.options(),
    } } });
    try t.until(srv, hits);
    try t.until(&cap, struct {
        fn done(c: *t.Capture) bool {
            return c.should_calls >= 1;
        }
    }.done);
    runFor(0.5);
    // Only the attachment was offered, as a subframe's; the bytes a frame
    // can't show were not.
    try testing.expectEqual(@as(usize, 1), cap.should_calls);
    try testing.expectEqual(false, cap.last_main_frame.?);
    try testing.expectEqual(@as(usize, 0), cap.decide_calls);
    try testing.expectEqual(@as(usize, 0), cap.completions);
    try t.expectOnlyFile(tmp, null);
    win.close();
    try testing.expectEqual(@as(usize, 0), cap.completions);
}

test "views sharing one web context or network session take only their own downloads" {
    const gpa = testing.allocator;
    const app = try t.makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try t.tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try t.join(base, "shared.bin");
    defer gpa.free(dest_path);

    var mine: t.Capture = .{ .gpa = gpa, .target_path = dest_path };
    defer mine.deinit();
    var other: t.Capture = .{ .gpa = gpa, .target_path = dest_path };
    defer other.deinit();
    // Not private: both are the app's one profile, so both handlers hear
    // every download it starts.
    var wins: [2]*Window = undefined;
    for ([_]*t.Capture{ &mine, &other }, 0..) |cap, i| {
        wins[i] = try app.newWindow(.{ .title = "shared", .content = .{ .page = .{
            .url = "/index.html",
            .assets = &t.export_assets,
            .download = cap.options(),
        } } });
        try t.waitReady(wins[i]);
    }
    try testing.expect(wins[0].page.?.downloads.source == wins[1].page.?.downloads.source);

    t.trigger(wins[0]);
    try t.waitCompletions(&mine, 1);
    runFor(0.3);
    try testing.expectEqual(wt.PageDownloadStatus.finished, mine.last_status.?);
    try testing.expectEqual(true, mine.last_main_frame.?);
    try testing.expectEqual(@as(usize, 0), other.should_calls);
    try testing.expectEqual(@as(usize, 0), other.decide_calls);
    try testing.expectEqual(@as(usize, 0), other.completions);
    const written = try tmp.dir.readFileAlloc(testing.io, "shared.bin", gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &t.expected_bytes, written);
}

test "a window closed from on_complete closes once, with nothing left behind" {
    const gpa = testing.allocator;
    const app = try t.makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try t.tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try t.join(base, "last.bin");
    defer gpa.free(dest_path);

    var cap: t.Capture = .{ .gpa = gpa, .target_path = dest_path };
    defer cap.deinit();
    const win = try t.exportPage(app, &cap);
    cap.close_in_complete = win;
    const before = app.windows.items.len;
    t.trigger(win);
    try t.waitCompletions(&cap, 1);
    runFor(0.3);
    try testing.expectEqual(@as(usize, 1), cap.completions);
    try testing.expectEqual(wt.PageDownloadStatus.finished, cap.last_status.?);
    try testing.expectEqual(before - 1, app.windows.items.len);
    try t.expectOnlyFile(tmp, "last.bin");
}

test "a download-started arriving after its window closed is cancelled while WebKit holds the view" {
    const gpa = testing.allocator;
    const app = try t.makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try t.tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try t.join(base, "late.bin");
    defer gpa.free(dest_path);

    var cap: t.Capture = .{ .gpa = gpa, .target_path = dest_path };
    defer cap.deinit();
    const win = try app.newWindow(.{ .title = "late", .content = .{ .page = .{
        .url = "/index.html",
        .assets = &t.export_assets,
        .download = cap.options(),
    } } });
    try t.waitReady(win);

    const view = win.page.?.view;
    const source = win.page.?.downloads.source.?;
    // Simulate WebKit holding an extra ref across win.close().
    _ = gtk.api.g_object_ref_sink(view);
    var view_released = false;
    defer if (!view_released) gtk.api.g_object_unref(view);

    const Observer = struct {
        view: *anyopaque,
        source: *anyopaque,
        started_signal: c_ulong = 0,
        download: ?*anyopaque = null,
        decide_signal: c_ulong = 0,
        finished_signal: c_ulong = 0,
        failed_signal: c_ulong = 0,
        started: usize = 0,
        decide_calls: usize = 0,
        finished_without_failed: bool = false,
        failed_calls: usize = 0,

        fn detachDownload(self: *@This()) void {
            const dl = self.download orelse return;
            if (self.decide_signal != 0) gtk.api.g_signal_handler_disconnect(dl, self.decide_signal);
            if (self.finished_signal != 0) gtk.api.g_signal_handler_disconnect(dl, self.finished_signal);
            if (self.failed_signal != 0) gtk.api.g_signal_handler_disconnect(dl, self.failed_signal);
            self.decide_signal = 0;
            self.finished_signal = 0;
            self.failed_signal = 0;
            gtk.api.g_object_unref(dl);
            self.download = null;
        }

        fn deinit(self: *@This()) void {
            self.detachDownload();
            if (self.started_signal != 0) {
                gtk.api.g_signal_handler_disconnect(self.source, self.started_signal);
                self.started_signal = 0;
            }
        }

        fn onStarted(_: *anyopaque, download: *anyopaque, data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            const v = wk.dl_api.webkit_download_get_web_view(download) orelse return;
            if (v != self.view) return;
            self.started += 1;
            self.detachDownload();
            self.download = gtk.api.g_object_ref_sink(download);
            self.decide_signal = gtk.api.g_signal_connect_data(download, "decide-destination", @ptrCast(&onDecide), self, null, 0);
            self.finished_signal = gtk.api.g_signal_connect_data(download, "finished", @ptrCast(&onFinished), self, null, 0);
            self.failed_signal = gtk.api.g_signal_connect_data(download, "failed", @ptrCast(&onFailed), self, null, 0);
        }

        fn onDecide(_: *anyopaque, _: ?[*:0]const u8, data: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.decide_calls += 1;
            return 1;
        }

        fn onFinished(_: *anyopaque, data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            if (self.failed_calls == 0) self.finished_without_failed = true;
        }

        fn onFailed(_: *anyopaque, _: *anyopaque, data: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.failed_calls += 1;
        }
    };

    var obs: Observer = .{ .view = view, .source = source };
    defer obs.deinit();
    obs.started_signal = gtk.api.g_signal_connect_data(source, "download-started", @ptrCast(&Observer.onStarted), &obs, null, 0);

    t.trigger(win);
    win.close();

    if (gtk.v4) {
        try testing.expect(page_download.orphanCount() >= 1);
        try t.until(&obs, struct {
            fn done(o: *Observer) bool {
                return o.started >= 1 and o.failed_calls >= 1;
            }
        }.done);
        runFor(0.25);
        try testing.expectEqual(@as(usize, 1), obs.started);
        try testing.expectEqual(@as(usize, 0), obs.decide_calls);
        try testing.expect(!obs.finished_without_failed);
        try testing.expect(obs.failed_calls >= 1);
    } else {
        runFor(0.25);
    }
    try testing.expectEqual(@as(usize, 0), cap.should_calls);
    try testing.expectEqual(@as(usize, 0), cap.decide_calls);
    try testing.expectEqual(@as(usize, 0), cap.completions);
    try t.expectOnlyFile(tmp, null);

    obs.detachDownload();
    gtk.api.g_object_unref(view);
    view_released = true;
    try testing.expectEqual(@as(usize, 0), page_download.orphanCount());
}

test "synchronous dest.cancel settles once and leaves the existing file intact" {
    const gpa = testing.allocator;
    const srv = try AttachmentServer.init(gpa, &t.expected_bytes);
    defer srv.deinit();
    const app = try t.makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try t.tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try t.join(base, "keep.bin");
    defer gpa.free(dest_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep.bin", .data = "keep-sync-cancel" });

    var cap: t.Capture = .{ .gpa = gpa, .target_path = "" };
    defer cap.deinit();
    var buf: [128]u8 = undefined;
    const win = try app.newWindow(.{ .title = "sync-cancel", .content = .{ .page = .{
        .url = try t.serverUrl(&buf, srv, "/dl"),
        .private = true,
        .download = cap.options(),
    } } });
    defer win.close();
    try t.waitCompletions(&cap, 1);
    runFor(0.2);
    try testing.expectEqual(@as(usize, 1), cap.should_calls);
    try testing.expectEqual(@as(usize, 1), cap.decide_calls);
    try testing.expectEqual(@as(usize, 1), cap.completions);
    try testing.expectEqual(wt.PageDownloadStatus.cancelled, cap.last_status.?);
    const kept = try tmp.dir.readFileAlloc(testing.io, "keep.bin", gpa, .limited(64));
    defer gpa.free(kept);
    try testing.expectEqualStrings("keep-sync-cancel", kept);
    try t.expectOnlyFile(tmp, "keep.bin");
}

test "network failure reports failed, preserves existing file, and retry on the same window succeeds" {
    const gpa = testing.allocator;
    const srv = try AttachmentServer.init(gpa, &t.expected_bytes);
    defer srv.deinit();
    const app = try t.makeApp(gpa);
    defer app.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try t.tempBase(tmp);
    defer gpa.free(base);
    const dest_path = try t.join(base, "retry.bin");
    defer gpa.free(dest_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "retry.bin", .data = "previous-data" });

    var cap: t.Capture = .{ .gpa = gpa, .defer_decision = true, .target_path = dest_path };
    defer cap.deinit();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const win = try app.newWindow(.{ .title = "network-fail", .content = .{ .page = .{
        .url = try t.serverUrl(&b1, srv, AttachmentServer.network_fail_route),
        .private = true,
        .download = cap.options(),
    } } });
    defer win.close();
    try t.waitPending(&cap);
    cap.answer(dest_path);
    srv.releaseNetworkFail();
    try t.waitCompletions(&cap, 1);
    runFor(0.2);
    try testing.expect(srv.network_fail_hits.load(.acquire) >= 1);
    try testing.expectEqual(@as(usize, 1), cap.completions);
    try testing.expectEqual(wt.PageDownloadStatus.failed, cap.last_status.?);
    const kept = try tmp.dir.readFileAlloc(testing.io, "retry.bin", gpa, .limited(64));
    defer gpa.free(kept);
    try testing.expectEqualStrings("previous-data", kept);
    try t.expectOnlyFile(tmp, "retry.bin");

    win.setPageUrl(try t.serverUrl(&b2, srv, "/dl"));
    try t.waitPending(&cap);
    cap.answer(dest_path);
    try t.waitCompletions(&cap, 2);
    runFor(0.2);
    try testing.expectEqual(@as(usize, 2), cap.completions);
    try testing.expectEqual(wt.PageDownloadStatus.finished, cap.last_status.?);
    const written = try tmp.dir.readFileAlloc(testing.io, "retry.bin", gpa, .limited(4096));
    defer gpa.free(written);
    try testing.expectEqualSlices(u8, &t.expected_bytes, written);
    try t.expectOnlyFile(tmp, "retry.bin");
}

test "cancellation matching checks domain and missing download APIs fail closed" {
    const Lookup = struct {
        fn find(name: [*:0]const u8) callconv(.c) u32 {
            const s = std.mem.span(name);
            if (std.mem.eql(u8, s, "WebKitDownloadError")) return 11;
            if (std.mem.eql(u8, s, "WebKitNetworkError")) return 22;
            return 0;
        }
    };
    try testing.expect(page_download.matchesCancellation(11, 400, Lookup.find));
    try testing.expect(page_download.matchesCancellation(22, 302, Lookup.find));
    try testing.expect(!page_download.matchesCancellation(11, 302, Lookup.find));
    try testing.expect(!page_download.matchesCancellation(0, 400, Lookup.find));
    try testing.expect(!page_download.matchesCancellation(99, 400, Lookup.find));

    if (!gtk.ready()) return error.SkipZigTest;
    const app = try t.makeApp(testing.allocator);
    defer app.destroy();
    const saved = wk.has_download_api;
    wk.has_download_api = false;
    defer wk.has_download_api = saved;
    var cap: t.Capture = .{ .gpa = testing.allocator };
    defer cap.deinit();
    try testing.expectError(error.Unsupported, app.newWindow(.{ .title = "unsupported", .content = .{ .page = .{
        .url = "/index.html",
        .assets = &t.export_assets,
        .download = cap.options(),
    } } }));
}
