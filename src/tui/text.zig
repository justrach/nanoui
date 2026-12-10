//! Terminal text shares the UI's Unicode grapheme boundaries, but measures
//! terminal cells rather than glyph advances. Use narrow ambiguous widths.
const std = @import("std");
const selection = @import("../ui/text_selection.zig");
const unicode = @import("../ui/text_selection_data.zig");

pub const replacement = "\u{fffd}";
pub const max_glyph_bytes = 48;

const Scalar = struct { cp: u21, len: usize };

fn decode(bytes: []const u8) ?Scalar {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (n > bytes.len) return null;
    return .{ .cp = std.unicode.utf8Decode(bytes[0..n]) catch return null, .len = n };
}

pub fn isControl(cp: u21) bool {
    if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return true;
    return cp >= 0xa0 and unicode.breakOf(cp) == .control;
}

const Glyph = struct { bytes: []const u8, consumed: usize, cols: usize = 1 };

pub fn next(s: []const u8) Glyph {
    std.debug.assert(s.len > 0);
    // Adjacent ASCII graphic characters cannot be part of the same cluster.
    if (s[0] >= ' ' and s[0] <= '~' and (s.len == 1 or s[1] < 0x80))
        return .{ .bytes = s[0..1], .consumed = 1 };
    const first = decode(s) orelse return .{ .bytes = replacement, .consumed = 1 };
    if (isControl(first.cp)) return .{ .bytes = replacement, .consumed = first.len };
    const end = selection.graphemeEnd(s, 0);
    const fallback: Glyph = .{ .bytes = replacement, .consumed = end };
    // Do not cut a ZWJ sequence or an arbitrary combining tail in half.
    if (end > max_glyph_bytes) return fallback;
    var base: ?u21 = null;
    var pictographic: usize = 0;
    var regional: usize = 0;
    var cols: usize = 1;
    var emoji_selector = false;
    var keycap = false;
    var joined = false;
    var i: usize = 0;
    while (i < end) {
        const scalar = decode(s[i..end]) orelse return fallback;
        i += scalar.len;
        const cp = scalar.cp;
        if (isControl(cp)) return fallback;
        emoji_selector = emoji_selector or cp == 0xfe0f;
        keycap = keycap or cp == 0x20e3;
        joined = joined or cp == 0x200d;
        switch (unicode.breakOf(cp)) {
            .regional_indicator => regional += 1,
            .extend, .spacingmark, .zwj, .prepend, .v, .t => continue,
            else => {},
        }
        if (base == null) base = cp;
        if (unicode.isPictographic(cp)) pictographic += 1;
        if (isWide(cp)) cols = 2;
    }
    // A bare combining mark must not modify the previous cell.
    const lead = base orelse return fallback;
    const keycap_base = lead == '#' or lead == '*' or (lead >= '0' and lead <= '9');
    if (regional >= 2 or (emoji_selector and pictographic > 0) or
        (joined and pictographic >= 2) or (keycap and keycap_base)) cols = 2;
    return .{ .bytes = s[0..end], .consumed = end, .cols = cols };
}

fn isWide(cp: u21) bool {
    return switch (cp) {
        // Hangul, ideographs, kana, fullwidth forms, and newer CJK blocks.
        0x1100...0x115f, 0x2329...0x232a, 0x2e80...0x303e, 0x3041...0x3247, 0x3250...0x4dbf, 0x4e00...0xa4cf, 0xa960...0xa97c, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6b, 0xff01...0xff60, 0xffe0...0xffe6, 0x16fe0...0x18dff, 0x1aff0...0x1b2ff, 0x1f200...0x1f265, 0x20000...0x2fffd, 0x30000...0x3fffd => true,
        // Emoji-presentation characters; text-default pictographs such as
        // "♥" are narrow unless a presentation selector or ZWJ joins them.
        0x231a...0x231b, 0x23e9...0x23ec, 0x23f0, 0x23f3, 0x25fd...0x25fe, 0x2614...0x2615, 0x2648...0x2653, 0x267f, 0x2693, 0x26a1, 0x26aa...0x26ab, 0x26bd...0x26be, 0x26c4...0x26c5, 0x26ce, 0x26d4, 0x26ea, 0x26f2...0x26f3, 0x26f5, 0x26fa, 0x26fd, 0x2705, 0x270a...0x270b, 0x2728, 0x274c, 0x274e, 0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27b0, 0x27bf, 0x2b1b...0x2b1c, 0x2b50, 0x2b55, 0x1f004, 0x1f0cf, 0x1f18e, 0x1f191...0x1f19a, 0x1f300...0x1f320, 0x1f32d...0x1f335, 0x1f337...0x1f37c, 0x1f37e...0x1f393, 0x1f3a0...0x1f3ca, 0x1f3cf...0x1f3d3, 0x1f3e0...0x1f3f0, 0x1f3f4, 0x1f3f8...0x1f43e, 0x1f440, 0x1f442...0x1f4fc, 0x1f4ff...0x1f53d, 0x1f54b...0x1f54e, 0x1f550...0x1f567, 0x1f57a, 0x1f595...0x1f596, 0x1f5a4, 0x1f5fb...0x1f64f, 0x1f680...0x1f6c5, 0x1f6cc, 0x1f6d0...0x1f6d2, 0x1f6d5...0x1f6d8, 0x1f6dc...0x1f6df, 0x1f6eb...0x1f6ec, 0x1f6f4...0x1f6fc, 0x1f7e0...0x1f7eb, 0x1f7f0, 0x1f90c...0x1f93a, 0x1f93c...0x1f945, 0x1f947...0x1f9ff, 0x1fa70...0x1faff => true,
        else => false,
    };
}
