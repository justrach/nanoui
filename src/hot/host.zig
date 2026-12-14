//! The running program's own symbols, read from its image in memory: where
//! each function and variable is now. New code is linked against these, so
//! it works on the variables the program already has.
const std = @import("std");
const object = @import("object.zig");

/// Which variables a symbol could stand for.
pub const Zone = enum {
    /// Code, constants and whatever else is never shared by name.
    other,
    /// Variables.
    data,
    /// Variables of the program's own Zig unit, when the linker keeps them in
    /// segments of their own (`__DATA_ZIG`, `__BSS_ZIG`: Zig's own linker).
    /// A library's variables of the same name are then never taken for them.
    unit,
    /// Descriptors of thread-local variables.
    tlv,
};

pub const Sym = struct {
    addr: usize,
    name: []const u8,
    zone: Zone,
    external: bool,
    /// The next symbol of the same name, or `none`.
    next: u32 = none,
};

pub const none = std.math.maxInt(u32);

const Range = struct { lo: usize, hi: usize, zone: Zone };

pub const Host = struct {
    gpa: std.mem.Allocator,
    /// By address.
    syms: []Sym = &.{},
    /// A name's first symbol; the rest follow by `next`.
    names: std.StringHashMapUnmanaged(u32) = .empty,
    sections: std.ArrayList(Range) = .empty,
    /// The image's extent in memory.
    lo: usize = std.math.maxInt(usize),
    hi: usize = 0,
    /// Whether the program's own unit has segments of its own (`Zone.unit`).
    has_unit: bool = false,

    extern "c" fn _dyld_get_image_header(index: u32) ?[*]const u8;
    extern "c" fn _dyld_get_image_vmaddr_slide(index: u32) isize;

    /// The program itself: the first image dyld loaded.
    pub fn program(gpa: std.mem.Allocator) !Host {
        const header = _dyld_get_image_header(0) orelse return error.NoImage;
        return fromImage(gpa, header, @bitCast(_dyld_get_image_vmaddr_slide(0)));
    }

    /// An image mapped at `header`, moved `slide` from where it was linked.
    pub fn fromImage(gpa: std.mem.Allocator, header: [*]const u8, slide: usize) !Host {
        var h: Host = .{ .gpa = gpa };
        errdefer h.deinit();
        const mh = std.mem.bytesToValue(object.Header, header[0..@sizeOf(object.Header)]);
        if (mh.magic != object.magic_64) return error.NotAnImage;
        var symtab: ?object.Symtab = null;
        // Where the file's offsets are in memory, by the segment that maps the symbols.
        var linkedit: ?usize = null;
        var at: usize = @sizeOf(object.Header);
        for (0..mh.ncmds) |_| {
            const lc = std.mem.bytesToValue(object.LoadCommand, header[at..][0..@sizeOf(object.LoadCommand)]);
            if (lc.cmd == object.lc_segment_64) {
                const seg = std.mem.bytesToValue(object.Segment, header[at..][0..@sizeOf(object.Segment)]);
                const seg_name = std.mem.sliceTo(&seg.segname, 0);
                if (std.mem.eql(u8, seg_name, "__LINKEDIT")) linkedit = seg.vmaddr +% slide -% seg.fileoff;
                if (seg.vmsize != 0 and !std.mem.eql(u8, seg_name, "__PAGEZERO")) {
                    h.lo = @min(h.lo, seg.vmaddr +% slide);
                    h.hi = @max(h.hi, seg.vmaddr +% slide + seg.vmsize);
                }
                const sections = std.mem.bytesAsSlice(object.Section, header[at + @sizeOf(object.Segment) ..][0 .. @as(usize, seg.nsects) * @sizeOf(object.Section)]);
                for (sections) |*s| {
                    const zone = zoneOf(seg_name, s);
                    if (zone == .unit) h.has_unit = true;
                    try h.sections.append(gpa, .{ .lo = s.addr +% slide, .hi = s.addr +% slide + s.size, .zone = zone });
                }
            } else if (lc.cmd == object.lc_symtab) {
                symtab = std.mem.bytesToValue(object.Symtab, header[at..][0..@sizeOf(object.Symtab)]);
            }
            at += lc.cmdsize;
        }
        const st = symtab orelse return error.NoSymbols;
        const base: [*]const u8 = @ptrFromInt(linkedit orelse return error.NoSymbols);
        const nlists = std.mem.bytesAsSlice(object.Nlist, base[st.symoff..][0 .. @as(usize, st.nsyms) * @sizeOf(object.Nlist)]);
        const strings = base[st.stroff..][0..st.strsize];

        var list: std.ArrayList(Sym) = .empty;
        errdefer list.deinit(gpa);
        try list.ensureTotalCapacity(gpa, nlists.len);
        for (nlists) |n| {
            if (n.type() != .section) continue;
            const addr = n.value +% slide;
            list.appendAssumeCapacity(.{ .addr = addr, .name = object.nameAt(strings, n.strx), .zone = h.zoneAt(addr), .external = n.external() });
        }
        h.syms = try list.toOwnedSlice(gpa);
        std.mem.sort(Sym, h.syms, {}, struct {
            fn less(_: void, a: Sym, b: Sym) bool {
                return a.addr < b.addr;
            }
        }.less);
        try h.names.ensureTotalCapacity(gpa, @intCast(h.syms.len));
        // Backwards, so a name's symbols are chained by rising address.
        var i = h.syms.len;
        while (i > 0) {
            i -= 1;
            const entry = h.names.getOrPutAssumeCapacity(h.syms[i].name);
            if (entry.found_existing) h.syms[i].next = entry.value_ptr.*;
            entry.value_ptr.* = @intCast(i);
        }
        return h;
    }

    pub fn deinit(h: *Host) void {
        h.gpa.free(h.syms);
        h.names.deinit(h.gpa);
        h.sections.deinit(h.gpa);
        h.* = undefined;
    }

    fn zoneOf(seg: []const u8, s: *align(1) const object.Section) Zone {
        if (s.isTlvDescriptors()) return .tlv;
        if (std.mem.eql(u8, seg, "__DATA_ZIG") or std.mem.eql(u8, seg, "__BSS_ZIG")) return .unit;
        if (!std.mem.eql(u8, seg, "__DATA")) return .other;
        return switch (s.kind()) {
            .data, .zero => .data,
            else => .other,
        };
    }

    fn zoneAt(h: *const Host, addr: usize) Zone {
        for (h.sections.items) |r| if (addr >= r.lo and addr < r.hi) return r.zone;
        return .other;
    }

    /// The first symbol named `name`: follow `Sym.next` for the others.
    pub fn first(h: *const Host, name: []const u8) u32 {
        return h.names.get(name) orelse none;
    }

    /// A function or variable other code may name: what an object's
    /// undefined symbol means when the program itself defines it.
    pub fn exported(h: *const Host, name: []const u8) ?usize {
        var i = h.first(name);
        var any: ?usize = null;
        while (i != none) : (i = h.syms[i].next) {
            if (h.syms[i].external) return h.syms[i].addr;
            if (any == null) any = h.syms[i].addr;
        }
        return any;
    }

    /// How far a symbol reaches: to the next one, or its section's end.
    pub fn extent(h: *const Host, index: u32) usize {
        const addr = h.syms[index].addr;
        var end: usize = addr;
        for (h.sections.items) |r| {
            if (addr >= r.lo and addr < r.hi) end = r.hi;
        }
        var i: usize = index + 1;
        while (i < h.syms.len and h.syms[i].addr == addr) i += 1;
        if (i < h.syms.len and h.syms[i].addr < end) end = h.syms[i].addr;
        return end - addr;
    }

    /// The symbols at exactly `addr`: a function's names.
    pub fn symbolsAt(h: *const Host, addr: usize) []const Sym {
        var lo: usize = 0;
        var hi: usize = h.syms.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (h.syms[mid].addr < addr) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < h.syms.len and h.syms[end].addr == addr) end += 1;
        return h.syms[lo..end];
    }
};
