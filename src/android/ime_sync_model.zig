//! Platform-free state machine synchronizing Android's EditText mirror across
//! IME composing commits, field switches, and long-press/handle selection holds.
const std = @import("std");
const access_text = @import("access_text.zig");
const input = @import("../ui/input.zig");

/// A selection in the field's text, in UTF-8 bytes, as the field takes it
/// (`TextOp.select`): where it was started and where the caret is.
pub const Selection = @FieldType(input.TextOp, "select");

/// No selection, the caret at `offset`.
pub fn caretAt(offset: usize) Selection {
    return .{ .anchor = offset, .caret = offset };
}

/// The EditText's selection (`getSelectionStart`, `getSelectionEnd`: UTF-16
/// units) in `text`, the EditText's whole text as UTF-8. An end in the
/// middle of a character goes to the character's start. Null when the
/// EditText has no selection (-1).
pub fn readSelection(text: []const u8, anchor: i32, caret: i32) ?Selection {
    if (anchor < 0 or caret < 0) return null;
    return .{ .anchor = access_text.utf16ToUtf8(text, @intCast(anchor)), .caret = access_text.utf16ToUtf8(text, @intCast(caret)) };
}

/// The bytes of `text` (the EditText's text as UTF-8) that the IME's
/// composing run `run` covers, from the Editable's UTF-16 offsets; an end
/// inside a character goes to the character's start.
pub fn runBytes(text: []const u8, run: ?[2]i32) ?[2]usize {
    const r = run orelse return null;
    return .{ access_text.utf16ToUtf8(text, @intCast(r[0])), access_text.utf16ToUtf8(text, @intCast(r[1])) };
}

/// The field's edit for `span` of a read's `text`: select what changed, then
/// type what replaced it. Two plain ops rather than `replace_range`, which a
/// custom editor need not take; the mirror is what the field holds.
pub fn replaceOps(span: Span, text: []const u8) [2]input.TextOp {
    return .{ .{ .select = .{ .anchor = span.start, .caret = span.old_end } }, .{ .insert = text[span.start..span.new_end] } };
}

/// A read of the EditText for the field: its text and selection.
pub const Settled = struct { text: []u8, selection: ?Selection };

/// What the field takes from a read of the EditText (`full`, UTF-8) while
/// the IME composes the bytes `run` of it. New composing text (pinyin, the
/// letters of a word not yet chosen) stays out of the field until it is
/// committed: the field reads `full` without the run, and an end of the
/// selection in the run goes to the run's start. A run over text the field
/// already holds (`setComposingRegion`, as Gboard does after the caret
/// moves into a word, and the edits typed into that word) is the field's
/// own text: the field reads `full`. So is a run typed over a selection,
/// which replaces the selection there and then, as typing would. Each read
/// is judged alone: once a run typed over a selection reaches the field,
/// later reads of that run match it too, so its letters show as the IME
/// types them until it commits. Caller frees `text`.
pub fn settleRead(gpa: std.mem.Allocator, mirror: []const u8, full: []const u8, run: ?[2]usize, selection: ?Selection) !Settled {
    const start, const end = run orelse return .{ .text = try gpa.dupe(u8, full), .selection = selection };
    std.debug.assert(start <= end and end <= full.len);
    const before = full[0..start];
    const after = full[end..];
    const over_field = mirror.len > before.len + after.len and
        std.mem.startsWith(u8, mirror, before) and std.mem.endsWith(u8, mirror, after);
    if (over_field) return .{ .text = try gpa.dupe(u8, full), .selection = selection };
    const text = try std.mem.concat(gpa, u8, &.{ before, after });
    const sel = selection orelse return .{ .text = text, .selection = null };
    return .{ .text = text, .selection = .{ .anchor = withoutRun(sel.anchor, start, end), .caret = withoutRun(sel.caret, start, end) } };
}

/// Offset `at` in a text once its bytes `start..end` are taken out: one in
/// them goes to `start`.
fn withoutRun(at: usize, start: usize, end: usize) usize {
    if (at >= end) return at - (end - start);
    return @min(at, start);
}

/// An offset in `old` (UTF-8 bytes, at a character's start) in `new`, the
/// text the IME holds since `old` was read from it: before what changed, it
/// stays; after it (or where text was only inserted), it moves with the
/// text that follows; inside it, it goes to the end of what replaced it.
pub fn rebase(old: []const u8, new: []const u8, at: usize) usize {
    const span = changedSpan(old, new);
    const x = @min(at, old.len);
    // At an insertion point both hold: the caret follows what was inserted.
    if (x >= span.old_end) return new.len - (old.len - x);
    if (x <= span.start) return x;
    return span.new_end;
}

