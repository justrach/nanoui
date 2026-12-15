//! Built-in widgets: a name, a role, keyboard focus, and Reduce Motion.
//! A known gap goes through `expect_issue.open` with its issue's number.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const access = ui.access;
const kit = @import("../kit/kit.zig");

const Form = struct {
    wifi: bool = false,
    agree: bool = false,
    volume: f32 = 0.5,
    name: ui.TextBuffer = .{},
    fn view(s: *@This(), c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(16), .gap = 10 });
        defer ui.end(c);
        _ = ui.toggle(c, "Wi-Fi", &s.wifi);
        _ = ui.checkbox(c, "Agree", &s.agree);
        _ = ui.button(c, "Save", .{ .focusable = true });
        _ = ui.slider(c, &s.volume, .{ .label = "Volume", .width = .{ .px = 160 } });
        _ = ui.textField(c, &s.name, .{ .placeholder = "you@example.com" });
    }
};

fn elements(t: *ui.Tester, arena: std.mem.Allocator) ![]access.Element {
    var out: std.ArrayList(access.Element) = .empty;
    try access.tree(&t.ctx, arena, &out);
    return out.items;
}

fn named(els: []const access.Element, role: access.Role) ?access.Element {
    for (els) |e| if (e.role == role) return e;
    return null;
}

fn inFocusOrder(t: *ui.Tester, id: u64) bool {
    return std.mem.indexOfScalar(u64, t.ctx.last_focusable_ids.items, id) != null;
}

test "built-in widgets publish a role and a name" {
    var s: Form = .{};
    defer s.name.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Form.view), .{ .width = 320, .height = 280 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const els = try elements(&t, arena.allocator());

    const tog = named(els, .switch_toggle) orelse return error.MissingToggle;
    try testing.expectEqualStrings("Wi-Fi", tog.label);
    const box = named(els, .checkbox) orelse return error.MissingCheckbox;
    try testing.expectEqualStrings("Agree", box.label);
    const btn = named(els, .button) orelse return error.MissingButton;
    try testing.expectEqualStrings("Save", btn.label);
    const field = named(els, .text_field) orelse return error.MissingField;
    try testing.expect(field.label.len > 0);
}

test "toggle and checkbox join the Tab order like a focusable button" {
    var s: Form = .{};
    defer s.name.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Form.view), .{ .width = 320, .height = 280 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const els = try elements(&t, arena.allocator());

    const tog = named(els, .switch_toggle) orelse return error.MissingToggle;
    const box = named(els, .checkbox) orelse return error.MissingCheckbox;
    const btn = named(els, .button) orelse return error.MissingButton;
    const field = named(els, .text_field) orelse return error.MissingField;

    try testing.expect(inFocusOrder(&t, btn.id));
    try testing.expect(inFocusOrder(&t, field.id));
    try testing.expect(inFocusOrder(&t, tog.id));
    try testing.expect(inFocusOrder(&t, box.id));
}

test "textField Options has a label apart from the placeholder" {
    try testing.expect(@hasField(ui.TextFieldOptions, "label"));
}

test "Context.animate jumps to its target under Reduce Motion" {
    const Anim = struct {
        on: bool = false,
        last: f32 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            c.reduce_motion = true;
            s.last = c.animate(42, 0, if (s.on) 1 else 0, 20);
        }
    };
    var s: Anim = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Anim.view), .{});
    defer t.deinit();
    try testing.expectEqual(@as(f32, 0), s.last);
    s.on = true;
    t.frame();
    try testing.expectEqual(@as(f32, 1), s.last);
}

test "kit.spinner requests no frames under Reduce Motion" {
    const Spin = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            c.reduce_motion = true;
            kit.spinner(c, .{});
        }
    };
    var s: Spin = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Spin.view), .{ .width = 64, .height = 64 });
    defer t.deinit();
    try testing.expect(!t.ctx.animating);
}
