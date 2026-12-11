//! EditorInfo metadata for the hidden EditText's focused mode.
const std = @import("std");

pub const Config = struct { input_type: i32, ime_options: i32 };

pub fn forField(multiline: bool) Config {
    const class_text = 0x0000_0001;
    const flag_multiline = 0x0002_0000;
    const no_fullscreen = 0x0200_0000;
    const no_extract_ui = 0x1000_0000;
    const action_none = 1;
    const action_done = 6;
    return .{
        .input_type = class_text | (if (multiline) @as(i32, flag_multiline) else 0),
        .ime_options = no_fullscreen | no_extract_ui | (if (multiline) @as(i32, action_none) else action_done),
    };
}

test "Android IME advertises Return for documents and Done for single-line fields" {
    const document = forField(true);
    const field = forField(false);
    try std.testing.expect(document.input_type & 0x0002_0000 != 0);
    try std.testing.expectEqual(@as(i32, 1), document.ime_options & 0xff);
    try std.testing.expectEqual(@as(i32, 0), field.input_type & 0x0002_0000);
    try std.testing.expectEqual(@as(i32, 6), field.ime_options & 0xff);
    try std.testing.expect(document.ime_options & 0x0200_0000 != 0);
    try std.testing.expect(field.ime_options & 0x0200_0000 != 0);
}
