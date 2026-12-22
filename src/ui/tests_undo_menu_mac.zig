//! The Edit menu's Undo and Redo on the Mac, without the app running: as
//! the menu opens they take their built titles back and are validated and
//! titled by what answers them; as it closes they take their key
//! equivalents again.
const std = @import("std");
const objc = @import("../objc.zig");
const menu = @import("../menu.zig");
const undo_offer = @import("undo_offer.zig");
const undo_menu = @import("undo_menu_mac.zig");
const testing = std.testing;

/// What the stand-in for nanoui's view says of both items.
var answer: undo_offer.UndoItem = .{};

fn validateView(_: objc.Object, _: objc.SEL, item: objc.Object) callconv(.c) objc.BOOL {
    return undo_menu.validate(item, answer);
}

/// Another responder (a window with an undo manager) titles the item its way.
fn validateForeign(_: objc.Object, _: objc.SEL, item: objc.Object) callconv(.c) objc.BOOL {
    objc.msg(void, item, "setTitle:", .{objc.nsString("Undo Typing")});
    return objc.YES;
}

fn step(_: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {}

fn responder(comptime name: [:0]const u8, validate: *const anyopaque) objc.Object {
    const cls = objc.defineClass(.{ .name = name, .methods = &.{
        .{ .name = "undo:", .imp = &step, .types = "v@:@" },
        .{ .name = "redo:", .imp = &step, .types = "v@:@" },
        .{ .name = "validateMenuItem:", .imp = validate, .types = "c@:@" },
    } });
    return objc.msg(objc.Object, cls, "new", .{});
}

fn titleOf(ns: objc.Object) []const u8 {
    return objc.fromNSString(objc.msg(?objc.Object, ns, "title", .{}));
}

fn enabled(ns: objc.Object) bool {
    return objc.msg(objc.BOOL, ns, "isEnabled", .{});
}

fn roleItem(m: *menu.Menu, role: menu.Role) *menu.Item {
    for (m.items.items) |it| if (it.role == role) return it;
    unreachable;
}

test "the Edit menu's Undo and Redo say what answers them while it shows" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const m = try menu.Menu.create(testing.allocator, "Test", &.{.{ .role = .edit_menu }});
    defer m.destroy();
    const undo = roleItem(m, .undo);
    const u = undo.ns;
    const r = roleItem(m, .redo).ns;
    const view = responder("NanoUITestUndoView", &validateView);
    defer objc.release(view);
    const foreign = responder("NanoUITestUndoForeign", &validateForeign);
    defer objc.release(foreign);
    objc.msg(void, u, "setTarget:", .{view});
    objc.msg(void, r, "setTarget:", .{view});
    const sub = objc.msg(objc.Object, u, "menu", .{});
    const delegate = objc.msg(?objc.Object, sub, "delegate", .{}) orelse return error.NoDelegate;

    answer = .{ .enabled = true, .name = "Move Panel" };
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo Move Panel", titleOf(u));
    try testing.expectEqualStrings("Redo Move Panel", titleOf(r));
    try testing.expect(enabled(u) and enabled(r));

    // Disabled by the view: plain titles, greyed while it shows.
    answer = .{};
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo", titleOf(u));
    try testing.expect(!enabled(u) and !enabled(r));
    // Closed, they take ⌘Z and ⇧⌘Z again.
    objc.msg(void, delegate, "menuDidClose:", .{sub});
    try testing.expect(enabled(u) and enabled(r));

    // Another responder's title is its own, and never the base of the next.
    objc.msg(void, u, "setTarget:", .{foreign});
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo Typing", titleOf(u));
    objc.msg(void, u, "setTarget:", .{view});
    answer = .{ .enabled = true, .name = "Delete Card" };
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo Delete Card", titleOf(u));

    // Disabled by the app: its plain title back, and it stays disabled.
    undo.setEnabled(false);
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo", titleOf(u));
    try testing.expect(!enabled(u) and enabled(r));
    objc.msg(void, delegate, "menuDidClose:", .{sub});
    try testing.expect(!enabled(u));
    undo.setEnabled(true);

    // A new label is the one a step's name is added to.
    undo.setLabel("Annuler");
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Annuler Delete Card", titleOf(u));

    // No target: whatever the responder chain finds answers, after the
    // item took its built title back.
    objc.msg(void, r, "setTarget:", .{@as(?objc.Object, null)});
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Redo", titleOf(r));
    objc.msg(void, delegate, "menuDidClose:", .{sub});
    try testing.expect(enabled(r));
}

test "a template's own Undo title is the one a step's name is added to" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const m = try menu.Menu.create(testing.allocator, "Test", &.{
        .{ .label = "Doc", .submenu = &.{.{ .role = .undo, .label = "Deshacer" }} },
    });
    defer m.destroy();
    const u = roleItem(m, .undo).ns;
    const view = responder("NanoUITestUndoView", &validateView);
    defer objc.release(view);
    objc.msg(void, u, "setTarget:", .{view});
    const sub = objc.msg(objc.Object, u, "menu", .{});
    const delegate = objc.msg(?objc.Object, sub, "delegate", .{}) orelse return error.NoDelegate;
    answer = .{ .enabled = true, .name = "Delete Card" };
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Deshacer Delete Card", titleOf(u));
    answer = .{ .enabled = true };
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Deshacer", titleOf(u));
    // Outside an opening menu, validating doesn't retitle.
    answer = .{ .enabled = true, .name = "Move Panel" };
    try testing.expect(undo_menu.validate(u, answer));
    try testing.expectEqualStrings("Deshacer", titleOf(u));
}
