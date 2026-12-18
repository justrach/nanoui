//! The Edit menu's Undo and Redo on the Mac, without the app running: as
//! the menu opens they are validated and titled by what answers them; as
//! it closes they take their key equivalents again.
const std = @import("std");
const objc = @import("../objc.zig");
const menu = @import("../menu.zig");
const undo_offer = @import("undo_offer.zig");
const undo_menu = @import("undo_menu_mac.zig");
const testing = std.testing;

/// What the stand-in view says of both items.
var answer: undo_offer.UndoItem = .{};

fn validateMenuItem(_: objc.Object, _: objc.SEL, item: objc.Object) callconv(.c) objc.BOOL {
    return undo_menu.validate(item, answer);
}

fn step(_: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {}

fn titleOf(ns: objc.Object) []const u8 {
    return objc.fromNSString(objc.msg(?objc.Object, ns, "title", .{}));
}

fn enabled(ns: objc.Object) bool {
    return objc.msg(objc.BOOL, ns, "isEnabled", .{});
}

test "the Edit menu's Undo and Redo say what the view would do while it shows" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const m = try menu.Menu.create(testing.allocator, "Test", &.{
        .{ .role = .edit_menu },
        .{ .label = "Doc", .submenu = &.{.{ .role = .undo, .id = "undo2", .label = "Deshacer" }} },
    });
    defer m.destroy();
    var undo: ?*menu.Item = null;
    var redo: ?*menu.Item = null;
    for (m.items.items) |it| if (it.role) |r| switch (r) {
        .undo => if (undo == null) {
            undo = it;
        },
        .redo => redo = it,
        else => {},
    };
    const u = undo.?.ns;
    const r = redo.?.ns;
    // A stand-in for the view: it answers undo: and redo: and validates them.
    const cls = objc.defineClass(.{ .name = "NanoUITestUndoView", .methods = &.{
        .{ .name = "undo:", .imp = &step, .types = "v@:@" },
        .{ .name = "redo:", .imp = &step, .types = "v@:@" },
        .{ .name = "validateMenuItem:", .imp = &validateMenuItem, .types = "c@:@" },
    } });
    const view = objc.msg(objc.Object, cls, "new", .{});
    defer objc.release(view);
    objc.msg(void, u, "setTarget:", .{view});
    objc.msg(void, r, "setTarget:", .{view});
    const sub = objc.msg(objc.Object, u, "menu", .{});
    const delegate = objc.msg(?objc.Object, sub, "delegate", .{}) orelse return error.NoDelegate;

    answer = .{ .enabled = true, .name = "Move Panel" };
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo Move Panel", titleOf(u));
    try testing.expectEqualStrings("Redo Move Panel", titleOf(r));
    try testing.expect(enabled(u) and enabled(r));

    // Nothing offered: disabled while it shows, the plain titles back.
    answer = .{};
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Undo", titleOf(u));
    try testing.expect(!enabled(u) and !enabled(r));
    // Closed, they take ⌘Z and ⇧⌘Z again (the view may still want them).
    objc.msg(void, delegate, "menuDidClose:", .{sub});
    try testing.expect(enabled(u) and enabled(r));

    // A name replaces the last one; an item the app disabled stays so.
    answer = .{ .enabled = true, .name = "Delete Card" };
    undo.?.setEnabled(false);
    objc.msg(void, delegate, "menuWillOpen:", .{sub});
    try testing.expectEqualStrings("Redo Delete Card", titleOf(r));
    try testing.expect(!enabled(u) and enabled(r));
    objc.msg(void, delegate, "menuDidClose:", .{sub});
    try testing.expect(!enabled(u));

    // A template's own title is the one a step's name is added to.
    const own = m.item("undo2").?.ns;
    objc.msg(void, own, "setTarget:", .{view});
    const doc = objc.msg(objc.Object, own, "menu", .{});
    try testing.expect(objc.msg(?objc.Object, doc, "delegate", .{}) != null);
    objc.msg(void, delegate, "menuWillOpen:", .{doc});
    try testing.expectEqualStrings("Deshacer Delete Card", titleOf(own));
    answer = .{ .enabled = true };
    objc.msg(void, delegate, "menuWillOpen:", .{doc});
    try testing.expectEqualStrings("Deshacer", titleOf(own));
}
