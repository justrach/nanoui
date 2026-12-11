//! Platform-free state machine synchronizing Android's EditText mirror across
//! IME composing commits, field switches, and long-press/handle selection holds.
const std = @import("std");

pub const WriteKind = enum { same_field, change_field, open_keyboard, cancel_composition };

pub const Model = struct {
    epoch: u32 = 0,
    needs_cancel_write: bool = false,

    pub fn cancelComposition(self: *Model) void {
        self.epoch +%= 1;
        self.needs_cancel_write = true;
    }

    pub fn nextWriteKind(self: *const Model, show_on_sync: bool, have_mirror: bool, text_changed: bool) ?WriteKind {
        if (!have_mirror) return if (show_on_sync) .open_keyboard else .change_field;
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
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, false, false));
    model.markWritePosted();
    const composing_epoch = model.epoch;
    try testing.expect(model.acceptRead(composing_epoch));
    try testing.expectEqual(@as(?WriteKind, null), model.nextWriteKind(false, true, false));

    // Long-press word selection while Gboard is composing invalidates any queued read
    // and requests a cancel write even though the field's text did not change.
    model.cancelComposition();
    try testing.expect(!model.acceptRead(composing_epoch));
    try testing.expect(!model.acceptRead(model.epoch));
    try testing.expectEqual(@as(?WriteKind, .cancel_composition), model.nextWriteKind(false, true, false));

    // After posting the cancel write, fresh reads in the newer epoch are accepted again.
    model.markWritePosted();
    try testing.expect(!model.acceptRead(composing_epoch));
    try testing.expect(model.acceptRead(model.epoch));
}

test "IME sync model isolates field switches and incremental edits" {
    const testing = std.testing;
    var model: Model = .{};

    try testing.expectEqual(@as(?WriteKind, .change_field), model.nextWriteKind(false, false, true));
    model.markWritePosted();
    const first_epoch = model.epoch;
    try testing.expectEqual(@as(?WriteKind, .same_field), model.nextWriteKind(false, true, true));

    model.cancelComposition();
    model.resetField();
    try testing.expect(!model.acceptRead(first_epoch));
    try testing.expectEqual(@as(?WriteKind, .open_keyboard), model.nextWriteKind(true, false, false));
}
