//! An object cut into the pieces a linker moves: each function, constant
//! and variable runs from its symbol to the next one in its section.
//!
//! Each function and constant gets a fingerprint of what it is: its bytes,
//! and every reference in it by what it refers to, never by where that is.
//! Two objects' pieces with the same identity and fingerprint are the same
//! code, so a reload loads only those that differ (`reloader.zig`).
//!
//! A piece is known by its name. Zig names anonymous constants (string
//! literals, embedded files) and the instances of generic functions by a
//! number that another compilation of the same code gives to something
//! else (`madeUp`), so those, and a name pieces that differ share, are known by
//! their fingerprint instead.
const std = @import("std");
const builtin = @import("builtin");
const object = @import("object.zig");
const fresh = @import("fresh.zig");

const Object = object.Object;
const Section = object.Section;

pub const none = std.math.maxInt(u32);

pub const Atom = struct {
    /// Its section, by index.
    sect: u32,
    /// Where it is in the object.
    start: u64,
    size: u64,
    /// The symbol named for it, or `none` for bytes before a section's first.
    sym: u32,
    kind: Section.Kind,
    /// Known by its fingerprint, not its name.
    anonymous: bool = false,
    /// Reached from the program's roots (`Atoms.reach`): not an earlier
    /// version an object kept up to date still lists, nor what only that used.
    live: bool = false,
    /// Its relocations: `Atoms.relocs[first..][0..count]`.
    first: u32 = 0,
    count: u32 = 0,
    /// Its fingerprint and its identity, once `fingerprint` has run. A
    /// variable's fingerprint is 0: what it holds is the program's.
    hash: u64 = 0,
    key: u64 = 0,

    /// Code or a constant: what a reload may load again.
    pub fn loadable(a: *const Atom) bool {
        return a.kind == .code or a.kind == .constant;
    }
};

/// A relocation the linker applies, by its index in its section's table.
pub const Rel = struct {
    index: u32,
    /// From the section's start.
    offset: u32,
};

