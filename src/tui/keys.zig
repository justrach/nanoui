//! Interpret completed keyboard sequences, independently of stream framing.
const std = @import("std");
const text = @import("text.zig");

pub const Key = union(enum) {
    text: []const u8,
    paste: []const u8,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    backspace,
    delete,
    delete_word,
    delete_line,
    enter,
    newline,
    tab,
    esc,
    ctrl_c,
    ctrl_d,
    ctrl_p,
    ctrl_v,
    ctrl_u,
    page_up,
    page_down,
    chat,
    review,
    session,
    preview,
    help,
    unknown,
};

const shift: u8 = 1;
const alt: u8 = 2;
const ctrl: u8 = 4;
const super: u8 = 8;
const meta: u8 = 16 | 32; // Hyper and Meta, not lock-state bits.
const shortcut = alt | ctrl | super | meta;

pub fn control(byte: u8) Key {
    return switch (byte) {
        1 => .home,
        2 => .left,
        3 => .ctrl_c,
        4 => .ctrl_d,
        5 => .end,
        6 => .right,
        8, 0x7f => .backspace,
        '\t' => .tab,
        '\n' => .newline, // Ctrl+J; the raw terminal sends CR for Return.
        '\r' => .enter,
        14 => .down,
        16 => .ctrl_p,
        21 => .ctrl_u,
        22 => .ctrl_v,
        23 => .delete_word,
        else => .unknown,
    };
}

pub fn escape(byte: u8) Key {
    return switch (byte) {
        'b', 'B' => .word_left,
        'f', 'F' => .word_right,
        '<' => .home,
        '>' => .end,
        8, 0x7f => .delete_word,
        '\r', '\n' => .newline,
        '1'...'4' => pane(byte),
        '?' => .help,
        else => .unknown,
    };
}

fn pane(cp: u32) Key {
    return switch (cp) {
        '1' => .chat,
        '2' => .review,
        '3' => .session,
        '4' => .preview,
        else => .unknown,
    };
}

pub fn function(index: u32) Key {
    return switch (index) {
        1 => .help,
        2...5 => pane('1' + index - 2),
        else => .unknown,
    };
}

fn move(left: bool, mods: u8) Key {
    if (mods & super != 0) return if (left) .home else .end;
    if (mods & (alt | ctrl | meta) != 0) return if (left) .word_left else .word_right;
    return if (left) .left else .right;
}

fn backwardDelete(mods: u8) Key {
    if (mods & super != 0) return .delete_line;
    if (mods & (alt | ctrl | meta) != 0) return .delete_word;
    return .backspace;
}

fn decimal(s: []const u8, default: u32) ?u32 {
    if (s.len == 0) return default;
    for (s) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

const Modifier = struct {
    bits: u8,
    release: bool,
};

fn modifier(s: []const u8) ?Modifier {
    var parts = std.mem.splitScalar(u8, s, ':');
    const encoded = decimal(parts.first(), 1) orelse return null;
    const event = decimal(parts.next() orelse "", 1) orelse return null;
    if (encoded > 256 or event < 1 or event > 3 or parts.next() != null) return null;
    return .{ .bits = @intCast(encoded -| 1), .release = event == 3 };
}

pub fn sequence(params: []const u8, final: u8, buffer: []u8) ?Key {
    if (final == 'u') return kitty(params, buffer);
    var args = std.mem.splitScalar(u8, params, ';');
    const code = decimal(args.first(), 0) orelse return .unknown;
    const mod = modifier(args.next() orelse "") orelse return .unknown;
    if (mod.release) return null;
    const mods = mod.bits;
    if (final == '~' and code == 27) {
        // xterm's modifyOtherKeys format: CSI 27 ; modifiers ; codepoint ~
        const cp = decimal(args.next() orelse return .unknown, 0) orelse return .unknown;
        if (args.next() != null) return .unknown;
        return codepoint(cp, 0, cp, mods, "", buffer);
    }
    if (args.next() != null) return .unknown;
    if (final == '~') return switch (code) {
        1, 7 => .home,
        4, 8 => .end,
        3 => .delete,
        5 => .page_up,
        6 => .page_down,
        11...15 => function(code - 10),
        else => .unknown,
    };
    if (code > 1) return .unknown;
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => move(false, mods),
        'D' => move(true, mods),
        'H' => .home,
        'F' => .end,
        'Z' => .tab,
        'P'...'S' => function(final - 'P' + 1),
        else => .unknown,
    };
}

