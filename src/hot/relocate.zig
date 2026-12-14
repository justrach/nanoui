//! Every reference in a loaded object, pointed at where its target is now:
//! what a linker's relocation pass does, on memory the program is about to
//! run. `link.zig` places the sections and finds the targets.
//!
//! Three kinds of reference cannot hold their target as they are, and go by
//! a word beside the code instead. A branch further than 128 MB takes a
//! stub. A load from the GOT or of a thread-local reads a slot holding the
//! address. And an address taken directly (`adrp`, `add`) of something more
//! than 4 GB away, the program's variables once the room near the program is
//! used up, is read from a slot too: the `add` becomes a load.
const std = @import("std");
const object = @import("object.zig");
const fixup = @import("fixup.zig");
const mem = @import("mem.zig");
const Diag = @import("link.zig").Diag;
const atoms_mod = @import("atoms.zig");

const Atoms = atoms_mod.Atoms;
const Atom = atoms_mod.Atom;

const Object = object.Object;
const Section = object.Section;

pub const none = std.math.maxInt(u32);
const weak_definition = 0x0080;

/// What the relocations need besides their targets, counted before anything
/// is placed.
pub const Plan = struct {
    /// Each symbol's stub and slot, or `none`.
    stub_of: []u32,
    slot_of: []u32,
    /// The slot for a symbol and addend whose address is taken directly and
    /// may be out of reach.
    far: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    stubs: u32 = 0,
    slots: u32 = 0,

    /// For the relocations of the atoms `load` marks.
    pub fn init(arena: std.mem.Allocator, obj: Object, atoms: *const Atoms, load: []const bool) !Plan {
        const nsyms = obj.symbols.len;
        var p: Plan = .{ .stub_of = try arena.alloc(u32, nsyms), .slot_of = try arena.alloc(u32, nsyms) };
        @memset(p.stub_of, none);
        @memset(p.slot_of, none);
        for (atoms.list, load) |*a, wanted| {
            if (!wanted) continue;
            const s = &obj.sections[a.sect];
            var addend: i64 = 0;
            for (atoms.relocsOf(a)) |rel| {
                const r = obj.reloc(s, rel.index);
                if (r.kind == .addend) {
                    addend = r.addend();
                    continue;
                }
                defer addend = 0;
                if (!r.external or r.symbol >= nsyms) continue;
                switch (r.kind) {
                    .branch26 => if (p.stub_of[r.symbol] == none) {
                        p.stub_of[r.symbol] = p.stubs;
                        p.stubs += 1;
                    },
                    .got_load_page21, .got_load_pageoff12, .pointer_to_got, .tlvp_load_page21, .tlvp_load_pageoff12 => if (p.slot_of[r.symbol] == none) {
                        p.slot_of[r.symbol] = p.slots;
                        p.slots += 1;
                    },
                    .page21 => if (outside(obj, atoms, load, r.symbol)) {
                        const entry = try p.far.getOrPut(arena, farKey(r.symbol, addend));
                        if (!entry.found_existing) {
                            entry.value_ptr.* = p.slots;
                            p.slots += 1;
                        }
                    },
                    else => {},
                }
            }
        }
        return p;
    }

    /// Whether a symbol may be somewhere other than this image: a variable,
    /// what the object does not define, a weak definition, an atom not
    /// loaded again (the program's, or an earlier image's).
    fn outside(obj: Object, atoms: *const Atoms, load: []const bool, sym: u32) bool {
        const n = obj.symbols[sym];
        if (n.type() != .section) return true;
        if (n.sect == 0 or n.sect > obj.sections.len or n.desc & weak_definition != 0) return true;
        return switch (obj.sections[n.sect - 1].kind()) {
            .code, .constant => atoms.of_sym[sym] == none or !load[atoms.of_sym[sym]],
            else => true,
        };
    }

    fn farKey(symbol: u24, addend: i64) u64 {
        return @as(u64, symbol) | (@as(u64, @as(u24, @truncate(@as(u64, @bitCast(addend))))) << 32);
    }
};

