//! Links a relocatable object into the running program (arm64 Mach-O).
//!
//! The object is the program's own code, compiled again after an edit. Its
//! code and constants are loaded beside the program's; its variables are
//! not: each one is the program's variable of the same name, so new code
//! reads and writes the state the program already has. What the object does
//! not define (libc, frameworks, C libraries linked into the program) is the
//! program's too. Nothing of the program is overwritten or unloaded: code
//! already running, on any thread, runs on.
//!
//! Only the atoms (`atoms.zig`) the caller marks are loaded: the rest are
//! where the caller says they already are, in the program or in an image
//! linked before. `reloader.zig` decides which.
const std = @import("std");
const object = @import("object.zig");
const host_mod = @import("host.zig");
const mem = @import("mem.zig");
const fixup = @import("fixup.zig");
const relocate = @import("relocate.zig");
const atoms_mod = @import("atoms.zig");

const Atoms = atoms_mod.Atoms;

const Host = host_mod.Host;
const Object = object.Object;
const Section = object.Section;
const none = host_mod.none;

/// What a link did, or why it could not.
pub const Diag = struct {
    buf: [600]u8 = undefined,
    len: usize = 0,
    /// Variables shared with the program, and those the object brought.
    shared: u32 = 0,
    fresh: u32 = 0,
    /// Shared variables whose name several of the program's had: the nearest
    /// to the unit's others was taken.
    guessed: u32 = 0,
    /// Shared variables that seem larger than the program's: a changed type.
    resized: u32 = 0,
    /// The first one's name, kept here: the object's own bytes are gone
    /// by the time this is read.
    resized_name: [80]u8 = undefined,
    resized_len: usize = 0,
    /// The object lists relocations of earlier writes of it, and the object
    /// before it was not seen: which are its own was a guess, and this many
    /// that did not fit were left out.
    inexact: bool = false,
    stale: u32 = 0,
    /// What was loaded: atoms and their bytes, of code and of constants.
    atoms: u32 = 0,
    code_bytes: usize = 0,
    constant_bytes: usize = 0,
    /// Functions and constants left where they already were.
    reused: u32 = 0,
    /// Earlier copies of a function now sent on to the new one.
    patched: u32 = 0,
    /// All of the object was loaded: the first load, or one from another
    /// compilation, which numbers errors its own way (`renumbered`).
    whole: bool = false,
    renumbered: bool = false,

    pub fn message(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn firstResized(d: *const Diag) []const u8 {
        return d.resized_name[0..d.resized_len];
    }

    fn resizedAt(d: *Diag, name: []const u8) void {
        if (d.resized == 0) {
            d.resized_len = @min(name.len, d.resized_name.len);
            @memcpy(d.resized_name[0..d.resized_len], name[0..d.resized_len]);
        }
        d.resized += 1;
    }

    pub fn fail(d: *Diag, comptime fmt: []const u8, args: anytype) error{HotLink} {
        const text: []const u8 = std.fmt.bufPrint(&d.buf, fmt, args) catch &d.buf;
        d.len = text.len;
        return error.HotLink;
    }
};

/// A name an image keeps, and where what it names is.
pub const Named = struct {
    name: []const u8,
    addr: usize,
};

pub const Options = struct {
    /// The image goes at or after this address.
    near: usize,
    /// Images linked before, oldest first.
    earlier: []const *const Image = &.{},
};

/// Which atoms to load, and where the others are.
pub const Selection = struct {
    /// By atom: load it into the new image. Variables are decided here.
    load: []bool,
    /// By atom: where a code or constant atom not loaded is now.
    current: []usize,
    /// All of the object, with nothing of an earlier image.
    whole: bool = false,
};

/// What `link` placed, by atom: kept by the caller to send earlier copies on.
pub const Placed = struct {
    image: *Image,
    /// Each atom's address now (0 for one nothing refers to).
    atom_addr: []usize,
    /// Each loaded code atom's island, by atom: `Image.island`.
    island_of: []u32,
};

/// An object linked into the program. It keeps nothing of the object's
/// bytes: the file may be written again at any time.
pub const Image = struct {
    gpa: std.mem.Allocator,
    text: []u8,
    data: []u8,
    /// Every name below.
    names: []u8,
    /// Its functions.
    funcs: []Named,
    /// The variables it brought, which the program did not have: an image
    /// linked later shares them.
    owned: []Named,
    /// The two tables of stubs, before and after the code, and where the
    /// islands start in each: one 16-byte stub per function this image
    /// brought, unused until a later image has a new version of it. Its
    /// first instruction then branches to the island, which goes on to the
    /// new version (`forward`).
    tables: [2]usize = .{ 0, 0 },
    islands_at: usize = 0,
    /// Where its constants end in `data`: the variables it brought follow.
    constants_end: usize = 0,

    /// Island `i`'s address in table `t`.
    pub fn island(img: *const Image, t: usize, i: u32) usize {
        return img.tables[t] + img.islands_at + @as(usize, i) * fixup.stub_size;
    }

    /// The name of the function at `addr`, when it is one of this image's.
    pub fn nameOf(img: *const Image, addr: usize) ?[]const u8 {
        const start = @intFromPtr(img.text.ptr);
        if (addr < start or addr >= start + img.text.len) return null;
        for (img.funcs) |f| if (f.addr == addr) return f.name;
        return null;
    }

    /// Where the next image may go.
    pub fn end(img: *const Image) usize {
        return @max(@intFromPtr(img.text.ptr) + img.text.len, @intFromPtr(img.data.ptr) + img.data.len);
    }

    /// Unmaps the image: only for one nothing runs or points into.
    pub fn destroy(img: *Image) void {
        mem.unmap(img.text);
        mem.unmap(img.data);
        img.gpa.free(img.names);
        img.gpa.free(img.funcs);
        img.gpa.free(img.owned);
        img.gpa.destroy(img);
    }
};

extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
/// `RTLD_DEFAULT`: every image, in the order dyld searches them.
const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));

