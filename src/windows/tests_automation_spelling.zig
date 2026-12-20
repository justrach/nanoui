//! UI Automation's spelling-error annotations over a hidden native Win32
//! window: the annotation types of a text range (a list of SpellingError,
//! none, or the mixed value), and FindAttribute's runs of them.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const ui = @import("../ui/ui.zig");
const spell = @import("../ui/text_spell.zig");
const App = @import("app.zig").App;
const uia = @import("automation.zig");
const model = @import("automation_model.zig");
const text_pat = @import("automation_text.zig");

// "teh" is 0..3, "cat" 4..7, "speling" 8..15, in UTF-16 units as in bytes.
const Form = struct {
    buf: ui.TextBuffer = .{},
    words: []const []const u8 = &.{ "teh", "speling" },
    fn view(self: *@This(), c: *ui.Context) void {
        c.spell_check = spell.wordList(&self.words);
        const root = ui.div(c).column().wFull().p(12);
        defer root.end();
        _ = ui.textField(c, &self.buf, .{ .spelling = true });
    }
};

const A = model.TextAttributeId;
const spelling_error = model.annotation_spelling_error;

/// The field's range [start, end), released by the caller.
fn rangeOf(state: *uia.State, id: u64, start: usize, end: usize) !*text_pat.TextRangeInterface {
    const node = text_pat.TextRangeNode.create(state, id, start, end) orelse return error.OutOfMemory;
    return &node.iface;
}

fn vtable(range: *text_pat.TextRangeInterface) *const text_pat.TextRangeVTable {
    return @ptrCast(@alignCast(range.table));
}

/// The annotation types over a range: the list's items, or null for UIA's
/// mixed value.
fn annotationTypes(range: *text_pat.TextRangeInterface, buf: []i32) !?[]i32 {
    var value: uia.Variant = .{};
    try testing.expectEqual(uia.ok, vtable(range).get_attribute_value(range, A.annotation_types, &value));
    if (value.kind == 13) {
        var mixed: ?*anyopaque = null;
        try testing.expectEqual(@as(i32, 0), w.UiaGetReservedMixedAttributeValue(&mixed));
        try testing.expectEqual(mixed, value.value.unknown);
        return null;
    }
    try testing.expectEqual(@as(u16, 0x2003), value.kind); // VT_ARRAY | VT_I4
    const arr = value.value.unknown.?;
    defer _ = w.SafeArrayDestroy(arr);
    var lo: i32 = 0;
    var hi: i32 = -1;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetLBound(arr, 1, &lo));
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetUBound(arr, 1, &hi));
    var n: usize = 0;
    var i = lo;
    while (i <= hi) : (i += 1) {
        try testing.expectEqual(@as(i32, 0), w.SafeArrayGetElement(arr, &i, &buf[n]));
        n += 1;
    }
    return buf[0..n];
}

/// FindAttribute's range over `range` for annotation types `value`, as
/// [start, end), or null when it finds none.
fn find(range: *text_pat.TextRangeInterface, value: uia.Variant, backward: bool) !?[2]usize {
    var out: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(uia.ok, vtable(range).find_attribute(range, A.annotation_types, value, @intFromBool(backward), &out));
    const found = out orelse return null;
    defer _ = vtable(found).release(found);
    return .{ found.range.start_u16, found.range.end_u16 };
}

test "UI Automation annotates misspellings in a text field and finds them" {
    const app = try testing.allocator.create(App);
    app.* = .{ .gpa = testing.allocator, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();
    var form: Form = .{};
    defer form.buf.deinit();
    form.buf.set("teh cat speling");
    form.buf.focus();
    const window = try app.newWindow(.{ .title = "UIA spelling", .width = 280, .height = 120, .visible = false, .content = .{ .view = .init(&form, Form.view) } });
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
    var buf: [4]i32 = undefined;

    // "teh": SpellingError; "cat": none; both: UIA's mixed value.
    const teh = try rangeOf(state, id, 0, 3);
    defer _ = vtable(teh).release(teh);
    try testing.expectEqualSlices(i32, &.{spelling_error}, (try annotationTypes(teh, &buf)).?);
    const cat = try rangeOf(state, id, 4, 7);
    defer _ = vtable(cat).release(cat);
    try testing.expectEqualSlices(i32, &.{}, (try annotationTypes(cat, &buf)).?);
    const all = try rangeOf(state, id, 0, 15);
    defer _ = vtable(all).release(all);
    try testing.expect(try annotationTypes(all, &buf) == null);
    // The caret's empty range inside a misspelled word is misspelled.
    const inside = try rangeOf(state, id, 10, 10);
    defer _ = vtable(inside).release(inside);
    try testing.expectEqualSlices(i32, &.{spelling_error}, (try annotationTypes(inside, &buf)).?);

    // FindAttribute: the first misspelling, the last, and the text between.
    try testing.expectEqual([2]usize{ 0, 3 }, (try find(all, .integer(spelling_error), false)).?);
    try testing.expectEqual([2]usize{ 8, 15 }, (try find(all, .integer(spelling_error), true)).?);
    const one = w.SafeArrayCreateVector(3, 0, 1).?;
    defer _ = w.SafeArrayDestroy(one);
    try testing.expectEqual(@as(i32, 0), w.SafeArrayPutElement(one, &@as(i32, 0), &spelling_error));
    try testing.expectEqual([2]usize{ 8, 15 }, (try find(all, .intArray(one), true)).?);
    const none = w.SafeArrayCreateVector(3, 0, 0).?;
    defer _ = w.SafeArrayDestroy(none);
    try testing.expectEqual([2]usize{ 3, 8 }, (try find(all, .intArray(none), false)).?);
    try testing.expect(try find(cat, .integer(spelling_error), false) == null);
    // AnnotationType_Comment: never made, never found.
    try testing.expect(try find(all, .integer(60003), false) == null);

    // Spelled right now: nothing to find, the whole text unannotated.
    form.buf.set("the cat spelling");
    window.surface.?.frame();
    try testing.expect(try find(all, .integer(spelling_error), false) == null);
    try testing.expectEqualSlices(i32, &.{}, (try annotationTypes(teh, &buf)).?);
    window.destroyNow();
}
