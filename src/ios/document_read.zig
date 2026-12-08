//! A document picked in place stays inside its coordinated, scoped read.
const std = @import("std");
const objc = @import("../objc.zig");
const Window = @import("window.zig").Window;
const App = @import("app.zig").App;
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

const ActivePicker = struct {
    picker: objc.Object,
    presenter: objc.Object,
    delegate: objc.Object,
};

pub const Request = struct {
    owner: ?*Window,
    options: Options,
    extensions: std.heap.ArenaAllocator,
    picker: ?ActivePicker = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    url: ?objc.Object = null,
    coordinator: ?objc.Object = null,
    result: Result = .failed,

    pub fn closeOwner(request: *Request) void {
        request.owner = null;
        request.cancelled.store(true, .release);
        if (request.picker != null) {
            request.releasePicker(true);
            objc.dispatchMain(request, complete);
        }
        if (request.coordinator) |coordinator| objc.msg(void, coordinator, "cancel", .{});
    }

    fn showPicker(request: *Request, controller: objc.Object) !void {
        if (objc.msg(?objc.Object, controller, "presentedViewController", .{}) != null or App.moving(controller))
            return error.DocumentPickerUnavailable;
        const view = objc.msg(?objc.Object, controller, "viewIfLoaded", .{}) orelse
            return error.DocumentPickerUnavailable;
        if (objc.msg(?objc.Object, view, "window", .{}) == null) return error.DocumentPickerUnavailable;

        const types = dialog.documentTypes(request.options.extensions, null, "public.data");
        const picker = objc.msg(?objc.Object, objc.alloc("UIDocumentPickerViewController"), "initForOpeningContentTypes:asCopy:", .{ types, objc.NO }) orelse
            return error.DocumentPickerUnavailable;
        const cls = objc.defineClass(.{
            .name = "NanoUIScopedDocumentPickerDelegate",
            .protocols = &.{"UIDocumentPickerDelegate"},
            .methods = &.{
                .{ .name = "documentPicker:didPickDocumentsAtURLs:", .imp = &picked, .types = "v@:@@" },
                .{ .name = "documentPickerWasCancelled:", .imp = &pickCancelled, .types = "v@:@" },
            },
        });
        const delegate = objc.msg(objc.Object, cls, "new", .{});
        request.picker = .{ .picker = picker, .presenter = objc.retain(controller), .delegate = delegate };
        objc.setZig(delegate, request);
        objc.msg(void, picker, "setDelegate:", .{delegate});
        // A remote picker can attach after the call returns. Keep the
        // delegate alive for the one-shot check. If the picker has already
        // answered, its cleared Zig pointer makes the check a no-op.
        objc.dispatchAfter(10 * std.time.ns_per_s, objc.retain(delegate), checkPresentation);
        objc.msg(void, controller, "presentViewController:animated:completion:", .{ picker, objc.YES, @as(?*anyopaque, null) });
    }

    fn releasePicker(request: *Request, dismiss: bool) void {
        const active = request.picker orelse return;
        request.picker = null;
        objc.setZig(active.delegate, null);
        objc.msg(void, active.picker, "setDelegate:", .{@as(?objc.Object, null)});
        if (dismiss) {
            const controller = objc.msg(?objc.Object, active.picker, "presentingViewController", .{}) orelse active.presenter;
            if (objc.msg(?objc.Object, controller, "presentedViewController", .{}) == active.picker)
                objc.msg(void, controller, "dismissViewControllerAnimated:completion:", .{ objc.NO, @as(?*anyopaque, null) });
        }
        if (App.shared()) |app| app.scheduleArrange();
        objc.release(active.delegate);
        objc.release(active.presenter);
        objc.release(active.picker);
    }

    fn checkPresentation(ctx: ?*anyopaque) callconv(.c) void {
        const delegate: objc.Object = @ptrCast(ctx.?);
        defer objc.release(delegate);
        const request = objc.getZig(Request, delegate) orelse return;
        const active = request.picker orelse return;
        if (objc.msg(?objc.Object, active.picker, "presentingViewController", .{}) != null) return;
        request.releasePicker(true);
        complete(request);
    }

    fn picked(delegate: objc.Object, _: objc.SEL, _: objc.Object, urls: objc.Object) callconv(.c) void {
        const request = objc.getZig(Request, delegate) orelse return;
        if (objc.msg(objc.NSUInteger, urls, "count", .{}) != 1) {
            request.releasePicker(false);
            return objc.dispatchMain(request, complete);
        }
        request.url = objc.retain(objc.msg(objc.Object, urls, "objectAtIndex:", .{@as(objc.NSUInteger, 0)}));
        request.releasePicker(false);
        request.coordinator = objc.msg(objc.Object, objc.alloc("NSFileCoordinator"), "initWithFilePresenter:", .{@as(?objc.Object, null)});
        const worker = std.Thread.spawn(.{}, work, .{request}) catch {
            objc.release(request.url.?);
            return objc.dispatchMain(request, complete);
        };
        worker.detach();
    }

    fn pickCancelled(delegate: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
        const request = objc.getZig(Request, delegate) orelse return;
        request.result = .cancelled;
        request.releasePicker(false);
        objc.dispatchMain(request, complete);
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
        App.moving(controller)) return error.DocumentOwnerUnavailable;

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
    request.showPicker(controller) catch Request.complete(request);
}

test "iOS scoped document picker rejects an unattached presenter" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const controller = objc.msg(objc.Object, objc.class("UIViewController"), "new", .{});
    defer objc.release(controller);
    const Callback = struct {
        fn chunk(_: ?*anyopaque, _: []const u8) bool {
            unreachable;
        }
        fn done(_: ?*anyopaque, _: Result) void {
            unreachable;
        }
    };
    var request: Request = .{
        .owner = null,
        .options = .{ .max_bytes = 1, .on_chunk = Callback.chunk, .on_complete = Callback.done },
        .extensions = .init(std.testing.allocator),
    };
    defer request.extensions.deinit();
    try std.testing.expectError(error.DocumentPickerUnavailable, request.showPicker(controller));
}
