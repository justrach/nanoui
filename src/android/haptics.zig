//! Interaction feedback through the Activity's view on Java's UI thread.
const activity = @import("activity.zig");
const jni = @import("jni.zig");
const model = @import("haptics_model.zig");

pub const Effect = model.Effect;

pub fn play(effect: Effect) void {
    // The job carries only a value, so dropping it during teardown is safe.
    _ = activity.onUiThread(@ptrFromInt(@as(usize, @intCast(@backingInt(effect) + 1))), perform);
}

fn perform(ctx: ?*anyopaque, env: jni.Env) void {
    const a = activity.activity orelse return;
    const pool = jni.Frame.push(env, 8);
    defer pool.pop();
    const window = (jni.call(env, a.clazz, "getWindow", "()Landroid/view/Window;", &.{}) orelse return) orelse return;
    const view = (jni.call(env, window, "getDecorView", "()Landroid/view/View;", &.{}) orelse return) orelse return;
    const effect: Effect = @fromBackingInt(@as(i32, @intCast(@intFromPtr(ctx) - 1)));
    // The one-argument call honors both view and system touch-feedback settings.
    const use_fallback = effect != .long_press and a.sdkVersion >= 30 and coarseFeedback(env, a.clazz);
    const requested = model.constant(if (use_fallback) .long_press else effect, a.sdkVersion);
    _ = jni.call(env, view, "performHapticFeedback", "(I)Z", &.{jni.int(requested)});
}

// Only the Java UI thread reads or populates this. The default vibrator is
// the same across Activity recreations.
var coarse_feedback: ?bool = null;

fn coarseFeedback(env: jni.Env, act: jni.Object) bool {
    if (coarse_feedback) |cached| return cached;
    const service = jni.string(env, "vibrator") orelse return false;
    const vibrator = (jni.call(env, act, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", &.{jni.ref(service)}) orelse return false) orelse return false;
    // VibrationEffect's click, double-click and tick. A device that explicitly
    // reports all three unsupported may drop the corresponding view effects
    // after accepting the request. Its long-press feedback can still work.
    const effects = jni.newIntArray(env, &.{ 0, 1, 2 }) orelse return false;
    const result = (jni.call(env, vibrator, "areEffectsSupported", "([I)[I", &.{jni.ref(effects)}) orelse return false) orelse return false;
    var support: [3]i32 = undefined;
    if (!jni.readIntArray(env, result, &support)) return false;
    const unsupported = 2; // Vibrator.VIBRATION_EFFECT_SUPPORT_NO.
    const coarse = support[0] == unsupported and support[1] == unsupported and support[2] == unsupported;
    coarse_feedback = coarse;
    return coarse;
}
