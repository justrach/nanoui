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
