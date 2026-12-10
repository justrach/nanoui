//! The composer stores UTF-8 byte offsets; movement and wrapping use terminal cells.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const draft_limit = 16 * 1024;
const replacement = "�";

pub const Rune = struct {
    scalar: u21,
    len: usize,
    valid: bool = true,
};

pub fn decode(s: []const u8) Rune {
    const invalid: Rune = .{ .scalar = 0xfffd, .len = 1, .valid = false };
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return invalid;
    if (n > s.len) return invalid;
    return .{ .scalar = std.unicode.utf8Decode(s[0..n]) catch return invalid, .len = n };
}

/// Admit displayable UTF-8 only. CRLF is one newline; single-line fields never
/// admit a newline. Remove terminal controls and bidirectional overrides.
pub fn appendSafe(out: *std.ArrayList(u8), a: Allocator, s: []const u8, limit: usize, multiline: bool) !bool {
    var i: usize = 0;
    while (i < s.len) {
        const r = decode(s[i..]);
        const start = i;
        i += r.len;
        const piece = switch (r.scalar) {
            '\r' => cr: {
                if (i < s.len and s[i] == '\n') i += 1;
                break :cr if (multiline) "\n" else " ";
            },
            '\n' => if (multiline) "\n" else " ",
            '\t' => if (multiline) "    " else " ",
            0...8, 11, 12, 14...31, 0x7f...0x9f, 0x00ad, 0x061c, 0x200b, 0x200e...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb => "",
            else => if (r.valid) s[start..i] else replacement,
        };
        if (piece.len > limit -| out.items.len) return true;
        try out.appendSlice(a, piece);
    }
    return false;
}

pub fn safeCopy(a: Allocator, s: []const u8, limit: usize, multiline: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    _ = try appendSafe(&out, a, s, limit, multiline);
    return try out.toOwnedSlice(a);
}

fn previousScalar(s: []const u8, at: usize) usize {
    if (at == 0) return 0;
    var i = at - 1;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

pub fn previous(s: []const u8, at: usize) usize {
    const tail = previousScalar(s, at);
    if (at == 0 or s[tail] < 0x80) return tail;
    var i = if (std.mem.lastIndexOfScalar(u8, s[0..at], '\n')) |line| line + 1 else 0;
    while (i < at) {
        const after = next(s, i);
        if (after >= at) return i;
        i = after;
    }
    return tail;
}

pub fn next(s: []const u8, at: usize) usize {
    return if (at == s.len) at else at + glyph(s[at..]).len;
}

const Glyph = struct { len: usize, width: usize = 1 };

fn extend(c: u21) bool {
    return switch (c) {
        0x0300...0x036f, 0x1ab0...0x1aff, 0x1dc0...0x1dff, 0x20d0...0x20ff, 0xfe00...0xfe0f, 0xfe20...0xfe2f, 0x1f3fb...0x1f3ff, 0xe0020...0xe007f, 0xe0100...0xe01ef => true,
        else => false,
    };
}

fn regional(c: u21) bool {
    return c >= 0x1f1e6 and c <= 0x1f1ff;
}

fn cells(c: u21) usize {
    return switch (c) {
        0x1100...0x115f, 0x2329...0x232a, 0x2e80...0x303e, 0x3041...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6b, 0xff01...0xff60, 0xffe0...0xffe6, 0x16fe0...0x18dff, 0x1f200...0x1f265, 0x1f300...0x1faff, 0x20000...0x3fffd => 2,
        else => 1,
    };
}

/// Treat common combining marks, flags, and joined emoji as a single cursor
/// stop. The terminal ultimately decides glyph width and shaping.
fn glyph(s: []const u8) Glyph {
    if (s[0] == '\n' or (s[0] < 0x80 and (s.len == 1 or s[1] < 0x80))) return .{ .len = 1 };
    const base = decode(s);
    var out: Glyph = .{ .len = base.len, .width = cells(base.scalar) };
    if (regional(base.scalar) and out.len < s.len) {
        const r = decode(s[out.len..]);
        if (regional(r.scalar)) {
            out.len += r.len;
            out.width = 2;
        }
    }
    while (out.len < s.len and s[out.len] >= 0x80) {
        const r = decode(s[out.len..]);
        if (extend(r.scalar)) {
            out.len += r.len;
            if (r.scalar == 0x20e3 or (r.scalar == 0xfe0f and base.scalar >= 0x2300)) out.width = 2;
        } else if (r.scalar == 0x200d) {
            out.len += r.len;
            if (out.len == s.len or base.scalar < 0x2300) break;
            const joined = decode(s[out.len..]);
            if (joined.scalar < 0x2300 or extend(joined.scalar)) break;
            out.len += joined.len;
            out.width = 2;
        } else break;
    }
    if (out.len > 48 or extend(base.scalar) or base.scalar == 0x200d) out.width = 1;
    return out;
}

pub fn columns(s: []const u8) usize {
    var rest = s;
    var n: usize = 0;
    while (rest.len != 0) {
        const g = glyph(rest);
        rest = rest[g.len..];
        n += g.width;
    }
    return n;
}

/// End of the largest prefix that occupies at most `width` columns.
pub fn fit(s: []const u8, width: usize) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and s[i] != '\n') {
        const g = glyph(s[i..]);
        if (n + g.width > width) break;
        n += g.width;
        i += g.len;
    }
    return i;
}