/// The bytes a read changed: `old[start..old_end]` became
/// `new[start..new_end]`, both on character boundaries.
pub const Span = struct { start: usize, old_end: usize, new_end: usize };

/// What changed between `old` and `new`: the field replaces only that, so
/// an editor that hands the IME one paragraph of a document (its field)
/// is never asked to replace more than the paragraph, and undo keeps the
/// edit as typed.
pub fn changedSpan(old: []const u8, new: []const u8) Span {
    const n = @min(old.len, new.len);
    var prefix: usize = 0;
    while (prefix < n and old[prefix] == new[prefix]) prefix += 1;
    while (prefix > 0 and (continues(old, prefix) or continues(new, prefix))) prefix -= 1;
    var suffix: usize = 0;
    while (suffix < n - prefix and old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
    while (suffix > 0 and continues(old, old.len - suffix)) suffix -= 1;
    return .{ .start = prefix, .old_end = old.len - suffix, .new_end = new.len - suffix };
}

fn continues(text: []const u8, at: usize) bool {
    return at < text.len and text[at] & 0xC0 == 0x80;
}

/// What a read of the EditText changes in the field.
pub const ReadSync = struct {
    /// The field's text in `span` is replaced with the read's (null: the
    /// text is unchanged).
    text: ?Span,
    /// Then this selection is set; null where the replacement leaves the
    /// caret anyway (the end of what was inserted).
    select: ?Selection,
};

/// The field's ops for a read, against the mirror (the text and selection
/// last known in the EditText); null when the read changes neither.
pub fn syncRead(mirror_text: []const u8, mirror_selection: Selection, text: []const u8, selection: ?Selection) ?ReadSync {
    if (!std.mem.eql(u8, text, mirror_text)) {
        const span = changedSpan(mirror_text, text);
        const select = selection orelse return .{ .text = span, .select = null };
        return .{ .text = span, .select = if (std.meta.eql(select, caretAt(span.new_end))) null else select };
    }
    const select = selection orelse return null;
    if (std.meta.eql(select, mirror_selection)) return null;
    return .{ .text = null, .select = select };
}

/// `move_selection`: the field moved its caret or selection over the same
/// text (a tap, a double tap, an arrow key), which the IME must type at.
pub const WriteKind = enum { same_field, change_field, open_keyboard, cancel_composition, move_selection };

/// Whether the field's selection moved away from the one the EditText holds.
/// Not while a read is staged for the field (`staged`): its ops still move
/// the field to the IME's selection, and the mirror with them.
pub fn selectionMoved(staged: bool, field: Selection, mirror: Selection) bool {
    return !staged and !std.meta.eql(field, mirror);
}

/// A tap on a focused field whose keyboard is down. If the first write never
/// ran (`have_mirror` false — window focus never arrived), the tap still
/// opens so a missed `onWindowFocusChanged` is not a dead end.
/// `show_after_write`: the first write is on its way, but only changes the
/// field, so showing the keyboard follows it.
pub const TapKind = enum { none, show, write_and_show, show_after_write };

/// `show_on_sync`: the first write opens the keyboard itself.
pub fn tapKind(have_field: bool, have_mirror: bool, keyboard_visible: bool, write_in_flight: bool, show_on_sync: bool) TapKind {
    if (!have_field or keyboard_visible) return .none;
    if (have_mirror) return .show;
    if (!write_in_flight) return .write_and_show;
    return if (show_on_sync) .none else .show_after_write;
}

pub const Model = struct {
    epoch: u32 = 0,
    needs_cancel_write: bool = false,

    pub fn cancelComposition(self: *Model) void {
        self.epoch +%= 1;
        self.needs_cancel_write = true;
    }

    /// The write the field needs now, if any. A keyboard asked for before the
    /// activity is resumed and its window focused would not come up
    /// (`showSoftInput` does nothing then), so it waits for `window_focused`.
    /// `selection_moved` (`selectionMoved`) writes only the selection.
    pub fn nextWriteKind(self: *const Model, show_on_sync: bool, window_focused: bool, have_mirror: bool, text_changed: bool, selection_moved: bool) ?WriteKind {
        if (!have_mirror) {
            if (!show_on_sync) return .change_field;
            return if (window_focused) .open_keyboard else null;
        }
        if (self.needs_cancel_write) return .cancel_composition;
        if (text_changed) return .same_field;
        if (selection_moved) return .move_selection;
        return null;
    }

    pub fn markWritePosted(self: *Model) void {
        self.needs_cancel_write = false;
        self.epoch +%= 1;
    }

    pub fn acceptRead(self: *const Model, read_epoch: u32) bool {
        return !self.needs_cancel_write and read_epoch == self.epoch;
    }

    pub fn resetField(self: *Model) void {
        self.needs_cancel_write = false;
        self.epoch +%= 1;
    }
};

test "IME sync model cancels active composition on unchanged text and drops stale reads" {
    const testing = std.testing;
    var model: Model = .{};

    // Initial field sync opens the keyboard once.
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false, false));
    model.markWritePosted();
    const composing_epoch = model.epoch;
    try testing.expect(model.acceptRead(composing_epoch));
    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(false, true, true, false, false));

    // Long-press word selection while Gboard is composing invalidates any queued read
    // and requests a cancel write even though the field's text did not change.
    model.cancelComposition();
    try testing.expect(!model.acceptRead(composing_epoch));
    try testing.expect(!model.acceptRead(model.epoch));
    try testing.expectEqual(@as(?WriteKind, .cancel_composition), model.nextWriteKind(false, true, true, false, false));

    // After posting the cancel write, fresh reads in the newer epoch are accepted again.
    model.markWritePosted();
    try testing.expect(!model.acceptRead(composing_epoch));
    try testing.expect(model.acceptRead(model.epoch));
}

