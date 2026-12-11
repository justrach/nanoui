//! Cross-platform unit and headless `ui.Tester` tests for custom text view
//! contracts: spelling/autocorrect/Services replacements, stale-selection and
//! stale-revision rejection, Look Up/context-menu capability resolution,
//! Writing Tools session lifecycle, and password-field exclusions.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const ts = @import("text_services.zig");
const input = @import("input.zig");
const textfield = @import("textfield.zig");
const Tester = @import("tester.zig").Tester;
const Context = @import("context.zig").Context;

test "Slice 1: applyToList validates UTF-8 boundaries, revisions, expected text, and password caps" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "teh 👋 café");
    var rev: u64 = 1;
    var caret: usize = 0;
    var anchor: usize = 0;
    var marked: ?[2]usize = .{ 0, 3 };

    // Valid spelling replacement on revision 1.
    const res1 = ts.applyToList(testing.allocator, &buf, &rev, &caret, &anchor, &marked, .{}, .{
        .start = 0,
        .end = 3,
        .text = "the",
        .expected_revision = 1,
        .expected_text = "teh",
        .source = .spelling,
    });
    try testing.expectEqual(ts.ValidationError.ok, res1);
    try testing.expectEqualStrings("the 👋 café", buf.items);
    try testing.expectEqual(@as(u64, 2), rev);
    try testing.expectEqual(@as(usize, 3), caret);
    try testing.expectEqual(@as(usize, 3), anchor);
    try testing.expect(marked == null);

    // Stale revision is rejected without mutating buffer.
    const stale_rev = ts.applyToList(testing.allocator, &buf, &rev, &caret, &anchor, &marked, .{}, .{
        .start = 0,
        .end = 3,
        .text = "thy",
        .expected_revision = 1,
        .expected_text = "the",
        .source = .spelling,
    });
    try testing.expectEqual(ts.ValidationError.stale_revision, stale_rev);
    try testing.expectEqualStrings("the 👋 café", buf.items);
    try testing.expectEqual(@as(u64, 2), rev);

    // Mid-UTF-8 byte offset inside 👋 is rejected.
    const mid_utf8 = ts.applyToList(testing.allocator, &buf, &rev, &caret, &anchor, &marked, .{}, .{
        .start = 5,
        .end = 8,
        .text = "hi",
        .expected_revision = 2,
        .source = .service,
    });
    try testing.expectEqual(ts.ValidationError.stale_range, mid_utf8);

    // Password or read-only capabilities block replacement.
    try testing.expectEqual(ts.ValidationError.password_blocked, ts.applyToList(testing.allocator, &buf, &rev, &caret, &anchor, &marked, .{ .password = true }, .{
        .start = 0,
        .end = 3,
        .text = "x",
        .source = .spelling,
    }));
    try testing.expectEqual(ts.ValidationError.not_editable, ts.applyToList(testing.allocator, &buf, &rev, &caret, &anchor, &marked, .{ .editable = false }, .{
        .start = 0,
        .end = 3,
        .text = "x",
        .source = .writing_tools,
    }));

    // Stale expected_text is rejected even if range/revision look current.
    try testing.expectEqual(ts.ValidationError.stale_text, ts.applyToList(testing.allocator, &buf, &rev, &caret, &anchor, &marked, .{}, .{
        .start = 0,
        .end = 3,
        .text = "our",
        .expected_revision = 2,
        .expected_text = "teh",
        .source = .autocorrect,
    }));
}

test "Slice 1: TextOp.replace_range works on stock textField/textArea and rejects password service edits" {
    const State = struct {
        normal: ui.TextBuffer = .{},
        secret: ui.TextBuffer = .{},
        focus_secret: bool = false,
        fn view(s: *@This(), c: *Context) void {
            ui.column(c, .{ .gap = 8 });
            defer ui.end(c);
            ui.key(c, "normal");
            _ = ui.textField(c, &s.normal, .{});
            ui.key(c, "secret");
            _ = ui.textField(c, &s.secret, .{ .password = true });
        }
    };
    var st: State = .{};
    defer {
        st.normal.deinit();
        st.secret.deinit();
    }
    st.normal.set("helpo world");
    st.secret.set("s3cr3t");
    st.normal.focus();

    var tester: Tester = undefined;
    try tester.init(testing.allocator, .init(&st, State.view), .{});
    defer tester.deinit();
    tester.settle(0.1);

    tester.textOps(&.{.{ .replace_range = .{
        .start = 0,
        .end = 5,
        .text = "hello",
        .expected_text = "helpo",
        .source = .autocorrect,
    } }});
    try testing.expectEqualStrings("hello world", st.normal.text());

    // Stale expected_text is ignored safely.
    tester.textOps(&.{.{ .replace_range = .{
        .start = 0,
        .end = 5,
        .text = "bad",
        .expected_text = "helpo",
        .source = .spelling,
    } }});
    try testing.expectEqualStrings("hello world", st.normal.text());

    // Switch focus to password field: native service replacements must not alter secret.
    st.secret.focus();
    tester.settle(0.1);
    try testing.expect(tester.ctx.focused_password);
    tester.textOps(&.{.{ .replace_range = .{
        .start = 0,
        .end = 6,
        .text = "leaked",
        .expected_text = "s3cr3t",
        .source = .writing_tools,
    } }});
    try testing.expectEqualStrings("s3cr3t", st.secret.text());
}

