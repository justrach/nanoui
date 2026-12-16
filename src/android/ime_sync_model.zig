//! Platform-free state machine synchronizing Android's EditText mirror across
//! IME composing commits, field switches, and long-press/handle selection holds.
const std = @import("std");

pub const WriteKind = enum { same_field, change_field, open_keyboard, cancel_composition };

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
    pub fn nextWriteKind(self: *const Model, show_on_sync: bool, window_focused: bool, have_mirror: bool, text_changed: bool) ?WriteKind {
        if (!have_mirror) {
            if (!show_on_sync) return .change_field;
            return if (window_focused) .open_keyboard else null;
        }
        if (self.needs_cancel_write) return .cancel_composition;
        if (text_changed) return .same_field;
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
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false));
    model.markWritePosted();
    const composing_epoch = model.epoch;
    try testing.expect(model.acceptRead(composing_epoch));
    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(false, true, true, false));

    // Long-press word selection while Gboard is composing invalidates any queued read
    // and requests a cancel write even though the field's text did not change.
    model.cancelComposition();
    try testing.expect(!model.acceptRead(composing_epoch));
    try testing.expect(!model.acceptRead(model.epoch));
    try testing.expectEqual(@as(?WriteKind, .cancel_composition), model.nextWriteKind(false, true, true, false));

    // After posting the cancel write, fresh reads in the newer epoch are accepted again.
    model.markWritePosted();
    try testing.expect(!model.acceptRead(composing_epoch));
    try testing.expect(model.acceptRead(model.epoch));
}

test "IME sync model isolates field switches and incremental edits" {
    const testing = std.testing;
    var model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, true));
    model.markWritePosted();
    const first_epoch = model.epoch;
    try testing.expectEqual(@as(?WriteKind, .same_field), model.nextWriteKind(false, true, true, true));

    model.cancelComposition();
    model.resetField();
    try testing.expect(!model.acceptRead(first_epoch));
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false));
}

test "IME sync model holds the keyboard until the window has focus" {
    const testing = std.testing;
    const model: Model = .{};

    // A cold launch into a focused field: nothing is written until the
    // resumed window has focus, then the keyboard opens.
    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(true, false, false, false));
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false));
    // A field that wants no keyboard is written at once.
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, false, false, true));
    // Edits after the first write do not wait.
    try testing.expectEqual(@as(?WriteKind, .same_field), model.nextWriteKind(false, false, true, true));
}

test "IME sync model drops the pending keyboard when the field changes while waiting" {
    const testing = std.testing;
    var model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(true, false, false, false));
    model.resetField();
    // The new field does not want the keyboard: the held open is gone,
    // even after the window later focuses.
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, false, false, false));
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, false));
}

test "IME sync model a tap opens the keyboard if focus never arrives" {
    const testing = std.testing;
    const model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(true, false, false, false));
    // keys.tapped sets tap_opens, passed as window_focused.
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, true, false, false));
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
    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, true, false, true));
    try testing.expectEqual(TapKind.show_after_write, tapKind(true, false, false, true, false));
    // A write that opens the keyboard itself needs no second request.
    try testing.expectEqual(TapKind.none, tapKind(true, false, false, true, true));
}