fn kitty(params: []const u8, buffer: []u8) ?Key {
    var args = std.mem.splitScalar(u8, params, ';');
    var codes = std.mem.splitScalar(u8, args.first(), ':');
    const cp = decimal(codes.first(), 0) orelse return .unknown;
    const shifted = decimal(codes.next() orelse "", 0) orelse return .unknown;
    const layout = decimal(codes.next() orelse "", cp) orelse return .unknown;
    if (codes.next() != null) return .unknown;
    const mod = modifier(args.next() orelse "") orelse return .unknown;
    if (mod.release) return null;
    const associated = args.next() orelse "";
    if (args.next() != null) return .unknown;
    return codepoint(cp, shifted, layout, mod.bits, associated, buffer);
}

fn codepoint(cp: u32, shifted: u32, layout: u32, mods: u8, associated: []const u8, buffer: []u8) Key {
    switch (cp) {
        8, 127, 57347 => return backwardDelete(mods),
        '\t', 57346 => return .tab,
        '\n' => return .newline,
        '\r', 57345, 57414 => return if (mods & (shift | shortcut) != 0) .newline else .enter,
        27, 57344 => return .esc,
        57349, 57426 => return .delete,
        57350, 57417 => return move(true, mods),
        57351, 57418 => return move(false, mods),
        57352, 57419 => return .up,
        57353, 57420 => return .down,
        57354, 57421 => return .page_up,
        57355, 57422 => return .page_down,
        57356, 57423 => return .home,
        57357, 57424 => return .end,
        57364...57368 => return function(cp - 57363),
        else => {},
    }
    if (mods & shortcut != 0) {
        const ascii: u8 = @intCast(if (layout <= 0x7f) layout else 0);
        const lower = std.ascii.toLower(ascii);
        if (lower >= '1' and lower <= '4') return pane(lower);
        if (ascii == '?' or shifted == '?') return .help;
        if (mods & ctrl != 0 and lower >= 'a' and lower <= 'z') return control(lower - 'a' + 1);
        if (mods & alt != 0 and lower == 'b') return .word_left;
        if (mods & alt != 0 and lower == 'f') return .word_right;
        if (mods & super != 0 and lower == 'v') return .ctrl_v;
        return .unknown;
    }
    if (associated.len != 0) {
        var args = std.mem.splitScalar(u8, associated, ':');
        var len: usize = 0;
        while (args.next()) |part| {
            const scalar = decimal(part, 0) orelse return .unknown;
            len += encode(scalar, buffer[len..]) orelse return .unknown;
        }
        return .{ .text = buffer[0..len] };
    }
    if (cp >= 57344 and cp <= 57599) return .unknown; // Unmapped Kitty functional key.
    const needs_upper = (mods & shift != 0) != (mods & 64 != 0);
    const scalar = if (mods & shift != 0 and shifted != 0)
        shifted
    else if (needs_upper and cp >= 'a' and cp <= 'z')
        cp - ('a' - 'A')
    else
        cp;
    const len = encode(scalar, buffer) orelse return .unknown;
    return .{ .text = buffer[0..len] };
}

fn encode(cp: u32, buffer: []u8) ?usize {
    if (cp > 0x10ffff or text.isControl(@intCast(cp))) return null;
    const n = std.unicode.utf8CodepointSequenceLength(@intCast(cp)) catch return null;
    if (n > buffer.len) return null;
    return std.unicode.utf8Encode(@intCast(cp), buffer) catch null;
}
