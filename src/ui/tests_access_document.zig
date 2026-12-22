//! Published documents for custom editors (`access.document`): paragraphs,
//! a selection that may span them, traversal, and set-selection actions.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const access = ui.access;
const doc_mod = @import("access_document.zig");
const access_text = @import("../android/access_text.zig");

const Editor = struct {
    paragraphs: [3][]const u8 = .{ "Hello world", "Café\nnext", "End" },
    ids: [3]u64 = .{ 7, 9, 11 },
    anchor_p: u64 = 7,
    anchor: usize = 0,
    caret_p: u64 = 7,
    caret: usize = 0,
    password: bool = false,
    last_p: u64 = 0,
    last_a: usize = 0,
    last_c: usize = 0,
    box: u64 = 0,

    fn view(e: *Editor, c: *ui.Context) void {
        const wrap = ui.div(c).column().p(8).gap(4).control();
        defer wrap.end();
        e.box = wrap.id();
        if (c.interact(wrap.index, .{ .focusable = true, .text = true }).focused) {
            c.focused_text = .{
                .id = wrap.id(),
                .text = e.paragraphs[0],
                .caret = e.caret,
                .anchor = e.anchor,
                .marked = null,
                .caret_rect = .{ .h = 16 },
            };
        }
        access.describe(c, wrap.index, .{
            .role = .text_field,
            .label = "Notes",
            .password = e.password,
            .expose_controls = true,
        });
        var paras: [3]doc_mod.Paragraph = undefined;
        for (e.paragraphs, e.ids, 0..) |text, id, i| {
            paras[i] = .{ .id = id, .text = text, .rect = .{ .x = 8, .y = 8 + @as(f32, @floatFromInt(i)) * 20, .w = 200, .h = 18 } };
            ui.text(c, text, .{});
        }
        access.document(c, wrap.index, .{
            .paragraphs = &paras,
            .selection = .{
                .anchor = .{ .paragraph = e.anchor_p, .offset = e.anchor },
                .caret = .{ .paragraph = e.caret_p, .offset = e.caret },
            },
        });
        if (c.input.a11y_select) |sel| {
            if (sel.id == wrap.id()) {
                e.last_p = sel.anchor_paragraph;
                e.last_a = sel.anchor;
                e.last_c = sel.caret;
                e.anchor_p = sel.anchor_paragraph;
                e.anchor = sel.anchor;
                e.caret_p = sel.caret_paragraph;
                e.caret = sel.caret;
            }
        }
    }
};

fn published(t: *ui.Tester) doc_mod.Document {
    return t.ctx.access.documents[0];
}

test "document: a custom editor publishes paragraphs, a spanning selection, and stable ids" {
    var ed: Editor = .{ .caret_p = 11, .caret = 0 };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 320, .height = 240 });
    defer t.deinit();

    try testing.expectEqual(@as(usize, 1), t.ctx.access.documents.len);
    const doc = published(&t);
    try testing.expectEqual(ed.box, doc.element_id);
    try testing.expectEqual(@as(usize, 3), doc.paragraphs.len);
    try testing.expectEqual(@as(u64, 7), doc.paragraphs[0].id);
    try testing.expectEqualStrings("Hello world", doc.paragraphs[0].text);
    try testing.expectEqualStrings("Café\nnext", doc.paragraphs[1].text);
    try testing.expect(doc.paragraphs[0].rect.h > 0);

    const o = doc_mod.ordered(doc, doc.selection);
    try testing.expectEqual(@as(u64, 7), o.start.paragraph);
    try testing.expectEqual(@as(u64, 11), o.end.paragraph);

    var out: [4]doc_mod.Span = undefined;
    try testing.expectEqual(@as(usize, 3), doc_mod.spans(doc, doc.selection, &out));
    try testing.expectEqual(@as(u64, 7), out[0].id);
    try testing.expectEqual(doc.paragraphs[0].text.len, out[0].range.end);
    try testing.expectEqual(@as(u64, 9), out[1].id);
    try testing.expectEqual(@as(u64, 11), out[2].id);
    try testing.expectEqual(@as(usize, 0), out[2].range.end);

    ed.ids = .{ 11, 7, 9 };
    ed.paragraphs = .{ "End", "Hello world", "Café\nnext" };
    t.frame();
    const again = published(&t);
    try testing.expectEqual(@as(usize, 1), doc_mod.indexOf(again, 7).?);
    try testing.expectEqualStrings("Hello world", doc_mod.paragraph(again, 7).?.text);
}

