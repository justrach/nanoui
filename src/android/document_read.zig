//! Provider-backed Android document reads streamed under the original
//! descriptor without staging a second full temporary copy.
const std = @import("std");
const activity = @import("activity.zig");
const jni = @import("jni.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const file_picker = @import("../file_picker.zig");
const model = @import("../document_read_model.zig");

pub const Result = model.Result;
pub const Options = model.Options;

const sys = struct {
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn eventfd(initval: c_uint, flags: c_int) c_int;
};

const EFD_CLOEXEC = 0o2000000;
const EFD_NONBLOCK = 0o4000;
const alloc_c = std.heap.c_allocator;

pub const Request = struct {
    owner: ?*Window,
    options: Options,
    extensions: std.heap.ArenaAllocator,
    serial: u32 = 0,
    cancelled: std.atomic.Value(bool) = .init(false),
    cancel_fd: c_int = -1,
    fd: c_int = -1,
    grant: model.GrantGuard = .{},
    result: Result = .failed,
    next: ?*Request = null,

    pub fn closeOwner(request: *Request) void {
        request.owner = null;
        request.cancelled.store(true, .release);
        var pending_serial: ?u32 = null;
        _ = std.c.pthread_mutex_lock(&mutex);
        if (request.cancel_fd >= 0) {
            const one: u64 = 1;
            _ = std.c.write(request.cancel_fd, std.mem.asBytes(&one), 8);
        }
        if (unlinkLocked(request)) pending_serial = request.serial;
        _ = std.c.pthread_mutex_unlock(&mutex);

        if (pending_serial) |serial| {
            if (activity.env) |env| if (activity.activity) |host| {
                _ = jni.call(env, host.clazz, "nanouiCancelScopedDocument", "(I)V", &.{jni.int(@bitCast(serial))});
            };
            request.result = .cancelled;
            if (!App.onMain(request, complete)) request.destroy();
        }
    }

    fn destroy(request: *Request) void {
        if (request.cancel_fd >= 0) _ = sys.close(request.cancel_fd);
        request.cancel_fd = -1;
        request.extensions.deinit();
        alloc_c.destroy(request);
    }
};

var mutex: std.c.pthread_mutex_t = .{};
var head: ?*Request = null;
var next_serial: u32 = 0;

/// Call from the app thread while `owner` is shown. Keep callback state
/// alive until `on_complete`.
pub fn open(owner: *Window, options: Options) !void {
    if (!activity.onAppThread()) return error.NotAppThread;
    if (activity.destroying or owner.closed or !owner.shown) return error.DocumentOwnerUnavailable;
    if (owner.scoped_document != null) return error.DocumentReaderBusy;
    try file_picker.validate(.{ .extensions = options.extensions });

    const env = activity.env orelse return error.DocumentPickerUnavailable;
    const host = (activity.activity orelse return error.DocumentPickerUnavailable).clazz;
    if (!jni.hasMethod(env, host, "nanouiOpenScopedDocument", "([Ljava/lang/String;I)Z") or
        !jni.hasMethod(env, host, "nanouiCancelScopedDocument", "(I)V"))
        return error.DocumentPickerUnavailable;
    const methods = [_]jni.NativeMethod{
        .{ .name = "nanouiScopedDocumentAnswered", .signature = "(II)V", .func = @ptrCast(&answered) },
    };
    if (!jni.registerOnAncestor(env, host, "dev.nanoui.android.NanoUIActivity", &methods))
        return error.DocumentPickerUnavailable;

    const cancel_fd = sys.eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (cancel_fd < 0) return error.DocumentPickerUnavailable;
    var fd_owned = true;
    errdefer if (fd_owned) {
        _ = sys.close(cancel_fd);
    };

    const request = try alloc_c.create(Request);
    request.* = .{
        .owner = owner,
        .options = options,
        .extensions = .init(alloc_c),
        .cancel_fd = cancel_fd,
    };
    fd_owned = false;
    var owned = true;
    errdefer if (owned) request.destroy();

    const ext_alloc = request.extensions.allocator();
    const copied = try ext_alloc.alloc([]const u8, options.extensions.len);
    for (options.extensions, copied) |from, *to| to.* = try ext_alloc.dupe(u8, from);
    request.options.extensions = copied;

    const frame = jni.Frame.push(env, 16);
    defer frame.pop();
    const count = std.math.cast(i32, copied.len) orelse return error.DocumentPickerUnavailable;
    const array = jni.newStringArray(env, count) orelse return error.DocumentPickerUnavailable;
    for (copied, 0..) |ext, i| {
        const s = jni.string(env, ext) orelse return error.DocumentPickerUnavailable;
        jni.setArrayElement(env, array, @intCast(i), s);
        jni.deleteLocal(env, s);
    }

    _ = std.c.pthread_mutex_lock(&mutex);
    const serial = std.math.add(u32, next_serial, 1) catch {
        _ = std.c.pthread_mutex_unlock(&mutex);
        return error.DocumentIdsExhausted;
    };
    next_serial = serial;
    request.serial = serial;
    request.next = head;
    head = request;
    owned = false;
    _ = std.c.pthread_mutex_unlock(&mutex);

    const accepted = jni.call(env, host, "nanouiOpenScopedDocument", "([Ljava/lang/String;I)Z", &.{
        jni.ref(array), jni.int(@bitCast(serial)),
    }) orelse false;
    if (!accepted) {
        _ = std.c.pthread_mutex_lock(&mutex);
        const still_linked = unlinkLocked(request);
        _ = std.c.pthread_mutex_unlock(&mutex);
        if (still_linked) request.destroy();
        return error.DocumentPickerUnavailable;
    }
    owner.scoped_document = request;
}

pub fn reset() void {
    _ = std.c.pthread_mutex_lock(&mutex);
    var list = head;
    head = null;
    _ = std.c.pthread_mutex_unlock(&mutex);
    while (list) |req| {
        list = req.next;
        req.owner = null;
        req.cancelled.store(true, .release);
        req.destroy();
    }
}

fn answered(_: jni.Env, _: jni.Object, serial_i: i32, fd: c_int) callconv(.c) void {
    const serial: u32 = @bitCast(serial_i);
    const req = takeBySerial(serial) orelse {
        if (fd >= 0) _ = sys.close(fd);
        return;
    };
    if (req.cancelled.load(.acquire)) {
        if (fd >= 0) _ = sys.close(fd);
        req.result = .cancelled;
        if (!App.onMain(req, complete)) req.destroy();
        return;
    }
    if (fd < 0) {
        req.result = if (fd == -1) .cancelled else .failed;
        if (!App.onMain(req, complete)) req.destroy();
        return;
    }
    req.fd = fd;
    const worker = std.Thread.spawn(.{}, work, .{req}) catch {
        _ = req.grant.releaseOnce(req.fd, closeFd);
        req.result = .failed;
        if (!App.onMain(req, complete)) req.destroy();
        return;
    };
    worker.detach();
}

fn work(request: *Request) void {
    defer {
        _ = request.grant.releaseOnce(request.fd, closeFd);
        if (!App.onMain(request, complete)) request.destroy();
    }
    request.result = model.streamFd(request.fd, request.cancel_fd, request.options, &request.cancelled);
    _ = request.grant.releaseOnce(request.fd, closeFd);
}

fn complete(ctx: ?*anyopaque) callconv(.c) void {
    const request: *Request = @ptrCast(@alignCast(ctx.?));
    if (request.owner) |owner| owner.scoped_document = null;
    const done = request.options.on_complete;
    const user = request.options.ctx;
    const result = if (request.cancelled.load(.acquire)) .cancelled else request.result;
    request.destroy();
    done(user, result);
}

fn takeBySerial(serial: u32) ?*Request {
    if (serial == 0) return null;
    _ = std.c.pthread_mutex_lock(&mutex);
    defer _ = std.c.pthread_mutex_unlock(&mutex);
    var link = &head;
    while (link.*) |req| : (link = &req.next) {
        if (req.serial != serial) continue;
        link.* = req.next;
        req.next = null;
        return req;
    }
    return null;
}

fn unlinkLocked(target: *Request) bool {
    var link = &head;
    while (link.*) |req| : (link = &req.next) {
        if (req != target) continue;
        link.* = req.next;
        req.next = null;
        return true;
    }
    return false;
}

fn closeFd(fd: c_int) void {
    _ = sys.close(fd);
}