pub const Atoms = struct {
    /// By section, then address.
    list: []Atom,
    /// The atom each symbol starts, or `none`.
    of_sym: []u32,
    relocs: []Rel,
    /// Each section's atoms: `list[sect_first[i]..sect_first[i + 1]]`.
    sect_first: []u32,
    /// Places where relocations of earlier writes were told apart by guess.
    guessed: u32 = 0,

    /// Cuts `obj` up: its code, constants and variables.
    pub fn split(arena: std.mem.Allocator, obj: Object, history: ?*const fresh.History) !Atoms {
        const nsyms = obj.symbols.len;
        var list: std.ArrayList(Atom) = .empty;
        const of_sym = try arena.alloc(u32, nsyms);
        @memset(of_sym, none);
        const sect_first = try arena.alloc(u32, obj.sections.len + 1);

        // Each section's symbols by address.
        var order: std.ArrayList(u32) = .empty;
        for (obj.symbols, 0..) |n, i| {
            if (n.type() != .section or n.sect == 0 or n.sect > obj.sections.len) continue;
            if (!piecewise(obj.sections[n.sect - 1].kind())) continue;
            try order.append(arena, @intCast(i));
        }
        const By = struct {
            obj: Object,
            fn less(c: @This(), a: u32, b: u32) bool {
                const x = c.obj.symbols[a];
                const y = c.obj.symbols[b];
                if (x.sect != y.sect) return x.sect < y.sect;
                if (x.value != y.value) return x.value < y.value;
                // At one address: an external symbol names the atom, then one
                // the compiler did not make up, then the shortest.
                if (x.external() != y.external()) return x.external();
                const nx = c.obj.symbolName(x);
                const ny = c.obj.symbolName(y);
                if (madeUp(nx) != madeUp(ny)) return !madeUp(nx);
                if (nx.len != ny.len) return nx.len < ny.len;
                return std.mem.order(u8, nx, ny) == .lt;
            }
        };
        std.mem.sort(u32, order.items, By{ .obj = obj }, By.less);

        var k: usize = 0;
        for (obj.sections, 0..) |*s, si| {
            sect_first[si] = @intCast(list.items.len);
            const kind = s.kind();
            if (!piecewise(kind)) {
                while (k < order.items.len and obj.symbols[order.items[k]].sect == si + 1) k += 1;
                continue;
            }
            const end = s.addr + s.size;
            while (k < order.items.len and obj.symbols[order.items[k]].sect == si + 1) {
                const value = obj.symbols[order.items[k]].value;
                if (value < s.addr or value >= end) {
                    k += 1;
                    continue;
                }
                // Bytes before the section's first symbol: unnamed.
                if (list.items.len == sect_first[si] and value > s.addr) {
                    try list.append(arena, .{ .sect = @intCast(si), .start = s.addr, .size = 0, .sym = none, .kind = kind, .anonymous = true });
                }
                const atom: u32 = @intCast(list.items.len);
                try list.append(arena, .{ .sect = @intCast(si), .start = value, .size = 0, .sym = order.items[k], .kind = kind });
                // Every symbol at this address starts it.
                while (k < order.items.len and obj.symbols[order.items[k]].sect == si + 1 and obj.symbols[order.items[k]].value == value) : (k += 1) {
                    of_sym[order.items[k]] = atom;
                }
            }
            if (list.items.len == sect_first[si] and s.size != 0) {
                try list.append(arena, .{ .sect = @intCast(si), .start = s.addr, .size = 0, .sym = none, .kind = kind, .anonymous = true });
            }
            // Each runs to the next.
            const atoms = list.items[sect_first[si]..];
            for (atoms, 0..) |*a, j| {
                const next = if (j + 1 < atoms.len) atoms[j + 1].start else end;
                a.size = next - a.start;
            }
        }
        sect_first[obj.sections.len] = @intCast(list.items.len);

        // Each atom's relocations, in the order the linker applies them.
        var rels: std.ArrayList(Rel) = .empty;
        var guessed: u32 = 0;
        for (obj.sections, 0..) |*s, si| {
            if (!piecewise(s.kind()) or s.kind() == .zero or s.nreloc == 0) continue;
            const atoms = list.items[sect_first[si]..sect_first[si + 1]];
            if (atoms.len == 0) continue;
            const bucket = try arena.alloc(std.ArrayList(Rel), atoms.len);
            @memset(bucket, .empty);
            var f: fresh.Fresh = .init(obj, s, history);
            while (f.next()) |i| {
                const r = obj.reloc(s, i);
                if (r.offset >= s.size) continue;
                const a = find(atoms, s.addr + r.offset) orelse continue;
                try bucket[a].append(arena, .{ .index = @intCast(i), .offset = r.offset });
            }
            guessed += f.guessed;
            for (atoms, bucket) |*a, b| {
                a.first = @intCast(rels.items.len);
                a.count = @intCast(b.items.len);
                try rels.appendSlice(arena, b.items);
            }
        }

        var atoms: Atoms = .{ .list = list.items, .of_sym = of_sym, .relocs = rels.items, .sect_first = sect_first, .guessed = guessed };
        try atoms.fingerprint(arena, obj);
        return atoms;
    }

    /// The atom of section `sect` that `addr` (an address in the object) is in.
    pub fn at(atoms: *const Atoms, sect: u32, addr: u64) ?u32 {
        if (sect >= atoms.sect_first.len - 1) return null;
        const list = atoms.list[atoms.sect_first[sect]..atoms.sect_first[sect + 1]];
        const i = find(list, addr) orelse return null;
        return atoms.sect_first[sect] + i;
    }

    pub fn relocsOf(atoms: *const Atoms, a: *const Atom) []const Rel {
        return atoms.relocs[a.first..][0..a.count];
    }

    pub fn name(atoms: *const Atoms, obj: Object, a: *const Atom) []const u8 {
        _ = atoms;
        return if (a.sym == none) "" else obj.symbolName(obj.symbols[a.sym]);
    }

    /// An atom's bytes in the object; none for zeros.
    pub fn bytes(atoms: *const Atoms, obj: Object, a: *const Atom) []const u8 {
        _ = atoms;
        if (a.kind == .zero) return "";
        const s = &obj.sections[a.sect];
        return obj.contents(s)[a.start - s.addr ..][0..a.size];
    }

    /// What a relocation of atom `from` refers to: an atom, and how far
    /// into it. Null for what is not one (a library's symbol, an absolute).
    pub fn target(atoms: *const Atoms, obj: Object, from: *const Atom, rel: Rel) ?Target {
        const s = &obj.sections[from.sect];
        const r = obj.reloc(s, rel.index);
        if (r.external) {
            if (r.symbol >= obj.symbols.len) return null;
            const a = atoms.of_sym[r.symbol];
            return if (a == none) null else .{ .atom = a, .delta = 0 };
        }
        if (r.kind != .unsigned or r.symbol == 0 or r.symbol > obj.sections.len or r.length < 2) return null;
        const there = placeIn(obj, s, rel.offset, r.length) orelse return null;
        const a = atoms.at(r.symbol - 1, there) orelse return null;
        return .{ .atom = a, .delta = there - atoms.list[a].start };
    }

    /// For each atom, the atoms that refer to it.
    pub fn referrers(atoms: *const Atoms, arena: std.mem.Allocator, obj: Object) !Referrers {
        const n = atoms.list.len;
        const counts = try arena.alloc(u32, n + 1);
        @memset(counts, 0);
        for (atoms.list, 0..) |*a, ai| for (atoms.relocsOf(a)) |rel| {
            const t = atoms.target(obj, a, rel) orelse continue;
            if (t.atom != ai) counts[t.atom + 1] += 1;
        };
        for (1..n + 1) |i| counts[i] += counts[i - 1];
        const list = try arena.alloc(u32, counts[n]);
        const fill = try arena.dupe(u32, counts[0..n]);
        for (atoms.list, 0..) |*a, ai| for (atoms.relocsOf(a)) |rel| {
            const t = atoms.target(obj, a, rel) orelse continue;
            if (t.atom == ai) continue;
            list[fill[t.atom]] = @intCast(ai);
            fill[t.atom] += 1;
        };
        return .{ .start = counts, .list = list };
    }

    /// Marks what the program reaches: from every variable, every exported
    /// symbol and the last of each name the compiler did not make up (an
    /// object kept up to date lists a function's newest version after its
    /// earlier ones), all they refer to.
    fn reach(atoms: *Atoms, arena: std.mem.Allocator, obj: Object) !void {
        var last: Names(u32) = .empty;
        for (atoms.list) |*a| {
            if (a.sym == none or !a.loadable()) continue;
            const n = obj.symbolName(obj.symbols[a.sym]);
            if (madeUp(n)) continue;
            const entry = try last.getOrPut(arena, n);
            if (!entry.found_existing or a.sym > entry.value_ptr.*) entry.value_ptr.* = a.sym;
        }
        var work: std.ArrayList(u32) = .empty;
        for (atoms.list, 0..) |*a, i| {
            const root = !a.loadable() or (a.sym != none and (obj.symbols[a.sym].external() or last.get(obj.symbolName(obj.symbols[a.sym])) == a.sym));
            if (!root) continue;
            a.live = true;
            try work.append(arena, @intCast(i));
        }
        while (work.pop()) |i| {
            const a = &atoms.list[i];
            for (atoms.relocsOf(a)) |rel| {
                const t = atoms.target(obj, a, rel) orelse continue;
                if (atoms.list[t.atom].live) continue;
                atoms.list[t.atom].live = true;
                try work.append(arena, t.atom);
            }
        }
    }

    /// Every atom's fingerprint and identity.
    fn fingerprint(atoms: *Atoms, arena: std.mem.Allocator, obj: Object) !void {
        // A name is an identity unless the compiler made it up, or atoms
        // of it that the program reaches differ (instances of a generic
        // with the same name). The copies of a function an object kept up
        // to date lists, the same but for where they are, share the name.
        try atoms.reach(arena, obj);
        var seen: Names(u32) = .empty;
        var ambiguous: Names(void) = .empty;
        for (atoms.list, 0..) |*a, i| {
            if (a.sym == none or !a.loadable()) continue;
            const n = obj.symbolName(obj.symbols[a.sym]);
            if (madeUp(n)) {
                a.anonymous = true;
                continue;
            }
            if (!a.live) continue;
            const entry = try seen.getOrPut(arena, n);
            if (!entry.found_existing) {
                entry.value_ptr.* = @intCast(i);
                continue;
            }
            const x = atoms.bytes(obj, &atoms.list[entry.value_ptr.*]);
            const y = atoms.bytes(obj, a);
            if (!std.mem.eql(u8, x[0..significant(x, a.kind)], y[0..significant(y, a.kind)])) try ambiguous.put(arena, n, {});
        }
        for (atoms.list) |*a| {
            if (a.sym == none or a.anonymous or !a.loadable()) continue;
            if (ambiguous.contains(obj.symbolName(obj.symbols[a.sym]))) a.anonymous = true;
        }
        const state = try arena.alloc(u8, atoms.list.len);
        @memset(state, 0);
        const names = try arena.alloc(u64, obj.symbols.len);
        @memset(names, 0);
        var ctx: Ctx = .{ .atoms = atoms, .obj = obj, .state = state, .names = names };
        // Only what the program reaches: an earlier version is never loaded.
        for (atoms.list, 0..) |*a, i| {
            if (a.live or !a.loadable()) ctx.hashOf(@intCast(i), 0);
        }
    }

    const Ctx = struct {
        atoms: *Atoms,
        obj: Object,
        /// 0 not yet, 1 under way, 2 done.
        state: []u8,
        /// Each symbol's name, hashed once.
        names: []u64,

        fn symbolHash(c: *Ctx, sym: u32) u64 {
            if (c.names[sym] == 0) c.names[sym] = nameHash(2, c.obj.symbolName(c.obj.symbols[sym])) | 1;
            return c.names[sym];
        }

        /// How deep anonymous constants that point at others are followed
        /// before one is known by its name instead.
        const depth_limit = 64;

        fn hashOf(c: *Ctx, i: u32, depth: u32) void {
            if (c.state[i] != 0) return;
            c.state[i] = 1;
            defer c.state[i] = 2;
            const a = &c.atoms.list[i];
            if (!a.loadable()) {
                a.key = if (a.sym == none) 0 else nameHash(1, c.obj.symbolName(c.obj.symbols[a.sym]));
                return;
            }
            const s = &c.obj.sections[a.sect];
            // Not the zeros at its end: the room an atom has in an object
            // depends on what follows it there. The linker makes sure a
            // copy found elsewhere has those zeros too (`Reloader.matches`).
            const all = c.atoms.bytes(c.obj, a);
            const b = all[0..significant(all, a.kind)];
            var h: Hasher = .init();
            h.update(&.{@backingInt(a.kind)});
            // The bytes, less those that are an address in the object.
            var from: usize = 0;
            var addend: i64 = 0;
            for (c.atoms.relocsOf(a)) |rel| {
                const r = c.obj.reloc(s, rel.index);
                const off = rel.offset - (a.start - s.addr);
                if (r.kind == .addend) {
                    addend = r.addend();
                    continue;
                }
                defer addend = 0;
                var tok: [5]u64 = .{ off, @backingInt(r.kind), @as(u64, r.length) | (@as(u64, @intFromBool(r.pcrel)) << 8) | (@as(u64, @intFromBool(r.external)) << 9), @bitCast(addend), 0 };
                if (r.external and r.symbol < c.obj.symbols.len and c.atoms.of_sym[r.symbol] == i) {
                    // Itself: a recursive function.
                    tok[4] = 0x5e1f;
                } else if (r.external) {
                    tok[4] = c.symbolToken(r.symbol, depth);
                } else if (c.atoms.target(c.obj, a, rel)) |t| {
                    // An address in a section: by what is there, which may move.
                    tok[4] = c.atomToken(t.atom, depth) +% t.delta *% 0x100000001b3;
                    const len = @as(usize, 1) << r.length;
                    if (off >= from and off + len <= b.len) {
                        h.update(b[from..off]);
                        from = off + len;
                    } else if (off >= from and off < b.len) {
                        h.update(b[from..off]);
                        from = b.len;
                    }
                } else {
                    tok[4] = 0xbad;
                }
                h.update(std.mem.asBytes(&tok));
            }
            h.update(b[from..]);
            a.hash = h.final();
            a.key = if (a.anonymous) a.hash else nameHash(1, c.obj.symbolName(c.obj.symbols[a.sym]));
        }

        /// What a reference to symbol `sym` stands for: a named one's name,
        /// an anonymous one's fingerprint.
        fn symbolToken(c: *Ctx, sym: u32, depth: u32) u64 {
            if (sym >= c.obj.symbols.len) return 0xbad;
            const atom = c.atoms.of_sym[sym];
            // By the atom, whichever of its names is used.
            if (atom != none) return c.atomToken(atom, depth);
            return c.symbolHash(sym);
        }

        fn atomToken(c: *Ctx, atom: u32, depth: u32) u64 {
            const a = &c.atoms.list[atom];
            const by_name = if (a.sym == none) 0x5eed else c.symbolHash(a.sym);
            if (!a.anonymous or c.state[atom] == 1 or depth >= depth_limit) return by_name;
            c.hashOf(atom, depth + 1);
            return a.hash ^ 0x9e3779b97f4a7c15;
        }
    };
};

