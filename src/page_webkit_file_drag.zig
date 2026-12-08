//! An AppKit source for a page's copy-only offers of prepared file URLs.
//! AppKit and this module's state are used on the main thread.
const std = @import("std");
const objc = @import("objc.zig");
const drag = @import("window_types.zig").PageFileDrag;

const copy = 1;
const max_files = 64;
var last_gesture: u64 = 0;

extern "CoreGraphics" fn CGEventSourceCounterForEventType(state: i32, event_type: u32) u32;

/// The session-wide release count includes events consumed by tracking loops.
pub fn releaseCount() u32 {
    return CGEventSourceCounterForEventType(0, 2); // Combined session, left mouse up.
}

pub fn nextGesture() drag.Gesture {
    last_gesture += 1;
    return @fromBackingInt(@intCast(last_gesture));
}

pub const Slot = struct {
    active: ?*Session = null,

    pub fn detach(slot: *Slot) void {
        if (slot.active) |session| session.owner = null;
        slot.active = null;
    }

    pub fn start(slot: *Slot, io: std.Io, view: objc.Object, event: objc.Object, offer: drag, gesture: *?drag.Gesture, releases: u32) !void {
        if (slot.active != null) return error.FileDragBusy;
        _ = objc.retain(view);
        defer objc.release(view);
        _ = objc.retain(event);
        defer objc.release(event);
        const window = objc.msg(?objc.Object, view, "window", .{}) orelse return error.NoFileDragGesture;
        if (!pressIsLive(window, event, releases)) return error.NoFileDragGesture;
        try validatePaths(io, offer.paths);

        const pool = objc.Pool.push();
        defer pool.pop();
        const location = objc.msg(objc.CGPoint, event, "locationInWindow", .{});
        const point = objc.msg(objc.CGPoint, view, "convertPoint:fromView:", .{ location, @as(?objc.Object, null) });
        const items = draggingItems(offer.paths, point);

        // File metadata and icon lookups can take time. Check the same
        // press again immediately before giving the offer to AppKit.
        if (gesture.* != offer.gesture or !pressIsLive(window, event, releases)) return error.NoFileDragGesture;
        try slot.begin(view, event, items, offer, gesture);
    }

    fn begin(slot: *Slot, view: objc.Object, event: objc.Object, items: objc.Object, offer: drag, gesture: *?drag.Gesture) !void {
        const state = try std.heap.c_allocator.create(Session);
        state.* = .{ .owner = slot, .token = offer.token, .ctx = offer.ctx, .on_end = offer.on_end };
        const source = objc.msg(objc.Object, sourceClass(), "new", .{});
        // One reference stays with the callback, and one keeps the receiver
        // alive until begin returns (even if AppKit ends it inline).
        _ = objc.retain(source);
        defer objc.release(source);
        objc.setZig(source, state);
        slot.active = state;
        gesture.* = null;
        const session = objc.msg(?objc.Object, view, "beginDraggingSessionWithItems:event:source:", .{ items, event, source });
        if (session == null) {
            if (objc.getZig(Session, source)) |unstarted| {
                _ = unstarted.complete();
                objc.setZig(source, null);
                std.heap.c_allocator.destroy(unstarted);
                objc.release(source);
                return error.FileDragNotStarted;
            }
        }
    }
};

fn draggingItems(paths: []const []const u8, point: objc.CGPoint) objc.Object {
    const items = objc.msg(objc.Object, objc.class("NSMutableArray"), "arrayWithCapacity:", .{paths.len});
    const workspace = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
    for (paths) |path| {
        const name = objc.nsString(path);
        const url = objc.msg(objc.Object, objc.class("NSURL"), "fileURLWithPath:", .{name});
        const item = objc.msg(objc.Object, objc.alloc("NSDraggingItem"), "initWithPasteboardWriter:", .{url});
        defer objc.release(item);
        const icon = objc.msg(objc.Object, workspace, "iconForFile:", .{name});
        const frame: objc.CGRect = .{ .origin = point, .size = .{ .width = 48, .height = 48 } };
        objc.msg(void, item, "setDraggingFrame:contents:", .{ frame, icon });
        objc.msg(void, items, "addObject:", .{item});
    }
    return items;
}

fn pressIsLive(window: objc.Object, event: objc.Object, releases: u32) bool {
    const app = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
    return objc.msg(objc.BOOL, app, "isActive", .{}) != objc.NO and
        objc.msg(?objc.Object, event, "window", .{}) == window and
        objc.msg(objc.NSUInteger, event, "type", .{}) == 1 and
        objc.msg(objc.BOOL, window, "isKeyWindow", .{}) != objc.NO and
        objc.msg(objc.NSUInteger, objc.class("NSEvent"), "pressedMouseButtons", .{}) & 1 != 0 and
        releaseCount() == releases;
}

