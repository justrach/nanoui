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
/// units of its whole text) in `committed`, the text read from it without
/// the run the IME is composing. An end inside that run goes to its start;
/// one in the middle of a character, to the character's start. Null when
/// the EditText has no selection (-1).
pub fn readSelection(committed: []const u8, anchor: i32, caret: i32, composing: ?[2]i32) ?Selection {
    if (anchor < 0 or caret < 0) return null;
    return .{ .anchor = committedOffset(committed, anchor, composing), .caret = committedOffset(committed, caret, composing) };
}

fn committedOffset(committed: []const u8, at: i32, composing: ?[2]i32) usize {
    var units = at;
    if (composing) |run| {
        if (units >= run[1]) units -= run[1] - run[0] else if (units > run[0]) units = run[0];
    }
    return access_text.utf16ToUtf8(committed, @intCast(units));
}

/// An offset in `old` (UTF-8 bytes, at a character's start) in `new`, the
/// text the IME holds since `old` was read from it: before what changed, it
/// stays; after it (or where text was only inserted), it moves with the
/// text that follows; inside it, it goes to the end of what replaced it.
pub fn rebase(old: []const u8, new: []const u8, at: usize) usize {
    const n = @min(old.len, new.len);
    var prefix: usize = 0;
    while (prefix < n and old[prefix] == new[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < n - prefix and old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
    const x = @min(at, old.len);
    // At an insertion point both hold: the caret follows what was inserted.
    if (x >= old.len - suffix) return new.len - (old.len - x);
    if (x <= prefix) return x;
    // The common end may start inside a character: on to its end.
    var end = new.len - suffix;
    while (end < new.len and new[end] & 0xC0 == 0x80) end += 1;
    return end;
}

/// What a read of the EditText changes in the field.
pub const ReadSync = struct {
    /// The field's text is replaced with the read's.
    text: bool,
    /// Then this selection is set; null where the replacement leaves the
    /// caret anyway (the end).
    select: ?Selection,
};

/// The field's ops for a read, against the mirror (the text and selection
/// last known in the EditText); null when the read changes neither.
pub fn syncRead(mirror_text: []const u8, mirror_selection: Selection, text: []const u8, selection: ?Selection) ?ReadSync {
    if (!std.mem.eql(u8, text, mirror_text)) {
        const select = selection orelse return .{ .text = true, .select = null };
        return .{ .text = true, .select = if (std.meta.eql(select, caretAt(text.len))) null else select };
    }
    const select = selection orelse return null;
    if (std.meta.eql(select, mirror_selection)) return null;
    return .{ .text = false, .select = select };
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

/// An offset in the EditText's committed text (UTF-16 units, the composing
/// run left out, as `readSelection` reads it) in its whole text once the run
/// `composing` is committed where it is. The run's start goes to its end,
/// the inverse of `readSelection`, which puts the IME's caret after the run
/// at the run's start.
pub fn withRun(at: i32, composing: ?[2]i32) i32 {
    const run = composing orelse return at;
    return if (at >= run[0]) at + (run[1] - run[0]) else at;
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
    try testing.expectEqual(@as(?Selection, .{ .anchor = 1, .caret = 7 }), readSelection(text, 1, 3, null));
    // Backwards selections keep their direction.
    try testing.expectEqual(@as(?Selection, .{ .anchor = 11, .caret = 0 }), readSelection(text, 5, 0, null));
    // The middle of the emoji's surrogate pair goes to its start; past the end, to the end.
    try testing.expectEqual(@as(?Selection, caretAt(7)), readSelection(text, 4, 4, null));
    try testing.expectEqual(@as(?Selection, caretAt(12)), readSelection(text, 99, 99, null));
    try testing.expectEqual(@as(?Selection, null), readSelection(text, -1, -1, null));
}

test "IME read selection leaves out the composing run" {
    const testing = std.testing;
    // "ab" + composing "ni" + "cd": the read's text is "abcd".
    const run: [2]i32 = .{ 2, 4 };
    try testing.expectEqual(@as(?Selection, caretAt(1)), readSelection("abcd", 1, 1, run));
    try testing.expectEqual(@as(?Selection, caretAt(2)), readSelection("abcd", 4, 4, run));
    try testing.expectEqual(@as(?Selection, caretAt(2)), readSelection("abcd", 3, 3, run));
    try testing.expectEqual(@as(?Selection, .{ .anchor = 0, .caret = 3 }), readSelection("abcd", 0, 5, run));
}

test "IME read: mid-paragraph edit keeps the caret after the inserted text" {
    const testing = std.testing;
    // Typing "x" in "ab|cd" → "abx|cd".
    try testing.expectEqual(@as(?ReadSync, .{ .text = true, .select = caretAt(3) }), syncRead("abcd", caretAt(2), "abxcd", caretAt(3)));
    // A backwards selection in the new text keeps its direction.
    const back: Selection = .{ .anchor = 5, .caret = 1 };
    try testing.expectEqual(@as(?ReadSync, .{ .text = true, .select = back }), syncRead("abc", caretAt(3), "abcdef", back));
}

test "IME read: Gboard suggestion in the middle of a paragraph" {
    const testing = std.testing;
    const after_word: Selection = caretAt(12);
    try testing.expectEqual(@as(?ReadSync, .{ .text = true, .select = after_word }), syncRead("harbor fery dock", caretAt(11), "harbor ferry dock", after_word));
}

test "IME read: Return splits a paragraph" {
    const testing = std.testing;
    try testing.expectEqual(@as(?ReadSync, .{ .text = true, .select = caretAt(4) }), syncRead("red ferry", caretAt(3), "red\n ferry", caretAt(4)));
}

test "IME read: select-word is a selection-only change" {
    const testing = std.testing;
    const word: Selection = .{ .anchor = 4, .caret = 9 };
    try testing.expectEqual(@as(?ReadSync, .{ .text = false, .select = word }), syncRead("red ferry dock", caretAt(4), "red ferry dock", word));
    const back: Selection = .{ .anchor = 9, .caret = 4 };
    try testing.expectEqual(@as(?ReadSync, .{ .text = false, .select = back }), syncRead("red ferry dock", caretAt(9), "red ferry dock", back));
}

test "IME read leaves the caret at the end where the insert puts it" {
    const testing = std.testing;
    try testing.expectEqual(@as(?ReadSync, .{ .text = true, .select = null }), syncRead("ca", caretAt(2), "cat", caretAt(3)));
    try testing.expectEqual(@as(?ReadSync, .{ .text = true, .select = null }), syncRead("ca", caretAt(2), "cat", null));
}

test "IME read moves only the selection when the text is the same" {
    const testing = std.testing;
    // The keyboard's cursor control moved the caret.
    try testing.expectEqual(@as(?ReadSync, .{ .text = false, .select = caretAt(1) }), syncRead("cat", caretAt(3), "cat", caretAt(1)));
    // Selecting to the end is still a move when the text is the same.
    try testing.expectEqual(@as(?ReadSync, .{ .text = false, .select = caretAt(3) }), syncRead("cat", caretAt(0), "cat", caretAt(3)));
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
    const run: [2]i32 = .{ 4, 7 };
    try testing.expectEqual(@as(i32, 2), withRun(2, run));
    // After the run: shifted past the letters it commits.
    try testing.expectEqual(@as(i32, 9), withRun(6, run));
    // At the run, where the field shows the IME's caret: after the letters.
    try testing.expectEqual(@as(i32, 7), withRun(4, run));
    try testing.expectEqual(@as(i32, 5), withRun(5, null));
    // Round trip with the read: the IME's caret after the run comes back there.
    const read = readSelection("abc def", 7, 7, run) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i32, 7), withRun(@intCast(read.caret), run));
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
