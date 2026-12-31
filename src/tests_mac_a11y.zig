//! Hidden-window macOS accessibility tests for embedded AppKit focus restoration,
//! editable document inline controls, and deduplicated picker announcements.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const picker = @import("kit/picker.zig");
const a11y = @import("ui/a11y.zig");
const App = @import("app.zig").App;

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    return app;
}

fn freeApp(app: *App) void {
    app.running = false;
    while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

fn keyDownEvent(code: u16, chars: []const u8) objc.Object {
    return objc.msg(
        objc.Object,
        objc.class("NSEvent"),
        "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
        .{
            @as(objc.NSUInteger, 10),
            objc.CGPoint{},
            @as(objc.NSUInteger, 0),
            @as(f64, 0),
            @as(objc.NSInteger, 0),
            @as(?objc.Object, null),
            objc.nsString(chars),
            objc.nsString(chars),
            objc.NO,
            code,
        },
    );
}

test "embedded AppKit controls appear in nested and sibling layouts and restore NanoUI focus" {
    const Buttons = struct {
        save_id: u64 = 0,
        fn view(b: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().p(8).gap(6);
            defer root.end();
            b.save_id = ui.button(c, "Save", .{ .focusable = true }).id;
        }
    };

    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);

    // 1. Nested subview inside NanoUIView.
    var nested_state: Buttons = .{};
    const nested_win = try app.newWindow(.{
        .title = "Nested AppKit",
        .width = 320,
        .height = 200,
        .visible = false,
        .content = .{ .view = .init(&nested_state, Buttons.view) },
    });
    const nested_surface = nested_win.surface.?;
    const nested_view = nested_surface.nsview;
    const nested_field = objc.msg(objc.Object, objc.class("NSTextField"), "textFieldWithString:", .{objc.nsString("Embedded field")});
    objc.msg(void, nested_field, "setFrame:", .{objc.CGRect{ .origin = .{ .x = 12, .y = 60 }, .size = .{ .width = 180, .height = 28 } }});
    objc.msg(void, nested_view, "addSubview:", .{nested_field});

    nested_surface.frame();
    try testing.expect(nested_state.save_id != 0);
    nested_surface.ctx.focus = nested_state.save_id;
    nested_surface.frame();

    const nested_children = objc.msg(objc.Object, nested_view, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 2), objc.msg(objc.NSUInteger, nested_children, "count", .{}));
    try testing.expectEqualStrings("Save", objc.fromNSString(objc.msg(?objc.Object, objc.msg(objc.Object, nested_children, "firstObject", .{}), "accessibilityLabel", .{})));
    try testing.expectEqualStrings("AXTextField", objc.fromNSString(objc.msg(?objc.Object, objc.msg(objc.Object, nested_children, "lastObject", .{}), "accessibilityRole", .{})));

    try testing.expect(objc.msg(objc.BOOL, nested_win.nswindow, "makeFirstResponder:", .{nested_field}) != objc.NO);
    try testing.expectEqual(@as(u64, 0), nested_surface.ctx.focus);
    const focused_sub = objc.msg(?objc.Object, nested_view, "accessibilityFocusedUIElement", .{}) orelse return error.MissingFocusedNativeChild;
    const editor = objc.msg(?objc.Object, nested_field, "currentEditor", .{});
    try testing.expect(focused_sub == nested_field or (editor != null and focused_sub == editor.?));
    try testing.expect(objc.msg(objc.BOOL, focused_sub, "isDescendantOf:", .{nested_view}) != objc.NO);

    try testing.expect(objc.msg(objc.BOOL, nested_win.nswindow, "makeFirstResponder:", .{nested_view}) != objc.NO);
    try testing.expectEqual(nested_state.save_id, nested_surface.ctx.focus);

    // 2. Sibling layout under a shared AppKit container view.
    var sib_state: Buttons = .{};
    const sib_win = try app.newWindow(.{
        .title = "Sibling AppKit",
        .width = 360,
        .height = 200,
        .visible = false,
        .content = .{ .view = .init(&sib_state, Buttons.view) },
    });
    const sib_surface = sib_win.surface.?;
    const sib_view = sib_surface.nsview;
    const host = objc.msg(objc.Object, objc.alloc("NSView"), "initWithFrame:", .{objc.CGRect{ .size = .{ .width = 360, .height = 200 } }});
    defer objc.release(host);
    objc.msg(void, host, "addSubview:", .{sib_view});
    const sib_field = objc.msg(objc.Object, objc.class("NSTextField"), "textFieldWithString:", .{objc.nsString("Sibling field")});
    objc.msg(void, sib_field, "setFrame:", .{objc.CGRect{ .origin = .{ .x = 180, .y = 20 }, .size = .{ .width = 160, .height = 28 } }});
    objc.msg(void, host, "addSubview:", .{sib_field});
    objc.msg(void, sib_win.nswindow, "setContentView:", .{host});

    sib_surface.frame();
    sib_surface.ctx.focus = sib_state.save_id;
    sib_surface.frame();
    const host_children = objc.msg(objc.Object, host, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 2), objc.msg(objc.NSUInteger, host_children, "count", .{}));

    try testing.expect(objc.msg(objc.BOOL, sib_win.nswindow, "makeFirstResponder:", .{sib_view}) != objc.NO);
    try testing.expect(objc.msg(objc.BOOL, sib_win.nswindow, "makeFirstResponder:", .{sib_field}) != objc.NO);
    try testing.expectEqual(@as(u64, 0), sib_surface.ctx.focus);
    try testing.expect(objc.msg(objc.BOOL, sib_win.nswindow, "makeFirstResponder:", .{sib_view}) != objc.NO);
    try testing.expectEqual(sib_state.save_id, sib_surface.ctx.focus);
}

