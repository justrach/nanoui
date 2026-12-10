//! One-byte-at-a-time framing for legacy ANSI, Kitty, UTF-8, and paste.
const std = @import("std");
const keys = @import("keys.zig");
const text = @import("text.zig");

pub const Key = keys.Key;

const State = enum { ground, escape, intermediate, csi, ss3, console, osc, string, paste };
const end_paste = "\x1b[201~";
const end_paste_c1 = "\x9b201~";
const max_paste = 64 * 1024;

pub const Decoder = struct {
    state: State = .ground,
    sequence: [128]u8 = undefined,
    sequence_len: usize = 0,
    sequence_overflow: bool = false,
    two_byte_csi: bool = false,
    string_escape: bool = false,
    text_buf: [128]u8 = undefined,
    utf8_len: usize = 0,
    utf8_expected: usize = 0,
    paste: [max_paste]u8 = undefined,
    paste_len: usize = 0,
    paste_prefix: usize = 0,
    paste_overflow: bool = false,
    paste_end_c1: bool = false,
    utf8_tail: usize = 0,

    /// Only the initial bare Escape is ambiguous. A known sequence's
    /// fragments (and the contents of a paste) never have a timeout.
    pub fn escapePending(self: *const Decoder) bool {
        return self.state == .escape;
    }

    pub fn expireEscape(self: *Decoder) ?Key {
        if (!self.escapePending()) return null;
        self.state = .ground;
        return .esc;
    }

    /// Event text is valid until the next feed. A single `.paste` borrows
    /// the raw payload, including CR/LF, without decoding its bytes as keys.
    /// An overlong paste is drained to its closing marker and then rejected.
    pub fn feed(self: *Decoder, byte: u8) ?Key {
        return switch (self.state) {
            .ground => self.ground(byte),
            .escape => self.afterEscape(byte),
            .intermediate => self.intermediate(byte),
            .csi, .ss3 => self.sequenceByte(byte),
            .console => self.consoleFunction(byte),
            .osc, .string => self.controlString(byte),
            .paste => self.pasteByte(byte),
        };
    }

    fn ground(self: *Decoder, byte: u8) ?Key {
        if (self.utf8_expected != 0) {
            if (byte & 0xc0 == 0x80) {
                self.text_buf[self.utf8_len] = byte;
                self.utf8_len += 1;
                if (self.utf8_len < self.utf8_expected) return null;
                self.utf8_expected = 0;
                const seq = self.text_buf[0..self.utf8_len];
                const cp = std.unicode.utf8Decode(seq) catch return .unknown;
                return if (text.isControl(cp)) .unknown else .{ .text = seq };
            }
            // Drop a malformed prefix, but reprocess the non-continuation
            // byte so it cannot swallow a key or a paste introducer.
            self.utf8_expected = 0;
        }
        switch (byte) {
            0x1b => {
                self.state = .escape;
                return null;
            },
            0x8f, 0x9b => {
                self.startSequence(if (byte == 0x8f) .ss3 else .csi, true);
                return null;
            },
            0x90, 0x98, 0x9d, 0x9e, 0x9f => {
                self.startString(if (byte == 0x9d) .osc else .string);
                return null;
            },
            0...26, 28...31, 0x7f => return keys.control(byte),
            ' '...'~' => {
                self.text_buf[0] = byte;
                return .{ .text = self.text_buf[0..1] };
            },
            0xc2...0xf4 => {
                self.text_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_expected = std.unicode.utf8ByteSequenceLength(byte) catch unreachable;
                return null;
            },
            else => return .unknown,
        }
    }

    fn afterEscape(self: *Decoder, byte: u8) ?Key {
        switch (byte) {
            0x1b => return .esc, // This byte starts a second bare Escape.
            '[', 'O' => self.startSequence(if (byte == '[') .csi else .ss3, false),
            ']', 'P', 'X', '^', '_' => self.startString(if (byte == ']') .osc else .string),
            0x20...0x2f => self.state = .intermediate,
            else => {
                self.state = .ground;
                return keys.escape(byte);
            },
        }
        return null;
    }

    fn intermediate(self: *Decoder, byte: u8) ?Key {
        if (byte == 0x1b) {
            self.state = .escape;
        } else if (byte >= 0x30 and byte <= 0x7e) {
            self.state = .ground;
            return .unknown;
        }
        return null;
    }

    fn startString(self: *Decoder, state: State) void {
        self.state = state;
        self.string_escape = false;
        self.utf8_tail = 0;
    }

    fn controlString(self: *Decoder, byte: u8) ?Key {
        if ((self.state == .osc and byte == 7) or (byte == '\\' and self.string_escape) or
            (byte == 0x9c and self.utf8_tail == 0))
        {
            self.state = .ground;
            return .unknown;
        }
        self.string_escape = byte == 0x1b;
        self.trackTail(byte);
        return null;
    }

    fn startSequence(self: *Decoder, state: State, c1: bool) void {
        self.state = state;
        self.two_byte_csi = !c1;
        self.sequence_len = 0;
        self.sequence_overflow = false;
    }

    fn sequenceByte(self: *Decoder, byte: u8) ?Key {
        if (byte == 0x1b) {
            self.state = .escape;
            return null;
        }
        if (byte == '[' and self.state == .csi and self.sequence_len == 0 and !self.sequence_overflow) {
            self.state = .console; // Linux console's ESC [[ A .. E.
            return null;
        }
        if (byte >= 0x40 and byte <= 0x7e) {
            const csi = self.state == .csi;
            self.state = .ground;
            if (self.sequence_overflow) return .unknown;
            const params = self.sequence[0..self.sequence_len];
            if (csi and byte == '~' and std.mem.eql(u8, params, "200")) {
                self.state = .paste;
                self.paste_len = 0;
                self.paste_prefix = 0;
                self.paste_overflow = false;
                self.utf8_tail = 0;
                return null;
            }
            return keys.sequence(params, byte, &self.text_buf);
        }
        if (byte >= 0x20 and byte <= 0x3f and self.sequence_len < self.sequence.len) {
            self.sequence[self.sequence_len] = byte;
            self.sequence_len += 1;
        } else {
            // Keep draining a malformed sequence; a CR here isn't Return.
            self.sequence_overflow = true;
        }
        return null;
    }

    fn consoleFunction(self: *Decoder, byte: u8) ?Key {
        self.state = .ground;
        if (byte == 0x1b) {
            self.state = .escape;
            return null;
        }
        return if (byte >= 'A' and byte <= 'E') keys.function(byte - 'A' + 1) else .unknown;
    }

    fn pasteByte(self: *Decoder, byte: u8) ?Key {
        if (self.paste_prefix != 0) {
            const marker = if (self.paste_end_c1) end_paste_c1 else end_paste;
            if (byte == marker[self.paste_prefix]) {
                self.paste_prefix += 1;
                if (self.paste_prefix < marker.len) return null;
                self.state = .ground;
                return if (self.paste_overflow) .unknown else .{ .paste = self.paste[0..self.paste_len] };
            }
            // Retain false prefixes, even across reads or overlapping ESCs.
            for (marker[0..self.paste_prefix]) |b| self.appendPaste(b);
            self.paste_prefix = 0;
        }
        if (byte == 0x1b or (!self.two_byte_csi and byte == 0x9b and self.utf8_tail == 0)) {
            self.paste_prefix = 1;
            self.paste_end_c1 = byte == 0x9b;
        } else {
            self.appendPaste(byte);
        }
        return null;
    }

    fn appendPaste(self: *Decoder, byte: u8) void {
        if (self.paste_len == self.paste.len) {
            self.paste_overflow = true;
        } else {
            self.paste[self.paste_len] = byte;
            self.paste_len += 1;
        }
        self.trackTail(byte);
    }

    fn trackTail(self: *Decoder, byte: u8) void {
        if (self.utf8_tail != 0 and byte & 0xc0 == 0x80) {
            self.utf8_tail -= 1;
        } else {
            self.utf8_tail = if (byte >= 0xc2 and byte <= 0xf4)
                @as(usize, std.unicode.utf8ByteSequenceLength(byte) catch unreachable) - 1
            else
                0;
        }
    }
};