const weak_definition = 0x0080;

/// Links the atoms of `obj` that `sel` marks against `host`. The object's
/// bytes are only read here. On `error.HotLink`, `diag.message()` says why.
/// `arena` holds what is returned besides the image.
pub fn link(gpa: std.mem.Allocator, arena: std.mem.Allocator, host: *const Host, obj: Object, atoms: *const Atoms, sel: Selection, options: Options, diag: *Diag) !Placed {
    const nsyms = obj.symbols.len;
    const load = sel.load;

    const addrs = try arena.alloc(usize, nsyms);
    @memset(addrs, 0);
    // The variables this object brings, by symbol: loaded as atoms.
    var brought: std.ArrayList(u32) = .empty;
    try resolve(arena, host, obj, options.earlier, addrs, &brought, diag);
    for (brought.items) |i| {
        const a = atoms.of_sym[i];
        if (a != atoms_mod.none) load[a] = true;
    }

    const plan: relocate.Plan = try .init(arena, obj, atoms, load);
    const stubs = plan.stubs;
    const slots = plan.slots;
    var islands: u32 = 0;
    for (atoms.list, load) |*a, l| {
        if (l and a.kind == .code) islands += 1;
    }

    // Code between two tables of stubs and islands, so a branch anywhere in
    // up to 256 MB of code reaches one of them; the slots, then constants
    // and variables.
    const table_len = @as(usize, stubs + islands) * fixup.stub_size;
    const offset = try arena.alloc(usize, atoms.list.len);
    var text_len: usize = table_len;
    var data_len: usize = @as(usize, slots) * 8;
    // Code, then constants, then the variables brought.
    var constants_len: usize = 0;
    for ([_]bool{ true, false }) |first| {
        for (atoms.list, load, offset) |*a, l, *o| {
            if (!l or (a.kind != .data and a.kind != .zero) == !first) continue;
            const cursor = if (a.kind == .code) &text_len else &data_len;
            cursor.* = std.mem.alignForward(usize, cursor.*, alignmentOf(obj, a));
            o.* = cursor.*;
            cursor.* += a.size;
            if (a.kind == .code) diag.code_bytes += a.size else if (a.kind == .constant) diag.constant_bytes += a.size;
            if (a.loadable()) diag.atoms += 1;
        }
        if (first) constants_len = data_len;
    }
    const stubs_at = std.mem.alignForward(usize, text_len, 16);
    text_len = stubs_at + table_len;

    // Near the program while there is room there: its variables are then in
    // reach of an `adrp`. Further on, their addresses are read from slots.
    const text = mem.map(text_len, .code, options.near) catch return diag.fail("no memory for {d} bytes of code", .{text_len});
    errdefer mem.unmap(text);
    const data = mem.mapBeside(data_len, text) catch |e| return diag.fail("no room for {d} bytes of data in reach of the {d} bytes of code at 0x{x} ({s})", .{ data_len, text.len, @intFromPtr(text.ptr), @errorName(e) });
    errdefer mem.unmap(data);

    const atom_addr = try arena.alloc(usize, atoms.list.len);
    const island_of = try arena.alloc(u32, atoms.list.len);
    @memset(island_of, atoms_mod.none);
    var next_island: u32 = 0;
    for (atoms.list, load, offset, sel.current, atom_addr, island_of) |*a, l, o, now, *addr, *isl| {
        if (!l) {
            addr.* = if (a.loadable()) now else 0;
            continue;
        }
        addr.* = o + @intFromPtr(if (a.kind == .code) text.ptr else data.ptr);
        if (a.kind == .code) {
            isl.* = next_island;
            next_island += 1;
        }
    }
    // Every symbol that starts an atom of code or constants is where it is;
    // a variable is the program's, or this image's when it brings it.
    for (obj.symbols, addrs, 0..) |n, *addr, i| {
        if (n.type() != .section) continue;
        const a = atoms.of_sym[i];
        if (a == atoms_mod.none) continue;
        if (atoms.list[a].loadable() or (load[a] and addr.* == 0)) addr.* = atom_addr[a];
    }
    // A variable brought, under a second name.
    for (brought.items) |i| {
        if (addrs[i] == 0 and atoms.of_sym[i] != atoms_mod.none) addrs[i] = atom_addr[atoms.of_sym[i]];
    }

    diag.inexact = atoms.guessed != 0;

    // Contents, then every reference in them.
    mem.writable(true);
    defer {
        mem.writable(false);
        mem.flush(text);
    }
    for (atoms.list, load, atom_addr) |*a, l, addr| {
        if (!l or a.kind == .zero) continue;
        @memcpy(@as([*]u8, @ptrFromInt(addr))[0..a.size], atoms.bytes(obj, a));
    }
    var ctx: relocate.Relocator = .{
        .obj = obj,
        .atoms = atoms,
        .atom_addr = atom_addr,
        .addrs = addrs,
        .plan = &plan,
        .text = text,
        .stubs = .{ @intFromPtr(text.ptr), @intFromPtr(text.ptr) + stubs_at },
        .slots = @intFromPtr(data.ptr),
        .diag = diag,
        .lenient = diag.inexact,
    };
    // Every slot holds its symbol's address, asked for or not.
    for (plan.slot_of, addrs) |slot, addr| {
        if (slot != none) @as(*align(1) u64, @ptrFromInt(ctx.slots + @as(usize, slot) * 8)).* = addr;
    }
    for (load, 0..) |l, i| {
        if (l) try ctx.atom(@intCast(i));
    }
    if (ctx.missing != 0) return diag.fail("{d} symbols the program does not have, the first: {s}", .{ ctx.missing, ctx.first_missing });

    const img = try keep(gpa, obj, atoms, load, addrs, brought.items, text, data);
    img.tables = .{ @intFromPtr(text.ptr), @intFromPtr(text.ptr) + stubs_at };
    img.islands_at = @as(usize, stubs) * fixup.stub_size;
    img.constants_end = @intFromPtr(data.ptr) + constants_len;
    return .{ .image = img, .atom_addr = atom_addr, .island_of = island_of };
}

