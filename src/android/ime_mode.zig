//! EditorInfo metadata for the hidden EditText's focused mode.
const std = @import("std");

pub const Config = struct { input_type: i32, ime_options: i32 };

pub const Mode = enum { single, multiline, password };

pub fn forField(mode: Mode) Config {
    const variation_password = 0x0000_0080;
    const no_suggestions = 0x0008_0000;
    const no_learning = 0x0100_0000;
    const class_text = 0x0000_0001;
    const flag_multiline = 0x0002_0000;
    const no_fullscreen = 0x0200_0000;
    const no_extract_ui = 0x1000_0000;
    const action_none = 1;
    const action_done = 6;
    if (mode == .password) return .{
        .input_type = class_text | variation_password | no_suggestions,
        .ime_options = no_fullscreen | no_extract_ui | no_learning | action_done,
    };
    const multiline = mode == .multiline;
    return .{
        .input_type = class_text | (if (multiline) @as(i32, flag_multiline) else 0),
        .ime_options = no_fullscreen | no_extract_ui | (if (multiline) @as(i32, action_none) else action_done),
    };
}

test "Android IME advertises Return for documents and Done for single-line fields" {
    try std.testing.expectEqual(Config{
        .input_type = 0x0002_0001,
        .ime_options = 0x1200_0001,
    }, forField(.multiline));
    try std.testing.expectEqual(Config{
        .input_type = 0x0000_0001,
        .ime_options = 0x1200_0006,
    }, forField(.single));
}

test "Android IME requests password input without suggestions or personalized learning" {
    try std.testing.expectEqual(Config{
        .input_type = 0x0008_0081,
        .ime_options = 0x1300_0006,
    }, forField(.password));
}
