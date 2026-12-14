//! A Mach-O relocatable object (arm64) read where it lies: its sections, its
//! symbols and each section's relocations. What `link.zig` links into the
//! running program. The format's own structs, since nothing here needs more
//! of `std.macho` than their layout.
const std = @import("std");

pub const Header = extern struct { magic: u32, cputype: u32, cpusubtype: u32, filetype: u32, ncmds: u32, sizeofcmds: u32, flags: u32, reserved: u32 };
pub const LoadCommand = extern struct { cmd: u32, cmdsize: u32 };
pub const Segment = extern struct { cmd: u32, cmdsize: u32, segname: [16]u8, vmaddr: u64, vmsize: u64, fileoff: u64, filesize: u64, maxprot: u32, initprot: u32, nsects: u32, flags: u32 };
pub const Symtab = extern struct { cmd: u32, cmdsize: u32, symoff: u32, nsyms: u32, stroff: u32, strsize: u32 };

pub const magic_64: u32 = 0xfeedfacf;
pub const cpu_arm64: u32 = 0x0100000c;
pub const lc_segment_64: u32 = 0x19;
pub const lc_symtab: u32 = 0x2;
const file_object: u32 = 1;

pub const Section = extern struct {
    sectname: [16]u8,
    segname: [16]u8,
    addr: u64,
    size: u64,
    offset: u32,
    alignment: u32,
    reloff: u32,
    nreloc: u32,
    flags: u32,
    reserved1: u32,
    reserved2: u32,
    reserved3: u32,

    /// What the linker does with a section.
    pub const Kind = enum {
        /// Debug information and unwind tables: not loaded.
        skip,
        code,
        /// Read-only once linked: literals, tables of pointers.
        constant,
        /// The program's variables.
        data,
        /// Variables that start as zeros: no bytes in the file.
        zero,
        /// Thread-local variables: the program's own are used, never these.
        tlv,
    };

    pub fn name(s: *align(1) const Section) []const u8 {
        return fixed(&s.sectname);
    }

    pub fn segment(s: *align(1) const Section) []const u8 {
        return fixed(&s.segname);
    }

    pub fn kind(s: *align(1) const Section) Kind {
        const flags = s.flags;
        const debug = 0x02000000;
        if (flags & debug != 0) return .skip;
        const seg = s.segment();
        const sect = s.name();
        if (eql(seg, "__DWARF") or eql(seg, "__LD")) return .skip;
        if (eql(sect, "__eh_frame") or eql(sect, "__compact_unwind")) return .skip;
        switch (flags & 0xff) {
            // Thread-local values, zeros, descriptors, pointers and initializers.
            0x11, 0x12, 0x13, 0x14, 0x15 => return .tlv,
            // Zero fill, and its gigabyte kind.
            0x1, 0xc => return .zero,
            else => {},
        }
        const pure_instructions = 0x80000000;
        const some_instructions = 0x400;
        if (flags & (pure_instructions | some_instructions) != 0) return .code;
        if (eql(seg, "__DATA") and !eql(sect, "__const")) return .data;
        return .constant;
    }

    /// The descriptors of thread-local variables (`__thread_vars`).
    pub fn isTlvDescriptors(s: *align(1) const Section) bool {
        return s.flags & 0xff == 0x13;
    }
};

pub const Nlist = extern struct {
    strx: u32,
    kind: u8,
    sect: u8,
    desc: u16,
    value: u64,

    pub const Type = enum { undefined, absolute, section, other };

    /// A debugger's entry, not a symbol.
    pub fn isStab(n: Nlist) bool {
        return n.kind & 0xe0 != 0;
    }

    pub fn external(n: Nlist) bool {
        return n.kind & 0x01 != 0;
    }

    pub fn @"type"(n: Nlist) Type {
        if (n.isStab()) return .other;
        return switch (n.kind & 0x0e) {
            0x0 => .undefined,
            0x2 => .absolute,
            0xe => .section,
            else => .other,
        };
    }
};

pub const Reloc = struct {
    /// From the section's start.
    offset: u32,
    /// A symbol's index, or a section's ordinal (from 1) when not `external`.
    /// An `addend`'s value is here too.
    symbol: u24,
    pcrel: bool,
    /// The fixup is 1 << length bytes.
    length: u2,
    external: bool,
    kind: Kind,

    pub const Kind = enum(u4) { unsigned, subtractor, branch26, page21, pageoff12, got_load_page21, got_load_pageoff12, pointer_to_got, tlvp_load_page21, tlvp_load_pageoff12, addend, _ };

    pub fn decode(raw: *const [8]u8) Reloc {
        const address = std.mem.readInt(u32, raw[0..4], .little);
        const word = std.mem.readInt(u32, raw[4..8], .little);
        return .{
            .offset = address,
            .symbol = @truncate(word),
            .pcrel = (word >> 24) & 1 != 0,
            .length = @truncate(word >> 25),
            .external = (word >> 27) & 1 != 0,
            .kind = @fromBackingInt(@intCast(@as(u4, @truncate(word >> 28)))),
        };
    }

    /// An `addend`'s 24 bits as the signed number they are.
    pub fn addend(r: Reloc) i64 {
        return @as(i24, @bitCast(r.symbol));
    }
};