pub const Relocator = struct {
    obj: Object,
    atoms: *const Atoms,
    /// Each atom's address now: in the image, or where it was before.
    atom_addr: []const usize,
    /// Each symbol's address anywhere.
    addrs: []const usize,
    plan: *const Plan,
    text: []const u8,
    /// The tables of stubs before and after the code.
    stubs: [2]usize,
    slots: usize,
    diag: *Diag,
    /// The object holds earlier writes' relocations and they could not all
    /// be told from its own: one that does not fit its place, or cannot be
    /// applied, is taken for one of theirs and left out.
    lenient: bool = false,
    missing: u32 = 0,
    first_missing: []const u8 = "",

    /// Every reference in atom `ai`, which is at `atom_addr[ai]`.
    pub fn atom(c: *Relocator, ai: u32) !void {
        const a = &c.atoms.list[ai];
        if (a.count == 0 or a.kind == .zero) return;
        const s = &c.obj.sections[a.sect];
        const start = c.atom_addr[ai] -% (a.start - s.addr);
        const original = c.obj.contents(s);
        var addend: i64 = 0;
        var minus: ?usize = null;
        for (c.atoms.relocsOf(a)) |rel| {
            const r = c.obj.reloc(s, rel.index);
            if (r.kind == .addend) {
                addend = r.addend();
                continue;
            }
            const leading = addend;
            addend = 0;
            const subtrahend = minus;
            minus = null;
            if (r.offset + (@as(u64, 1) << r.length) > a.start - s.addr + a.size) {
                if (c.lenient) continue;
                return c.diag.fail("a relocation past the end of {s}", .{c.atoms.name(c.obj, a)});
            }
            if (c.lenient and !fits(r, original[r.offset..])) {
                c.diag.stale += 1;
                continue;
            }
            const at = start + r.offset;
            const target = c.targetOf(a, rel, r) orelse {
                if (c.lenient) {
                    c.diag.stale += 1;
                    continue;
                }
                if (c.missing == 0) c.first_missing = if (r.external and r.symbol < c.obj.symbols.len) c.obj.symbolName(c.obj.symbols[r.symbol]) else "(a place in a section that is not loaded)";
                c.missing += 1;
                continue;
            };
            if (r.kind == .subtractor) {
                minus = target;
                continue;
            }
            c.apply(r, at, original[r.offset..], target, leading, subtrahend) catch |e| {
                if (c.lenient) {
                    c.diag.stale += 1;
                    continue;
                }
                const name = if (r.external) c.obj.symbolName(c.obj.symbols[r.symbol]) else "";
                return c.diag.fail("{s} at {s}+0x{x} to {s}: {s}", .{ @tagName(r.kind), c.atoms.name(c.obj, a), r.offset - (a.start - s.addr), name, @errorName(e) });
            };
        }
    }

    /// Whether the object has, where `r` applies, an instruction such a
    /// relocation is for. An entry from an earlier write may be for code that
    /// has moved since.
    fn fits(r: object.Reloc, was: []const u8) bool {
        const site: fixup.Site = switch (r.kind) {
            .branch26 => .branch,
            .page21, .got_load_page21, .tlvp_load_page21 => .page,
            .pageoff12, .got_load_pageoff12, .tlvp_load_pageoff12 => .page_offset,
            else => return true,
        };
        return was.len >= 4 and fixup.unpatched(site, std.mem.readInt(u32, was[0..4], .little));
    }

    /// What a relocation refers to, or null when the program has no such
    /// symbol. A place in a section is the address of what is there now.
    fn targetOf(c: *Relocator, a: *const Atom, rel: atoms_mod.Rel, r: object.Reloc) ?usize {
        if (r.external) {
            if (r.symbol >= c.addrs.len) return null;
            const addr = c.addrs[r.symbol];
            return if (addr == 0) null else addr;
        }
        if (r.kind != .unsigned) return null;
        const t = c.atoms.target(c.obj, a, rel) orelse return null;
        const base = c.atom_addr[t.atom];
        return if (base == 0) null else base + t.delta;
    }

    /// `was` is the place as the object has it: what an address is added to
    /// is read there, so applying one twice changes nothing.
    fn apply(c: *Relocator, r: object.Reloc, at: usize, was: []const u8, sym: usize, addend: i64, minus: ?usize) !void {
        const p: [*]u8 = @ptrFromInt(at);
        switch (r.kind) {
            .unsigned => {
                var value: u64 = sym;
                if (minus) |m| value -%= m;
                // By symbol, what is there is added to its address; a place
                // in a section is its address already.
                if (r.length == 3) {
                    const there = if (r.external) std.mem.readInt(u64, was[0..8], .little) else 0;
                    std.mem.writeInt(u64, p[0..8], value +% there, .little);
                } else if (r.length == 2) {
                    const there = if (r.external) std.mem.readInt(u32, was[0..4], .little) else 0;
                    std.mem.writeInt(u32, p[0..4], @truncate(value +% there), .little);
                } else return error.UnsupportedLength;
            },
            .branch26 => {
                if (!r.external) return error.UnsupportedRelocation;
                const insn = std.mem.readInt(u32, was[0..4], .little);
                const to = sym +% @as(usize, @bitCast(addend));
                const patched = fixup.branch(insn, at, to) catch blk: {
                    // Too far (the program's own functions, a library's, code
                    // 128 MB on in this image): by the stub in reach.
                    if (addend != 0) return error.UnsupportedRelocation;
                    for (c.stubs) |table| {
                        const stub = table + @as(usize, c.plan.stub_of[r.symbol]) * fixup.stub_size;
                        const by_stub = fixup.branch(insn, at, stub) catch continue;
                        fixup.writeStub(@ptrFromInt(stub), to);
                        break :blk by_stub;
                    }
                    return error.OutOfReach;
                };
                std.mem.writeInt(u32, p[0..4], patched, .little);
            },
            .page21, .got_load_page21, .tlvp_load_page21 => {
                if (!r.external) return error.UnsupportedRelocation;
                var to = if (r.kind == .page21) sym +% @as(usize, @bitCast(addend)) else c.slot(r);
                if (!mem.reaches(c.text, to)) to = try c.farSlot(r, addend, to);
                const insn = std.mem.readInt(u32, was[0..4], .little);
                std.mem.writeInt(u32, p[0..4], try fixup.page(insn, at, to), .little);
            },
            .pageoff12, .got_load_pageoff12, .tlvp_load_pageoff12 => {
                if (!r.external) return error.UnsupportedRelocation;
                var to = if (r.kind == .pageoff12) sym +% @as(usize, @bitCast(addend)) else c.slot(r);
                var insn = std.mem.readInt(u32, was[0..4], .little);
                if (!mem.reaches(c.text, to)) {
                    // The address is read from its slot where it was added up.
                    to = try c.farSlot(r, addend, to);
                    insn = try fixup.addToLoad(insn);
                }
                std.mem.writeInt(u32, p[0..4], try fixup.pageOffset(insn, to), .little);
            },
            .pointer_to_got => {
                if (!r.external) return error.UnsupportedRelocation;
                const to = c.slot(r);
                if (r.pcrel and r.length == 2) {
                    const delta: i64 = @bitCast(to -% at);
                    if (delta < std.math.minInt(i32) or delta > std.math.maxInt(i32)) return error.OutOfReach;
                    std.mem.writeInt(i32, p[0..4], @intCast(delta), .little);
                } else if (!r.pcrel and r.length == 3) {
                    std.mem.writeInt(u64, p[0..8], to, .little);
                } else return error.UnsupportedLength;
            },
            else => return error.UnsupportedRelocation,
        }
    }

    fn slot(c: *Relocator, r: object.Reloc) usize {
        std.debug.assert(r.external);
        return c.slots + @as(usize, c.plan.slot_of[r.symbol]) * 8;
    }

    /// The slot holding `to`, an address this code cannot reach by itself.
    fn farSlot(c: *Relocator, r: object.Reloc, addend: i64, to: usize) !usize {
        if (r.kind != .page21 and r.kind != .pageoff12) return error.OutOfReach;
        const index = c.plan.far.get(Plan.farKey(r.symbol, addend)) orelse return error.OutOfReach;
        const at = c.slots + @as(usize, index) * 8;
        @as(*align(1) u64, @ptrFromInt(at)).* = to;
        return at;
    }
};
