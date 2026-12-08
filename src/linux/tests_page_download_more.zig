//! More of `PageOptions.download` in WebKitGTK, with `tests_page_download.zig`'s
//! fixtures: whose downloads a page takes (subframes, views sharing a web
//! context or network session), a window closed from `on_complete`, and the
//! adapter's pure decisions.
const std = @import("std");
const testing = std.testing;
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
