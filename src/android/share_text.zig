//! Window-owned text sharing through the app Activity's result bridge.
const std = @import("std");
const activity = @import("activity.zig");
const jni = @import("jni.zig");
const Window = @import("window.zig").Window;

pub const Result = enum { selected, dismissed, failed, owner_closed };
pub const Done = *const fn (?*anyopaque, Result) void;

pub const Completion = struct {
    ctx: ?*anyopaque,
    callback: Done,
    result: Result,

    pub fn call(self: Completion) void {
        self.callback(self.ctx, self.result);
    }
};

const Share = struct {
    owner: *Window,
    serial: u32,
    ctx: ?*anyopaque,
    done: Done,
};

var next_serial: u32 = 0;
var pending: ?Share = null;
/// Upper bits identify the one request Java may answer. The low two bits
/// are zero until that request's first result is ready.
var answer: std.atomic.Value(u64) = .init(0);

pub fn show(window: *Window, text: []const u8, ctx: ?*anyopaque, done: Done) !void {
    if (!activity.onAppThread()) return error.NotAppThread;
    if (activity.destroying or window.closed or !window.shown) return error.ShareWindowUnavailable;
    if (pending != null) return error.ShareAlreadyPresented;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidShareText;
    const env = activity.env orelse return error.ShareUnavailable;
    const host = (activity.activity orelse return error.ShareUnavailable).clazz;
    if (!jni.hasMethod(env, host, "nanouiCancelShare", "(I)V")) return error.ShareUnavailable;
    const methods = [_]jni.NativeMethod{
        .{ .name = "nanouiShareAnswered", .signature = "(II)V", .func = @ptrCast(&answered) },
    };
    if (!jni.registerOnAncestor(env, host, "dev.nanoui.android.NanoUIActivity", &methods))
        return error.ShareUnavailable;

    const frame = jni.Frame.push(env, 4);
    defer frame.pop();
    const java_text = jni.string(env, text) orelse return error.ShareUnavailable;
    const serial = std.math.add(u32, next_serial, 1) catch return error.ShareIdsExhausted;
    next_serial = serial;
    answer.store(@as(u64, serial) << 2, .release);
    const accepted = jni.call(env, host, "nanouiShareText", "(Ljava/lang/String;I)Z", &.{
        jni.ref(java_text), jni.int(@bitCast(serial)),
    }) orelse false;
    if (!accepted) {
        answer.store(0, .release);
        return error.ShareUnavailable;
    }
    pending = .{ .owner = window, .serial = serial, .ctx = ctx, .done = done };
}

pub fn ownerClosed(window: *Window) ?Completion {
    const share = pending orelse return null;
    if (share.owner != window) return null;
    pending = null;
    answer.store(0, .release);
    if (activity.env) |env| {
        if (activity.activity) |host| {
            _ = jni.call(env, host.clazz, "nanouiCancelShare", "(I)V", &.{jni.int(@bitCast(share.serial))});
        }
    }
    return .{ .ctx = share.ctx, .callback = share.done, .result = .owner_closed };
}

fn answered(_: jni.Env, _: jni.Object, serial: i32, status: i32) callconv(.c) void {
    if (status < 0 or status > 2) return;
    const id: u32 = @bitCast(serial);
    if (id == 0) return;
    const waiting = @as(u64, id) << 2;
    const ready = waiting | @as(u64, @intCast(status + 1));
    if (answer.cmpxchgStrong(waiting, ready, .release, .monotonic) == null)
        activity.wake();
}

/// Called on the app thread when the Activity looper returns.
pub fn drain() void {
    const value = answer.load(.acquire);
    const status = value & 3;
    if (status == 0) return;
    const share = pending orelse return;
    if (share.serial != value >> 2) return;
    answer.store(0, .release);
    pending = null;
    const result: Result = switch (status) {
        1 => .dismissed,
        2 => .selected,
        else => .failed,
    };
    share.done(share.ctx, result);
}