const Session = struct {
    owner: ?*Slot,
    token: u64,
    ctx: ?*anyopaque,
    on_end: drag.End,

    /// Release the slot before app code runs, so it can close the page or
    /// start another offer without reaching this session.
    fn complete(state: *Session) bool {
        const owner = state.owner orelse return false;
        owner.active = null;
        state.owner = null;
        return true;
    }
};

fn validatePaths(io: std.Io, paths: []const []const u8) !void {
    if (paths.len == 0 or paths.len > max_files) return error.FileDragCount;
    for (paths) |path| {
        if (path.len < 2 or path.len >= std.Io.Dir.max_path_bytes or path[0] != '/' or
            std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path))
            return error.InvalidFileDragPath;
        const metadata = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (metadata.kind != .file) return error.InvalidFileDragPath;
    }
}

fn sourceClass() objc.Class {
    return objc.defineClass(.{
        .name = "NanoUIPageFileDragSource",
        .protocols = &.{"NSDraggingSource"},
        .methods = &.{
            .{ .name = "draggingSession:sourceOperationMaskForDraggingContext:", .imp = &operationMask, .types = "Q@:@q" },
            .{ .name = "draggingSession:endedAtPoint:operation:", .imp = &ended, .types = "v@:@{CGPoint=dd}Q" },
        },
    });
}

fn operationMask(_: objc.Object, _: objc.SEL, _: objc.Object, _: objc.NSInteger) callconv(.c) objc.NSUInteger {
    return copy;
}

fn ended(source: objc.Object, _: objc.SEL, _: objc.Object, _: objc.CGPoint, operation: objc.NSUInteger) callconv(.c) void {
    const state = objc.getZig(Session, source) orelse return;
    objc.setZig(source, null);
    defer std.heap.c_allocator.destroy(state);
    defer objc.release(source);
    if (state.complete()) state.on_end(state.ctx, state.token, if (operation & copy != 0) .copied else .cancelled);
}

test "outbound page file drag rejects an invalid batch before AppKit" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    try std.testing.expectError(error.FileDragCount, validatePaths(std.testing.io, &.{}));
    const oversized: [max_files + 1][]const u8 = @splat("/tmp/prepared.epub");
    try std.testing.expectError(error.FileDragCount, validatePaths(std.testing.io, &oversized));
    try std.testing.expectError(error.InvalidFileDragPath, validatePaths(std.testing.io, &.{"relative"}));
    try std.testing.expectError(error.InvalidFileDragPath, validatePaths(std.testing.io, &.{"/tmp/a\x00b"}));
}

test "outbound page file drag delivers the native result once while its owner lives" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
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
    const pool = objc.Pool.push();
    defer pool.pop();
    var probe: Probe = .{};
    var slot: Slot = .{};
    for ([_]objc.NSUInteger{ copy, 0, copy }, 0..) |operation, i| {
        const source = objc.msg(objc.Object, sourceClass(), "new", .{});
        _ = objc.retain(source);
        defer objc.release(source);
        const state = try std.heap.c_allocator.create(Session);
        state.* = .{ .owner = &slot, .ctx = &probe, .token = 42 + @as(u64, @intCast(i)), .on_end = Probe.done };
        slot.active = state;
        objc.setZig(source, state);

        if (i == 2) slot.detach();
        for (0..2) |_| {
            objc.msg(void, source, "draggingSession:endedAtPoint:operation:", .{ source, objc.CGPoint{}, operation });
        }
        try std.testing.expectEqual(null, slot.active);
        try std.testing.expectEqual(@min(i + 1, 2), probe.calls);
        try std.testing.expectEqual(if (i == 0) @as(u64, 42) else 43, probe.token);
        try std.testing.expectEqual(if (i == 0) drag.Result.copied else .cancelled, probe.result);
    }
}