fn feedOne(decoder: *Decoder, bytes: []const u8) !?Key {
    for (bytes[0 .. bytes.len - 1]) |b| try std.testing.expect(decoder.feed(b) == null);
    return decoder.feed(bytes[bytes.len - 1]);
}

test "terminal decoder waits for fragmented UTF-8 and resynchronizes after invalid input" {
    var decoder: Decoder = .{};
    try std.testing.expectEqualStrings("界", (try feedOne(&decoder, "界")).?.text);
    try std.testing.expectEqualStrings("💡", (try feedOne(&decoder, "💡")).?.text);
    try std.testing.expect(decoder.feed(0xe3) == null);
    try std.testing.expectEqualStrings("a", decoder.feed('a').?.text);
    try std.testing.expect((try feedOne(&decoder, "\xed\xa0\x80")).? == .unknown);
    try std.testing.expect((try feedOne(&decoder, "\u{009b}")).? == .unknown);
    try std.testing.expect((try feedOne(&decoder, "\x9bD")).? == .left);
}

test "terminal decoder times out a bare Escape but not sequence fragments" {
    var decoder: Decoder = .{};
    try std.testing.expect(decoder.feed(0x1b) == null);
    try std.testing.expect(decoder.escapePending());
    try std.testing.expect(decoder.expireEscape().? == .esc);
    try std.testing.expect(decoder.expireEscape() == null);
    try std.testing.expect(decoder.feed(0x1b) == null);
    try std.testing.expect(decoder.feed('[') == null);
    try std.testing.expect(!decoder.escapePending());
    try std.testing.expect(decoder.expireEscape() == null);
    try std.testing.expect((try feedOne(&decoder, "1;5D")).? == .word_left);
    try std.testing.expect((try feedOne(&decoder, "\x1b\x1b")).? == .esc);
    try std.testing.expect(decoder.expireEscape().? == .esc);
}

