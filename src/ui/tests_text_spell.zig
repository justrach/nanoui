//! Misspellings: the test-hook checker, host cache, custom-editor publish,
//! none/all/mixed classification, and squiggles drawn from the same list.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const spell = @import("text_spell.zig");
const ts = @import("text_services.zig");
const input = @import("input.zig");

const Field = struct {
    buf: ui.TextBuffer = .{},
    words: []const []const u8 = &.{ "teh", "speling" },
    password: bool = false,
    fn deinit(s: *@This()) void {
        s.buf.deinit();
    }
    fn view(s: *@This(), c: *ui.Context) void {
        c.spell_check = spell.wordList(&s.words);
        ui.column(c, .{ .padding = .all(8) });
        defer ui.end(c);
        _ = ui.textField(c, &s.buf, .{ .password = s.password });
    }
};

test "spell: a word-list checker marks listed words and drops stale cache" {
    var tmp: [8]ts.ByteRange = undefined;
    const n = spell.collectWordList(&.{ "teh", "speling" }, "teh quick speling", &tmp);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("teh", "teh quick speling"[tmp[0].start..tmp[0].end]);
    try testing.expectEqualStrings("speling", "teh quick speling"[tmp[1].start..tmp[1].end]);

    var merged: [8]ts.ByteRange = undefined;
    const m = spell.pack("ab cd", &.{
        .{ .start = 3, .end = 5 },
        .{ .start = 0, .end = 2 },
        .{ .start = 1, .end = 4 },
        .{ .start = 9, .end = 9 },
    }, &merged);
    try testing.expectEqual(@as(usize, 1), m);
    try testing.expectEqual(@as(usize, 0), merged[0].start);
    try testing.expectEqual(@as(usize, 5), merged[0].end);
}

test "spell: presence is none, all or mixed; FindAttribute walks to the next" {
    const miss = [_]ts.ByteRange{ .{ .start = 0, .end = 3 }, .{ .start = 10, .end = 17 } };
    try testing.expectEqual(spell.Presence.all, spell.presence(&miss, .{ .start = 0, .end = 3 }));
    try testing.expectEqual(spell.Presence.none, spell.presence(&miss, .{ .start = 4, .end = 9 }));
    try testing.expectEqual(spell.Presence.mixed, spell.presence(&miss, .{ .start = 0, .end = 9 }));
    try testing.expectEqual(spell.Presence.all, spell.presence(&miss, .{ .start = 1, .end = 1 }));
    try testing.expectEqual(spell.Presence.none, spell.presence(&miss, .{ .start = 4, .end = 4 }));
    try testing.expectEqual(@as(usize, 10), spell.nextAfter(&miss, 3).?.start);
    try testing.expect(spell.nextAfter(&miss, 18) == null);
}

test "spell: a focused field publishes misspellings and draws squiggles" {
    var st: Field = .{};
    defer st.deinit();
    st.buf.set("teh cat");
    st.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&st, Field.view), .{ .width = 280, .height = 80 });
    defer t.deinit();

    const f = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 1), f.misspellings.len);
    try testing.expectEqualStrings("teh", f.text[f.misspellings[0].start..f.misspellings[0].end]);
    try testing.expect(hasDanger(&t.ctx));

    st.buf.set("the cat");
    t.frame();
    try testing.expectEqual(@as(usize, 0), t.ctx.focused_text.?.misspellings.len);
}

test "spell: a password field publishes none, even when the hook would match" {
    var st: Field = .{ .password = true };
    defer st.deinit();
    st.buf.set("teh");
    st.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&st, Field.view), .{ .width = 280, .height = 80 });
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.ctx.focused_text.?.misspellings.len);
    try testing.expect(!hasDanger(&t.ctx));
}