/// How an atom is aligned in the object: by its section, no more than its
/// address there shows.
fn alignmentOf(obj: Object, a: *const atoms_mod.Atom) usize {
    const s = &obj.sections[a.sect];
    const most = @as(usize, 1) << @intCast(@min(s.alignment, 14));
    if (a.start == 0) return most;
    const shown = @as(usize, 1) << @intCast(@min(@ctz(a.start), 14));
    return @min(most, shown);
}

/// Sends the function at `entry`, a copy in an earlier image, on to its new
/// version at `to`: its first instruction becomes a branch to `to`, or to
/// the copy's island when `to` is further than a branch reaches. Code
/// running in the copy goes on; a call to it from then on is the new
/// version's. Writes code: call between `mem.writable(true)` and `(false)`.
pub fn forward(img: *const Image, island: u32, entry: usize, to: usize) !void {
    const first: *u32 = @ptrFromInt(entry);
    if (fixup.branch(0x14000000, entry, to)) |b| {
        @atomicStore(u32, first, b, .release);
        mem.flush(@as([*]u8, @ptrFromInt(entry))[0..4]);
        return;
    } else |_| {}
    if (island == atoms_mod.none) return error.NoIsland;
    for (0..2) |t| {
        const at = img.island(t, island);
        const b = fixup.branch(0x14000000, entry, at) catch continue;
        // The address first: a thread may be in the island already, on its
        // way to a version before this one.
        fixup.writeStub(@ptrFromInt(at), to);
        mem.flush(@as([*]u8, @ptrFromInt(at))[0..fixup.stub_size]);
        @atomicStore(u32, first, b, .release);
        mem.flush(@as([*]u8, @ptrFromInt(entry))[0..4]);
        return;
    }
    return error.OutOfReach;
}

