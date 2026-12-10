//! A text field's undo history (Vim's u and ^R, Emacs's C-_ and C-/):
//! snapshots of the text and caret, the last `depth` of them. A run of
//! typing is one step, as both editors have it (in Vim, one insert
//! session, with the command that began it); text the app sets between
//! events is a step of its own, so undo never loses it silently.
const std = @import("std");

pub const depth = 12;
// Keep at most 12 complete snapshots of up to 64 KiB per edited field.
const max_snapshot_bytes = 64 * 1024;

const Snap = struct {
    bytes: []u8 = &.{},
    caret: usize = 0,

    pub fn text(s: *const Snap) []const u8 {
        return s.bytes;
    }

    fn set(s: *Snap, gpa: std.mem.Allocator, bytes: []const u8, caret: usize) !void {
        s.bytes = try gpa.realloc(s.bytes, bytes.len);
        @memcpy(s.bytes, bytes);
        s.caret = @min(caret, bytes.len);
    }

    fn deinit(s: *Snap, gpa: std.mem.Allocator) void {
        gpa.free(s.bytes);
        s.* = .{};
    }
};

pub const History = struct {
    snaps: [depth]Snap = @splat(.{}),
    /// The ring's oldest state, how many there are, and which is current
    /// (counted from the oldest).
    first: usize = 0,
    count: usize = 0,
    at: usize = 0,
    /// The last change was typing: more typing joins it.
    group: bool = false,
    /// Undo or redo ran in this event: nothing to record after it.
    restored: bool = false,

    fn slot(h: *History, i: usize) *Snap {
        return &h.snaps[(h.first + i) % depth];
    }

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        h.discardAfter(gpa, 0);
        h.* = .{};
    }

    fn discardAfter(h: *History, gpa: std.mem.Allocator, keep: usize) void {
        while (h.count > keep) {
            h.count -= 1;
            h.slot(h.count).deinit(gpa);
        }
    }

    /// A new state after the current one. Discard redo and evict the oldest
    /// state when full. A gap in recorded edits invalidates the history.
    fn push(h: *History, gpa: std.mem.Allocator, text: []const u8, caret: usize) void {
        if (text.len > max_snapshot_bytes) return h.deinit(gpa);
        if (h.count > 0) h.discardAfter(gpa, h.at + 1);
        if (h.count == depth) {
            h.slot(0).deinit(gpa);
            h.first = (h.first + 1) % depth;
            h.count -= 1;
        }
        h.slot(h.count).set(gpa, text, caret) catch return h.deinit(gpa);
        h.at = h.count;
        h.count += 1;
    }

    /// Before an event: the text as it is now is a state (the first, or one
    /// the app set since).
    pub fn begin(h: *History, gpa: std.mem.Allocator, text: []const u8, caret: usize) void {
        h.restored = false;
        if (h.count == 0 or !std.mem.eql(u8, h.slot(h.at).text(), text)) {
            h.push(gpa, text, caret);
            h.group = false;
        }
    }

    /// After an event: records the change, joining a run of typing.
    pub fn commit(h: *History, gpa: std.mem.Allocator, text: []const u8, caret: usize, changed: bool, typing: bool) void {
        if (h.restored) return;
        if (!changed) {
            if (h.count > 0 and caret != h.slot(h.at).caret) h.group = false;
            return;
        }
        if (h.count == 0 or std.mem.eql(u8, h.slot(h.at).text(), text)) return;
        if (text.len > max_snapshot_bytes) return h.deinit(gpa);
        if (typing and h.group and h.at > 0) {
            h.slot(h.at).set(gpa, text, caret) catch return h.deinit(gpa);
        } else h.push(gpa, text, caret);
        h.group = h.count != 0 and typing;
    }

    /// The next typing joins the change just made (Vim's c, s, o: one step).
    pub fn join(h: *History) void {
        h.group = true;
    }

    /// The state before the current one, or null at the oldest.
    pub fn undo(h: *History) ?*const Snap {
        if (h.count == 0 or h.at == 0) return null;
        h.at -= 1;
        h.group = false;
        h.restored = true;
        return h.slot(h.at);
    }

    pub fn redo(h: *History) ?*const Snap {
        if (h.at + 1 >= h.count) return null;
        h.at += 1;
        h.group = false;
        h.restored = true;
        return h.slot(h.at);
    }
};

test "typing is one step; undo and redo walk the states; a new change drops redo" {
    const gpa = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(gpa);
    h.begin(gpa, "", 0);
    h.commit(gpa, "a", 1, true, true);
    h.begin(gpa, "a", 1);
    h.commit(gpa, "ab", 2, true, true);
    h.begin(gpa, "ab", 2);
    h.commit(gpa, "", 0, true, false); // a kill
    try std.testing.expectEqualStrings("ab", h.undo().?.text());
    try std.testing.expectEqualStrings("", h.undo().?.text());
    try std.testing.expect(h.undo() == null);
    try std.testing.expectEqualStrings("ab", h.redo().?.text());
    h.begin(gpa, "ab", 2);
    h.commit(gpa, "abc", 3, true, true);
    try std.testing.expect(h.redo() == null);
    // Text the app set is a state of its own.
    h.begin(gpa, "ls -la", 6);
    try std.testing.expectEqualStrings("abc", h.undo().?.text());
}

test "the oldest states go when it is full" {
    const gpa = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(gpa);
    var buf: [4]u8 = undefined;
    h.begin(gpa, "", 0);
    for (0..depth + 5) |i| {
        const t = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        h.commit(gpa, t, t.len, true, false);
        h.begin(gpa, t, t.len);
    }
    var n: usize = 0;
    while (h.undo() != null) n += 1;
    try std.testing.expectEqual(@as(usize, depth - 1), n);
}

test "long UTF-8 edits retain complete states for undo and redo" {
    const gpa = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(gpa);
    const units: [600][2]u8 = @splat(.{ 0xc3, 0xa9 });
    const original = std.mem.asBytes(&units);
    const edited = original.* ++ .{'x'};
    h.begin(gpa, original, original.len);
    h.commit(gpa, &edited, edited.len, true, true);
    const before = h.undo() orelse return error.MissingUndo;
    try std.testing.expectEqualStrings(original, before.text());
    try std.testing.expectEqual(original.len, before.caret);
    const after = h.redo() orelse return error.MissingRedo;
    try std.testing.expectEqualStrings(&edited, after.text());
    try std.testing.expectEqual(edited.len, after.caret);
}