test "macOS editable document keeps inline checkbox in reading order and toggles once" {
    const Document = struct {
        done: bool = false,
        secure: bool = false,

        fn view(self: *@This(), c: *ui.Context) void {
            const editor = ui.div(c).column().p(10).gap(8).control();
            defer editor.end();
            ui.access.describe(c, editor.index, .{
                .role = .text_field,
                .label = "Notes",
                .value = if (self.secure) "" else "Plan the release.",
                .password = self.secure,
                .expose_controls = true,
            });
            ui.text(c, "Plan the release.", .{});
            _ = ui.checkbox(c, "Task complete", &self.done);
        }
    };

    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);

    var doc: Document = .{};
    const w = try app.newWindow(.{ .title = "Doc a11y", .width = 320, .height = 200, .visible = false, .content = .{ .view = .init(&doc, Document.view) } });
    const view = w.surface.?.nsview;
    w.surface.?.frame();

    const children = objc.msg(objc.Object, view, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 2), objc.msg(objc.NSUInteger, children, "count", .{}));
    const ed_el = objc.msg(objc.Object, children, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const cb_el = objc.msg(objc.Object, children, "objectAtIndex:", .{@as(objc.NSUInteger, 1)});
    try testing.expectEqualStrings("AXTextField", objc.fromNSString(objc.msg(?objc.Object, ed_el, "accessibilityRole", .{})));
    try testing.expectEqualStrings("Plan the release.", objc.fromNSString(objc.msg(?objc.Object, ed_el, "accessibilityValue", .{})));
    try testing.expectEqualStrings("AXCheckBox", objc.fromNSString(objc.msg(?objc.Object, cb_el, "accessibilityRole", .{})));
    try testing.expectEqualStrings("Task complete", objc.fromNSString(objc.msg(?objc.Object, cb_el, "accessibilityLabel", .{})));

    try testing.expect(objc.msg(objc.BOOL, cb_el, "accessibilityPerformPress", .{}) != objc.NO);
    try testing.expect(doc.done);
    w.surface.?.frame();
    try testing.expect(doc.done);

    doc.secure = true;
    w.surface.?.frame();
    const masked = objc.msg(objc.Object, view, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, masked, "count", .{}));
    const sec_el = objc.msg(objc.Object, masked, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    try testing.expectEqualStrings("", objc.fromNSString(objc.msg(?objc.Object, sec_el, "accessibilityValue", .{})));
}

