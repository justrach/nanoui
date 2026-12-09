//! An overlay owner can isolate its focus and semantics with existing APIs.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Dialogs = struct {
    depth: usize = 0,
    focus_depth: ?usize = null,
    restore_focus: [2]u64 = @splat(0),

    fn control(c: *ui.Context, label: []const u8, active: bool) ?ui.Interaction {
        ui.key(c, label);
        const box = ui.div(c).px(8).py(4).control();
        defer box.end();
        ui.label(c, label);
        if (!active) {
            ui.access.hide(c, box.index);
            return null;
        }
        ui.access.describe(c, box.index, .{ .role = .button, .label = label });
        return c.interact(box.index, .{ .focusable = true });
    }

    fn open(s: *Dialogs, c: *ui.Context, owner: u64) void {
        s.restore_focus[s.depth] = owner;
        s.depth += 1;
        s.focus_depth = s.depth;
        c.changed = true;
    }

    fn focusAt(s: *Dialogs, c: *ui.Context, depth: usize, label: []const u8) void {
        if (s.focus_depth == depth or (s.depth == depth and c.focus == 0)) {
            ui.key(c, label);
            c.focusNext(false);
            s.focus_depth = null;
        }
    }

    fn view(s: *Dialogs, c: *ui.Context) void {
        if (s.depth > 0 and c.shortcut(.{ .key = ui.Shortcut.escape })) {
            s.depth -= 1;
            c.focus = s.restore_focus[s.depth];
            c.changed = true;
        }

        const layout = ui.div(c).column().p(8).gap(4);
        defer layout.end();
        const trigger = control(c, "Open", s.depth == 0);
        if (trigger) |it| if (it.clicked) s.open(c, it.id);
        _ = control(c, "Background", s.depth == 0);
        if (s.depth == 0) return;

        s.focusAt(c, 1, "Nested");
        const nested = control(c, "Nested", s.depth == 1);
        if (nested) |it| if (it.clicked) s.open(c, it.id);
        _ = control(c, "Parent action", s.depth == 1);
        if (s.depth == 2) {
            s.focusAt(c, 2, "Child action");
            _ = control(c, "Child action", true);
        }
    }
};

fn expectActive(t: *ui.Tester, labels: []const []const u8, focused: usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var items: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &items);
    try testing.expectEqual(labels.len, items.items.len);
    for (items.items, labels) |element, label| try testing.expectEqualStrings(label, element.label);
    try testing.expectEqual(items.items[focused].id, t.ctx.focus);
}

test "overlay modality isolates nested focus and returns it on Escape" {
    var state: Dialogs = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&state, Dialogs.view), .{ .width = 320, .height = 300 });
    defer t.deinit();

    try t.clickText("Open");
    try expectActive(&t, &.{ "Nested", "Parent action" }, 0);
    try t.clickText("Background");
    try expectActive(&t, &.{ "Nested", "Parent action" }, 0);
    t.key(.tab);
    try expectActive(&t, &.{ "Nested", "Parent action" }, 1);
    t.key(.tab);
    try expectActive(&t, &.{ "Nested", "Parent action" }, 0);

    try t.clickText("Nested");
    try expectActive(&t, &.{"Child action"}, 0);
    t.key(.tab);
    try expectActive(&t, &.{"Child action"}, 0);

    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try expectActive(&t, &.{ "Nested", "Parent action" }, 0);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try expectActive(&t, &.{ "Open", "Background" }, 0);
}
