//! Misspellings for focused text: a sorted, bounded list of UTF-8 ranges
//! that fields, custom editors, screen readers and squiggles share.
//!
//! Built-in fields fill the list from `Context.spell_check` (a test hook)
//! or from `Context.spellings` (a host's last check, tagged by element and
//! text), when their `spelling` option asks. Custom editors publish their
//! own on `FocusedText.misspellings`, or call `attach`.
const std = @import("std");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const lines = @import("textfield_lines.zig");
const text_services = @import("text_services.zig");
const text_selection = @import("text_selection.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;

pub const ByteRange = text_services.ByteRange;
pub const max_matches: usize = 32;
/// The most text a host checks after a change (`scanWindow`).
pub const max_scan: usize = 16 * 1024;

pub const Checker = struct {
    ctx: ?*anyopaque = null,
    check: ?*const fn (?*anyopaque, []const u8, []ByteRange) usize = null,
};

pub const Cache = struct {
    id: u64 = 0,
    hash: u64 = 0,
    len: usize = 0,
    ranges: [max_matches]ByteRange = undefined,
    /// The hash of each range's word, to find it again after an edit.
    words: [max_matches]u64 = undefined,
    count: usize = 0,
    set: bool = false,

    pub fn has(self: *const Cache, id: u64, text: []const u8) bool {
        return self.set and self.id == id and self.hash == hashOf(text);
    }

    pub fn get(self: *const Cache, id: u64, text: []const u8) []const ByteRange {
        if (!self.has(id, text)) return &.{};
        return self.ranges[0..self.count];
    }

    pub fn put(self: *Cache, id: u64, text: []const u8, src: []const ByteRange) void {
        self.id = id;
        self.hash = hashOf(text);
        self.len = text.len;
        self.set = true;
        const n = @min(src.len, max_matches);
        for (src[0..n], self.ranges[0..n], self.words[0..n]) |r, *dst, *word| {
            dst.* = r.clampIn(text);
            word.* = hashOf(text[dst.start..dst.end]);
        }
        self.count = n;
    }

    /// The ranges as they are in `text`, into `out`: those checked, or after
    /// an edit the words it left alone, where they are now, so squiggles
    /// stay while a person types and the host has yet to check again.
    pub fn carry(self: *const Cache, id: u64, text: []const u8, out: *[max_matches]ByteRange) usize {
        if (!self.set or self.id != id) return 0;
        if (self.has(id, text)) {
            @memcpy(out[0..self.count], self.ranges[0..self.count]);
            return self.count;
        }
        var n: usize = 0;
        for (self.ranges[0..self.count], self.words[0..self.count]) |r, word| {
            // Before the edit a word is where it was; after it, as far from the end.
            const moved: ByteRange = .{ .start = (r.start + text.len) -| self.len, .end = (r.end + text.len) -| self.len };
            const at = if (isWord(text, r, word)) r else if (isWord(text, moved, word)) moved else continue;
            out[n] = at;
            n += 1;
        }
        return n;
    }

    pub fn clear(self: *Cache) void {
        self.* = .{};
    }
};

/// Whether `r` is the whole word of this hash, not a part of a longer one.
fn isWord(text: []const u8, r: ByteRange, word: u64) bool {
    if (r.len() == 0 or !r.validIn(text) or hashOf(text[r.start..r.end]) != word) return false;
    return !(r.start > 0 and letter(text[r.start - 1])) and !(r.end < text.len and letter(text[r.end]));
}

fn letter(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '\'' or b >= 0x80;
}

/// What a host checks of `text` after a change: all of it, or of a long
/// text the `max_scan` bytes around the caret, cut between words.
pub fn scanWindow(text: []const u8, caret: usize) ByteRange {
    if (text.len <= max_scan) return .{ .start = 0, .end = text.len };
    const from = @min(@min(caret, text.len) -| max_scan / 2, text.len - max_scan);
    const to = from + max_scan;
    const start = if (from == 0) 0 else for (text[from..to], from..) |b, i| {
        if (std.ascii.isWhitespace(b)) break i + 1;
    } else utf8.floorBoundary(text, from);
    var end = to;
    if (to < text.len) {
        while (end > start and !std.ascii.isWhitespace(text[end - 1])) end -= 1;
        if (end == start) end = @max(start, utf8.floorBoundary(text, to));
    }
    return .{ .start = start, .end = end };
}

pub const Presence = enum { none, all, mixed };

/// A checker that marks each listed word misspelled wherever it appears as
/// a whole word in the text. `words` must outlive the checker.
pub fn wordList(words: *const []const []const u8) Checker {
    return .{ .ctx = @ptrCast(@constCast(words)), .check = checkWordList };
}

pub fn checkWordList(ctx: ?*anyopaque, text: []const u8, out: []ByteRange) usize {
    const words: *const []const []const u8 = @ptrCast(@alignCast(ctx.?));
    return collectWordList(words.*, text, out);
}

/// Collects whole-word occurrences of `words` in `text`, sorted, overlapping
/// merged, at most `out.len`.
pub fn collectWordList(words: []const []const u8, text: []const u8, out: []ByteRange) usize {
    if (words.len == 0 or text.len == 0 or out.len == 0) return 0;
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len and n < out.len) {
        const r = text_selection.wordRange(text, at);
        const word = text[r[0]..r[1]];
        if (listed(words, word)) {
            out[n] = .{ .start = r[0], .end = r[1] };
            n += 1;
        }
        at = if (r[1] > at) r[1] else at + utf8.seqLen(text[at]);
    }
    return n;
}

