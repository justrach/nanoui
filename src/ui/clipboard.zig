//! Desktop text paste. A single-line field replaces each CR and LF with
//! a space. A multiline editor treats CRLF and bare CR as one line break.
const std = @import("std");

pub fn normalizePaste(text: []u8, multiline: bool) []u8 {
    var n: usize = 0;
    const newline: u8 = if (multiline) '\n' else ' ';
    var cr = false;
    for (text) |ch| {
        if (!(multiline and cr and ch == '\n')) {
            text[n] = if (ch == '\n' or ch == '\r') newline else ch;
            n += 1;
        }
        cr = ch == '\r';
    }
    return text[0..n];
}

test "Desktop clipboard preserves lines only for multiline fields" {
    var one = "中\r\n文\rA\nB".*;
    var many = one;
    try std.testing.expectEqualStrings("中  文 A B", normalizePaste(&one, false));
    try std.testing.expectEqualStrings("中\n文\nA\nB", normalizePaste(&many, true));
}
