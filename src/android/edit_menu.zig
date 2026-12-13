//! The edit menu over a selection or the caret on a touch screen: Cut, Copy,
//! Paste and Select All, as iOS's host shows them (`ios/selecting.zig`). The
//! tap rules are the platform-free `ui/tap_menu.zig`. The menu itself is the
//! app's: an app-supplied `dev.nanoui.android.NanoUIActivity` shows it
//! (`nanouiShowEditMenu`), as a floating ActionMode beside the rect it is
//! given, and takes it down (`nanouiHideEditMenu`); docs/android.md has the
//! contract. Its items come back to the app's thread (`nanouiEditMenuAction`)
//! and run as text commands, as on iOS; word of a menu going
//! (`nanouiEditMenuGone`) carries its serial, so an older one's going leaves
//! a newer one up. An activity without the contract shows no menu.
const std = @import("std");
const activity = @import("activity.zig");
const jni = @import("jni.zig");
const types = @import("../ui/types.zig");
const handles = @import("../ui/handles.zig");
const tap_menu = @import("../ui/tap_menu.zig");
const ctx_mod = @import("../ui/context.zig");
const App = @import("app.zig").App;
const Surface = @import("surface.zig").Surface;

pub const State = struct {
    /// What the finger's tap does to the menu.
    tap: tap_menu.Tap = .{},
    /// The menu up, if any, and the serial of the last one shown.
    shown: tap_menu.Shown = .{},
};

/// The items' bits, as NanoUIActivity reads them.
const cut_bit: i32 = 1;
const copy_bit: i32 = 2;
const paste_bit: i32 = 4;
const select_all_bit: i32 = 8;

/// A finger landed at `p`, before it takes a handle. True when it is on the
/// selection: it presses nothing, and its tap shows or hides the menu
/// (`tap_menu.landedOn`, as on iOS). The menu goes as it lands either way,
/// as UIKit's does.
pub fn landed(s: *Surface, p: types.Point) bool {
    const st = &s.edit_menu;
    const on = tap_menu.landedOn(&st.tap, &s.ctx, p, st.shown.up());
    hide(s);
    return on;
}

fn caretOf(s: *Surface) ?tap_menu.Caret {
    const f = s.ctx.focused_text orelse return null;
    return .{ .id = f.id, .caret = f.caret, .anchor = f.anchor };
}

/// After a tap's or a hold's release: the menu over what it selected, or
/// shown or hidden by the tap (`tap_menu.Tap.lifted`). `went`: how far the
/// finger went from where it landed, points.
pub fn settled(s: *Surface, held: bool, went: f32) void {
    const menu = s.edit_menu.tap.lifted(went, caretOf(s));
    if (held or menu == .show) show(s);
}

/// After a handle's release: the menu over the new selection, unless the
/// handle was only tapped with the menu up.
pub fn handleSettled(s: *Surface, went: f32) void {
    if (s.edit_menu.tap.handleLifted(went) == .show) show(s);
}

/// The system took the touch.
pub fn cancelled(s: *Surface) void {
    s.edit_menu.tap = .{};
    hide(s);
}

/// The focused field's caret, while it has no selection.
fn caretRect(s: *Surface) ?types.Rect {
    const f = s.ctx.focused_text orelse return null;
    return if (f.caret == f.anchor and f.ends == null) f.caret_rect else null;
}

/// What the menu points at: the whole selection, or the caret.
fn target(s: *Surface) ?types.Rect {
    return tap_menu.target(handles.ends(&s.ctx), caretRect(s));
}

fn itemsOf(s: *Surface) tap_menu.Items {
    const c = &s.ctx;
    const field: ?tap_menu.Field = if (c.focused_text) |f| .{
        // A document editor mirrors one paragraph: a selection over several
        // shows as its ends, the paragraph's caret and anchor maybe together.
        .selected = f.caret != f.anchor or f.ends != null,
        .password = c.focused_password,
        .has_text = f.text.len > 0,
    } else null;
    // Java leaves Paste out when the clipboard has nothing.
    return tap_menu.items(field, c.selection.text.items.len > 0, true);
}

/// Shows the menu beside the selection, or the caret.
pub fn show(s: *Surface) void {
    if (s.dead) return;
    const r = target(s) orelse return;
    const i = itemsOf(s);
    if (i.none()) return;
    const env = activity.env orelse return;
    const host = (activity.activity orelse return).clazz;
    if (!bind(env, host)) return;
    const bits: i32 = (if (i.cut) cut_bit else 0) | (if (i.copy) copy_bit else 0) |
        (if (i.paste) paste_bit else 0) | (if (i.select_all) select_all_bit else 0);
    const k = s.scale;
    const serial = s.edit_menu.shown.show(r);
    const args = [_]jni.Value{
        jni.int(@bitCast(serial)),
        jni.int(pixel(r.x, k)),
        jni.int(pixel(r.y, k)),
        jni.int(pixel(r.x + r.w, k)),
        jni.int(pixel(r.y + r.h, k)),
        jni.int(bits),
    };
    // Not a NanoUIActivity: no menu is up.
    // No such method: no menu is up.
    if (jni.call(env, host, "nanouiShowEditMenu", "(IIIIII)V", &args) == null) s.edit_menu.shown.hide();
}

