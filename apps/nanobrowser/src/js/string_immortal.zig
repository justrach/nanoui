//! Immortal pre-hashed strings for `script_cache`, fast ASCII interning for `Lexer`,
//! and UTF-16 `Units` / UTF-8 `Builder` helpers split out of `string.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const s_mod = @import("string.zig");
const JSString = s_mod.JSString;
const PropKey = @import("value.zig").PropKey;
const Vm = @import("vm.zig").Vm;
const Error = @import("vm.zig").Error;

pub const no_index_key: u32 = std.math.maxInt(u32);

/// Pre-scanned, pre-hashed string metadata living in `script_cache`'s immortal arena.
pub const PrehashedStr = struct {
    bytes: []const u8,
    hash: u64,
    len16: u32,
    idx_key: u32,
    is_ascii: bool,
    has_lone: bool,
};

pub const PrehashedAdapter = struct {
    pub inline fn hash(_: @This(), k: PrehashedStr) u64 {
        return k.hash;
    }
    pub inline fn eql(_: @This(), a: PrehashedStr, b: []const u8) bool {
        return (a.bytes.ptr == b.ptr and a.bytes.len == b.len) or std.mem.eql(u8, a.bytes, b);
    }
};

/// Copies `raw` into `arena` (sanitizing invalid WTF-8 once if needed) and precomputes
/// its Wyhash, UTF-16 length, ASCII / lone-surrogate flags, and canonical index key.
pub fn prepareImmortal(arena: Allocator, raw: []const u8) Allocator.Error!PrehashedStr {
    const r = s_mod.scanBytes(raw);
    const bytes: []const u8 = if (r.valid)
        try arena.dupe(u8, raw)
    else blk: {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var tmp: [4]u8 = undefined;
        while (i < raw.len) {
            const d = s_mod.decode(raw, i);
            i += d.len;
            const n = s_mod.encode(d.cp, &tmp);
            try out.appendSlice(arena, tmp[0..n]);
        }
        break :blk try out.toOwnedSlice(arena);
    };
    const final_scan = if (r.valid) r else s_mod.scanBytes(bytes);
    const is_ascii = final_scan.len16 == bytes.len;
    return .{
        .bytes = bytes,
        .hash = std.hash_map.hashString(bytes),
        .len16 = @intCast(final_scan.len16),
        .idx_key = if (is_ascii) (s_mod.parseIndex(bytes) orelse no_index_key) else no_index_key,
        .is_ascii = is_ascii,
        .has_lone = final_scan.has_lone,
    };
}

/// Interns a pre-scanned, pre-hashed string backed by immortal `script_cache` memory.
pub fn internImmortal(vm: *Vm, p: PrehashedStr) Error!*JSString {
    if (p.bytes.len == 0) return vm.empty;
    if (p.bytes.len == 1 and p.is_ascii) return vm.char_strs[p.bytes[0]];
    if (vm.atoms.getAdapted(p, PrehashedAdapter{})) |a| return a;
    try vm.atoms.ensureUnusedCapacity(vm.gpa, 1);
    const s = try s_mod.allocSlabOnly(vm, p.is_ascii, p.bytes.ptr, p.bytes.len, p.len16);
    s.has_lone = p.has_lone;
    s.is_atom = true;
    s.key = if (p.idx_key != no_index_key) PropKey.fromIndex(p.idx_key) else PropKey.fromAtom(s);
    const gop = vm.atoms.getOrPutAssumeCapacityAdapted(p, PrehashedAdapter{});
    gop.key_ptr.* = p.bytes;
    gop.value_ptr.* = s;
    return s;
}

/// Instantiates a non-atom string constant directly borrowing immortal `script_cache` bytes.
pub fn fromImmortal(vm: *Vm, p: PrehashedStr) Error!*JSString {
    if (p.bytes.len == 0) return vm.empty;
    if (p.bytes.len == 1 and p.is_ascii) return vm.char_strs[p.bytes[0]];
    const s = try s_mod.allocSlabOnly(vm, p.is_ascii, p.bytes.ptr, p.bytes.len, p.len16);
    s.has_lone = p.has_lone;
    return s;
}

/// Interns bytes already verified to be pure ASCII (`< 0x80`), hashing once.
pub fn internAscii(vm: *Vm, bytes: []const u8) Error!*JSString {
    if (bytes.len == 0) return vm.empty;
    if (bytes.len == 1) return vm.char_strs[bytes[0]];
    const p = PrehashedStr{
        .bytes = bytes,
        .hash = std.hash_map.hashString(bytes),
        .len16 = @intCast(bytes.len),
        .idx_key = no_index_key,
        .is_ascii = true,
        .has_lone = false,
    };
    if (vm.atoms.getAdapted(p, PrehashedAdapter{})) |a| return a;
    try vm.atoms.ensureUnusedCapacity(vm.gpa, 1);
    if (bytes.len <= s_mod.inline_bytes) {
        const s = try s_mod.allocSlabOnly(vm, true, undefined, bytes.len, bytes.len);
        @memcpy(s.inline_buf[0..bytes.len], bytes);
        s.ptr = &s.inline_buf;
        s.is_atom = true;
        s.key = if (s_mod.parseIndex(bytes)) |idx| PropKey.fromIndex(idx) else PropKey.fromAtom(s);
        const gop = vm.atoms.getOrPutAssumeCapacityAdapted(p, PrehashedAdapter{});
        gop.key_ptr.* = s.inline_buf[0..bytes.len];
        gop.value_ptr.* = s;
        return s;
    }
    const copy = try vm.gpa.dupe(u8, bytes);
    errdefer vm.gpa.free(copy);
    const s = try s_mod.allocHeap(vm, true, copy.ptr, copy.len, copy.len);
    s.owns = true;
    s.is_atom = true;
    s.key = if (s_mod.parseIndex(copy)) |idx| PropKey.fromIndex(idx) else PropKey.fromAtom(s);
    const gop = vm.atoms.getOrPutAssumeCapacityAdapted(p, PrehashedAdapter{});
    gop.key_ptr.* = copy;
    gop.value_ptr.* = s;
    return s;
}