pub const Row = struct {
    start: usize,
    end: usize,
    soft: bool,

    fn has(self: Row, at: usize) bool {
        return at >= self.start and (at < self.end or (at == self.end and !self.soft));
    }
};

pub const Rows = struct {
    s: []const u8,
    width: usize,
    at: usize = 0,
    done: bool = false,

    pub fn pop(self: *Rows) ?Row {
        if (self.done) return null;
        const start = self.at;
        const stop = start + fit(self.s[start..], @max(2, self.width));
        const soft = stop < self.s.len and self.s[stop] != '\n';
        self.done = stop == self.s.len;
        self.at = if (!self.done and !soft) stop + 1 else stop;
        return .{ .start = start, .end = stop, .soft = soft };
    }
};

pub const Position = struct { row: usize, col: usize };

pub const Editor = struct {
    text: std.ArrayList(u8) = .empty,
    at: usize = 0,
    desired_col: ?usize = null,

    pub fn deinit(self: *Editor, a: Allocator) void {
        self.text.deinit(a);
    }

    pub fn bytes(self: *const Editor) []const u8 {
        return self.text.items;
    }

    pub fn insert(self: *Editor, a: Allocator, s: []const u8) !bool {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(a);
        const clipped = try appendSafe(&clean, a, s, draft_limit -| self.bytes().len, true);
        try self.text.insertSlice(a, self.at, clean.items);
        self.at += clean.items.len;
        if (clean.items.len != 0 and self.at < self.bytes().len) {
            const start = previous(self.bytes(), self.at);
            self.at = @max(self.at, next(self.bytes(), start));
        }
        self.desired_col = null;
        return clipped;
    }

    pub fn truncate(self: *Editor, len: usize) void {
        self.text.items.len = len;
        self.move(len);
    }

    fn erase(self: *Editor, start: usize, stop: usize) void {
        const text = self.text.items;
        std.mem.copyForwards(u8, text[start..][0 .. text.len - stop], text[stop..]);
        self.text.items.len = text.len - (stop - start);
        self.move(start);
    }

    pub fn move(self: *Editor, at: usize) void {
        self.at = at;
        self.desired_col = null;
    }

    pub fn left(self: *Editor) void {
        self.move(previous(self.bytes(), self.at));
    }

    pub fn right(self: *Editor) void {
        self.move(next(self.bytes(), self.at));
    }

    pub fn home(self: *Editor) void {
        self.move(self.lineStart());
    }

    pub fn end(self: *Editor) void {
        self.move(std.mem.indexOfScalarPos(u8, self.bytes(), self.at, '\n') orelse self.bytes().len);
    }

    fn lineStart(self: *const Editor) usize {
        return if (std.mem.lastIndexOfScalar(u8, self.bytes()[0..self.at], '\n')) |i| i + 1 else 0;
    }

    pub fn backspace(self: *Editor) void {
        self.erase(previous(self.bytes(), self.at), self.at);
    }

    pub fn delete(self: *Editor) void {
        self.erase(self.at, next(self.bytes(), self.at));
    }

    pub fn deleteWord(self: *Editor) void {
        self.erase(self.wordStart(), self.at);
    }

    pub fn deleteLine(self: *Editor) void {
        self.erase(self.lineStart(), self.at);
    }

    const Word = enum { space, word, punctuation };

    fn wordClass(b: u8) Word {
        if (std.ascii.isWhitespace(b)) return .space;
        if (b >= 0x80 or std.ascii.isAlphanumeric(b) or b == '_') return .word;
        return .punctuation;
    }

    fn wordStart(self: *const Editor) usize {
        const s = self.bytes();
        var at = self.at;
        while (at > 0 and wordClass(s[previousScalar(s, at)]) == .space) at = previousScalar(s, at);
        if (at == 0) return 0;
        const class = wordClass(s[previousScalar(s, at)]);
        while (at > 0 and wordClass(s[previousScalar(s, at)]) == class) at = previousScalar(s, at);
        if (at == self.at or at == 0) return at;
        const start = previous(s, at);
        return if (next(s, start) > at) start else at;
    }

    pub fn wordLeft(self: *Editor) void {
        self.move(self.wordStart());
    }

    pub fn wordRight(self: *Editor) void {
        const s = self.bytes();
        var at = self.at;
        while (at < s.len and wordClass(s[at]) == .space) at = next(s, at);
        if (at < s.len) {
            const class = wordClass(s[at]);
            while (at < s.len and wordClass(s[at]) == class) at = next(s, at);
        }
        self.move(at);
    }

    pub fn position(self: *const Editor, width: usize) Position {
        var rows: Rows = .{ .s = self.bytes(), .width = width };
        var n: usize = 0;
        while (rows.pop()) |row| : (n += 1) {
            if (row.has(self.at)) return .{ .row = n, .col = columns(self.bytes()[row.start..self.at]) };
        }
        unreachable;
    }

    pub fn vertical(self: *Editor, width: usize, down: bool) void {
        const pos = self.position(width);
        if (!down and pos.row == 0) return;
        const target_row = if (down) pos.row + 1 else pos.row - 1;
        var rows: Rows = .{ .s = self.bytes(), .width = width };
        var n: usize = 0;
        while (rows.pop()) |row| : (n += 1) {
            if (n != target_row) continue;
            const col = self.desired_col orelse pos.col;
            const at = row.start + fit(self.bytes()[row.start..row.end], col);
            self.at = if (row.soft and at == row.end) previous(self.bytes(), at) else at;
            self.desired_col = col;
            return;
        }
    }
};

