//! Which of a section's relocations are the ones to apply.
//!
//! An object written once lists each relocation once. One that a compiler
//! keeps up to date (`-fincremental`, Zig's own backend) may not: each time
//! it is written, its relocations are appended to those of every write
//! before, and the table sorted again by address (a stable sort, highest
//! address first). The entries of earlier writes are still there, and wrong:
//! their symbol numbers are those of an older symbol table, and some are for
//! code that has since moved, at places that now hold something else.
//!
//! So the table of the object linked last is kept (`History`). What a
//! section's table has at an address is then what it had there last time,
//! followed by this write's own entries: only those are given. Without the
//! table from before (the app started on an object written several times
//! already, or a write was missed), the newest entry at each address is
//! taken, which is the last; `Fresh.guessed` counts those, and the linker
//! then checks each against the instruction it is for.
const std = @import("std");
const object = @import("object.zig");

const Object = object.Object;
const Section = object.Section;
const Kind = object.Reloc.Kind;

/// One entry's size (`relocation_info`).
const entry = 8;

/// Each section's relocations as the object linked last had them, by the
/// section's name: a compiler may list its sections in another order the
/// next time.
pub const History = struct {
    tables: []Table = &.{},

    const Table = struct {
        /// The section's name, then its segment's.
        name: [32]u8,
        entries: []u8,
    };

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        for (h.tables) |t| gpa.free(t.entries);
        gpa.free(h.tables);
        h.* = .{};
    }

    /// Takes `obj`'s tables as what the next object goes on from.
    pub fn remember(h: *History, gpa: std.mem.Allocator, obj: Object) !void {
        const tables = try gpa.alloc(Table, obj.sections.len);
        var made: usize = 0;
        errdefer {
            for (tables[0..made]) |t| gpa.free(t.entries);
            gpa.free(tables);
        }
        for (obj.sections, tables) |*s, *t| {
            t.* = .{ .name = named(s), .entries = try gpa.dupe(u8, table(obj, s)) };
            made += 1;
        }
        h.deinit(gpa);
        h.tables = tables;
    }

    /// What the section `s` had, or nothing.
    pub fn of(h: *const History, s: *align(1) const Section) []const u8 {
        const name = named(s);
        for (h.tables) |t| {
            if (std.mem.eql(u8, &t.name, &name)) return t.entries;
        }
        return "";
    }

    fn named(s: *align(1) const Section) [32]u8 {
        return s.sectname ++ s.segname;
    }
};

/// A section's relocation table, as bytes.
pub fn table(obj: Object, s: *align(1) const Section) []const u8 {
    if (s.kind() == .skip or s.nreloc == 0) return "";
    return obj.bytes[s.reloff..][0 .. @as(usize, s.nreloc) * entry];
}

fn address(t: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, t[i * entry ..][0..4], .little);
}

/// Whether entry `i` only says something about the one after it.
fn prefix(t: []const u8, i: usize) bool {
    const kind: Kind = @fromBackingInt(@intCast(t[i * entry + 7] >> 4));
    return kind == .addend or kind == .subtractor;
}

/// Whether a table lists more than one relocation for one place: it holds
/// earlier writes' too.
pub fn accumulated(t: []const u8) bool {
    const n = t.len / entry;
    var i: usize = 0;
    while (i < n) {
        const a = address(t, i);
        var mains: usize = 0;
        while (i < n and address(t, i) == a) : (i += 1) {
            if (!prefix(t, i)) mains += 1;
        }
        if (mains > 1) return true;
    }
    return false;
}