test "outbound page file drag releases the slot when AppKit refuses to start" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const Probe = struct {
        fn decline(_: objc.Object, _: objc.SEL, _: objc.Object, _: objc.Object, _: objc.Object) callconv(.c) ?objc.Object {
            return null;
        }

        fn done(_: ?*anyopaque, _: u64, _: drag.Result) void {
            unreachable;
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const holder = objc.defineClass(.{
        .name = "NanoUIRefusedFileDragTest",
        .methods = &.{.{ .name = "beginDraggingSessionWithItems:event:source:", .imp = &Probe.decline, .types = "@@:@@@" }},
    });
    const view = objc.msg(objc.Object, holder, "new", .{});
    defer objc.release(view);
    var slot: Slot = .{};
    var gesture: ?drag.Gesture = nextGesture();
    try std.testing.expectError(error.FileDragNotStarted, slot.begin(view, view, view, .{
        .paths = &.{"/tmp/prepared.epub"},
        .gesture = gesture.?,
        .token = 1,
        .on_end = Probe.done,
    }, &gesture));
    try std.testing.expectEqual(null, slot.active);
    try std.testing.expectEqual(null, gesture);
}

test "outbound page file drag rejects an offer captured during a previous press" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const Page = @import("page_webkit.zig").Page;
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag_releases = releaseCount();
    page.file_drag_gesture = nextGesture();
    const stale = page.fileDragGesture().?;
    page.invalidateFileDragGesture();
    page.file_drag_gesture = nextGesture();
    const current = page.fileDragGesture().?;
    try std.testing.expectError(error.NoFileDragGesture, page.startFileDrag(.{
        .paths = &.{"/tmp/prepared.epub"},
        .gesture = stale,
        .token = 1,
        .on_end = struct {
            fn done(_: ?*anyopaque, _: u64, _: drag.Result) void {
                unreachable;
            }
        }.done,
    }));
    try std.testing.expectEqual(current, page.fileDragGesture());
    page.invalidateFileDragGesture();
    try std.testing.expectEqual(null, page.fileDragGesture());
}

test "outbound page file drag does not expose a press that has been released" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const Page = @import("page_webkit.zig").Page;
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag_releases = releaseCount() -% 1;
    page.file_drag_gesture = nextGesture();
    try std.testing.expectEqual(null, page.fileDragGesture());
}

test "outbound page file drag requires every path to be an existing regular file" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "book.epub", .data = "fixture" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const gpa = std.testing.allocator;
    const file = try std.fs.path.join(gpa, &.{ base, "book.epub" });
    defer gpa.free(file);
    const missing = try std.fs.path.join(gpa, &.{ base, "absent.epub" });
    defer gpa.free(missing);
    try validatePaths(io, &.{file});
    try std.testing.expectError(error.FileNotFound, validatePaths(io, &.{ file, missing }));
    try std.testing.expectError(error.InvalidFileDragPath, validatePaths(io, &.{base}));
}

test "outbound page file drag prepares both file URLs in one AppKit offer" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const names = [_][]const u8{ "first export.txt", "第二 export.txt" };
    var paths: [names.len][]const u8 = undefined;
    var count: usize = 0;
    defer for (paths[0..count]) |path| gpa.free(path);
    for (names) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });
        paths[count] = try std.fs.path.join(gpa, &.{ root, name });
        count += 1;
    }
    try validatePaths(io, &paths);
    const pool = objc.Pool.push();
    defer pool.pop();
    const items = draggingItems(&paths, .{});
    try std.testing.expectEqual(paths.len, objc.msg(objc.NSUInteger, items, "count", .{}));
    for (paths, 0..) |path, index| {
        const item = objc.msg(objc.Object, items, "objectAtIndex:", .{index});
        const url = objc.msg(objc.Object, item, "item", .{});
        try std.testing.expect(objc.msg(objc.BOOL, url, "isFileURL", .{}) != objc.NO);
        try std.testing.expectEqualStrings(path, objc.fromNSString(objc.msg(?objc.Object, url, "path", .{})));
    }
}

test "outbound page file drag navigation invalidates the press alongside download delegation" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const Page = @import("page_webkit.zig").Page;
    const nav = @import("page_webkit_nav.zig");
    const pool = objc.Pool.push();
    defer pool.pop();
    const delegate = objc.msg(objc.Object, nav.delegateClass(), "new", .{});
    defer objc.release(delegate);
    var page: Page = undefined;
    page.queue.dead = false;
    page.file_drag_releases = releaseCount();
    page.file_drag_gesture = nextGesture();
    objc.setZig(delegate, &page);
    defer objc.setZig(delegate, null);
    try std.testing.expect(objc.msg(objc.BOOL, delegate, "respondsToSelector:", .{objc.sel("webView:navigationResponse:didBecomeDownload:")}) != objc.NO);
    objc.msg(void, delegate, "webView:didStartProvisionalNavigation:", .{ delegate, delegate });
    try std.testing.expectEqual(null, page.fileDragGesture());
}
