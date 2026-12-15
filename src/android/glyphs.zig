//! Characters no font has, drawn by Android's own text: emoji in Noto
//! Color Emoji, whose bitmaps or COLRv1 paints nanoui's TrueType reader
//! can't draw (`fontdb.Db.system_draws_color` leaves them to this). A
//! `Paint` measures a cluster and gives its bounds; a `Canvas` draws it
//! into a `Bitmap` whose pixels are copied out (`glyphs_model.zig` turns
//! these into `glyph_fallback.Hooks`). Java is used from the app's thread
//! only, where frames are laid out: from another, nothing is drawn.
const std = @import("std");
const jni = @import("jni.zig");
const activity = @import("activity.zig");
const model = @import("glyphs_model.zig");

/// The Paint, a global reference, made on first use and let go with the
/// app's thread (`threadEnded`). App thread only.
var paint: jni.Object = null;

const drawer: model.Drawer = .{ .measure = measure, .bounds = bounds, .draw = draw };

/// Installed in each window's text (`TextSystem.fallback_glyphs`).
pub const hooks = model.hooks(&drawer);

/// The app's thread's Java and the Paint at `size`.
fn java(size: f32) ?struct { env: jni.Env, paint: jni.Object } {
    if (!activity.onAppThread()) return null;
    const env = activity.env orelse return null;
    if (paint == null) {
        const p = jni.new(env, "android/graphics/Paint", "(I)V", &.{jni.int(1)}); // ANTI_ALIAS_FLAG
        if (p == null) return null;
        defer jni.deleteLocal(env, p);
        // White, so text that isn't an emoji is its coverage.
        _ = jni.call(env, p, "setColor", "(I)V", &.{jni.int(-1)}) orelse return null;
        paint = jni.newGlobal(env, p);
        if (paint == null) return null;
    }
    _ = jni.call(env, paint, "setTextSize", "(F)V", &.{jni.float(size)}) orelse return null;
    return .{ .env = env, .paint = paint };
}

/// The app's thread ends: the Paint is let go.
pub fn threadEnded(env: jni.Env) void {
    if (paint != null) jni.deleteGlobal(env, paint);
    paint = null;
}

fn measure(_: ?*anyopaque, text: []const u8, size: f32) f32 {
    const j = java(size) orelse return 0;
    const frame = jni.Frame.push(j.env, 4);
    defer frame.pop();
    const s = jni.string(j.env, text) orelse return 0;
    return jni.call(j.env, j.paint, "measureText", "(Ljava/lang/String;)F", &.{jni.ref(s)}) orelse 0;
}

fn bounds(_: ?*anyopaque, text: []const u8, px: f32) ?model.Bounds {
    const units = std.unicode.calcUtf16LeLen(text) catch return null;
    const end = std.math.cast(i32, units) orelse return null;
    const j = java(px) orelse return null;
    const frame = jni.Frame.push(j.env, 4);
    defer frame.pop();
    const s = jni.string(j.env, text) orelse return null;
    const rect = jni.new(j.env, "android/graphics/Rect", "()V", &.{}) orelse return null;
    const sig = "(Ljava/lang/String;IILandroid/graphics/Rect;)V";
    _ = jni.call(j.env, j.paint, "getTextBounds", sig, &.{ jni.ref(s), jni.int(0), jni.int(end), jni.ref(rect) }) orelse return null;
    return .{
        .left = jni.intField(j.env, rect, "left") orelse return null,
        .top = jni.intField(j.env, rect, "top") orelse return null,
        .right = jni.intField(j.env, rect, "right") orelse return null,
        .bottom = jni.intField(j.env, rect, "bottom") orelse return null,
    };
}

/// A bitmap of `width` × `height`, cleared, with `text` drawn at `x`, `y`,
/// copied into `rgba` as Android keeps ARGB_8888: R, G, B, A, premultiplied.
fn draw(_: ?*anyopaque, text: []const u8, px: f32, x: f32, y: f32, width: u32, height: u32, rgba: []u8) bool {
    const j = java(px) orelse return false;
    const env = j.env;
    const frame = jni.Frame.push(env, 8);
    defer frame.pop();
    const s = jni.string(env, text) orelse return false;
    const argb = jni.string(env, "ARGB_8888") orelse return false;
    const config_class = "android/graphics/Bitmap$Config";
    const config = jni.callStatic(env, config_class, "valueOf", "(Ljava/lang/String;)Landroid/graphics/Bitmap$Config;", &.{jni.ref(argb)}) orelse return false;
    const create = "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;";
    const size = [_]jni.Value{ jni.int(@intCast(width)), jni.int(@intCast(height)), jni.ref(config) };
    const bitmap = jni.callStatic(env, "android/graphics/Bitmap", "createBitmap", create, &size) orelse return false;
    if (bitmap == null) return false;
    defer _ = jni.call(env, bitmap, "recycle", "()V", &.{});
    // Rows without padding, or the copy would not be `rgba`'s layout.
    const bytes = jni.call(env, bitmap, "getByteCount", "()I", &.{}) orelse return false;
    if (bytes != rgba.len) return false;
    const canvas = jni.new(env, "android/graphics/Canvas", "(Landroid/graphics/Bitmap;)V", &.{jni.ref(bitmap)}) orelse return false;
    const text_sig = "(Ljava/lang/String;FFLandroid/graphics/Paint;)V";
    _ = jni.call(env, canvas, "drawText", text_sig, &.{ jni.ref(s), jni.float(x), jni.float(y), jni.ref(j.paint) }) orelse return false;
    const buffer = jni.newDirectByteBuffer(env, rgba) orelse return false;
    _ = jni.call(env, bitmap, "copyPixelsToBuffer", "(Ljava/nio/Buffer;)V", &.{jni.ref(buffer)}) orelse return false;
    return true;
}
