//! Windows UI Automation runtime tests over hidden native Win32 windows.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const ui = @import("../ui/ui.zig");
const picker = @import("../kit/picker.zig");
const App = @import("app.zig").App;
const uia = @import("automation.zig");
const model = @import("automation_model.zig");
const patterns = @import("automation_patterns.zig");
const text_pat = @import("automation_text.zig");

const loop = @import("loop.zig");

fn querySimple(el: *uia.Interface) !*uia.Interface {
    return try queryPattern(el, &uia.simple_iid);
}

fn propString(el: *uia.Interface, id: i32) ![]u8 {
    const simple_el = try querySimple(el);
    defer _ = uia.release(simple_el);
    const simple_vt: *const uia.SimpleVTable = @ptrCast(@alignCast(simple_el.table));
    var value: uia.Variant = .{};
    try testing.expectEqual(uia.ok, simple_vt.property(simple_el, id, &value));
    const ptr = value.value.string orelse return error.MissingString;
    defer w.SysFreeString(ptr);
    const wide: [*:0]const u16 = @ptrCast(@alignCast(ptr));
    return std.unicode.utf16LeToUtf8Alloc(testing.allocator, std.mem.span(wide));
}

fn propInt(el: *uia.Interface, id: i32) !i32 {
    const simple_el = try querySimple(el);
    defer _ = uia.release(simple_el);
    const simple_vt: *const uia.SimpleVTable = @ptrCast(@alignCast(simple_el.table));
    var value: uia.Variant = .{};
    try testing.expectEqual(uia.ok, simple_vt.property(simple_el, id, &value));
    return value.value.integer;
}

fn propBool(el: *uia.Interface, id: i32) !bool {
    const simple_el = try querySimple(el);
    defer _ = uia.release(simple_el);
    const simple_vt: *const uia.SimpleVTable = @ptrCast(@alignCast(simple_el.table));
    var value: uia.Variant = .{};
    try testing.expectEqual(uia.ok, simple_vt.property(simple_el, id, &value));
    return value.value.boolean != 0;
}

fn queryPattern(el: *uia.Interface, iid: *const w.Guid) !*uia.Interface {
    const unk: *const uia.Unknown = @ptrCast(@alignCast(el.table));
    var out: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, unk.query(el, iid, &out));
    return out orelse error.MissingPattern;
}