test "document: traversal walks characters, words, lines and paragraphs, including emoji" {
    const paras = [_]doc_mod.Paragraph{
        .{ .id = 7, .text = "Hello world" },
        .{ .id = 9, .text = "Café\nnext" },
        .{ .id = 11, .text = "Hi😀!" },
    };
    const doc: doc_mod.Document = .{
        .element_id = 1,
        .paragraphs = &paras,
        .selection = .{ .anchor = .{ .paragraph = 7, .offset = 0 }, .caret = .{ .paragraph = 7, .offset = 0 } },
    };

    const after_h = doc_mod.move(doc, .{ .paragraph = 7, .offset = 0 }, .character, 1);
    try testing.expectEqual(@as(usize, 1), after_h.offset);
    const end_hello = doc_mod.move(doc, .{ .paragraph = 7, .offset = 0 }, .character, 11);
    try testing.expectEqual(@as(u64, 7), end_hello.paragraph);
    try testing.expectEqual(@as(usize, 11), end_hello.offset);
    const into_next = doc_mod.move(doc, end_hello, .character, 1);
    try testing.expectEqual(@as(u64, 9), into_next.paragraph);
    try testing.expectEqual(@as(usize, 0), into_next.offset);

    const word = doc_mod.move(doc, .{ .paragraph = 7, .offset = 0 }, .word, 1);
    try testing.expectEqual(@as(usize, 5), word.offset);
    const across = doc_mod.move(doc, .{ .paragraph = 7, .offset = paras[0].text.len }, .word, 1);
    try testing.expectEqual(@as(u64, 9), across.paragraph);

    const line = doc_mod.unitRange(doc, .{ .paragraph = 9, .offset = 0 }, .line);
    try testing.expectEqualStrings("Café", paras[1].text[line.start.offset..line.end.offset]);
    const second = doc_mod.move(doc, .{ .paragraph = 9, .offset = 0 }, .line, 1);
    try testing.expectEqualStrings("next", paras[1].text[second.offset..]);
    const past_lines = doc_mod.move(doc, second, .line, 1);
    try testing.expectEqual(@as(u64, 11), past_lines.paragraph);

    const p2 = doc_mod.move(doc, .{ .paragraph = 7, .offset = 3 }, .paragraph, 1);
    try testing.expectEqual(@as(u64, 9), p2.paragraph);
    try testing.expectEqual(@as(usize, 0), p2.offset);
    const back = doc_mod.move(doc, p2, .paragraph, -1);
    try testing.expectEqual(@as(u64, 7), back.paragraph);

    const grin = std.mem.indexOf(u8, paras[2].text, "😀").?;
    const after_grin = doc_mod.move(doc, .{ .paragraph = 11, .offset = grin }, .character, 1);
    try testing.expectEqual(grin + "😀".len, after_grin.offset);
    const before_grin = doc_mod.move(doc, after_grin, .character, -1);
    try testing.expectEqual(grin, before_grin.offset);

    const stuck = doc_mod.move(doc, .{ .paragraph = 11, .offset = paras[2].text.len }, .character, 3);
    try testing.expectEqual(paras[2].text.len, stuck.offset);
    const top = doc_mod.move(doc, .{ .paragraph = 7, .offset = 0 }, .character, -2);
    try testing.expectEqual(@as(usize, 0), top.offset);
}