/// Copies valid, sorted, non-overlapping ranges into the frame's memory.
pub fn normalize(c: *Context, text: []const u8, src: []const ByteRange) []const ByteRange {
    var tmp: [max_matches]ByteRange = undefined;
    const n = pack(text, src, &tmp);
    if (n == 0) return &.{};
    const out = c.alloc().alloc(ByteRange, n) catch return &.{};
    @memcpy(out, tmp[0..n]);
    return out;
}

pub fn pack(text: []const u8, src: []const ByteRange, out: []ByteRange) usize {
    var tmp: [max_matches]ByteRange = undefined;
    var n: usize = 0;
    for (src) |r| {
        const c = r.clampIn(text);
        if (c.len() == 0 or !c.validIn(text) or n >= tmp.len) continue;
        tmp[n] = c;
        n += 1;
    }
    if (n == 0 or out.len == 0) return 0;
    std.mem.sort(ByteRange, tmp[0..n], {}, lessStart);
    var w: usize = 0;
    for (tmp[0..n]) |r| {
        if (w == 0 or r.start > tmp[w - 1].end) {
            tmp[w] = r;
            w += 1;
        } else if (r.end > tmp[w - 1].end) {
            tmp[w - 1].end = r.end;
        }
    }
    const m = @min(w, out.len);
    @memcpy(out[0..m], tmp[0..m]);
    return m;
}

/// Ranges for the focused field: the test hook if set, else the host's
/// last check, less the words edited since. Empty for password or spelling-off.
pub fn forField(c: *Context, id: u64, text: []const u8, allow: bool) []const ByteRange {
    if (!allow or text.len == 0) return &.{};
    if (c.spell_check.check) |check| {
        var buf: [max_matches]ByteRange = undefined;
        const n = check(c.spell_check.ctx, text, &buf);
        const out = normalize(c, text, buf[0..n]);
        c.spellings.put(id, text, out);
        return out;
    }
    var buf: [max_matches]ByteRange = undefined;
    return normalize(c, text, buf[0..c.spellings.carry(id, text, &buf)]);
}