/// The entries of `now` to apply, in order, by index.
pub const Fresh = struct {
    now: []const u8,
    /// The same section's table in the object linked before; empty when
    /// there was none, or `now` is not `accumulated`.
    before: []const u8 = "",
    i: usize = 0,
    /// The end of the run at one address being given.
    stop: usize = 0,
    j: usize = 0,
    /// Places where the newest of several entries was taken on trust.
    guessed: u32 = 0,

    pub fn init(obj: Object, s: *align(1) const Section, history: ?*const History) Fresh {
        const now = table(obj, s);
        const h = history orelse return .{ .now = now };
        return .{ .now = now, .before = if (accumulated(now)) h.of(s) else "" };
    }

    pub fn next(f: *Fresh) ?usize {
        const n = f.now.len / entry;
        const m = f.before.len / entry;
        while (true) {
            if (f.i < f.stop) {
                defer f.i += 1;
                return f.i;
            }
            if (f.stop >= n) return null;
            const first = f.stop;
            const a = address(f.now, first);
            var last = first + 1;
            while (last < n and address(f.now, last) == a) last += 1;
            // What the table had here before comes first, as it was.
            while (f.j < m and address(f.before, f.j) > a) f.j += 1;
            var old = f.j;
            while (old < m and address(f.before, old) == a) old += 1;
            const had = old - f.j;
            const known = had <= last - first and std.mem.eql(u8, f.before[f.j * entry .. old * entry], f.now[first * entry ..][0 .. had * entry]);
            f.j = old;
            var from = if (known) first + had else first;
            // Still several: the newest is the last, with what leads it in.
            var mains: usize = 0;
            var newest = from;
            for (from..last) |k| {
                if (prefix(f.now, k)) continue;
                mains += 1;
                newest = k;
            }
            if (mains > 1) {
                f.guessed += 1;
                from = if (newest > from and prefix(f.now, newest - 1)) newest - 1 else newest;
            }
            f.i = from;
            f.stop = last;
        }
    }
};

/// How many places in `obj` have several relocations that the tables in
/// `history` do not tell apart.
pub fn guesses(obj: Object, history: ?*const History) u32 {
    var total: u32 = 0;
    for (obj.sections) |*s| {
        const k = s.kind();
        if (k == .skip or k == .zero) continue;
        var f: Fresh = .init(obj, s, history);
        while (f.next()) |_| {}
        total += f.guessed;
    }
    return total;
}

fn put(buf: []u8, i: usize, addr: u32, symbol: u24, kind: Kind) void {
    std.mem.writeInt(u32, buf[i * entry ..][0..4], addr, .little);
    std.mem.writeInt(u32, buf[i * entry + 4 ..][0..4], @as(u32, symbol) | (@as(u32, 1) << 27) | (@as(u32, @backingInt(kind)) << 28), .little);
}

fn collect(f: *Fresh, out: []usize) []usize {
    var n: usize = 0;
    while (f.next()) |i| : (n += 1) out[n] = i;
    return out[0..n];
}

test "a table written once is given whole" {
    var t: [4 * entry]u8 = undefined;
    put(&t, 0, 0x40, 3, .addend);
    put(&t, 1, 0x40, 7, .pageoff12);
    put(&t, 2, 0x3c, 7, .page21);
    put(&t, 3, 0x10, 9, .branch26);
    try std.testing.expect(!accumulated(&t));
    var out: [8]usize = undefined;
    var f: Fresh = .{ .now = &t };
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, collect(&f, &out));
    try std.testing.expectEqual(0, f.guessed);
}

test "what the table had before is left out" {
    // Before: a call at 0x40 and one at 0x20, and code at 0x30 that has moved.
    var before: [3 * entry]u8 = undefined;
    put(&before, 0, 0x40, 5, .branch26);
    put(&before, 1, 0x30, 5, .page21);
    put(&before, 2, 0x20, 6, .branch26);
    // Now: the same call at 0x40 by a new symbol number, the one at 0x20 as
    // it was, nothing at 0x30, and a new one at 0x50 with an addend.
    var now: [7 * entry]u8 = undefined;
    put(&now, 0, 0x50, 1, .addend);
    put(&now, 1, 0x50, 8, .pageoff12);
    put(&now, 2, 0x40, 5, .branch26);
    put(&now, 3, 0x40, 9, .branch26);
    put(&now, 4, 0x30, 5, .page21);
    put(&now, 5, 0x20, 6, .branch26);
    put(&now, 6, 0x20, 6, .branch26);
    try std.testing.expect(accumulated(&now));
    var out: [8]usize = undefined;
    var f: Fresh = .{ .now = &now, .before = &before };
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 6 }, collect(&f, &out));
    try std.testing.expectEqual(0, f.guessed);
}

test "without the table from before, the newest at each place" {
    var now: [6 * entry]u8 = undefined;
    put(&now, 0, 0x40, 2, .addend);
    put(&now, 1, 0x40, 5, .pageoff12);
    put(&now, 2, 0x40, 9, .pageoff12);
    put(&now, 3, 0x20, 6, .branch26);
    put(&now, 4, 0x20, 4, .addend);
    put(&now, 5, 0x20, 6, .branch26);
    var out: [8]usize = undefined;
    var f: Fresh = .{ .now = &now };
    try std.testing.expectEqualSlices(usize, &.{ 2, 4, 5 }, collect(&f, &out));
    try std.testing.expectEqual(2, f.guessed);
}
