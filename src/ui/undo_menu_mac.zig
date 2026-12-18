//! The Edit menu's Undo and Redo on the Mac (`undo_offer.zig`): the view
//! validates and titles them ("Undo Move Panel"), and the menu asks it as
//! the Edit menu opens. nanoui's menus don't enable their items themselves
//! (`autoenablesItems` is off), so a key equivalent always reaches its
//! action; the items say what they'd do only while the menu shows, and are
//! enabled again when it closes.
const objc = @import("../objc.zig");
const undo_offer = @import("undo_offer.zig");

/// `validateMenuItem:` for an Undo or Redo item: titled from the step's
/// name, enabled as `it` says.
pub fn validate(item: objc.Object, it: undo_offer.UndoItem) objc.BOOL {
    retitle(item, it.name);
    return it.enabled;
}

/// The item's own title (its template's, which may not be "Undo"),
/// kept as its represented object the first time a step names it: the
/// next name replaces the last instead of adding to it.
fn baseTitle(item: objc.Object, keep: bool) ?objc.Object {
    if (objc.msg(?objc.Object, item, "representedObject", .{})) |o| {
        if (objc.msg(objc.BOOL, o, "isKindOfClass:", .{objc.class("NSString")})) return o;
        return null;
    }
    if (!keep) return null;
    const t = objc.msg(?objc.Object, item, "title", .{}) orelse return null;
    objc.msg(void, item, "setRepresentedObject:", .{t});
    return t;
}

fn retitle(item: objc.Object, name: []const u8) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const base = baseTitle(item, name.len > 0) orelse return;
    var buf: [256]u8 = undefined;
    const t = undo_offer.title(&buf, objc.fromNSString(base), name);
    objc.msg(void, item, "setTitle:", .{objc.nsString(t)});
}

fn isUndo(ns: objc.Object) bool {
    const action = objc.msg(?objc.SEL, ns, "action", .{}) orelse return false;
    return action == objc.sel("undo:") or action == objc.sel("redo:");
}

/// The menu holding `ns` is opening: an Undo or Redo item asks what would
/// answer it, as AppKit would (its target, or the responder chain's), and
/// takes its title back before that names a step again.
pub fn menuOpening(ns: objc.Object) void {
    if (!isUndo(ns)) return;
    retitle(ns, "");
    const action = objc.msg(objc.SEL, ns, "action", .{});
    const target = objc.msg(?objc.Object, ns, "target", .{}) orelse blk: {
        const app = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
        break :blk objc.msg(?objc.Object, app, "targetForAction:to:from:", .{ action, @as(?objc.Object, null), ns });
    };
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