pub const Target = struct {
    atom: u32,
    delta: u64,
};

/// A name's hash: quick in a debug build, where the loader runs as the app does.
pub fn nameHash(seed: u64, name: []const u8) u64 {
    @setRuntimeSafety(false);
    var h: u64 = 0xcbf29ce484222325 ^ seed;
    for (name) |c| {
        h ^= c;
        h *%= 0x100000001b3;
    }
    return h;
}

/// A table by name, hashed by `nameHash`.
fn Names(comptime V: type) type {
    return std.HashMapUnmanaged([]const u8, V, struct {
        pub fn hash(_: @This(), k: []const u8) u64 {
            return nameHash(0, k);
        }
        pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }, std.hash_map.default_max_load_percentage);
}

/// The fingerprint of a whole file's bytes.
pub fn hashBytes(b: []const u8) u64 {
    var h: Hasher = .init();
    h.update(b);
    return h.final();
}

/// A fingerprint of bytes: the system's SHA-256 where there is one, which
/// is fast even in a debug build (an object is hundreds of megabytes).
const Hasher = if (builtin.os.tag == .macos) struct {
    ctx: [104]u8 align(8) = undefined,

    extern "c" fn CC_SHA256_Init(ctx: *anyopaque) c_int;
    extern "c" fn CC_SHA256_Update(ctx: *anyopaque, data: [*]const u8, len: u32) c_int;
    extern "c" fn CC_SHA256_Final(md: *[32]u8, ctx: *anyopaque) c_int;

    fn init() @This() {
        var h: @This() = .{};
        _ = CC_SHA256_Init(&h.ctx);
        return h;
    }

    fn update(h: *@This(), b: []const u8) void {
        var rest = b;
        while (rest.len != 0) {
            const n: u32 = @intCast(@min(rest.len, 1 << 30));
            _ = CC_SHA256_Update(&h.ctx, rest.ptr, n);
            rest = rest[n..];
        }
    }

    fn final(h: *@This()) u64 {
        var md: [32]u8 = undefined;
        _ = CC_SHA256_Final(&md, &h.ctx);
        return std.mem.readInt(u64, md[0..8], .little);
    }
} else struct {
    w: std.hash.Wyhash = .init(0),

    fn init() @This() {
        return .{};
    }

    fn update(h: *@This(), b: []const u8) void {
        h.w.update(b);
    }

    fn final(h: *@This()) u64 {
        return h.w.final();
    }
};

