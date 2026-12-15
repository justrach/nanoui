//! UI Automation's caret over a hidden native Win32 window: ITextProvider2's
//! caret range following typing and arrow keys, the selection's empty range
//! at it, and the caret position attribute.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const ui = @import("../ui/ui.zig");
const App = @import("app.zig").App;
const uia = @import("automation.zig");
const model = @import("automation_model.zig");
const text_pat = @import("automation_text.zig");

const Form = struct {
    buf: ui.TextBuffer = .{},
    other: ui.TextBuffer = .{},
    fn view(self: *@This(), c: *ui.Context) void {
        const root = ui.div(c).column().wFull().p(12);
        defer root.end();
        _ = ui.textField(c, &self.buf, .{});
        _ = ui.textField(c, &self.other, .{});
    }
};

const Caret = struct { at: usize, active: bool };

fn caretOf(text: *uia.Interface) !Caret {
    const vt: *const @TypeOf(text_pat.text_vtable) = @ptrCast(@alignCast(text.table));
    var active: w.BOOL = -1;
    var out: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(uia.ok, vt.get_caret_range(text, &active, &out));
    const range = out orelse return error.MissingRange;
    const tr_vt: *const text_pat.TextRangeVTable = @ptrCast(@alignCast(range.table));
    defer _ = tr_vt.release(range);
    // Degenerate: the caret, no text.
    try testing.expectEqual(range.range.start_u16, range.range.end_u16);
    return .{ .at = range.range.start_u16, .active = active != 0 };
}

fn caretPlace(text: *uia.Interface) !i32 {
    const vt: *const @TypeOf(text_pat.text_vtable) = @ptrCast(@alignCast(text.table));
    var out: ?*text_pat.TextRangeInterface = null;
    var active: w.BOOL = 0;
    try testing.expectEqual(uia.ok, vt.get_caret_range(text, &active, &out));
    const range = out.?;
    const tr_vt: *const text_pat.TextRangeVTable = @ptrCast(@alignCast(range.table));
    defer _ = tr_vt.release(range);
    var value: uia.Variant = .{};
    try testing.expectEqual(uia.ok, tr_vt.get_attribute_value(range, model.TextAttributeId.caret_position, &value));
    try testing.expectEqual(@as(u16, 3), value.kind);
    return value.value.integer;
}

fn key(s: *uia.Surface, h: w.HWND, vk: usize) void {
    _ = s.handle(h, w.WM_KEYDOWN, vk, 0x014B0001);
    _ = s.handle(h, w.WM_KEYUP, vk, 0xC14B0001);
    s.frame();
}

test "UI Automation's caret range follows typing and arrow keys in a text field" {
    const app = try testing.allocator.create(App);
    app.* = .{ .gpa = testing.allocator, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();
    var form: Form = .{};
    defer form.buf.deinit();
    defer form.other.deinit();
    form.buf.set("hi\u{1F600}");
    form.other.set("other");
    form.buf.focus();
    const window = try app.newWindow(.{ .title = "UIA caret", .width = 240, .height = 160, .visible = false, .content = .{ .view = .init(&form, Form.view) } });
    const s = window.surface.?;
    const h = window.hwnd.?;
    s.frame();
    s.frame();
    _ = w.SendMessageW(h, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = s.automation orelse return error.MissingProvider;
    const root_node = uia.Node.create(state, 0) orelse return error.OutOfMemory;
    defer _ = uia.release(&root_node.simple);
    var edit_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(&root_node.fragment, 3, &edit_el));
    const edit = edit_el orelse return error.MissingEdit;
    defer _ = uia.release(edit);
    // ITextProvider2 by its own IID, and as the text pattern 2 by id.
    const text = try query(edit, &text_pat.text2_iid);
    defer _ = uia.release(text);
    const simple = try query(edit, &uia.simple_iid);
    defer _ = uia.release(simple);
    const simple_vt: *const uia.SimpleVTable = @ptrCast(@alignCast(simple.table));
    var by_id: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, simple_vt.pattern(simple, model.PatternId.text2, &by_id));
    try testing.expectEqual(text, by_id.?);
    _ = uia.release(by_id.?);

    // At the end, in UTF-16 units (the emoji is two), active as the focus is.
    const focused = window.isFocused();
    try testing.expectEqual(Caret{ .at = 4, .active = focused }, try caretOf(text));
    try testing.expectEqual(@as(i32, 1), try caretPlace(text)); // CaretPosition_EndOfLine
    _ = s.handle(h, w.WM_CHAR, '!', 0x00020001);
    s.frame();
    try testing.expectEqual(@as(usize, 5), (try caretOf(text)).at);
    key(s, h, 0x25); // Left, over "!"
    key(s, h, 0x25); // Left, over the emoji's pair
    try testing.expectEqual(@as(usize, 2), (try caretOf(text)).at);
    try testing.expectEqual(@as(i32, 0), try caretPlace(text)); // CaretPosition_Unknown
    key(s, h, 0x24); // Home
    try testing.expectEqual(@as(usize, 0), (try caretOf(text)).at);
    try testing.expectEqual(@as(i32, 2), try caretPlace(text)); // CaretPosition_BeginningOfLine

    // Nothing selected: the selection is one empty range at the caret.
    const vt: *const @TypeOf(text_pat.text_vtable) = @ptrCast(@alignCast(text.table));
    var sel: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, vt.get_selection(text, &sel));
    defer _ = w.SafeArrayDestroy(sel);
    var ubound: i32 = -1;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetUBound(sel.?, 1, &ubound));
    try testing.expectEqual(@as(i32, 0), ubound);

    // Another field: not active, its caret where it was left (its end).
    const other = uia.Node.create(state, form.other.last_id) orelse return error.OutOfMemory;
    defer _ = uia.release(&other.simple);
    try testing.expectEqual(Caret{ .at = 5, .active = false }, try caretOf(&other.text));
    window.destroyNow();
}

fn query(el: *uia.Interface, iid: *const w.Guid) !*uia.Interface {
    const unk: *const uia.Unknown = @ptrCast(@alignCast(el.table));
    var out: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, unk.query(el, iid, &out));
    return out orelse error.MissingPattern;
}