/// A custom editor's misspellings, each frame it is focused: asks the host
/// to check its text (`mark_spelling`) and fills `f.misspellings` from the
/// hook or the host's last check, unless the editor already published its
/// own, or spelling is excluded.
pub fn attach(c: *Context, f: *ctx_mod.FocusedText) void {
    if (f.misspellings.len > 0) return;
    if (text_services.isPassword(f.*, c.focused_password)) return;
    if (!f.services.capabilities.allowsSpelling()) return;
    f.services.capabilities.mark_spelling = true;
    f.misspellings = forField(c, f.id, f.text, true);
}

/// A host's check of the focused text `f`, kept for the next frame, which
/// is asked for when it would draw other squiggles than this one did.
pub fn checked(c: *Context, f: ctx_mod.FocusedText, found: []const ByteRange) void {
    c.spellings.put(f.id, f.text, found);
    var buf: [max_matches]ByteRange = undefined;
    const now = buf[0..pack(f.text, found, &buf)];
    const same = now.len == f.misspellings.len and for (now, f.misspellings) |a, b| {
        if (a.start != b.start or a.end != b.end) break false;
    } else true;
    if (!same) c.frameIn(0);
}

/// The focused text's misspellings for a host to hand on: none of a password's.
pub fn published(c: *const Context) []const ByteRange {
    const f = c.focused_text orelse return &.{};
    return if (text_services.isPassword(f, c.focused_password)) &.{} else f.misspellings;
}

pub fn presence(miss: []const ByteRange, range: ByteRange) Presence {
    const lo = @min(range.start, range.end);
    const hi = @max(range.start, range.end);
    if (hi < lo) return .none;
    if (hi == lo) {
        for (miss) |m| if (m.start <= lo and lo < m.end) return .all;
        return .none;
    }
    var covered: usize = 0;
    var any = false;
    for (miss) |m| {
        const a = @max(lo, m.start);
        const b = @min(hi, m.end);
        if (b <= a) continue;
        any = true;
        covered += b - a;
    }
    if (!any) return .none;
    if (covered >= hi - lo) return .all;
    return .mixed;
}

pub fn nextAfter(miss: []const ByteRange, from: usize) ?ByteRange {
    for (miss) |m| if (m.start >= from) return m;
    return null;
}

/// Wavy underlines for misspellings on a single laid-out line of `shown`.
pub fn underlineShown(c: *Context, shown: []const u8, style: types.TextStyle, scroll_x: f32, y: f32, miss: []const ByteRange) void {
    for (miss) |r| underlineRange(c, shown, style, .{ .start = 0, .end = shown.len, .stop = shown.len }, r, scroll_x, y);
}

pub fn underlineRange(c: *Context, s: []const u8, style: types.TextStyle, line: lines.Line, r: ByteRange, scroll_x: f32, y: f32) void {
    var spans = lines.ranges(c, s, style, line, r.start, @min(r.end, line.end), 0);
    defer spans.deinit();
    while (spans.next()) |pair| wave(c, pair[0] - scroll_x, pair[1] - scroll_x, y);
}

/// A wavy underline in `theme.danger` for each misspelling on one line.
pub fn wave(c: *Context, x0: f32, x1: f32, y: f32) void {
    if (x1 <= x0) return;
    const color = c.theme.danger;
    var x = x0;
    var up = true;
    while (x < x1) {
        const w = @min(3, x1 - x);
        const dy: f32 = if (up) 0 else 1.5;
        _ = c.leaf(.{
            .absolute = true,
            .width = .{ .px = w },
            .height = .{ .px = 1.2 },
            .background = color,
            .offset = .{ .x = x, .y = y + dy },
        }, .none, null);
        x += w;
        up = !up;
    }
}

fn listed(words: []const []const u8, word: []const u8) bool {
    for (words) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn lessStart(_: void, a: ByteRange, b: ByteRange) bool {
    return a.start < b.start;
}

fn hashOf(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

test {
    _ = @import("tests_text_spell.zig");
}