/// Who refers to atom `i`: `list[start[i]..start[i + 1]]`.
pub const Referrers = struct {
    start: []u32,
    list: []u32,

    pub fn of(r: *const Referrers, i: u32) []const u32 {
        return r.list[r.start[i]..r.start[i + 1]];
    }
};

/// How much of an atom's bytes is more than the zeros after it: for code,
/// up to its last instruction that is not 0.
pub fn significant(b: []const u8, kind: Section.Kind) usize {
    @setRuntimeSafety(false);
    var real = b.len;
    // Eight at a time: an atom may end in megabytes of zeros.
    while (real >= 8 and std.mem.readInt(u64, b[real - 8 ..][0..8], .little) == 0) real -= 8;
    if (kind == .code) {
        while (real >= 4 and std.mem.readInt(u32, b[real - 4 ..][0..4], .little) == 0) real -= 4;
    } else {
        while (real > 0 and b[real - 1] == 0) real -= 1;
    }
    return real;
}

/// The address in the object that a section-relative relocation's place holds.
pub fn placeIn(obj: Object, s: *align(1) const Section, offset: u32, length: u2) ?u64 {
    const len = @as(usize, 1) << length;
    if (s.kind() == .zero or offset + len > s.size) return null;
    const b = obj.contents(s)[offset..][0..len];
    return switch (len) {
        8 => std.mem.readInt(u64, b[0..8], .little),
        4 => std.mem.readInt(u32, b[0..4], .little),
        else => null,
    };
}