test "document: unknown positions clamp; an empty document has no spans" {
    const paras = [_]doc_mod.Paragraph{.{ .id = 1, .text = "ab" }};
    const doc: doc_mod.Document = .{
        .element_id = 1,
        .paragraphs = &paras,
        .selection = .{ .anchor = .{ .paragraph = 1, .offset = 0 }, .caret = .{ .paragraph = 1, .offset = 0 } },
    };
    const clamped = doc_mod.clamp(doc, .{ .paragraph = 99, .offset = 80 });
    try testing.expectEqual(@as(u64, 1), clamped.paragraph);
    try testing.expectEqual(@as(usize, 2), clamped.offset);
    try testing.expect(doc_mod.selectionIn(doc, 99, 0, 1) == null);
    try testing.expect(doc_mod.selectionIn(doc, 1, 1, 8).?.caret.offset == 2);

    const empty: doc_mod.Document = .{
        .element_id = 2,
        .paragraphs = &.{},
        .selection = .{ .anchor = .{ .paragraph = 1, .offset = 0 }, .caret = .{ .paragraph = 1, .offset = 0 } },
    };
    var buf: [1]doc_mod.Span = undefined;
    try testing.expectEqual(@as(usize, 0), doc_mod.spans(empty, empty.selection, &buf));
    try testing.expect(doc_mod.selectionIn(empty, 0, 0, 0) == null);
}

test "document: set-selection with a paragraph id routes through a11y_select" {
    var ed: Editor = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 320, .height = 240 });
    defer t.deinit();

    const doc = published(&t);
    try testing.expect(doc_mod.applySelect(&t.ctx, doc.element_id, 9, 0, 5));
    t.frame();
    try testing.expectEqual(@as(u64, 9), ed.last_p);
    try testing.expectEqual(@as(u64, 9), ed.anchor_p);
    try testing.expectEqual(@as(u64, 9), ed.caret_p);
    try testing.expectEqual(@as(usize, 0), ed.anchor);
    try testing.expectEqual(@as(usize, 5), ed.caret);
    try testing.expectEqualStrings("Café", ed.paragraphs[1][ed.anchor..ed.caret]);

    try testing.expect(!doc_mod.applySelect(&t.ctx, doc.element_id, 99, 0, 1));
}

test "document: Android UTF-16 set_selection maps onto a published paragraph" {
    var ed: Editor = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 320, .height = 240 });
    defer t.deinit();

    const doc = published(&t);
    const cafe = doc_mod.paragraph(doc, 9).?.text;
    const start16 = access_text.utf8ToUtf16(cafe, 0);
    const end16 = access_text.utf8ToUtf16(cafe, "Café".len);
    try testing.expectEqual(@as(u32, 4), end16);
    try testing.expect(access_text.applyDocumentSelect(&t.ctx, doc.element_id, .{
        .start = start16,
        .end = end16,
        .paragraph = 9,
    }));
    t.frame();
    try testing.expectEqualStrings("Café", ed.paragraphs[1][ed.anchor..ed.caret]);
}

test "document: a password editor publishes no paragraph text" {
    var ed: Editor = .{ .password = true };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 320, .height = 240 });
    defer t.deinit();
    try testing.expectEqual(@as(usize, 1), t.ctx.access.documents.len);
    try testing.expectEqual(@as(usize, 0), published(&t).paragraphs.len);
}

test "document: the accessibility tree still holds the editor and inline text is omitted" {
    var ed: Editor = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 320, .height = 240 });
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(access.Element) = .empty;
    try access.tree(&t.ctx, arena.allocator(), &els);
    try testing.expectEqual(@as(usize, 1), els.items.len);
    try testing.expectEqual(access.Role.text_field, els.items[0].role);
    try testing.expectEqualStrings("Notes", els.items[0].label);
}

