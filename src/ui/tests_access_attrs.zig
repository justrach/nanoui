//! Text attributes for accessibility text ranges (`access_range.attributes`):
//! the focused field's font, size, weight, italics, color and editability,
//! and a custom editor's runs in more than one style (`access_range.runs`).
const std = @import("std");
const ui = @import("ui.zig");
const types = @import("types.zig");
const ar = @import("access_range.zig");
const testing = std.testing;

const red = types.Color.hex(0xcc2211);
const blue = types.Color.hex(0x1144aa);

const Field = struct {
    buf: ui.TextBuffer = .{},
    other: ui.TextBuffer = .{},
    kind: enum { single, multiline, password, area } = .single,
    fn view(s: *@This(), c: *ui.Context) void {
        const d = ui.div(c).column().sizeFull().p(10);
        defer d.end();
        _ = switch (s.kind) {
            .single => ui.textField(c, &s.buf, .{ .size = 18, .weight = .bold, .color = red }),
            .multiline => ui.textField(c, &s.buf, .{ .size = 16, .mono = true, .multiline = true, .color = red }),
            .password => ui.textField(c, &s.buf, .{ .size = 15, .password = true }),
            .area => ui.textArea(c, &s.buf, .{ .size = 17, .width = .{ .px = 160 }, .color = blue }),
        };
        _ = ui.textField(c, &s.other, .{});
    }
};

fn start(t: *ui.Tester, s: *Field) !void {
    s.buf.set("hello world");
    s.other.set("other");
    s.buf.focus();
    try t.init(testing.allocator, .init(s, Field.view), .{ .width = 240, .height = 200 });
    t.settle(0.1);
}

test "attributes of a focused text field and text area match their style and color" {
    const Want = struct { style: types.TextStyle, color: ?types.Color };
    const cases = [_]struct { kind: @TypeOf(@as(Field, .{}).kind), want: Want }{
        .{ .kind = .single, .want = .{ .style = .{ .size = 18, .weight = .bold }, .color = red } },
        .{ .kind = .multiline, .want = .{ .style = .{ .size = 16, .mono = true }, .color = red } },
        .{ .kind = .password, .want = .{ .style = .{ .size = 15 }, .color = null } },
        .{ .kind = .area, .want = .{ .style = .{ .size = 17 }, .color = blue } },
    };
    for (cases) |case| {
        var s: Field = .{ .kind = case.kind };
        defer s.buf.deinit();
        defer s.other.deinit();
        var t: ui.Tester = undefined;
        try start(&t, &s);
        defer t.deinit();
        var name: [128]u8 = undefined;
        const a = ar.attributes(&t.ctx, s.buf.last_id, &name) orelse return error.NoAttributes;
        try testing.expectEqual(case.want.style.size, a.size);
        try testing.expectEqual(case.want.style.weight.css(), a.weight);
        try testing.expect(!a.italic);
        try testing.expect(!a.read_only);
        try testing.expectEqual(case.want.color orelse t.ctx.theme.text, a.color);
        // The family the text system resolved for the field's font.
        var want_name: [128]u8 = undefined;
        try testing.expect(a.font_name.len > 0);
        try testing.expectEqualStrings(t.text.familyName(case.want.style, &want_name), a.font_name);
    }
}

test "attributes are null for an element that is not the focused text" {
    var s: Field = .{};
    defer s.buf.deinit();
    defer s.other.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    var name: [64]u8 = undefined;
    try testing.expect(ar.attributes(&t.ctx, s.buf.last_id, &name) != null);
    try testing.expect(ar.attributes(&t.ctx, s.other.last_id, &name) == null);
    try testing.expect(ar.attributes(&t.ctx, s.buf.last_id +% 99, &name) == null);
}

/// A custom editor that publishes its one style and says it is not editable.
const Viewer = struct {
    fn view(_: *Viewer, c: *ui.Context) void {
        const box = ui.div(c).w(100).h(80);
        defer box.end();
        const it = c.interact(box.index, .{ .focusable = true, .text = true });
        if (c.focus == 0) c.focus = it.id;
        if (c.focus != it.id) return;
        c.focused_text = .{
            .id = it.id,
            .text = "read me",
            .caret = 0,
            .anchor = 0,
            .marked = null,
            .caret_rect = .{ .x = 0, .y = 0, .w = 2, .h = 20 },
            .services = .{ .capabilities = .{ .editable = false } },
            .style = .{ .size = 12, .css_weight = 950, .italic = true, .color = red },
        };
    }
};