/// UTF-16 units of any string; ascii ones are widened into a temporary.
pub const Units = struct {
    items: []const u16,
    owned: bool,
    pub fn deinit(u: Units, vm: *Vm) void {
        if (u.owned) vm.gpa.free(u.items);
    }
};

pub fn toUnits(vm: *Vm, s: *JSString) Error!Units {
    if (!s.is_ascii) return .{ .items = try s.units(vm), .owned = false };
    const b = try s.flat(vm);
    const out = try vm.gpa.alloc(u16, b.len);
    for (b, out) |c, *o| o.* = c;
    return .{ .items = out, .owned = true };
}

pub fn scanBytesSlow(b: []const u8) s_mod.Scan {
    var r = s_mod.Scan{ .len16 = 0, .has_lone = false, .valid = true };
    var i: usize = 0;
    while (i < b.len) {
        while (i + 16 <= b.len) {
            const v: @Vector(16, u8) = @as(*align(1) const [16]u8, @ptrCast(b.ptr + i)).*;
            if ((@reduce(.Or, v) & 0x80) != 0) break;
            r.len16 += 16;
            i += 16;
        }
        while (i < b.len and b[i] < 0x80) {
            r.len16 += 1;
            i += 1;
        }
        if (i >= b.len) break;
        const d = s_mod.decode(b, i);
        if (d.cp == 0xFFFD and d.len == 1) r.valid = false;
        if (d.cp >= 0xD800 and d.cp < 0xE000) r.has_lone = true;
        r.len16 += if (d.cp >= 0x10000) 2 else 1;
        i += d.len;
    }
    return r;
}

/// Grows a UTF-8 result piece by piece, then adopts it as a string.
pub const Builder = struct {
    vm: *Vm,
    buf: std.ArrayList(u8) = .empty,
    all_ascii: bool = true,

    pub fn init(vm: *Vm) Builder {
        return .{ .vm = vm };
    }
    pub fn deinit(b: *Builder) void {
        b.buf.deinit(b.vm.gpa);
    }
    pub fn bytes(b: *Builder, s: []const u8) Error!void {
        if (b.all_ascii and !s_mod.isAscii(s)) b.all_ascii = false;
        try b.buf.appendSlice(b.vm.gpa, s);
    }
    pub fn byte(b: *Builder, c: u8) Error!void {
        if (c >= 0x80) b.all_ascii = false;
        try b.buf.append(b.vm.gpa, c);
    }
    pub fn str(b: *Builder, s: *JSString) Error!void {
        if (!s.is_ascii) b.all_ascii = false;
        try b.buf.appendSlice(b.vm.gpa, try s.flat(b.vm));
    }
    pub fn sub(b: *Builder, s: *JSString, start: usize, end: usize) Error!void {
        if (start >= end) return;
        if (s.is_ascii) {
            try b.buf.appendSlice(b.vm.gpa, (try s.flat(b.vm))[start..end]);
        } else {
            try b.str(try s_mod.substring(b.vm, s, start, end));
        }
    }
    pub fn cp(b: *Builder, c: u32) Error!void {
        if (c < 0x80) {
            try b.buf.append(b.vm.gpa, @intCast(c));
            return;
        }
        b.all_ascii = false;
        var t: [4]u8 = undefined;
        const n = s_mod.encode(c, &t);
        try b.buf.appendSlice(b.vm.gpa, t[0..n]);
    }
    pub fn print(b: *Builder, comptime f: []const u8, args: anytype) Error!void {
        var t: [128]u8 = undefined;
        try b.bytes(std.fmt.bufPrint(&t, f, args) catch unreachable);
    }
    pub fn finish(b: *Builder) Error!*JSString {
        const n = b.buf.items.len;
        if (n == 0) return b.vm.empty;
        if (b.all_ascii) {
            if (n == 1) return b.vm.char_strs[b.buf.items[0]];
            if (n > s_mod.max_length) return b.vm.throwError(.RangeError, "Invalid string length");
            if (n <= s_mod.inline_bytes) {
                const s = try s_mod.allocSlabOnly(b.vm, true, undefined, n, n);
                @memcpy(s.inline_buf[0..n], b.buf.items);
                s.ptr = &s.inline_buf;
                return s;
            }
            const owned = try b.buf.toOwnedSlice(b.vm.gpa);
            errdefer b.vm.gpa.free(owned);
            const s = try s_mod.allocHeap(b.vm, true, owned.ptr, n, n);
            s.owns = true;
            return s;
        }
        if (n <= s_mod.inline_bytes) return s_mod.fromUtf8(b.vm, b.buf.items);
        return s_mod.adopt(b.vm, try b.buf.toOwnedSlice(b.vm.gpa));
    }
};