test "terminal decoder matches ANSI, xterm, and Kitty edit and view commands" {
    var decoder: Decoder = .{};
    const Tag = std.meta.Tag(Key);
    for ([_]struct { []const u8, Tag }{
        .{ "\x1b[A", .up },               .{ "\x1bOD", .left },             .{ "\x1b[8~", .end },
        .{ "\x1b[3~", .delete },          .{ "\x1b[6~", .page_down },       .{ "\x1b\x7f", .delete_word },
        .{ "\x1b[127;9u", .delete_line }, .{ "\x1b[8;3u", .delete_word },   .{ "\x1b[27;2;13~", .newline },
        .{ "\x1b[1;9C", .end },           .{ "\x1b[57350;3u", .word_left }, .{ "\x1b[13;2u", .newline },
        .{ "\x1b[13u", .enter },          .{ "\x1b[118;5u", .ctrl_v },      .{ "\x1b[1089::99;5u", .ctrl_c },
        .{ "\x1bOP", .help },             .{ "\x1b[[A", .help },            .{ "\x1b2", .review },
        .{ "\x1b[52;9u", .preview },      .{ "\x1b[57349;1:2u", .delete },  .{ "\x1b[49;5u", .chat },
    }) |case| {
        try std.testing.expectEqual(case[1], std.meta.activeTag((try feedOne(&decoder, case[0])).?));
    }
    try std.testing.expect(try feedOne(&decoder, "\x1b[127;9:3u") == null);
    try std.testing.expectEqualStrings("!", (try feedOne(&decoder, "\x1b[49:33;2u")).?.text);
    try std.testing.expectEqualStrings("é", (try feedOne(&decoder, "\x1b[101;1;101:769u")).?.text);
    try std.testing.expect((try feedOne(&decoder, "\x1b[120;1;120:13u")).? == .unknown);
}

test "terminal decoder returns interior CR LF and escape sequences only as one paste" {
    var decoder: Decoder = .{};
    const payload = "hello\r\n界\n\x1b[13u\x1b[20x\x1b";
    try std.testing.expect(try feedOne(&decoder, "\x1b[200~") == null);
    try std.testing.expect(try feedOne(&decoder, payload) == null);
    try std.testing.expect(!decoder.escapePending());
    try std.testing.expect(decoder.expireEscape() == null);
    try std.testing.expectEqualStrings(payload, (try feedOne(&decoder, end_paste)).?.paste);
    try std.testing.expect(decoder.feed('\r').? == .enter);
    try std.testing.expect(decoder.feed('\n').? == .newline);

    // A C1 terminator must not consume a legitimate UTF-8 continuation.
    try std.testing.expect(try feedOne(&decoder, "\x9b200~Л201~") == null);
    try std.testing.expectEqualStrings("Л201~", (try feedOne(&decoder, end_paste_c1)).?.paste);
}

test "terminal decoder drains oversized paste and terminal replies without submissions" {
    var decoder: Decoder = .{};
    try std.testing.expect(try feedOne(&decoder, "\x1b[200~") == null);
    for (0..max_paste + 1) |_| try std.testing.expect(decoder.feed('\r') == null);
    try std.testing.expect((try feedOne(&decoder, end_paste)).? == .unknown);
    try std.testing.expect((try feedOne(&decoder, "\x1b]0;title\r\n\x1b\\")).? == .unknown);
    try std.testing.expect((try feedOne(&decoder, "\x1b[123\r\nu")).? == .unknown);
    try std.testing.expect(decoder.feed('\r').? == .enter);
}