test "UI Automation navigates buttons, invokes only enabled controls and rejects late calls" {
    const Page = struct {
        presses: usize = 0,
        fn view(page: *@This(), c: *ui.Context) void {
            ui.column(c, .{});
            defer ui.end(c);
            if (ui.button(c, "Apply", .{ .focusable = true }).clicked) page.presses += 1;
            if (ui.button(c, "Unavailable", .{ .focusable = true, .disabled = true }).clicked) unreachable;
        }
    };
    const app = try testing.allocator.create(App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    defer app.destroy();
    var page: Page = .{};
    const window = try app.newWindow(.{ .title = "UIA buttons", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const surface = window.surface.?;
    surface.frame();
    _ = w.SendMessageW(window.hwnd.?, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = surface.automation orelse return error.MissingProvider;
    const root_node = uia.Node.create(state, 0) orelse return error.OutOfMemory;
    defer _ = uia.release(&root_node.simple);

    var first: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(&root_node.fragment, 3, &first));
    const button = first orelse return error.MissingButton;
    defer _ = uia.release(button);

    const utf8_label = try propString(button, model.PropertyId.name);
    defer testing.allocator.free(utf8_label);
    try testing.expectEqualStrings("Apply", utf8_label);
    try testing.expectEqual(model.ControlType.button, try propInt(button, model.PropertyId.control_type));
    try testing.expect(try propBool(button, model.PropertyId.is_keyboard_focusable));
    _ = w.SendMessageW(window.hwnd.?, w.WM_KEYDOWN, 9, 0);
    try testing.expectEqual(button.node.id, surface.ctx.focus);

    var sibling: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(button, 1, &sibling));
    const unavailable_button = sibling orelse return error.MissingDisabledButton;
    defer _ = uia.release(unavailable_button);
    try testing.expect(!(try propBool(unavailable_button, model.PropertyId.is_enabled)));
    try testing.expectEqual(uia.disabled, uia.post(unavailable_button.node, uia.invoke_message));
    try testing.expectEqual(uia.ok, uia.post(button.node, uia.invoke_message));
    loop.runFor(0.1);
    try testing.expectEqual(@as(usize, 1), page.presses);

    window.destroyNow();
    try testing.expectEqual(uia.unavailable, uia.post(button.node, uia.invoke_message));
}

test "UI Automation exposes text, password redaction, toggle, range, and picker selection patterns" {
    const Controls = struct {
        const Row = struct { id: picker.Id, label: []const u8 };
        const rows = [_]Row{
            .{ .id = 1, .label = "Alpha" },
            .{ .id = 2, .label = "Beta" },
        };

        query_buf: ui.TextBuffer = .{},
        secret_buf: ui.TextBuffer = .{},
        checked: bool = false,
        volume: f32 = 0.5,
        active: ?picker.Id = 1,

        fn deinit(self: *@This()) void {
            self.query_buf.deinit();
            self.secret_buf.deinit();
        }

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull().p(12).gap(8);
            defer root.end();

            const ids = [_]picker.Id{ 1, 2 };
            if (picker.keys(c, .{ .consume = true })) |intent| switch (intent) {
                .next => _ = picker.step(&self.active, &ids, .next, .wrap),
                .previous => _ = picker.step(&self.active, &ids, .previous, .wrap),
                else => {},
            };
            _ = ui.textField(c, &self.query_buf, .{ .placeholder = "Search", .width = .{ .px = 200 } });
            _ = ui.textField(c, &self.secret_buf, .{ .placeholder = "Password", .password = true, .width = .{ .px = 200 } });
            _ = ui.checkbox(c, "Notifications", &self.checked);
            _ = ui.slider(c, &self.volume, .{ .label = "Volume", .width = .{ .px = 200 } });

            const list = ui.div(c).column().wFull();
            defer list.end();
            ui.access.describe(c, list.index, .{ .role = .listbox, .label = "Results" });
            ui.access.controls(c, self.query_buf.last_id, c.node(list.index).id);
            for (rows) |r| {
                picker.rowKey(c, 1, r.id);
                const row = ui.div(c).row().p(6).wFull().control();
                defer row.end();
                ui.access.describe(c, row.index, .{ .role = .option, .label = r.label, .selected = self.active == r.id });
                ui.label(c, r.label);
            }
        }
    };

    const app = try testing.allocator.create(App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    defer app.destroy();

    var model_state: Controls = .{};
    defer model_state.deinit();
    _ = model_state.secret_buf.insert(0, "s3cr3t");

    const window = try app.newWindow(.{ .title = "UIA full controls", .width = 360, .height = 420, .visible = false, .content = .{ .view = .init(&model_state, Controls.view) } });
    const surface = window.surface.?;
    surface.frame();
    _ = w.SendMessageW(window.hwnd.?, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = surface.automation orelse return error.MissingProvider;
    const root_node = uia.Node.create(state, 0) orelse return error.OutOfMemory;
    defer _ = uia.release(&root_node.simple);

    // 1. Edit field: Value SetValue/GetValue + Text GetSelection/Select/BoundingRects + UTF-16.
    var edit_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(&root_node.fragment, 3, &edit_el));
    const edit = edit_el orelse return error.MissingEdit;
    defer _ = uia.release(edit);
    try testing.expectEqual(model.ControlType.edit, try propInt(edit, model.PropertyId.control_type));

    const val_iface = try queryPattern(edit, &patterns.value_iid);
    defer _ = uia.release(val_iface);
    const val_vt: *const @TypeOf(patterns.value_vtable) = @ptrCast(@alignCast(val_iface.table));
    const wide_hi = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, "hi😀!");
    defer testing.allocator.free(wide_hi);
    try testing.expectEqual(uia.ok, val_vt.set_value(val_iface, wide_hi.ptr));
    loop.runFor(0.1);
    try testing.expectEqualStrings("hi😀!", model_state.query_buf.text());

    var val_bstr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, val_vt.get_value(val_iface, &val_bstr));
    defer w.SysFreeString(val_bstr);
    const got_val = try std.unicode.utf16LeToUtf8Alloc(testing.allocator, std.mem.span(@as([*:0]const u16, @ptrCast(@alignCast(val_bstr.?)))));
    defer testing.allocator.free(got_val);
    try testing.expectEqualStrings("hi😀!", got_val);

    const text_iface = try queryPattern(edit, &text_pat.text_iid);
    defer _ = uia.release(text_iface);
    const text_vt: *const @TypeOf(text_pat.text_vtable) = @ptrCast(@alignCast(text_iface.table));
    var doc_range: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(uia.ok, text_vt.get_document_range(text_iface, &doc_range));
    const doc = doc_range orelse return error.MissingRange;
    const tr_vt: *const text_pat.TextRangeVTable = @ptrCast(@alignCast(doc.table));
    defer _ = tr_vt.release(doc);

    // Trim end endpoint backward by 1 UTF-16 unit ('!') and select "hi😀" (0..4).
    var moved: i32 = 0;
    try testing.expectEqual(uia.ok, tr_vt.move_endpoint_by_unit(doc, 1, 0, -1, &moved));
    try testing.expectEqual(@as(i32, -1), moved);
    var part_bstr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, tr_vt.get_text(doc, -1, &part_bstr));
    defer w.SysFreeString(part_bstr);
    const got_part = try std.unicode.utf16LeToUtf8Alloc(testing.allocator, std.mem.span(@as([*:0]const u16, @ptrCast(@alignCast(part_bstr.?)))));
    defer testing.allocator.free(got_part);
    try testing.expectEqualStrings("hi😀", got_part);

    try testing.expectEqual(uia.ok, tr_vt.select(doc));
    loop.runFor(0.1);
    var sel_ranges: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, text_vt.get_selection(text_iface, &sel_ranges));
    defer _ = w.SafeArrayDestroy(sel_ranges);
    var sel_item: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetElement(sel_ranges.?, &@as(i32, 0), @ptrCast(&sel_item)));
    const sel_range = sel_item orelse return error.MissingSelectionRange;
    defer _ = tr_vt.release(sel_range);
    var sel_bstr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, tr_vt.get_text(sel_range, -1, &sel_bstr));
    defer w.SysFreeString(sel_bstr);
    const got_sel = try std.unicode.utf16LeToUtf8Alloc(testing.allocator, std.mem.span(@as([*:0]const u16, @ptrCast(@alignCast(sel_bstr.?)))));
    defer testing.allocator.free(got_sel);
    try testing.expectEqualStrings("hi😀", got_sel);

    var rects_arr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, tr_vt.get_bounding_rectangles(doc, &rects_arr));
    defer _ = w.SafeArrayDestroy(rects_arr);
    var ubound: i32 = -1;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetUBound(rects_arr.?, 1, &ubound));
    try testing.expectEqual(@as(i32, 3), ubound);
    var rw: f64 = 0;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetElement(rects_arr.?, &@as(i32, 2), &rw));
    try testing.expect(rw > 0);

    // 2. Password field redacts values & text.
    var sec_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(edit, 1, &sec_el));
    const sec = sec_el orelse return error.MissingSecret;
    defer _ = uia.release(sec);
    try testing.expect(try propBool(sec, model.PropertyId.is_password));
    const sec_val = try queryPattern(sec, &patterns.value_iid);
    defer _ = uia.release(sec_val);
    var sec_bstr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, val_vt.get_value(sec_val, &sec_bstr));
    defer w.SysFreeString(sec_bstr);
    try testing.expectEqual(@as(u16, 0), @as([*:0]const u16, @ptrCast(@alignCast(sec_bstr.?)))[0]);

    // 3. Checkbox Toggle.
    var cb_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(sec, 1, &cb_el));
    const cb = cb_el orelse return error.MissingCheckbox;
    defer _ = uia.release(cb);
    try testing.expectEqual(model.ControlType.checkbox, try propInt(cb, model.PropertyId.control_type));
    const tog_iface = try queryPattern(cb, &patterns.toggle_iid);
    defer _ = uia.release(tog_iface);
    const tog_vt: *const @TypeOf(patterns.toggle_vtable) = @ptrCast(@alignCast(tog_iface.table));
    var tstate: i32 = -1;
    try testing.expectEqual(uia.ok, tog_vt.get_toggle_state(tog_iface, &tstate));
    try testing.expectEqual(@as(i32, 0), tstate);
    try testing.expectEqual(uia.ok, tog_vt.toggle(tog_iface));
    loop.runFor(0.1);
    try testing.expect(model_state.checked);
    try testing.expectEqual(uia.ok, tog_vt.get_toggle_state(tog_iface, &tstate));
    try testing.expectEqual(@as(i32, 1), tstate);

    // 4. Slider RangeValue.
    var sl_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(cb, 1, &sl_el));
    const sl = sl_el orelse return error.MissingSlider;
    defer _ = uia.release(sl);
    try testing.expectEqual(model.ControlType.slider, try propInt(sl, model.PropertyId.control_type));
    const rng_iface = try queryPattern(sl, &patterns.range_value_iid);
    defer _ = uia.release(rng_iface);
    const rng_vt: *const @TypeOf(patterns.range_value_vtable) = @ptrCast(@alignCast(rng_iface.table));
    var cur_v: f64 = 0;
    try testing.expectEqual(uia.ok, rng_vt.get_value(rng_iface, &cur_v));
    try testing.expectApproxEqAbs(@as(f64, 50), cur_v, 1.0);
    try testing.expectEqual(uia.ok, rng_vt.set_value(rng_iface, 70));
    loop.runFor(0.1);
    try testing.expect(model_state.volume > 0.55);

    // 5. Listbox hierarchy + Selection/SelectionItem + arrow move selection event.
    var lb_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(sl, 1, &lb_el));
    const lb = lb_el orelse return error.MissingListbox;
    defer _ = uia.release(lb);
    try testing.expectEqual(model.ControlType.list, try propInt(lb, model.PropertyId.control_type));
    var opt0_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(lb, 3, &opt0_el));
    const opt0 = opt0_el orelse return error.MissingOption0;
    defer _ = uia.release(opt0);
    try testing.expectEqual(@as(i32, 1), try propInt(opt0, model.PropertyId.position_in_set));
    try testing.expectEqual(@as(i32, 2), try propInt(opt0, model.PropertyId.size_of_set));

    const sel_pat = try queryPattern(lb, &patterns.selection_iid);
    defer _ = uia.release(sel_pat);
    const sel_vt: *const @TypeOf(patterns.selection_vtable) = @ptrCast(@alignCast(sel_pat.table));
    var lb_sel_arr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, sel_vt.get_selection(sel_pat, &lb_sel_arr));
    defer _ = w.SafeArrayDestroy(lb_sel_arr);
    var sel_child: ?*uia.Interface = null;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetElement(lb_sel_arr.?, &@as(i32, 0), @ptrCast(&sel_child)));
    const chosen = sel_child orelse return error.MissingSelectedChild;
    defer _ = uia.release(chosen);
    try testing.expectEqual(opt0.node.id, chosen.node.id);

    const before_ev = state.selection_events;
    _ = w.SendMessageW(window.hwnd.?, w.WM_KEYDOWN, 0x28, 0); // VK_DOWN
    try testing.expectEqual(@as(?picker.Id, 2), model_state.active);
    try testing.expectEqual(before_ev + 1, state.selection_events);

    // 6. Teardown invalidates TextRangeNode too.
    window.destroyNow();
    var late_bstr: ?*anyopaque = null;
    try testing.expectEqual(uia.unavailable, tr_vt.get_text(doc, -1, &late_bstr));
}