test "IME sync model isolates field switches and incremental edits" {
    const testing = std.testing;
    var model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, true, false));
    model.markWritePosted();
    const first_epoch = model.epoch;
    try testing.expectEqual(@as(?WriteKind, .same_field), model.nextWriteKind(false, true, true, true, false));

    model.cancelComposition();
    model.resetField();
    try testing.expect(!model.acceptRead(first_epoch));
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false, false));
}

test "IME sync model holds the keyboard until the window has focus" {
    const testing = std.testing;
    const model: Model = .{};

    // A cold launch into a focused field: nothing is written until the
    // resumed window has focus, then the keyboard opens.
    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(true, false, false, false, false));
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false, false));
    // A field that wants no keyboard is written at once.
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, false, false, true, false));
    // Edits after the first write do not wait.
    try testing.expectEqual(@as(?WriteKind, .same_field), model.nextWriteKind(false, false, true, true, false));
}

test "IME sync model drops the pending keyboard when the field changes while waiting" {
    const testing = std.testing;
    var model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(true, false, false, false, false));
    model.resetField();
    // The new field does not want the keyboard: the held open is gone,
    // even after the window later focuses.
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, false, false, false, false));
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, false, false));
}

test "IME sync model a tap opens the keyboard if focus never arrives" {
    const testing = std.testing;
    const model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(true, false, false, false, false));
    // keys.tapped sets tap_opens, passed as window_focused.
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false, false));
    try testing.expectEqual(TapKind.write_and_show, tapKind(true, false, false, false, true));
    try testing.expectEqual(TapKind.show, tapKind(true, true, false, false, false));
    try testing.expectEqual(TapKind.none, tapKind(true, false, true, false, true));
    try testing.expectEqual(TapKind.none, tapKind(false, false, false, false, false));
}

test "IME sync model a tap on another field shows the keyboard after that field's write" {
    const testing = std.testing;
    // Back took the keyboard down; a tap moves from one field to another.
    // The change is posted before the finger lifts, and opens nothing.
    const model: Model = .{};
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, true, false));
    try testing.expectEqual(TapKind.show_after_write, tapKind(true, false, false, true, false));
    // A write that opens the keyboard itself needs no second request.
    try testing.expectEqual(TapKind.none, tapKind(true, false, false, true, true));
}

test "IME read selection maps UTF-16 ends to UTF-8 boundaries" {
    const testing = std.testing;
    const text = "a日本😀b";
    try testing.expectEqual(@as(?Selection, .{ .anchor = 1, .caret = 7 }), readSelection(text, 1, 3));
    // Backwards selections keep their direction.
    try testing.expectEqual(@as(?Selection, .{ .anchor = 11, .caret = 0 }), readSelection(text, 5, 0));
    // The middle of the emoji's surrogate pair goes to its start; past the end, to the end.
    try testing.expectEqual(@as(?Selection, caretAt(7)), readSelection(text, 4, 4));
    try testing.expectEqual(@as(?Selection, caretAt(12)), readSelection(text, 99, 99));
    try testing.expectEqual(@as(?Selection, null), readSelection(text, -1, -1));
}