test "attributes report a custom editor's style and a text that is not editable as read-only" {
    var v: Viewer = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&v, Viewer.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    t.settle(0.1);
    var name: [64]u8 = undefined;
    const a = ar.attributes(&t.ctx, t.ctx.focused_text.?.id, &name) orelse return error.NoAttributes;
    try testing.expect(a.read_only);
    try testing.expect(a.italic);
    try testing.expectEqual(@as(f32, 12), a.size);
    try testing.expectEqual(red, a.color);
    // UI Automation's scale stops at 900.
    try testing.expectEqual(@as(u16, 900), a.weight);
}

/// A custom editor in two styles: "plain " regular and "bold" bold, its
/// runs told through `services.style_run`.
const Styled = struct {
    const text = "plain bold";
    const plain: types.TextStyle = .{ .size = 12, .color = red };
    const bold: types.TextStyle = .{ .size = 12, .weight = .bold, .color = red };
    /// Answer runs that do not hold the offset asked about, as a careless
    /// editor might: they must be left for `FocusedText.style`.
    careless: bool = false,

    fn run(ctx: ?*anyopaque, offset: usize) ?@import("text_services.zig").StyleRun {
        const self: *Styled = @ptrCast(@alignCast(ctx.?));
        if (self.careless) return .{ .range = .{ .start = 99, .end = 120 }, .style = bold };
        if (offset < 6) return .{ .range = .{ .start = 0, .end = 6 }, .style = plain };
        return .{ .range = .{ .start = 6, .end = text.len }, .style = bold };
    }

    fn view(self: *Styled, c: *ui.Context) void {
        const box = ui.div(c).w(100).h(80);
        defer box.end();
        const it = c.interact(box.index, .{ .focusable = true, .text = true });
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

test "runs split a custom editor's range where its style changes" {
    var v: Styled = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&v, Styled.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    t.settle(0.1);
    const id = t.ctx.focused_text.?.id;
    var name: [64]u8 = undefined;

    // Over both styles: two runs, cut where the style changes.
    var it = ar.runs(&t.ctx, id, .{ .start = 2, .end = Styled.text.len }).?;
    const first = it.next(&name).?;
    try testing.expectEqual(@as(usize, 2), first.range.start);
    try testing.expectEqual(@as(usize, 6), first.range.end);
    try testing.expectEqual(@as(u16, 400), first.attributes.weight);
    const second = it.next(&name).?;
    try testing.expectEqual(@as(usize, 6), second.range.start);
    try testing.expectEqual(Styled.text.len, second.range.end);
    try testing.expectEqual(@as(u16, 700), second.attributes.weight);
    try testing.expect(it.next(&name) == null);

    // Inside one run: one run, the range itself.
    it = ar.runs(&t.ctx, id, .{ .start = 7, .end = 9 }).?;
    try testing.expectEqual(@as(usize, 9), it.next(&name).?.range.end);
    try testing.expect(it.next(&name) == null);
    // An empty range is one run, at it.
    try testing.expectEqual(@as(u16, 700), ar.attributesAt(&t.ctx, id, 8, &name).?.weight);
    try testing.expectEqual(@as(u16, 400), ar.attributesAt(&t.ctx, id, 0, &name).?.weight);
    try testing.expect(ar.runs(&t.ctx, id +% 1, .{ .start = 0, .end = 4 }) == null);

    // Runs that do not hold the offset: the editor's one style, all of it.
    v.careless = true;
    t.frame();
    it = ar.runs(&t.ctx, id, .{ .start = 0, .end = Styled.text.len }).?;
    const all = it.next(&name).?;
    try testing.expectEqual(Styled.text.len, all.range.end);
    try testing.expectEqual(@as(u16, 400), all.attributes.weight);
    try testing.expect(it.next(&name) == null);
}

test "runs give a field's whole range in its one style" {
    var s: Field = .{};
    defer s.buf.deinit();
    defer s.other.deinit();
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    var name: [64]u8 = undefined;
    var it = ar.runs(&t.ctx, s.buf.last_id, .{ .start = 0, .end = 11 }).?;
    const run = it.next(&name).?;
    try testing.expectEqual(@as(usize, 0), run.range.start);
    try testing.expectEqual(@as(usize, 11), run.range.end);
    try testing.expectEqual(@as(f32, 18), run.attributes.size);
    try testing.expect(it.next(&name) == null);
    try testing.expect(ar.runs(&t.ctx, s.other.last_id, .{ .start = 0, .end = 2 }) == null);
}