test "spell: a text area publishes misspellings on each wrapped line" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        words: []const []const u8 = &.{"teh"},
        fn deinit(s: *@This()) void {
            s.buf.deinit();
        }
        fn view(s: *@This(), c: *ui.Context) void {
            c.spell_check = spell.wordList(&s.words);
            ui.column(c, .{ .padding = .all(8) });
            defer ui.end(c);
            _ = ui.textArea(c, &s.buf, .{ .min_lines = 2, .max_lines = 4 });
        }
    };
    var st: Area = .{};
    defer st.deinit();
    st.buf.set("teh cat");
    st.buf.focus();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&st, Area.view), .{ .width = 280, .height = 120 });
    defer t.deinit();
    const f = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 1), f.misspellings.len);
    try testing.expectEqualStrings("teh", f.text[f.misspellings[0].start..f.misspellings[0].end]);
    try testing.expect(hasDanger(&t.ctx));
}

test "spell: a custom editor publishes its own list; the hook does not replace it" {
    const Editor = struct {
        text: []const u8 = "own list",
        words: []const []const u8 = &.{"list"},
        fn view(s: *@This(), c: *ui.Context) void {
            c.spell_check = spell.wordList(&s.words);
            const box = ui.div(c).p(8).control();
            defer box.end();
            _ = c.interact(box.index, .{ .focusable = true, .text = true });
            c.focused_text = .{
                .id = box.id(),
                .text = s.text,
                .caret = 0,
                .anchor = 0,
                .marked = null,
                .caret_rect = .{ .h = 16 },
                .misspellings = &.{.{ .start = 0, .end = 3 }},
            };
            if (c.focused_text) |*f| spell.attach(c, f);
        }
    };
    var ed: Editor = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 200, .height = 80 });
    defer t.deinit();
    const f = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 1), f.misspellings.len);
    try testing.expectEqualStrings("own", f.text[f.misspellings[0].start..f.misspellings[0].end]);
}

test "spell: attach fills from the hook when the editor left the list empty" {
    const Editor = struct {
        text: []const u8 = "teh list",
        words: []const []const u8 = &.{"teh"},
        fn view(s: *@This(), c: *ui.Context) void {
            c.spell_check = spell.wordList(&s.words);
            const box = ui.div(c).p(8).control();
            defer box.end();
            _ = c.interact(box.index, .{ .focusable = true, .text = true });
            c.focused_text = .{
                .id = box.id(),
                .text = s.text,
                .caret = 0,
                .anchor = 0,
                .marked = null,
                .caret_rect = .{ .h = 16 },
            };
            if (c.focused_text) |*f| spell.attach(c, f);
        }
    };
    var ed: Editor = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&ed, Editor.view), .{ .width = 200, .height = 80 });
    defer t.deinit();
    const f = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 1), f.misspellings.len);
    try testing.expectEqualStrings("teh", f.text[f.misspellings[0].start..f.misspellings[0].end]);
}

test "spell: host cache is dropped when the text changes" {
    var cache: spell.Cache = .{};
    cache.put(7, "teh", &.{.{ .start = 0, .end = 3 }});
    try testing.expect(cache.has(7, "teh"));
    try testing.expectEqual(@as(usize, 1), cache.get(7, "teh").len);
    try testing.expectEqual(@as(usize, 0), cache.get(7, "the").len);
    try testing.expectEqual(@as(usize, 0), cache.get(8, "teh").len);
    cache.put(7, "ok", &.{});
    try testing.expect(cache.has(7, "ok"));
    try testing.expectEqual(@as(usize, 0), cache.get(7, "ok").len);
}

test "spell: SpellMatch still names the word at a range" {
    const f: input.FocusedText = .{
        .id = 1,
        .text = "teh",
        .caret = 3,
        .anchor = 0,
        .marked = null,
        .caret_rect = .{},
        .misspellings = &.{.{ .start = 0, .end = 3 }},
    };
    try testing.expectEqualStrings("teh", f.text[f.misspellings[0].start..f.misspellings[0].end]);
    const match: ts.SpellMatch = .{ .range = f.misspellings[0], .word = f.text[0..3] };
    try testing.expectEqualStrings("teh", match.word);
}

fn hasDanger(c: *const ui.Context) bool {
    const want = c.theme.danger;
    for (c.nodes.items) |n| {
        const bg = n.style.background orelse continue;
        if (bg.r == want.r and bg.g == want.g and bg.b == want.b) return true;
    }
    return false;
}