test "macOS picker projects AXList selected row and emits one announcement per move" {
    const Picker = struct {
        const Row = struct { id: picker.Id, label: []const u8 };
        const all_rows = [_]Row{
            .{ .id = 1, .label = "Alpha" },
            .{ .id = 2, .label = "Bravo" },
            .{ .id = 3, .label = "Charlie" },
        };
        query: ui.TextBuffer = .{},
        active: ?picker.Id = 1,

        fn deinit(p: *@This()) void {
            p.query.deinit();
        }

        fn view(p: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull().p(10).gap(6);
            defer root.end();
            const ids = [_]picker.Id{ 1, 2, 3 };
            if (picker.keys(c, .{ .consume = true })) |intent| switch (intent) {
                .next => _ = picker.step(&p.active, &ids, .next, .wrap),
                .previous => _ = picker.step(&p.active, &ids, .previous, .wrap),
                else => {},
            };
            _ = ui.textField(c, &p.query, .{ .placeholder = "Find", .width = .fill });
            const list = ui.div(c).column().wFull();
            defer list.end();
            ui.access.describe(c, list.index, .{ .role = .listbox, .label = "Items" });
            ui.access.controls(c, p.query.last_id, c.node(list.index).id);
            for (all_rows) |r| {
                picker.rowKey(c, 1, r.id);
                const row = ui.div(c).row().p(6).wFull().control();
                defer row.end();
                ui.access.describe(c, row.index, .{ .role = .option, .label = r.label, .selected = p.active == r.id });
                ui.label(c, r.label);
            }
        }
    };

    const pool = objc.Pool.push();
    defer pool.pop();
    a11y.screen_reader_override = true;
    defer a11y.screen_reader_override = null;

    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var p: Picker = .{};
    defer p.deinit();
    p.query.focus();

    const w = try app.newWindow(.{ .title = "Picker a11y", .width = 320, .height = 240, .visible = false, .content = .{ .view = .init(&p, Picker.view) } });
    const s = w.surface.?;
    const view = s.nsview;
    s.frame();

    const st = &s.a11y_cache;
    try testing.expectEqual(@as(u32, 0), st.selection_announcements);
    const top = objc.msg(objc.Object, view, "accessibilityChildren", .{});
    const list_el = objc.msg(objc.Object, top, "objectAtIndex:", .{@as(objc.NSUInteger, 1)});
    try testing.expectEqualStrings("AXList", objc.fromNSString(objc.msg(?objc.Object, list_el, "accessibilityRole", .{})));
    const sel0 = objc.msg(objc.Object, list_el, "accessibilitySelectedRows", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, sel0, "count", .{}));
    try testing.expectEqualStrings("Alpha", objc.fromNSString(objc.msg(?objc.Object, objc.msg(objc.Object, sel0, "firstObject", .{}), "accessibilityLabel", .{})));

    // Down arrow moves selection once -> exactly one announcement.
    objc.msg(void, view, "keyDown:", .{keyDownEvent(125, "\u{F701}")});
    try testing.expectEqual(@as(?picker.Id, 2), p.active);
    try testing.expectEqual(@as(u32, 1), st.selection_announcements);
    try testing.expectEqualStrings("Bravo, 2 of 3", st.last_sel_announced[0..st.last_sel_announced_len]);
    const sel1 = objc.msg(objc.Object, list_el, "accessibilitySelectedRows", .{});
    try testing.expectEqualStrings("Bravo", objc.fromNSString(objc.msg(?objc.Object, objc.msg(objc.Object, sel1, "firstObject", .{}), "accessibilityLabel", .{})));

    // Redraw without move emits no extra announcement.
    s.frame();
    try testing.expectEqual(@as(u32, 1), st.selection_announcements);
}

fn axString(el: objc.Object, comptime attribute: [:0]const u8) []const u8 {
    return objc.fromNSString(objc.msg(?objc.Object, el, attribute, .{}));
}

fn axNumber(el: objc.Object) f64 {
    const n = objc.msg(?objc.Object, el, "accessibilityValue", .{}) orelse return -1;
    return objc.msg(f64, n, "doubleValue", .{});
}