test "IME read: mid-paragraph edit keeps the caret after the inserted text" {
    const testing = std.testing;
    // Typing "x" in "ab|cd" → "abx|cd".
    try testing.expectEqual(@as(?ReadSync, .{ .text = .{ .start = 2, .old_end = 2, .new_end = 3 }, .select = null }), syncRead("abcd", caretAt(2), "abxcd", caretAt(3)));
    // A backwards selection in the new text keeps its direction.
    const back: Selection = .{ .anchor = 5, .caret = 1 };
    try testing.expectEqual(@as(?ReadSync, .{ .text = .{ .start = 3, .old_end = 3, .new_end = 6 }, .select = back }), syncRead("abc", caretAt(3), "abcdef", back));
}

test "IME read: Gboard suggestion in the middle of a paragraph" {
    const testing = std.testing;
    const after_word: Selection = caretAt(12);
    try testing.expectEqual(@as(?ReadSync, .{ .text = .{ .start = 10, .old_end = 10, .new_end = 11 }, .select = after_word }), syncRead("harbor fery dock", caretAt(11), "harbor ferry dock", after_word));
}

test "IME read: Return splits a paragraph" {
    const testing = std.testing;
    try testing.expectEqual(@as(?ReadSync, .{ .text = .{ .start = 3, .old_end = 3, .new_end = 4 }, .select = null }), syncRead("red ferry", caretAt(3), "red\n ferry", caretAt(4)));
}

test "IME read: select-word is a selection-only change" {
    const testing = std.testing;
    const word: Selection = .{ .anchor = 4, .caret = 9 };
    try testing.expectEqual(@as(?ReadSync, .{ .text = null, .select = word }), syncRead("red ferry dock", caretAt(4), "red ferry dock", word));
    const back: Selection = .{ .anchor = 9, .caret = 4 };
    try testing.expectEqual(@as(?ReadSync, .{ .text = null, .select = back }), syncRead("red ferry dock", caretAt(9), "red ferry dock", back));
}

test "IME read leaves the caret at the end where the insert puts it" {
    const testing = std.testing;
    try testing.expectEqual(@as(?ReadSync, .{ .text = .{ .start = 2, .old_end = 2, .new_end = 3 }, .select = null }), syncRead("ca", caretAt(2), "cat", caretAt(3)));
    try testing.expectEqual(@as(?ReadSync, .{ .text = .{ .start = 2, .old_end = 2, .new_end = 3 }, .select = null }), syncRead("ca", caretAt(2), "cat", null));
}

test "IME read moves only the selection when the text is the same" {
    const testing = std.testing;
    // The keyboard's cursor control moved the caret.
    try testing.expectEqual(@as(?ReadSync, .{ .text = null, .select = caretAt(1) }), syncRead("cat", caretAt(3), "cat", caretAt(1)));
    // Selecting to the end is still a move when the text is the same.
    try testing.expectEqual(@as(?ReadSync, .{ .text = null, .select = caretAt(3) }), syncRead("cat", caretAt(0), "cat", caretAt(3)));
    try testing.expectEqual(@as(?ReadSync, null), syncRead("cat", caretAt(1), "cat", caretAt(1)));
    try testing.expectEqual(@as(?ReadSync, null), syncRead("cat", caretAt(1), "cat", null));
}

test "IME sync model writes a caret the field moved over the same text" {
    const testing = std.testing;
    var model: Model = .{};
    // A tap mid-paragraph with the keyboard up: "red ferry| dock" → "red| ferry dock".
    try testing.expect(selectionMoved(false, caretAt(3), caretAt(9)));
    try testing.expectEqual(@as(?WriteKind, .move_selection), model.nextWriteKind(false, true, true, false, true));
    // A double tap selects a word: a selection, kept in its direction.
    try testing.expect(selectionMoved(false, .{ .anchor = 9, .caret = 4 }, .{ .anchor = 4, .caret = 9 }));
    // The same caret, or a read still staged for the field: nothing to write.
    try testing.expect(!selectionMoved(false, caretAt(3), caretAt(3)));
    try testing.expect(!selectionMoved(true, caretAt(3), caretAt(9)));
    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(false, true, true, false, false));
    // A text edit or a cancelled composition carries the selection anyway.
    try testing.expectEqual(@as(?WriteKind, .same_field), model.nextWriteKind(false, true, true, true, true));
    model.cancelComposition();
    try testing.expectEqual(@as(?WriteKind, .cancel_composition), model.nextWriteKind(false, true, true, false, true));
    // Before the field's first write, that write carries it.
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, false, true));
}

