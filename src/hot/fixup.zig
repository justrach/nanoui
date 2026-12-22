//! arm64's instructions as a linker patches them: a branch's distance, an
//! `adrp`'s pages, the offset in a page of an `add` or a load, and the stub
//! a branch takes to somewhere out of its reach.
const std = @import("std");

pub const stub_size = 16;

/// `b`/`bl` at `at`, to `to`: within 128 MB either way.
pub fn branch(insn: u32, at: usize, to: usize) error{OutOfReach}!u32 {
    const delta: i64 = @bitCast(to -% at);
    if (delta & 3 != 0 or delta < -(1 << 27) or delta >= (1 << 27)) return error.OutOfReach;
    const imm: u32 = @truncate(@as(u64, @bitCast(delta >> 2)));
    return (insn & 0xfc000000) | (imm & 0x03ffffff);
}

/// `adrp` at `at`, to the page of `to`: within 4 GB either way.
pub fn page(insn: u32, at: usize, to: usize) error{OutOfReach}!u32 {
    const pages: i64 = @as(i64, @bitCast(to >> 12)) - @as(i64, @bitCast(at >> 12));
    if (pages < -(1 << 20) or pages >= (1 << 20)) return error.OutOfReach;
    const imm: u32 = @as(u32, @truncate(@as(u64, @bitCast(pages)))) & 0x1fffff;
    return (insn & 0x9f00001f) | ((imm & 3) << 29) | ((imm >> 2) << 5);
}

/// The 12 bits of `to` within its page, in an `add` as they are, in a load
/// or store divided by what it loads.
pub fn pageOffset(insn: u32, to: usize) error{Misaligned}!u32 {
    var imm: u32 = @intCast(to & 0xfff);
    // Loads and stores with an unsigned offset.
    if (insn & 0x3b000000 == 0x39000000) {
        var shift: u5 = @intCast(insn >> 30);
        // A 128-bit vector's has its size in other bits.
        if (shift == 0 and insn & 0x04800000 == 0x04800000) shift = 4;
        if (imm & ((@as(u32, 1) << shift) - 1) != 0) return error.Misaligned;
        imm >>= shift;
    }
    return (insn & 0xffc003ff) | (imm << 10);
}

/// `add Xd, Xn, #offset` as `ldr Xd, [Xn, #offset]`: the address read from
/// a slot instead of made, for one out of an `adrp`'s reach.
pub fn addToLoad(insn: u32) error{OutOfReach}!u32 {
    // 64-bit `add` of an unshifted immediate, flags untouched.
    if (insn & 0xffc00000 != 0x91000000) return error.OutOfReach;
    return 0xf9400000 | (insn & 0x3ff);
}

/// What a relocation fills in.
pub const Site = enum { branch, page, page_offset };

/// Whether `insn` is what an object has where a relocation of that kind
/// applies: the instruction, with nothing yet in the field to fill.
pub fn unpatched(site: Site, insn: u32) bool {
    return switch (site) {
        .branch => insn & 0x7fffffff == 0x14000000,
        .page => insn & 0xffffffe0 == 0x90000000,
        // An `add` of an immediate, or a load or store by an unsigned offset.
        .page_offset => insn & 0xfffffc00 == 0x91000000 or (insn & 0x3b000000 == 0x39000000 and insn & 0x003ffc00 == 0),
    };
}

/// `ldr x16, 8; br x16; .quad to`: anywhere, by the register calls may clobber.
/// The address is written first and at once, so a stub already in use
/// changes from one target to the other. `at` is 8-byte aligned.
pub fn writeStub(at: [*]u8, to: usize) void {
    @atomicStore(u64, @as(*u64, @ptrCast(@alignCast(at + 8))), to, .release);
    std.mem.writeInt(u32, at[0..4], stub_load, .little);
    std.mem.writeInt(u32, at[4..8], stub_branch, .little);
}

const stub_load = 0x58000050;
const stub_branch = 0xd61f0200;
test "a branch's distance" {
    // bl +8
    try std.testing.expectEqual(@as(u32, 0x94000002), try branch(0x94000000, 0x1000, 0x1008));
    // b -4
    try std.testing.expectEqual(@as(u32, 0x17ffffff), try branch(0x14000000, 0x1000, 0xffc));
    try std.testing.expectError(error.OutOfReach, branch(0x94000000, 0x1000, 0x1000 + (1 << 27)));
    try std.testing.expectError(error.OutOfReach, branch(0x94000000, 0x1000, 0x1002));
}

test "an adrp's pages" {
    // adrp x0, 0: one page on sets immlo to 1.
    try std.testing.expectEqual(@as(u32, 0xb0000000), try page(0x90000000, 0x4000, 0x5008));
    // Four pages back: immhi all ones, immlo 0.
    try std.testing.expectEqual(@as(u32, 0x90ffffe1), try page(0x90000001, 0x8000, 0x4000));
    try std.testing.expectError(error.OutOfReach, page(0x90000000, 0, 1 << 33));
}

test "an offset in a page" {
    // add x0, x0, #0: the offset as it is.
    try std.testing.expectEqual(@as(u32, 0x91048c00), try pageOffset(0x91000000, 0x7123));
    // ldr x0, [x0]: in 8s.
    try std.testing.expectEqual(@as(u32, 0xf9409000), try pageOffset(0xf9400000, 0x7120));
    try std.testing.expectError(error.Misaligned, pageOffset(0xf9400000, 0x7124));
    // ldrb w0, [x0]: in bytes.
    try std.testing.expectEqual(@as(u32, 0x39448c00), try pageOffset(0x39400000, 0x7123));
    // ldr q0, [x0]: in 16s.
    try std.testing.expectEqual(@as(u32, 0x3dc04800), try pageOffset(0x3dc00000, 0x7120));
}

test "a stub's target" {
    var stub: [2]u64 align(16) = .{ 0, 0 };
    writeStub(@ptrCast(&stub), 0xdead0000);
    try std.testing.expectEqual(@as(u64, 0xdead0000), stub[1]);
    try std.testing.expectEqual(@as(u32, 0x58000050), @as(u32, @truncate(stub[0])));
}

test "an add made a load" {
    // add x1, x2, #0 → ldr x1, [x2]
    try std.testing.expectEqual(@as(u32, 0xf9400041), try addToLoad(0x91000041));
    // A 32-bit add, a load: not an address being made.
    try std.testing.expectError(error.OutOfReach, addToLoad(0x11000041));
    try std.testing.expectError(error.OutOfReach, addToLoad(0xf9400041));
}

test "an instruction a relocation is for" {
    // bl 0, b 0; a branch somewhere is the code's own.
    try std.testing.expect(unpatched(.branch, 0x94000000) and unpatched(.branch, 0x14000000));
    try std.testing.expect(!unpatched(.branch, 0x94000002) and !unpatched(.branch, 0xd28001a0));
    // adrp x8, 0
    try std.testing.expect(unpatched(.page, 0x90000008) and !unpatched(.page, 0xb0000008));
    // add x1, x2, #0; ldr x0, [x0]; ldr q0, [x0]; not str x0, [sp, #0x1160]
    try std.testing.expect(unpatched(.page_offset, 0x91000041) and unpatched(.page_offset, 0xf9400000) and unpatched(.page_offset, 0x3dc00000));
    try std.testing.expect(!unpatched(.page_offset, 0xf908b3e0) and !unpatched(.page_offset, 0x91001041));
}
