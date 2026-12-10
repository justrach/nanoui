//! Window-owned text sharing through the app Activity's result bridge.
const std = @import("std");
const activity = @import("activity.zig");
const jni = @import("jni.zig");
const Window = @import("window.zig").Window;
const model = @import("share_text_model.zig");

pub const Result = model.Result;
pub const Done = model.Done;
pub const Completion = model.Completion;

var state: model.State(*Window) = .{};

pub fn show(window: *Window, text: []const u8, ctx: ?*anyopaque, done: Done) !void {
    if (!activity.onAppThread()) return error.NotAppThread;
    if (activity.destroying or window.closed or !window.shown) return error.ShareWindowUnavailable;
    if (state.pending != null) return error.ShareAlreadyPresented;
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
    const serial = try state.begin(window, ctx, done);
    const accepted = jni.call(env, host, "nanouiShareText", "(Ljava/lang/String;I)Z", &.{
        jni.ref(java_text), jni.int(@bitCast(serial)),
    }) orelse false;
    if (!accepted) {
        state.cancelStart();
        return error.ShareUnavailable;
    }
}

pub fn ownerClosed(window: *Window) ?Completion {
    const closed = state.ownerClosed(window) orelse return null;
    if (activity.env) |env| {
        if (activity.activity) |host| {
            _ = jni.call(env, host.clazz, "nanouiCancelShare", "(I)V", &.{jni.int(@bitCast(closed.serial))});
        }
    }
    return closed.completion;
}

pub fn reset() void {
    state.reset();
}

fn answered(_: jni.Env, _: jni.Object, serial: i32, status: i32) callconv(.c) void {
    if (state.answered(serial, status)) activity.wake();
}

/// Called on the app thread when the Activity looper returns.
pub fn drain() void {
    state.drain();
}