test "UI Automation gives a wrapped text area's range one bounding rectangle per line" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        lines: usize = 0,
        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull().p(12);
            defer root.end();
            // Each word too wide to share a line with the next.
            self.lines = ui.textArea(c, &self.buf, .{ .width = .{ .px = 120 } }).lines;
        }
    };
    const app = try testing.allocator.create(App);
    app.* = .{ .gpa = testing.allocator, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();
    var area: Area = .{};
    defer area.buf.deinit();
    area.buf.set("aaaaaaaaaa bbbbbbbbbb cccccccccc");
    area.buf.focus();
    const window = try app.newWindow(.{ .title = "UIA text area", .width = 240, .height = 200, .visible = false, .content = .{ .view = .init(&area, Area.view) } });
    window.surface.?.frame();
    window.surface.?.frame();
    try testing.expectEqual(@as(usize, 3), area.lines);
    _ = w.SendMessageW(window.hwnd.?, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = window.surface.?.automation orelse return error.MissingProvider;
    const root_node = uia.Node.create(state, 0) orelse return error.OutOfMemory;
    defer _ = uia.release(&root_node.simple);
    var edit_el: ?*uia.Interface = null;
    try testing.expectEqual(uia.ok, uia.navigate(&root_node.fragment, 3, &edit_el));
    const edit = edit_el orelse return error.MissingEdit;
    defer _ = uia.release(edit);
    const text_iface = try queryPattern(edit, &text_pat.text_iid);
    defer _ = uia.release(text_iface);
    const text_vt: *const @TypeOf(text_pat.text_vtable) = @ptrCast(@alignCast(text_iface.table));
    var doc_range: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(uia.ok, text_vt.get_document_range(text_iface, &doc_range));
    const doc = doc_range orelse return error.MissingRange;
    const tr_vt: *const text_pat.TextRangeVTable = @ptrCast(@alignCast(doc.table));
    defer _ = tr_vt.release(doc);

    var arr: ?*anyopaque = null;
    try testing.expectEqual(uia.ok, tr_vt.get_bounding_rectangles(doc, &arr));
    defer _ = w.SafeArrayDestroy(arr);
    var ubound: i32 = -1;
    try testing.expectEqual(@as(i32, 0), w.SafeArrayGetUBound(arr.?, 1, &ubound));
    // Three lines of left, top, width, height.
    try testing.expectEqual(@as(i32, 11), ubound);
    var prev_top: f64 = -1e9;
    for (0..3) |k| {
        var top: f64 = 0;
        var width: f64 = 0;
        try testing.expectEqual(@as(i32, 0), w.SafeArrayGetElement(arr.?, &@as(i32, @intCast(k * 4 + 1)), &top));
        try testing.expectEqual(@as(i32, 0), w.SafeArrayGetElement(arr.?, &@as(i32, @intCast(k * 4 + 2)), &width));
        try testing.expect(top > prev_top);
        try testing.expect(width > 0);
        prev_top = top;
    }
    window.destroyNow();
}

test "UI Automation ScrollIntoView scrolls a long text area to the range" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull().p(12);
            defer root.end();
            _ = ui.textArea(c, &self.buf, .{ .width = .{ .px = 160 }, .max_lines = 4 });
        }
    };
    const app = try testing.allocator.create(App);
    app.* = .{ .gpa = testing.allocator, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();
    var area: Area = .{};
    defer area.buf.deinit();
    // Twenty lines of four bytes ("l00\n"), four of them in view.
    var text: [80]u8 = undefined;
    for (0..20) |k| _ = std.fmt.bufPrint(text[k * 4 ..][0..4], "l{d:0>2}\n", .{k}) catch unreachable;
    area.buf.set(text[0..79]);
    area.buf.focus();
    area.buf.want_caret = 0;
    const window = try app.newWindow(.{ .title = "UIA scroll", .width = 240, .height = 300, .visible = false, .content = .{ .view = .init(&area, Area.view) } });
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
    // Line 15, below the view: no rectangle is in view.
    const node = text_pat.TextRangeNode.create(state, edit.node.id, 60, 63) orelse return error.OutOfMemory;
    const range = &node.iface;
    const tr_vt: *const text_pat.TextRangeVTable = @ptrCast(@alignCast(range.table));
    defer _ = tr_vt.release(range);
    const Rects = struct {
        fn count(vt: *const text_pat.TextRangeVTable, r: *text_pat.TextRangeInterface) !i32 {
            var arr: ?*anyopaque = null;
            try testing.expectEqual(uia.ok, vt.get_bounding_rectangles(r, &arr));
            defer _ = w.SafeArrayDestroy(arr);
            var ubound: i32 = -1;
            try testing.expectEqual(@as(i32, 0), w.SafeArrayGetUBound(arr.?, 1, &ubound));
            return @divExact(ubound + 1, 4);
        }
    };
    try testing.expectEqual(@as(i32, 0), try Rects.count(tr_vt, range));
    try testing.expectEqual(uia.ok, tr_vt.scroll_into_view(range, 1));
    loop.runFor(0.1);
    try testing.expectEqual(@as(i32, 1), try Rects.count(tr_vt, range));
    window.destroyNow();
}