/// Whether a section is cut into atoms: all that is placed in an image.
pub fn piecewise(k: Section.Kind) bool {
    return k == .code or k == .constant or k == .data or k == .zero;
}

/// Whether a name holds a number the compiler made up (`__anon_12`,
/// `__func_51`, `__enum_3301`): another compilation of the same code may
/// give it to something else.
pub fn madeUp(name: []const u8) bool {
    // An assembler's local labels: `l._str29`, `ltmp0`.
    if (std.mem.startsWith(u8, name, "l.") or std.mem.startsWith(u8, name, "l_") or std.mem.startsWith(u8, name, "ltmp") or std.mem.startsWith(u8, name, "L")) return true;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, name, i, "__")) |at| {
        var j = at + 2;
        while (j < name.len and std.ascii.isAlphabetic(name[j])) j += 1;
        if (j > at + 2 and j + 1 < name.len and name[j] == '_' and std.ascii.isDigit(name[j + 1])) return true;
        i = at + 1;
    }
    return false;
}

fn find(atoms: []const Atom, addr: u64) ?u32 {
    var lo: usize = 0;
    var hi: usize = atoms.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (atoms[mid].start <= addr) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const a = &atoms[lo - 1];
    if (addr >= a.start + a.size) return null;
    return @intCast(lo - 1);
}

test "names with a number the compiler made up" {
    try std.testing.expect(madeUp("__anon_12") and madeUp("___anon_12"));
    try std.testing.expect(madeUp("_tools_schema.writeValueSchema__func_51"));
    try std.testing.expect(madeUp("_Io.File.Permissions__enum_3301.executable_file"));
    try std.testing.expect(!madeUp("_ui.View.draw"));
    try std.testing.expect(!madeUp("___stack_chk_guard"));
    try std.testing.expect(!madeUp("_a__b_c"));
    try std.testing.expect(madeUp("l._str29") and madeUp("ltmp0"));
}

test "the zeros at an atom's end" {
    const code = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqual(4, significant(&code, .code));
    try std.testing.expectEqual(1, significant(&code, .constant));
    const zeros: [20]u8 = @splat(0);
    try std.testing.expectEqual(0, significant(&zeros, .constant));
}
