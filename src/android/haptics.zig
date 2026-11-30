//! Interaction feedback through the Activity's view on Java's UI thread.
const activity = @import("activity.zig");
const jni = @import("jni.zig");

/// HapticFeedbackConstants available at the APK's minimum of API 29,
/// plus confirm and reject from API 30.
pub const Effect = enum(i32) {
    long_press = 0,
    tick = 4,
    click = 6,
    confirm = 16,
    reject = 17,
};

pub fn play(effect: Effect) void {
    // The job carries only a value, so dropping it during teardown is safe.
    _ = activity.onUiThread(@ptrFromInt(@as(usize, @intCast(@backingInt(effect) + 1))), perform);
}

fn perform(ctx: ?*anyopaque, env: jni.Env) void {
    const a = activity.activity orelse return;
    const pool = jni.Frame.push(env, 4);
    defer pool.pop();
    const window = (jni.call(env, a.clazz, "getWindow", "()Landroid/view/Window;", &.{}) orelse return) orelse return;
    const view = (jni.call(env, window, "getDecorView", "()Landroid/view/View;", &.{}) orelse return) orelse return;
    const effect: Effect = @fromBackingInt(@as(i32, @intCast(@intFromPtr(ctx) - 1)));
    const compatible: Effect = if (a.sdkVersion >= 30) effect else switch (effect) {
        .confirm => .click,
        .reject => .long_press,
        else => effect,
    };
    // The one-argument call honors both view and system touch-feedback settings.
    _ = jni.call(env, view, "performHapticFeedback", "(I)Z", &.{jni.int(@backingInt(compatible))});
}
