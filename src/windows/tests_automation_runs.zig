//! UI Automation text attributes over a custom editor in more than one
//! style, in a hidden native Win32 window: UIA's mixed value where the
//! range's runs differ, and FindAttribute's run.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const ui = @import("../ui/ui.zig");
const text_services = @import("../ui/text_services.zig");
const App = @import("app.zig").App;
const uia = @import("automation.zig");
const model = @import("automation_model.zig");
const text_pat = @import("automation_text.zig");

/// "plain " regular, "bold" bold, both 12 points (9 on Windows' scale).
const Editor = struct {
    const text = "plain bold";
    const plain: ui.TextStyle = .{ .size = 12 };
    const bold: ui.TextStyle = .{ .size = 12, .weight = .bold };

    fn run(_: ?*anyopaque, offset: usize) ?text_services.StyleRun {
        if (offset < 6) return .{ .range = .{ .start = 0, .end = 6 }, .style = plain };
        return .{ .range = .{ .start = 6, .end = text.len }, .style = bold };
    }

    fn view(self: *Editor, c: *ui.Context) void {
        const root = ui.div(c).column().wFull().p(12);
        defer root.end();
        const box = ui.div(c).w(160).h(40);
        const it = c.interact(box.index, .{ .focusable = true, .text = true });
        ui.access.describe(c, box.index, .{ .role = .text_field, .label = "Styled", .value = text });
        box.end();
        if (c.focus == 0) c.focus = it.id;
        if (c.focus != it.id) return;
        c.focused_text = .{
            .id = it.id,
            .text = text,
            .caret = 0,
            .anchor = 0,
            .marked = null,
            .caret_rect = .{ .x = 0, .y = 0, .w = 2, .h = 20 },
            .services = .{ .ctx = self, .style_run = run },
            .style = plain,
        };
    }
};

const A = model.TextAttributeId;

fn vtable(range: *text_pat.TextRangeInterface) *const text_pat.TextRangeVTable {
    return @ptrCast(@alignCast(range.table));
}

fn weight(state: *uia.State, id: u64, start: usize, end: usize) !uia.Variant {
    const node = text_pat.TextRangeNode.create(state, id, start, end) orelse return error.OutOfMemory;
    const range = &node.iface;
    defer _ = vtable(range).release(range);
    var value: uia.Variant = .{};
    try testing.expectEqual(uia.ok, vtable(range).get_attribute_value(range, A.font_weight, &value));
    return value;
}

fn find(range: *text_pat.TextRangeInterface, id: i32, value: uia.Variant, backward: bool) !?[2]usize {
    var out: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(uia.ok, vtable(range).find_attribute(range, id, value, @intFromBool(backward), &out));
    const found = out orelse return null;
    defer _ = vtable(found).release(found);
    return .{ found.range.start_u16, found.range.end_u16 };
}

test "UI Automation gives a custom editor's mixed styles the mixed value and finds each run" {
    const app = try testing.allocator.create(App);
    app.* = .{ .gpa = testing.allocator, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();
    var editor: Editor = .{};
    const window = try app.newWindow(.{ .title = "UIA runs", .width = 240, .height = 120, .visible = false, .content = .{ .view = .init(&editor, Editor.view) } });
    window.surface.?.frame();
    window.surface.?.frame();
    _ = w.SendMessageW(window.hwnd.?, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = window.surface.?.automation orelse return error.MissingProvider;
    const root_node = uia.Node.create(state, 0) orelse return error.OutOfMemory;
    defer _ = uia.release(&root_node.simple);
    var edit_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(&root_node.fragment, 3, &edit_el));
    const edit = edit_el orelse return error.MissingEdit;
    defer _ = uia.release(edit);
    const id = edit.node.id;
    try testing.expectEqual(window.surface.?.ctx.focused_text.?.id, id);

    // Within one run, its weight; over both, UIA's mixed value.
    try testing.expectEqual(@as(i32, 400), (try weight(state, id, 0, 4)).value.integer);
    try testing.expectEqual(@as(i32, 700), (try weight(state, id, 7, 9)).value.integer);
    var mixed: ?*anyopaque = null;
    try testing.expectEqual(@as(i32, 0), w.UiaGetReservedMixedAttributeValue(&mixed));
    const both = try weight(state, id, 0, 10);
    try testing.expectEqual(@as(u16, 13), both.kind);
    try testing.expectEqual(mixed, both.value.unknown);

    // The size is the same over both: one value, not mixed.
    const node = text_pat.TextRangeNode.create(state, id, 0, 10) orelse return error.OutOfMemory;
    const all = &node.iface;
    defer _ = vtable(all).release(all);
    var size: uia.Variant = .{};
    try testing.expectEqual(uia.ok, vtable(all).get_attribute_value(all, A.font_size, &size));
    try testing.expectEqual(@as(u16, 5), size.kind);
    try testing.expectEqual(@as(f64, 9), size.value.real);

    // FindAttribute: the run with the weight, and all of it for the size.
    try testing.expectEqual([2]usize{ 6, 10 }, (try find(all, A.font_weight, .integer(700), false)).?);
    try testing.expectEqual([2]usize{ 0, 6 }, (try find(all, A.font_weight, .integer(400), true)).?);
    try testing.expectEqual([2]usize{ 0, 10 }, (try find(all, A.font_size, .real(9), false)).?);
    try testing.expect(try find(all, A.font_weight, .integer(900), false) == null);
    window.destroyNow();
}