test "IME sync model commits a composing run in place under a moved caret" {
    const testing = std.testing;
    // "abc " + composing "hel" + "def": the field holds "abc def".
    try testing.expectEqual(@as(usize, 2), rebase("abc def", "abc heldef", 2));
    // After the run: shifted past the letters it commits.
    try testing.expectEqual(@as(usize, 9), rebase("abc def", "abc heldef", 6));
    // At the run, where the field shows the IME's caret: after the letters.
    try testing.expectEqual(@as(usize, 7), rebase("abc def", "abc heldef", 4));
}

test "IME sync model moves a tapped caret onto text the IME typed since" {
    const testing = std.testing;
    // "sozt" read; "ug" typed since, quickly, then a tap before them.
    try testing.expectEqual(@as(usize, 1), rebase("sozt laeft", "soztug laeft", 1));
    // After what changed: moved with the text that follows.
    try testing.expectEqual(@as(usize, 9), rebase("sozt laeft", "soztug laeft", 7));
    // At the insertion point: after the inserted letters.
    try testing.expectEqual(@as(usize, 6), rebase("sozt laeft", "soztug laeft", 4));
    // Inside a word the IME replaced: the end of its replacement.
    try testing.expectEqual(@as(usize, 5), rebase("a teh b", "a the b", 4));
    try testing.expectEqual(@as(usize, 4), rebase("same", "same", 99));
    try testing.expectEqual(@as(usize, 5), rebase("", "typed", 0));
    // A common end that starts inside a character: on to that character's end.
    try testing.expectEqual(@as(usize, 4), rebase("aX\u{e9}b", "aY\u{129}b", 2));
    try testing.expectEqual(@as(usize, 1), rebase("x\u{e9}", "x\u{129}", 1));
    try testing.expectEqual(@as(usize, 3), rebase("x\u{e9}", "x\u{129}", 3));
}

test "IME settled read: marking committed text as composing changes nothing" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Gboard's setComposingRegion(0, 1) over "absentfixture".
    const marked = try settleRead(gpa, "absentfixture", "absentfixture", .{ 0, 1 }, caretAt(13));
    defer gpa.free(marked.text);
    try testing.expectEqualStrings("absentfixture", marked.text);
    try testing.expectEqual(@as(?Selection, caretAt(13)), marked.selection);
    // A heading above the paragraph being typed in stays while a word composes.
    const heading = try settleRead(gpa, "# Chapter One\n\n", "# Chapter One\n\nzig", .{ 15, 18 }, caretAt(18));
    defer gpa.free(heading.text);
    try testing.expectEqualStrings("# Chapter One\n\n", heading.text);
    try testing.expectEqual(@as(?Selection, caretAt(15)), heading.selection);
}

test "IME settled read: edits in a word the IME marked arrive as typed" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // "fery" marked and fixed to "ferry" while still composing.
    const fixing = try settleRead(gpa, "harbor fery dock", "harbor ferry dock", .{ 7, 12 }, caretAt(12));
    defer gpa.free(fixing.text);
    try testing.expectEqualStrings("harbor ferry dock", fixing.text);
    try testing.expectEqual(@as(?Selection, caretAt(12)), fixing.selection);
    // A marked CJK word fixed with Latin letters keeps the IME's caret.
    const cjk = try settleRead(gpa, "a日b", "aXYb", .{ 1, 3 }, caretAt(2));
    defer gpa.free(cjk.text);
    try testing.expectEqualStrings("aXYb", cjk.text);
    try testing.expectEqual(@as(?Selection, caretAt(2)), cjk.selection);
    // Committed: the run is gone and the read is the text.
    const done = try settleRead(gpa, "harbor fery dock", "harbor ferry dock", null, caretAt(12));
    defer gpa.free(done.text);
    try testing.expectEqualStrings("harbor ferry dock", done.text);
    try testing.expectEqual(@as(?Selection, caretAt(12)), done.selection);
}

