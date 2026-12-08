//! Window-owned text sharing through the app Activity's result bridge.
const std = @import("std");
const activity = @import("activity.zig");
const jni = @import("jni.zig");
const App = @import("app.zig").App;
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

pub fn show(window: *Window, text: []const u8, ctx: ?*anyopaque, done: Done) !void {
    if (!activity.onAppThread()) return error.NotAppThread;
    if (activity.destroying or window.closed or !window.shown) return error.ShareWindowUnavailable;
    if (pending != null) return error.ShareAlreadyPresented;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidShareText;
    const env = activity.env orelse return error.ShareUnavailable;
    const host = (activity.activity orelse return error.ShareUnavailable).clazz;
    const methods = [_]jni.NativeMethod{
        .{ .name = "nanouiShareAnswered", .signature = "(II)V", .func = @ptrCast(&answered) },
    };
    if (!jni.registerOnAncestor(env, host, "dev.nanoui.android.NanoUIActivity", &methods))
        return error.ShareUnavailable;

    const frame = jni.Frame.push(env, 4);
    defer frame.pop();
    const java_text = jni.string(env, text) orelse return error.ShareUnavailable;
    const serial = std.math.add(u32, next_serial, 1) catch return error.ShareIdsExhausted;
    if (serial > std.math.maxInt(usize) >> 2) return error.ShareIdsExhausted;
    next_serial = serial;
    const accepted = jni.call(env, host, "nanouiShareText", "(Ljava/lang/String;I)Z", &.{
        jni.ref(java_text), jni.int(@bitCast(serial)),
    }) orelse false;
    if (!accepted) return error.ShareUnavailable;
    pending = .{ .owner = window, .serial = serial, .ctx = ctx, .done = done };
}

pub fn ownerClosed(window: *Window) ?Completion {
    const share = pending orelse return null;
    if (share.owner != window) return null;
    pending = null;
    if (activity.env) |env| {
        if (activity.activity) |host| {
            _ = jni.call(env, host.clazz, "nanouiCancelShare", "(I)V", &.{jni.int(@bitCast(share.serial))});
        }
    }
    return .{ .ctx = share.ctx, .callback = share.done, .result = .owner_closed };
}

fn answered(_: jni.Env, _: jni.Object, serial: i32, status: i32) callconv(.c) void {
    // Encode the response by value. It may be queued when the window closes.
    if (status < 0 or status > 2) return;
    const id: u32 = @bitCast(serial);
    if (id == 0 or id > std.math.maxInt(usize) >> 2) return;
    const value = (@as(usize, id) << 2) | @as(usize, @intCast(status));
    _ = App.onMain(@ptrFromInt(value), deliver);
}

fn deliver(ctx: ?*anyopaque) callconv(.c) void {
    const value = @intFromPtr(ctx);
    const share = pending orelse return;
    if (share.serial != value >> 2) return;
    pending = null;
    const result: Result = switch (value & 3) {
        0 => .dismissed,
        1 => .selected,
        else => .failed,
    };
    share.done(share.ctx, result);
}