test "UI Automation reports a text field's font attributes and finds them over its range" {
    const Form = struct {
        buf: ui.TextBuffer = .{},
        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull().p(12);
            defer root.end();
            _ = ui.textField(c, &self.buf, .{ .size = 18, .weight = .bold, .color = ui.Color.hex(0xcc2211) });
        }
    };
    const app = try testing.allocator.create(App);
    app.* = .{ .gpa = testing.allocator, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();
    var form: Form = .{};
    defer form.buf.deinit();
    form.buf.set("hello");
    form.buf.focus();
    const window = try app.newWindow(.{ .title = "UIA attributes", .width = 240, .height = 120, .visible = false, .content = .{ .view = .init(&form, Form.view) } });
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
    const node = text_pat.TextRangeNode.create(state, edit.node.id, 0, 5) orelse return error.OutOfMemory;
    const range = &node.iface;
    const tr_vt: *const text_pat.TextRangeVTable = @ptrCast(@alignCast(range.table));
    defer _ = tr_vt.release(range);
    const A = model.TextAttributeId;

    var size: uia.Variant = .{};
    try testing.expectEqual(uia.ok, tr_vt.get_attribute_value(range, A.font_size, &size));
    try testing.expectEqual(@as(u16, 5), size.kind);
    // 18 view points (device-independent pixels) are 13.5 points.
    try testing.expectEqual(@as(f64, 13.5), size.value.real);
    var weight: uia.Variant = .{};
    try testing.expectEqual(uia.ok, tr_vt.get_attribute_value(range, A.font_weight, &weight));
    try testing.expectEqual(@as(i32, 700), weight.value.integer);
    var color: uia.Variant = .{};
    try testing.expectEqual(uia.ok, tr_vt.get_attribute_value(range, A.foreground_color, &color));
    try testing.expectEqual(@as(i32, 0x0011_22cc), color.value.integer);

    // An attribute it does not keep: UIA's not-supported object.
    var sentinel: ?*anyopaque = null;
    try testing.expectEqual(@as(i32, 0), w.UiaGetReservedNotSupportedValue(&sentinel));
    var culture: uia.Variant = .{};
    try testing.expectEqual(uia.ok, tr_vt.get_attribute_value(range, 40004, &culture));
    try testing.expectEqual(@as(u16, 13), culture.kind);
    try testing.expectEqual(sentinel, culture.value.unknown);

    // One style for all the text: the whole range matches, or nothing.
    var found: ?*text_pat.TextRangeInterface = null;
    try testing.expectEqual(uia.ok, tr_vt.find_attribute(range, A.font_size, .real(13.5), 0, &found));
    const match = found orelse return error.MissingRange;
    try testing.expectEqual(@as(usize, 0), match.range.start_u16);
    try testing.expectEqual(@as(usize, 5), match.range.end_u16);
    _ = tr_vt.release(match);
    found = null;
    try testing.expectEqual(uia.ok, tr_vt.find_attribute(range, A.font_size, .real(9), 0, &found));
    try testing.expect(found == null);
    window.destroyNow();
}

