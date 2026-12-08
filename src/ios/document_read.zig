//! A document picked in place stays inside its coordinated, scoped read.
const std = @import("std");
const objc = @import("../objc.zig");
const Window = @import("window.zig").Window;
const dialog = @import("dialog.zig");

pub const Result = enum { finished, cancelled, too_large, failed };
pub const Options = struct {
    extensions: []const []const u8 = &.{},
    max_bytes: u64,
    ctx: ?*anyopaque = null,
    /// Worker thread. Consume the bytes before returning. False stops reading.
    on_chunk: *const fn (?*anyopaque, []const u8) bool,
    /// Main thread, once, after the provider grant has been released.
    on_complete: *const fn (?*anyopaque, Result) void,
};

pub const Request = struct {
    owner: ?*Window,
    options: Options,
    extensions: std.heap.ArenaAllocator,
    picker: ?dialog.ActiveDocumentPicker = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    url: ?objc.Object = null,
    coordinator: ?objc.Object = null,
    result: Result = .failed,

    pub fn closeOwner(request: *Request) void {
        request.owner = null;
        request.cancelled.store(true, .release);
        if (request.picker) |picker| picker.cancel();
        if (request.coordinator) |coordinator| objc.msg(void, coordinator, "cancel", .{});
    }

    fn work(request: *Request) void {
        {
            const pool = objc.Pool.push();
            defer pool.pop();
            const url = request.url.?;
            defer objc.release(url);
            request.coordinate(url);
        }
        objc.dispatchMain(request, complete);
    }

    fn coordinate(request: *Request, url: objc.Object) void {
        if (request.cancelled.load(.acquire)) return;
        if (!objc.msg(objc.BOOL, url, "startAccessingSecurityScopedResource", .{})) return;
        defer objc.msg(void, url, "stopAccessingSecurityScopedResource", .{});
        const coordinator = request.coordinator.?;
        var block = objc.Block(Request, &.{objc.Object}).init(request, read);
        var failure: ?objc.Object = null;
        objc.msg(void, coordinator, "coordinateReadingItemAtURL:options:error:byAccessor:", .{
            url, @as(objc.NSUInteger, 0), &failure, &block,
        });
        if (failure != null) request.result = .failed;
    }

    fn read(request: *Request, url: objc.Object) void {
        if (request.cancelled.load(.acquire)) return;
        const path = objc.fromNSString(objc.msg(?objc.Object, url, "path", .{}));
        if (!std.fs.path.isAbsolute(path)) return;
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        const file = std.Io.Dir.openFileAbsolute(io, path, .{ .allow_directory = false }) catch return;
        defer file.close(io);
        const info = file.stat(io) catch return;
        if (info.kind != .file) return;
        if (info.size > request.options.max_bytes) {
            request.result = .too_large;
            return;
        }

        var bytes: [32 * 1024]u8 = undefined;
        var remaining = request.options.max_bytes;
        while (!request.cancelled.load(.acquire)) {
            const len = if (remaining < bytes.len) @as(usize, @intCast(remaining)) + 1 else bytes.len;
            const size = file.readStreaming(io, &.{bytes[0..len]}) catch |err| {
                if (err == error.EndOfStream) request.result = .finished;
                return;
            };
            if (size > remaining) {
                request.result = .too_large;
                return;
            }
            if (request.cancelled.load(.acquire)) return;
            remaining -= size;
            if (size != 0 and !request.options.on_chunk(request.options.ctx, bytes[0..size])) {
                request.result = .cancelled;
                return;
            }
        }
    }

    fn complete(ctx: ?*anyopaque) callconv(.c) void {
        const request: *Request = @ptrCast(@alignCast(ctx.?));
        if (request.owner) |owner| owner.scoped_document = null;
        const done = request.options.on_complete;
        const user = request.options.ctx;
        const result = if (request.cancelled.load(.acquire)) .cancelled else request.result;
        if (request.coordinator) |coordinator| objc.release(coordinator);
        request.extensions.deinit();
        std.heap.c_allocator.destroy(request);
        done(user, result);
    }
};

/// Call from App.soon on the main thread. The window owns the picker and
/// cancellation. Keep the callback context valid until on_complete.
pub fn open(owner: *Window, options: Options) !void {
    if (!objc.isMainThread()) return error.NotMainThread;
    if (owner.closed or !owner.shown) return error.DocumentOwnerUnavailable;
    if (owner.scoped_document != null) return error.DocumentReaderBusy;
    const controller = owner.controller orelse return error.DocumentOwnerUnavailable;
    if (objc.msg(?objc.Object, controller, "presentedViewController", .{}) != null or
        @import("app.zig").App.moving(controller)) return error.DocumentOwnerUnavailable;

    const gpa = std.heap.c_allocator;
    const request = try gpa.create(Request);
    errdefer gpa.destroy(request);
    request.* = .{ .owner = owner, .options = options, .extensions = .init(gpa) };
    errdefer request.extensions.deinit();
    const alloc = request.extensions.allocator();
    const extensions = try alloc.alloc([]const u8, options.extensions.len);
    for (options.extensions, extensions) |from, *to| to.* = try alloc.dupe(u8, from);
    request.options.extensions = extensions;
    try @import("../cf_soon.zig").trySoon(request, pick);
    owner.scoped_document = request;
}

fn pick(ctx: ?*anyopaque) callconv(.c) void {
    const request: *Request = @ptrCast(@alignCast(ctx.?));
    const owner = request.owner orelse return Request.complete(request);
    if (!owner.shown) return Request.complete(request);
    const controller = objc.retain(owner.controller orelse return Request.complete(request));
    defer objc.release(controller);
    const pool = objc.Pool.push();
    defer pool.pop();
    request.url = (dialog.pickScopedDocument(controller, request) catch
        return Request.complete(request)) orelse {
        request.result = .cancelled;
        return Request.complete(request);
    };
    request.coordinator = objc.msg(objc.Object, objc.alloc("NSFileCoordinator"), "initWithFilePresenter:", .{@as(?objc.Object, null)});
    const worker = std.Thread.spawn(.{}, Request.work, .{request}) catch {
        objc.release(request.url.?);
        return Request.complete(request);
    };
    worker.detach();
}