/// The image, with the names it needs copied out of the object: those of
/// the functions it brought, and of the variables.
fn keep(gpa: std.mem.Allocator, obj: Object, atoms: *const Atoms, load: []const bool, addrs: []const usize, brought: []const u32, text: []u8, data: []u8) !*Image {
    var nfuncs: usize = 0;
    var bytes: usize = 0;
    for (obj.symbols, addrs, 0..) |n, addr, i| {
        if (!isFunction(obj, atoms, load, n, i, addr)) continue;
        nfuncs += 1;
        bytes += obj.symbolName(n).len;
    }
    for (brought) |i| bytes += obj.symbolName(obj.symbols[i]).len;
    const names = try gpa.alloc(u8, bytes);
    errdefer gpa.free(names);
    const funcs = try gpa.alloc(Named, nfuncs);
    errdefer gpa.free(funcs);
    const owned = try gpa.alloc(Named, brought.len);
    errdefer gpa.free(owned);
    var at: usize = 0;
    var f: usize = 0;
    for (obj.symbols, addrs, 0..) |n, addr, i| {
        if (!isFunction(obj, atoms, load, n, i, addr)) continue;
        const name = obj.symbolName(n);
        @memcpy(names[at..][0..name.len], name);
        funcs[f] = .{ .name = names[at..][0..name.len], .addr = addr };
        f += 1;
        at += name.len;
    }
    for (brought, owned) |i, *o| {
        const name = obj.symbolName(obj.symbols[i]);
        @memcpy(names[at..][0..name.len], name);
        o.* = .{ .name = names[at..][0..name.len], .addr = addrs[i] };
        at += name.len;
    }
    const img = try gpa.create(Image);
    img.* = .{ .gpa = gpa, .text = text, .data = data, .names = names, .funcs = funcs, .owned = owned };
    return img;
}

/// A function this image brought.
fn isFunction(obj: Object, atoms: *const Atoms, load: []const bool, n: object.Nlist, i: usize, addr: usize) bool {
    if (addr == 0 or n.type() != .section or n.sect == 0 or n.sect > obj.sections.len) return false;
    if (obj.sections[n.sect - 1].kind() != .code) return false;
    const a = atoms.of_sym[i];
    return a != atoms_mod.none and load[a];
}