test "IME settled read: new composing text is held back, other edits are not" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Pinyin "ni" composing between "ab" and "cd": the field reads "abcd".
    const pinyin = try settleRead(gpa, "abcd", "abnicd", .{ 2, 4 }, .{ .anchor = 0, .caret = 5 });
    defer gpa.free(pinyin.text);
    try testing.expectEqualStrings("abcd", pinyin.text);
    try testing.expectEqual(@as(?Selection, .{ .anchor = 0, .caret = 3 }), pinyin.selection);
    // A caret inside the pinyin goes to where it will be committed.
    const inside = try settleRead(gpa, "abcd", "abnicd", .{ 2, 4 }, caretAt(3));
    defer gpa.free(inside.text);
    try testing.expectEqual(@as(?Selection, caretAt(2)), inside.selection);
    // An edit outside the run (a deleted "a") still arrives.
    const outside = try settleRead(gpa, "xab", "xb日", .{ 2, 5 }, caretAt(5));
    defer gpa.free(outside.text);
    try testing.expectEqualStrings("xb", outside.text);
    try testing.expectEqual(@as(?Selection, caretAt(2)), outside.selection);
}

test "IME settled read: composing over a selection replaces it at once" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // "X" selected in "abXcd", then pinyin "ni" composed over it.
    const over = try settleRead(gpa, "abXcd", "abnicd", .{ 2, 4 }, caretAt(4));
    defer gpa.free(over.text);
    try testing.expectEqualStrings("abnicd", over.text);
    try testing.expectEqual(@as(?Selection, caretAt(4)), over.selection);
}

test "IME settled read: allocation failure" {
    const Check = struct {
        fn run(gpa: std.mem.Allocator) !void {
            gpa.free((try settleRead(gpa, "abc", "abXc", .{ 2, 3 }, null)).text);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "IME read replaces only what changed, on character boundaries" {
    const testing = std.testing;
    try testing.expectEqual(Span{ .start = 2, .old_end = 2, .new_end = 5 }, changedSpan("ab", "abzig"));
    try testing.expectEqual(Span{ .start = 0, .old_end = 1, .new_end = 0 }, changedSpan("abcd", "bcd"));
    // "日" (e6 97 a5) to "早" (e6 97 a9): the whole character, not its last byte.
    try testing.expectEqual(Span{ .start = 1, .old_end = 4, .new_end = 4 }, changedSpan("a日b", "a早b"));
    // A shared trailing byte inside a character is not a boundary either.
    try testing.expectEqual(Span{ .start = 0, .old_end = 3, .new_end = 3 }, changedSpan("日", "早"));
    try testing.expectEqual(Span{ .start = 3, .old_end = 3, .new_end = 3 }, changedSpan("abc", "abc"));
    // A caret left at the end of a mid-text insert is still set.
    const mid = syncRead("abcd", caretAt(2), "abxcd", caretAt(5)).?;
    try testing.expectEqual(Span{ .start = 2, .old_end = 2, .new_end = 3 }, mid.text.?);
    try testing.expectEqual(@as(?Selection, caretAt(5)), mid.select);
}

test "IME settled read: a run typed over a selection keeps reaching the field" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // After "ni" replaced the selected "X", the field holds it; "nih" follows.
    const next = try settleRead(gpa, "abnicd", "abnihcd", .{ 2, 5 }, caretAt(5));
    defer gpa.free(next.text);
    try testing.expectEqualStrings("abnihcd", next.text);
}

test "IME composing run ends map from UTF-16 past an emoji" {
    const testing = std.testing;
    // "a😀" then "ni" composing: the emoji is two UTF-16 units, four bytes.
    try testing.expectEqual(@as(?[2]usize, .{ 5, 7 }), runBytes("a\u{1f600}ni", .{ 3, 5 }));
    try testing.expectEqual(@as(?[2]usize, null), runBytes("abc", null));
}

test "IME read edit selects what changed and types what replaced it" {
    const testing = std.testing;
    const ops = replaceOps(changedSpan("harbor fery dock", "harbor ferry dock"), "harbor ferry dock");
    try testing.expectEqual(Selection{ .anchor = 10, .caret = 10 }, ops[0].select);
    try testing.expectEqualStrings("r", ops[1].insert);
    // A deletion types nothing over what it selects.
    const cut = replaceOps(changedSpan("abcd", "bcd"), "bcd");
    try testing.expectEqual(Selection{ .anchor = 0, .caret = 1 }, cut[0].select);
    try testing.expectEqualStrings("", cut[1].insert);
}