/// An editor of a secret, which says so in one way, before or after it
/// publishes its document.
const Secret = struct {
    const How = enum { described, described_around, focused_password, focused_capabilities, document_capabilities };
    how: How,
    document_first: bool,
    box: u64 = 0,

    fn publish(c: *ui.Context, index: u32, how: How) void {
        access.document(c, index, .{
            .paragraphs = &.{.{ .id = 7, .text = "hunter2" }},
            .selection = .{ .anchor = .{ .paragraph = 7, .offset = 2 }, .caret = .{ .paragraph = 7, .offset = 5 } },
            .services = .{ .capabilities = .{ .password = how == .document_capabilities } },
        });
    }

    fn view(s: *Secret, c: *ui.Context) void {
        const outer = ui.div(c).column();
        defer outer.end();
        const wrap = ui.div(c).column().p(8).w(200).h(40);
        defer wrap.end();
        s.box = wrap.id();
        if (c.focus == 0) c.focus = wrap.id();
        _ = c.interact(wrap.index, .{ .focusable = true, .text = true });
        if (s.document_first) publish(c, wrap.index, s.how);
        access.describe(c, wrap.index, .{ .role = .text_field, .label = "PIN", .value = "hunter2", .password = s.how == .described });
        if (s.how == .described_around) access.describe(c, outer.index, .{ .role = .text_field, .label = "Login", .password = true });
        c.focused_password = s.how == .focused_password;
        c.focused_text = .{
            .id = wrap.id(),
            .text = "hunter2",
            .caret = 5,
            .anchor = 2,
            .marked = null,
            .caret_rect = .{ .h = 16 },
            .services = .{ .capabilities = .{ .password = s.how == .focused_capabilities } },
        };
        if (!s.document_first) publish(c, wrap.index, s.how);
    }
};

test "document: a password's is empty however the editor says it is one, before or after publishing" {
    for (std.enums.values(Secret.How)) |how| for ([_]bool{ true, false }) |document_first| {
        var ed: Secret = .{ .how = how, .document_first = document_first };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&ed, Secret.view), .{ .width = 320, .height = 240 });
        defer t.deinit();
        try testing.expectEqual(@as(usize, 1), t.ctx.access.documents.len);
        const doc = published(&t);
        try testing.expectEqual(ed.box, doc.element_id);
        try testing.expectEqual(@as(usize, 0), doc.paragraphs.len);
        try testing.expectEqual(@as(u64, 0), doc.selection.anchor.paragraph);
        try testing.expectEqual(@as(usize, 0), doc.selection.anchor.offset);
        try testing.expectEqual(@as(usize, 0), doc.selection.caret.offset);
        try testing.expect(doc.services.capabilities.password);

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var els: std.ArrayList(access.Element) = .empty;
        try access.tree(&t.ctx, arena.allocator(), &els);
        try testing.expectEqual(@as(usize, 1), els.items.len);
        try testing.expect(els.items[0].password);
        if (how != .described_around) {
            try testing.expectEqualStrings("PIN", els.items[0].label);
            try testing.expectEqualStrings("", els.items[0].value);
        }
    };
}

test "document: an editor keeps the name it is given after publishing, and one given none is still an element" {
    const S = struct {
        named: bool,
        fn view(s: *@This(), c: *ui.Context) void {
            const box = ui.div(c).w(200).h(40);
            defer box.end();
            access.document(c, box.index, .{
                .paragraphs = &.{.{ .id = 1, .text = "One" }},
                .selection = .{ .anchor = .{ .paragraph = 1, .offset = 1 }, .caret = .{ .paragraph = 1, .offset = 1 } },
            });
            if (s.named) access.describe(c, box.index, .{ .role = .text_field, .label = "Notes" });
        }
    };
    for ([_]bool{ true, false }) |named| {
        var s: S = .{ .named = named };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, S.view), .{});
        defer t.deinit();
        try testing.expectEqualStrings("One", published(&t).paragraphs[0].text);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var els: std.ArrayList(access.Element) = .empty;
        try access.tree(&t.ctx, arena.allocator(), &els);
        try testing.expectEqual(@as(usize, 1), els.items.len);
        try testing.expectEqual(access.Role.text_field, els.items[0].role);
        try testing.expectEqualStrings(if (named) "Notes" else "", els.items[0].label);
    }
}