/// Stands in for UiaRaiseNotificationEvent: counts what would be spoken.
const Spoken = struct {
    var count: u32 = 0;
    var kind: i32 = -1;
    var processing: i32 = -1;
    var text: [64]u8 = undefined;
    var text_len: usize = 0;

    fn raise(_: *uia.Interface, k: i32, p: i32, display: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) uia.HR {
        count += 1;
        kind = k;
        processing = p;
        const wide: [*:0]const u16 = @ptrCast(@alignCast(display.?));
        text_len = std.unicode.utf16LeToUtf8(&text, std.mem.span(wide)) catch 0;
        return uia.ok;
    }

    fn last() []const u8 {
        return text[0..text_len];
    }
};

test "UI Automation raises one notification per announcement and picker move, none on a redraw" {
    const Page = struct {
        say: ?[]const u8 = null,
        active: ?picker.Id = 1,

        fn view(page: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull();
            defer root.end();
            if (page.say) |m| ui.access.announce(c, m);
            page.say = null;
            const ids = [_]picker.Id{ 1, 2 };
            if (picker.keys(c, .{ .consume = true })) |intent| switch (intent) {
                .next => _ = picker.step(&page.active, &ids, .next, .wrap),
                else => {},
            };
            const list = ui.div(c).column().wFull();
            defer list.end();
            ui.access.describe(c, list.index, .{ .role = .listbox, .label = "Results" });
            for (ids, [_][]const u8{ "Alpha", "Beta" }) |id, label| {
                picker.rowKey(c, 1, id);
                const row = ui.div(c).row().p(6).wFull().control();
                defer row.end();
                ui.access.describe(c, row.index, .{ .role = .option, .label = label, .selected = page.active == id });
                ui.label(c, label);
            }
        }
    };
    const app = try testing.allocator.create(App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    defer app.destroy();
    var page: Page = .{};
    const window = try app.newWindow(.{ .title = "UIA announcements", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const surface = window.surface.?;
    surface.frame();
    _ = w.SendMessageW(window.hwnd.?, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = surface.automation orelse return error.MissingProvider;
    state.notify = Spoken.raise;
    Spoken.count = 0;

    page.say = "Stop starred";
    surface.frame();
    try testing.expectEqual(@as(u32, 1), Spoken.count);
    try testing.expectEqualStrings("Stop starred", Spoken.last());
    try testing.expectEqual(model.Notification.action_completed, Spoken.kind);
    try testing.expectEqual(model.Notification.most_recent, Spoken.processing);
    surface.frame();
    try testing.expectEqual(@as(u32, 1), Spoken.count);

    _ = w.SendMessageW(window.hwnd.?, w.WM_KEYDOWN, 0x28, 0); // VK_DOWN
    try testing.expectEqual(@as(?picker.Id, 2), page.active);
    try testing.expectEqual(@as(u32, 2), Spoken.count);
    try testing.expectEqualStrings("Beta, 2 of 2", Spoken.last());
    surface.frame();
    try testing.expectEqual(@as(u32, 2), Spoken.count);
    window.destroyNow();
}