test "Slice 2: contextMenuSpec resolves words, clamps stale selection, and excludes passwords" {
    const f: input.FocusedText = .{
        .id = 42,
        .text = "speling 👋 café",
        .caret = 99,
        .anchor = 8,
        .marked = null,
        .caret_rect = .{},
    };
    // Clamped stale selection protects against out-of-bounds / mid-scalar offsets.
    const clamped = ts.selectedRange(f);
    try testing.expectEqual(@as(usize, 8), clamped.start);
    try testing.expectEqual(f.text.len, clamped.end);
    try testing.expectEqualStrings("👋 café", ts.selectedText(f, false));
    try testing.expectEqualStrings("", ts.selectedText(f, true));

    // When clicking at byte 3 ("speling"), context menu offers spelling + Look Up for that word.
    const no_sel: input.FocusedText = .{
        .id = 42,
        .text = "speling café",
        .caret = 3,
        .anchor = 3,
        .marked = null,
        .caret_rect = .{},
    };
    const spec = ts.contextMenuSpec(no_sel, false, 0, 3);
    try testing.expect(!spec.can_cut);
    try testing.expect(!spec.can_copy);
    try testing.expect(spec.can_paste);
    try testing.expect(spec.can_select_all);
    try testing.expect(spec.can_lookup);
    try testing.expect(spec.can_services);
    try testing.expect(spec.can_spelling);
    try testing.expectEqualStrings("speling", no_sel.text[spec.lookup_range.?.start..spec.lookup_range.?.end]);
    try testing.expectEqualStrings("speling", no_sel.text[spec.spelling_range.?.start..spec.spelling_range.?.end]);

    // Password capability or focused_password suppresses Cut/Copy/Look Up/Services/Spelling.
    const pw_spec = ts.contextMenuSpec(f, true, 5, 2);
    try testing.expect(!pw_spec.can_cut);
    try testing.expect(!pw_spec.can_copy);
    try testing.expect(!pw_spec.can_lookup);
    try testing.expect(!pw_spec.can_services);
    try testing.expect(!pw_spec.can_spelling);
    try testing.expect(pw_spec.can_paste);

    var pw_caps_f = f;
    pw_caps_f.services.capabilities.password = true;
    const pw_caps_spec = ts.contextMenuSpec(pw_caps_f, false, 5, 2);
    try testing.expect(!pw_caps_spec.can_copy);
    try testing.expect(!pw_caps_spec.can_lookup);
    try testing.expect(!pw_caps_spec.can_services);
    try testing.expect(!pw_caps_spec.can_spelling);
}

test "Slice 3: WritingToolsSession validates scope, revisions, focus changes, and password exclusions" {
    var session: ts.WritingToolsSession = .{};
    const f1: input.FocusedText = .{
        .id = 10,
        .text = "Hello wrld 👋",
        .caret = 10,
        .anchor = 6,
        .marked = null,
        .caret_rect = .{},
        .services = .{ .revision = 3 },
    };

    // Denied on password fields or when writing_tools == .none.
    try testing.expect(session.begin(f1, true, true) == null);
    var disabled = f1;
    disabled.services.capabilities.writing_tools = .none;
    try testing.expect(session.begin(disabled, false, true) == null);

    // Whole-document context begins on revision 3.
    const snap = session.begin(f1, false, true).?;
    try testing.expectEqual(@as(usize, 0), snap.range.start);
    try testing.expectEqual(f1.text.len, snap.range.end);

    const planned = session.planReplacement(f1, false, snap.context_id, .{ .start = 6, .end = 10 }, "world").?;
    try testing.expectEqual(@as(usize, 6), planned.start);
    try testing.expectEqual(@as(usize, 10), planned.end);
    try testing.expectEqualStrings("wrld", planned.expected_text.?);
    try testing.expectEqual(@as(?u64, 3), planned.expected_revision);
    try testing.expectEqual(input.Source.writing_tools, planned.source);

    // Simulate accepted streaming replacement incrementing revision.
    session.noteApplied(4, .{ .start = 6, .end = 10 }, "world".len);
    const f1_updated: input.FocusedText = .{
        .id = 10,
        .text = "Hello world 👋",
        .caret = 11,
        .anchor = 11,
        .marked = null,
        .caret_rect = .{},
        .services = .{ .revision = 4 },
    };
    try testing.expect(!session.sync(f1_updated, false));

    // Selection mapping within context works.
    const sel_doc = session.planSelection(f1_updated, false, snap.context_id, .{ .start = 6, .end = 11 }).?;
    try testing.expectEqual(@as(usize, 6), sel_doc.start);
    try testing.expectEqual(@as(usize, 11), sel_doc.end);

    // External edit (revision jumps unexpectedly) causes sync() to terminate session.
    var f1_external = f1_updated;
    f1_external.services.revision = 5;
    try testing.expect(session.planReplacement(f1_external, false, snap.context_id, .{ .start = 0, .end = 5 }, "Hi") == null);
    try testing.expect(session.sync(f1_external, false));
    try testing.expect(!session.active);

    // Switching focus to a password view also terminates an active session.
    const snap2 = session.begin(f1_updated, false, false).?;
    try testing.expect(snap2.context_id > snap.context_id);
    try testing.expect(session.sync(f1_updated, true));
    try testing.expect(!session.active);
}