test "document: a long one is published whole, its caret where it is" {
    const S = struct {
        first: usize = 1,
        fn view(s: *@This(), c: *ui.Context) void {
            const box = ui.div(c).w(200).h(40);
            defer box.end();
            var paras: [600]doc_mod.Paragraph = undefined;
            for (&paras, s.first..) |*p, id| p.* = .{ .id = id, .text = "Paragraph" };
            access.document(c, box.index, .{
                .paragraphs = &paras,
                .selection = .{ .anchor = .{ .paragraph = 580, .offset = 2 }, .caret = .{ .paragraph = 590, .offset = 4 } },
            });
        }
    };
    var s: S = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, S.view), .{});
    defer t.deinit();
    const doc = published(&t);
    try testing.expectEqual(@as(usize, 600), doc.paragraphs.len);
    try testing.expectEqual(doc_mod.Position{ .paragraph = 590, .offset = 4 }, doc.selection.caret);
    // Room for fewer spans than it covers: as many as were written.
    var out: [3]doc_mod.Span = undefined;
    const n = doc_mod.spans(doc, doc.selection, &out);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(u64, 582), out[0..n][2].id);
}

test "document: a text cut short inside a character ends at its end" {
    const paras = [_]doc_mod.Paragraph{.{ .id = 1, .text = "a\xf0\x9f" }};
    const at: doc_mod.Position = .{ .paragraph = 1, .offset = 1 };
    const doc: doc_mod.Document = .{ .element_id = 1, .paragraphs = &paras, .selection = .{ .anchor = at, .caret = at } };
    try testing.expectEqual(@as(usize, 3), doc_mod.move(doc, at, .character, 1).offset);
    try testing.expectEqual(@as(usize, 3), doc_mod.unitRange(doc, at, .character).end.offset);
}

test "document: a scroll builds the view when a document is published or a reader asks, else shifts the scene" {
    const S = struct {
        document: bool = false,
        builds: usize = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            s.builds += 1;
            ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = 4 });
            defer ui.end(c);
            for (0..30) |i| {
                ui.keyInt(c, i);
                ui.row(c, .{ .width = .fill, .height = .{ .px = 24 } });
                defer ui.end(c);
                ui.textf(c, .{}, "Item {d}", .{i});
                if (s.document and i == 2) access.document(c, c.stack.items[c.stack.items.len - 1], .{
                    .paragraphs = &.{.{ .id = 1, .text = "One" }},
                    .selection = .{ .anchor = .{ .paragraph = 1, .offset = 0 }, .caret = .{ .paragraph = 1, .offset = 0 } },
                });
            }
        }
    };
    const Asks = enum { nothing, document, select, reveal };
    for (std.enums.values(Asks)) |asks| {
        var s: S = .{ .document = asks == .document };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, S.view), .{ .width = 240, .height = 160 });
        defer t.deinit();
        t.frame();
        const before = s.builds;
        switch (asks) {
            .select => t.ctx.input.a11y_select = .{ .id = 1, .anchor_paragraph = 1, .anchor = 0, .caret_paragraph = 1, .caret = 0 },
            .reveal => t.ctx.input.a11y_reveal = .{ .id = 1, .range = .{ .start = 0, .end = 1 } },
            else => {},
        }
        t.scroll(100, 80, -28);
        try testing.expectEqual(asks == .nothing, t.ctx.stats.retained);
        try testing.expectEqual(asks != .nothing, s.builds > before);
        try testing.expect(t.ctx.input.a11y_select == null and t.ctx.input.a11y_reveal == null);
    }
}
