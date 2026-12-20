//! The Edit menu's Undo and Redo on the Mac (`undo_offer.zig`). nanoui's
//! menus don't enable their items themselves (`autoenablesItems` is off),
//! so a key equivalent always reaches its action. As a menu built from
//! roles (`menu.zig`) opens, its Undo and Redo take their built titles back
//! and ask what would answer them, as AppKit would: their target, or the
//! responder chain's. nanoui's view enables and titles them ("Undo Move
//! Panel"); another (a web view, a panel's window) answers as it does. As
//! the menu closes they are enabled again, unless the app disabled them
//! through `menu.Item.setEnabled`: one disabled through its `ns` directly
//! is enabled again too. Items an app builds itself aren't touched.
const objc = @import("../objc.zig");
const undo_offer = @import("undo_offer.zig");

/// The item being validated as its menu opens, and its built title: the
/// one a step's name is added to.
var opening: ?struct { ns: objc.Object, base: []const u8 } = null;

/// `validateMenuItem:` for an Undo or Redo item: enabled as `it` says, and
/// titled from the step's name when its menu is opening.
pub fn validate(item: objc.Object, it: undo_offer.UndoItem) objc.BOOL {
    if (opening) |o| if (o.ns == item) {
        var buf: [512]u8 = undefined;
        setTitle(item, undo_offer.title(&buf, o.base, it.name));
    };
    return it.enabled;
}

fn setTitle(ns: objc.Object, t: []const u8) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    objc.msg(void, ns, "setTitle:", .{objc.nsString(t)});
}

pub fn isUndo(ns: objc.Object) bool {
    const action = objc.msg(?objc.SEL, ns, "action", .{}) orelse return false;
    return action == objc.sel("undo:") or action == objc.sel("redo:");
}

/// The menu holding `ns` opens: it takes `base` back (whatever titled it
/// last), then, if the app hasn't disabled it (`enabled`), asks what would
/// answer it.
pub fn menuOpening(ns: objc.Object, base: []const u8, enabled: bool) void {
    if (!isUndo(ns)) return;
    setTitle(ns, base);
    if (!enabled) return;
    const action = objc.msg(objc.SEL, ns, "action", .{});
    const target = objc.msg(?objc.Object, ns, "target", .{}) orelse blk: {
        const app = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
        break :blk objc.msg(?objc.Object, app, "targetForAction:to:from:", .{ action, @as(?objc.Object, null), ns });
    };
    opening = .{ .ns = ns, .base = base };
    defer opening = null;
    const on = if (target) |t|
        (if (objc.msg(objc.BOOL, t, "respondsToSelector:", .{objc.sel("validateMenuItem:")}))
            objc.msg(objc.BOOL, t, "validateMenuItem:", .{ns})
        else
            objc.msg(objc.BOOL, t, "respondsToSelector:", .{action}))
    else
        false;
    objc.msg(void, ns, "setEnabled:", .{on});
}

/// The menu closed: the item takes its key equivalent again, as before
/// it opened (`enabled`: unless the app disabled it).
pub fn menuClosed(ns: objc.Object, enabled: bool) void {
    if (isUndo(ns)) objc.msg(void, ns, "setEnabled:", .{enabled});
}