pub const Object = struct {
    bytes: []const u8,
    sections: []align(1) const Section,
    symbols: []align(1) const Nlist,
    strings: []const u8,

    pub const Error = error{ NotAnObject, Truncated };

    /// Reads `bytes`, which must outlive the object: nothing is copied.
    pub fn parse(bytes: []const u8) Error!Object {
        if (bytes.len < @sizeOf(Header)) return error.Truncated;
        const header = std.mem.bytesToValue(Header, bytes[0..@sizeOf(Header)]);
        if (header.magic != magic_64 or header.cputype != cpu_arm64 or header.filetype != file_object) return error.NotAnObject;
        var o: Object = .{ .bytes = bytes, .sections = &.{}, .symbols = &.{}, .strings = "" };
        var at: usize = @sizeOf(Header);
        const end = at + header.sizeofcmds;
        if (end > bytes.len) return error.Truncated;
        for (0..header.ncmds) |_| {
            if (at + @sizeOf(LoadCommand) > end) return error.Truncated;
            const lc = std.mem.bytesToValue(LoadCommand, bytes[at..][0..@sizeOf(LoadCommand)]);
            if (lc.cmdsize < @sizeOf(LoadCommand) or at + lc.cmdsize > end) return error.Truncated;
            if (lc.cmd == lc_segment_64 and o.sections.len == 0) {
                // An object has one segment, without a name, holding every section.
                if (lc.cmdsize < @sizeOf(Segment)) return error.Truncated;
                const seg = std.mem.bytesToValue(Segment, bytes[at..][0..@sizeOf(Segment)]);
                const from = at + @sizeOf(Segment);
                const len = @as(usize, seg.nsects) * @sizeOf(Section);
                if (from + len > at + lc.cmdsize) return error.Truncated;
                o.sections = std.mem.bytesAsSlice(Section, bytes[from..][0..len]);
            } else if (lc.cmd == lc_symtab) {
                if (lc.cmdsize < @sizeOf(Symtab)) return error.Truncated;
                const st = std.mem.bytesToValue(Symtab, bytes[at..][0..@sizeOf(Symtab)]);
                const len = @as(usize, st.nsyms) * @sizeOf(Nlist);
                if (@as(usize, st.symoff) + len > bytes.len or @as(usize, st.stroff) + st.strsize > bytes.len) return error.Truncated;
                o.symbols = std.mem.bytesAsSlice(Nlist, bytes[st.symoff..][0..len]);
                o.strings = bytes[st.stroff..][0..st.strsize];
            }
            at += lc.cmdsize;
        }
        // A file still being written has its header before its contents.
        for (o.sections) |*s| {
            const k = s.kind();
            if (k != .skip and k != .zero and k != .tlv and @as(usize, s.offset) + s.size > bytes.len) return error.Truncated;
            if (@as(usize, s.reloff) + @as(usize, s.nreloc) * 8 > bytes.len) return error.Truncated;
        }
        return o;
    }

    pub fn symbolName(o: *const Object, n: Nlist) []const u8 {
        return nameAt(o.strings, n.strx);
    }

    pub fn contents(o: *const Object, s: *align(1) const Section) []const u8 {
        return o.bytes[s.offset..][0..s.size];
    }

    pub fn reloc(o: *const Object, s: *align(1) const Section, index: usize) Reloc {
        return .decode(o.bytes[s.reloff + index * 8 ..][0..8]);
    }
};

/// The name at `strx` in a string table: up to its zero.
pub fn nameAt(strings: []const u8, strx: u32) []const u8 {
    if (strx >= strings.len) return "";
    return std.mem.sliceTo(strings[strx..], 0);
}

fn fixed(raw: *const [16]u8) []const u8 {
    return std.mem.sliceTo(raw, 0);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "a relocation's packed fields" {
    // BRANCH26 to symbol 0x1234 at offset 0x40: pc-relative, 4 bytes, external.
    const word: u32 = 0x1234 | (1 << 24) | (2 << 25) | (1 << 27) | (2 << 28);
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u32, raw[0..4], 0x40, .little);
    std.mem.writeInt(u32, raw[4..8], word, .little);
    const r: Reloc = .decode(&raw);
    try std.testing.expectEqual(@as(u32, 0x40), r.offset);
    try std.testing.expectEqual(@as(u24, 0x1234), r.symbol);
    try std.testing.expect(r.pcrel and r.external);
    try std.testing.expectEqual(@as(u2, 2), r.length);
    try std.testing.expectEqual(Reloc.Kind.branch26, r.kind);
    // An addend of -8 in the symbol's bits.
    const neg: Reloc = .{ .offset = 0, .symbol = @bitCast(@as(i24, -8)), .pcrel = false, .length = 2, .external = false, .kind = .addend };
    try std.testing.expectEqual(@as(i64, -8), neg.addend());
}

test "what is not an object is refused" {
    try std.testing.expectError(error.Truncated, Object.parse("short"));
    var zeros: [64]u8 = @splat(0);
    try std.testing.expectError(error.NotAnObject, Object.parse(&zeros));
}