/// Where every symbol of the object is: in the new image, or in the program.
fn resolve(arena: std.mem.Allocator, host: *const Host, obj: Object, earlier: []const *const Image, addrs: []usize, brought: *std.ArrayList(u32), diag: *Diag) !void {
    const unit_zone: host_mod.Zone = if (host.has_unit) .unit else .data;
    // Variables whose name several of the program's have, decided once the
    // unit's others say where its variables are.
    var unsure: std.ArrayList(u32) = .empty;
    const Span = struct { lo: usize = std.math.maxInt(usize), hi: usize = 0 };
    var spans: [2]Span = .{ .{}, .{} };
    var order: std.ArrayList(u32) = .empty;
    const extents = try objectExtents(arena, obj, &order);

    for (obj.symbols, addrs, 0..) |n, *addr, i| {
        switch (n.type()) {
            .other => {},
            .absolute => addr.* = n.value,
            .undefined => {
                const name = obj.symbolName(n);
                addr.* = host.exported(name) orelse lookup(name) orelse 0;
            },
            .section => {
                if (n.sect == 0 or n.sect > obj.sections.len) continue;
                const s = &obj.sections[n.sect - 1];
                const k = s.kind();
                const name = obj.symbolName(n);
                // Code and constants are placed by atom (`link`).
                if (k == .code or k == .constant) continue;
                // A weak definition gives way to the program's own (`__mh_execute_header`).
                if (n.desc & weak_definition != 0) {
                    if (host.exported(name)) |a| {
                        addr.* = a;
                        continue;
                    }
                }
                const tlv = k == .tlv and s.isTlvDescriptors();
                if (!tlv and k != .data and k != .zero) continue;
                const zone: host_mod.Zone = if (tlv) .tlv else unit_zone;
                var count: u32 = 0;
                var found: u32 = none;
                var at = host.first(name);
                while (at != none) : (at = host.syms[at].next) {
                    if (host.syms[at].zone != zone) continue;
                    count += 1;
                    found = at;
                }
                if (count == 1) {
                    addr.* = host.syms[found].addr;
                    const span = &spans[@intFromBool(tlv)];
                    span.lo = @min(span.lo, addr.*);
                    span.hi = @max(span.hi, addr.*);
                    diag.shared += 1;
                    if (!tlv and extents[i] > host.extent(found)) diag.resizedAt(name);
                } else if (count > 1) {
                    try unsure.append(arena, @intCast(i));
                } else if (broughtEarlier(earlier, name)) |a| {
                    addr.* = a;
                    diag.shared += 1;
                } else if (!tlv) {
                    // A variable the program has never had: this image's,
                    // placed with its atom.
                    try brought.append(arena, @intCast(i));
                }
                // A thread-local the program has never had stays nowhere:
                // only a restart gives every thread one.
            },
        }
    }

    for (unsure.items) |i| {
        const n = obj.symbols[i];
        const s = &obj.sections[n.sect - 1];
        const tlv = s.kind() == .tlv;
        const zone: host_mod.Zone = if (tlv) .tlv else unit_zone;
        const span = spans[@intFromBool(tlv)];
        const middle = if (span.hi == 0) 0 else span.lo + (span.hi - span.lo) / 2;
        var best: usize = 0;
        var best_distance: usize = std.math.maxInt(usize);
        var at = host.first(obj.symbolName(n));
        while (at != none) : (at = host.syms[at].next) {
            if (host.syms[at].zone != zone) continue;
            const a = host.syms[at].addr;
            const distance = if (a > middle) a - middle else middle - a;
            if (distance < best_distance) {
                best_distance = distance;
                best = a;
            }
        }
        addrs[i] = best;
        diag.shared += 1;
        diag.guessed += 1;
    }

    // A second name for a shared variable (an assembler's label at a
    // section's start) is the program's variable too, not a copy of it.
    var kept: usize = 0;
    for (brought.items) |i| {
        const n = obj.symbols[i];
        const twin: ?usize = for (order.items) |j| {
            const m = obj.symbols[j];
            if (j != i and m.sect == n.sect and m.value == n.value and addrs[j] != 0) break addrs[j];
        } else null;
        if (twin) |a| {
            addrs[i] = a;
            continue;
        }
        brought.items[kept] = i;
        kept += 1;
    }
    brought.items.len = kept;
    diag.fresh = @intCast(kept);
}

/// How far each variable of the object reaches: to the next symbol of its
/// section, or the section's end. 0 for what is not a variable. `order` is
/// left holding the variables by address.
fn objectExtents(arena: std.mem.Allocator, obj: Object, order: *std.ArrayList(u32)) ![]usize {
    const extents = try arena.alloc(usize, obj.symbols.len);
    @memset(extents, 0);
    for (obj.symbols, 0..) |n, i| {
        if (n.type() != .section or n.sect == 0 or n.sect > obj.sections.len) continue;
        const k = obj.sections[n.sect - 1].kind();
        if (k == .data or k == .zero) try order.append(arena, @intCast(i));
    }
    const Ctx = struct {
        symbols: []align(1) const object.Nlist,
        fn less(c: @This(), a: u32, b: u32) bool {
            return c.symbols[a].value < c.symbols[b].value;
        }
    };
    std.mem.sort(u32, order.items, Ctx{ .symbols = obj.symbols }, Ctx.less);
    for (order.items, 0..) |i, at| {
        const n = obj.symbols[i];
        const s = &obj.sections[n.sect - 1];
        var limit = s.addr + s.size;
        var next = at + 1;
        while (next < order.items.len and obj.symbols[order.items[next]].value == n.value) next += 1;
        if (next < order.items.len and obj.symbols[order.items[next]].value < limit) limit = obj.symbols[order.items[next]].value;
        extents[i] = limit - n.value;
    }
    return extents;
}

fn broughtEarlier(earlier: []const *const Image, name: []const u8) ?usize {
    var i = earlier.len;
    while (i > 0) {
        i -= 1;
        for (earlier[i].owned) |o| if (std.mem.eql(u8, o.name, name)) return o.addr;
    }
    return null;
}

/// A symbol of a library the program loaded: libc's, a framework's.
fn lookup(name: []const u8) ?usize {
    // C's names have an underscore before them; a name ends at its zero in
    // the string table it came from.
    if (name.len < 2 or name[0] != '_') return null;
    const z: [*:0]const u8 = @ptrCast(name.ptr + 1);
    return if (dlsym(rtld_default, z)) |p| @intFromPtr(p) else null;
}