test "safe input normalizes line endings and never admits terminal controls" {
    var text: Editor = .{};
    defer text.deinit(std.testing.allocator);
    try std.testing.expect(!try text.insert(std.testing.allocator, "A\r\nB\rC\x1b\x07\u{009b}\u{202e}界"));
    try std.testing.expectEqualStrings("A\nB\nC界", text.bytes());
    text.left();
    text.delete();
    try std.testing.expectEqualStrings("A\nB\nC", text.bytes());
}

test "arrows and deletion keep combining marks and joined emoji together" {
    const a = std.testing.allocator;
    var editor: Editor = .{};
    defer editor.deinit(a);
    _ = try editor.insert(a, "e\u{0301}👩‍💻界");
    try std.testing.expectEqual(@as(usize, 5), columns(editor.bytes()));
    editor.left();
    editor.backspace();
    try std.testing.expectEqualStrings("e\u{0301}界", editor.bytes());
    editor.left();
    editor.delete();
    try std.testing.expectEqualStrings("界", editor.bytes());
}

test "vertical wrapped movement remembers column; delete line is logical" {
    var text: Editor = .{};
    defer text.deinit(std.testing.allocator);
    _ = try text.insert(std.testing.allocator, "12345\nx\n12345");
    text.left();
    text.vertical(10, false);
    try std.testing.expectEqual(@as(usize, 7), text.at);
    text.vertical(10, false);
    try std.testing.expectEqual(@as(usize, 4), text.at);
    text.vertical(3, true);
    try std.testing.expectEqual(@as(usize, 7), text.at);
    text.deleteLine();
    try std.testing.expectEqualStrings("12345\n\n12345", text.bytes());
}