test "macOS scroll box is an AXScrollArea whose scroll bar VoiceOver pages and sets" {
    const Filters = struct {
        box: u64 = 0,
        fn view(f: *@This(), c: *ui.Context) void {
            ui.column(c, .{ .width = .fill, .height = .fill });
            defer ui.end(c);
            ui.text(c, "Filters", .{ .size = 24 });
            f.box = ui.scrollBox(c, .{ .width = .fill, .height = .{ .px = 150 } }, "filters");
            for (0..20) |i| {
                _ = c.open(.{ .width = .fill, .height = .{ .px = 30 } }, c.print("row{d}", .{i}));
                _ = ui.button(c, c.print("Row {d}", .{i}), .{});
                c.end();
            }
            ui.end(c);
        }
    };

    const pool = objc.Pool.push();
    defer pool.pop();
    a11y.screen_reader_override = true;
    defer a11y.screen_reader_override = null;
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var f: Filters = .{};
    const w = try app.newWindow(.{ .title = "Scroll a11y", .width = 320, .height = 240, .visible = false, .content = .{ .view = .init(&f, Filters.view) } });
    const s = w.surface.?;
    s.frame();

    const top = objc.msg(objc.Object, s.nsview, "accessibilityChildren", .{});
    try testing.expectEqual(@as(objc.NSUInteger, 2), objc.msg(objc.NSUInteger, top, "count", .{}));
    const area = objc.msg(objc.Object, top, "objectAtIndex:", .{@as(objc.NSUInteger, 1)});
    try testing.expectEqualStrings("AXScrollArea", axString(area, "accessibilityRole"));
    const rows = objc.msg(objc.Object, area, "accessibilityChildren", .{});
    const first = objc.msg(objc.Object, rows, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    try testing.expectEqualStrings("Row 0", axString(first, "accessibilityLabel"));
    try testing.expect(objc.msg(?objc.Object, first, "accessibilityParent", .{}) == area);
    try testing.expect(objc.msg(?objc.Object, area, "accessibilityParent", .{}) == s.nsview);
    try testing.expect(objc.msg(?objc.Object, area, "accessibilityHorizontalScrollBar", .{}) == null);

    const bar = objc.msg(?objc.Object, area, "accessibilityVerticalScrollBar", .{}) orelse return error.NoScrollBar;
    try testing.expectEqualStrings("AXScrollBar", axString(bar, "accessibilityRole"));
    try testing.expectEqual(@as(objc.NSInteger, 1), objc.msg(objc.NSInteger, bar, "accessibilityOrientation", .{}));
    try testing.expect(objc.msg(?objc.Object, bar, "accessibilityParent", .{}) == area);
    try testing.expectEqual(@as(f64, 0), axNumber(bar));
    try testing.expect(objc.msg(objc.BOOL, bar, "accessibilityPerformDecrement", .{}) == objc.NO);
    // A page down: the box moves, the bar's value follows, and the area
    // now starts further down.
    try testing.expect(objc.msg(objc.BOOL, bar, "accessibilityPerformIncrement", .{}) == objc.YES);
    // 20 rows of 30 in 150: 450 to scroll, a page of 131.25.
    try testing.expectEqual(@as(f32, 131.25), ui.scrollOffset(&s.ctx, f.box, .y));
    try testing.expectApproxEqAbs(@as(f64, 131.25 / 450.0), axNumber(bar), 0.001);
    const moved = objc.msg(objc.Object, objc.msg(objc.Object, area, "accessibilityChildren", .{}), "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    try testing.expect(!std.mem.eql(u8, "Row 0", axString(moved, "accessibilityLabel")));
    // Setting the value jumps there: the end, where a page down stops.
    objc.msg(void, bar, "setAccessibilityValue:", .{objc.msg(objc.Object, objc.class("NSNumber"), "numberWithDouble:", .{@as(f64, 1)})});
    s.frame();
    try testing.expectEqual(@as(f64, 1), axNumber(bar));
    try testing.expect(objc.msg(objc.BOOL, bar, "accessibilityPerformIncrement", .{}) == objc.NO);
    try testing.expect(objc.msg(objc.BOOL, bar, "accessibilityPerformDecrement", .{}) == objc.YES);
}