/// Whether the activity's natives are bound: null until a menu is first
/// asked for. One activity class serves the process, so binding once holds.
var bound: ?bool = null;

fn bind(env: jni.Env, host: jni.Object) bool {
    if (bound) |b| return b;
    const methods = [_]jni.NativeMethod{
        .{ .name = "nanouiEditMenuAction", .signature = "(II)V", .func = @ptrCast(&menuAction) },
        .{ .name = "nanouiEditMenuGone", .signature = "(I)V", .func = @ptrCast(&menuGone) },
    };
    bound = jni.registerOnAncestor(env, host, "dev.nanoui.android.NanoUIActivity", &methods);
    return bound.?;
}

fn pixel(point: f32, scale: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(point * scale, -1e9, 1e9)));
}

/// Takes the menu down, if one is up.
pub fn hide(s: *Surface) void {
    const st = &s.edit_menu;
    if (!st.shown.up()) return;
    st.shown.hide();
    const env = activity.env orelse return;
    const host = (activity.activity orelse return).clazz;
    _ = jni.call(env, host, "nanouiHideEditMenu", "()V", &.{});
}

/// After a frame: the menu goes when what it points at moves without a
/// finger (new text, the keyboard, a resize).
pub fn afterFrame(s: *Surface) void {
    if (s.edit_menu.shown.moved(target(s))) hide(s);
}

const Item = enum(u8) { cut = 1, copy = 2, paste = 3, select_all = 4 };

/// A request from Java's thread, as `App.onMain`'s context: the menu's
/// serial and what it asks, packed into the pointer itself (never zero).
fn pack(serial: u32, what: u8) ?*anyopaque {
    return @ptrFromInt((@as(usize, serial) << 8 | what) + 0x100);
}

fn unpack(ctx: ?*anyopaque) struct { serial: u32, what: u8 } {
    const v = @intFromPtr(ctx) - 0x100;
    return .{ .serial = @truncate(v >> 8), .what = @truncate(v) };
}

/// On Java's thread: item `item` (1 cut, 2 copy, 3 paste, 4 select all) of
/// menu `serial` was chosen.
fn menuAction(_: jni.Env, _: jni.Object, serial: i32, item: i32) callconv(.c) void {
    if (item < 1 or item > 4) return;
    _ = App.onMain(pack(@bitCast(serial), @intCast(item)), onAction);
}

/// On Java's thread: menu `serial` went, chosen, dismissed or replaced.
fn menuGone(_: jni.Env, _: jni.Object, serial: i32) callconv(.c) void {
    _ = App.onMain(pack(@bitCast(serial), 0), onGone);
}

fn topSurface() ?*Surface {
    const app = App.shared() orelse return null;
    const s = (app.top orelse return null).surface orelse return null;
    return if (s.dead) null else s;
}

fn onGone(ctx: ?*anyopaque) callconv(.c) void {
    const s = topSurface() orelse return;
    s.edit_menu.shown.gone(unpack(ctx).serial);
}

fn onAction(ctx: ?*anyopaque) callconv(.c) void {
    const req = unpack(ctx);
    const s = topSurface() orelse return;
    // Only the menu up now acts: one shown since asks for itself.
    if (req.serial != s.edit_menu.shown.serial) return;
    _ = s.enter();
    defer s.leave();
    s.edit_menu.shown.hide();
    const item: Item = @fromBackingInt(@intCast(req.what));
    const c = &s.ctx;
    if (c.focused_text == null) {
        // The page's selection: Copy is all it offers.
        if (item == .copy and c.selection.text.items.len > 0) c.clipboard.write(c.clipboard.ctx, c.selection.text.items);
        return;
    }
    switch (item) {
        .cut => run(s, .{ .command = .cut }),
        .copy => run(s, .{ .command = .copy }),
        .select_all => {
            // The keyboard takes the selection in place of what it composes.
            @import("keys.zig").cancelComposition(s);
            run(s, .{ .command = .select_all });
            // As Android's own fields do: the menu comes back over it all.
            if (!s.dead) show(s);
        },
        .paste => {
            const pasted = @import("desktop.zig").clipboard.readText(s.gpa) catch return;
            const t = pasted orelse return;
            defer s.gpa.free(t);
            run(s, .{ .insert = t });
        },
    }
}

fn run(s: *Surface, op: ctx_mod.TextOp) void {
    var ops = [1]ctx_mod.TextOp{op};
    s.ctx.input.ops = &ops;
    s.frame();
    if (!s.dead) s.ctx.input.ops = &.{};
}
