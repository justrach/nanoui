//! Memory for new code and its constants, near enough to the program that
//! an `adrp` in one reaches the other (within 4 GB, both ways).
const std = @import("std");
const builtin = @import("builtin");

/// Apple silicon's pages.
pub const page = 16384;

extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;

const prot_read = 1;
const prot_write = 2;
const prot_exec = 4;
const map_private = 0x0002;
const map_anon = 0x1000;
const map_jit = 0x0800;

/// Pages a terabyte up, for what a load only reads and works out (the
/// object's bytes, its atoms): left to the kernel, they take the free room
/// near the program, which the code and data loaded must be in reach of.
pub const far: std.mem.Allocator = .{ .ptr = undefined, .vtable = &far_vtable };

const far_vtable: std.mem.Allocator.VTable = .{ .alloc = farAlloc, .resize = farResize, .remap = farRemap, .free = farFree };
const far_hint = 1 << 40;

fn farAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() > page) return null;
    const got = mmap(@ptrFromInt(far_hint), std.mem.alignForward(usize, @max(len, 1), page), prot_read | prot_write, map_private | map_anon, -1, 0);
    if (got == null or @intFromPtr(got) == std.math.maxInt(usize)) return null;
    return @ptrCast(got.?);
}

fn farResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    return std.mem.alignForward(usize, new_len, page) <= std.mem.alignForward(usize, memory.len, page);
}

fn farRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
    return if (farResize(ctx, memory, alignment, new_len, ret)) memory.ptr else null;
}

fn farFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    _ = munmap(memory.ptr, std.mem.alignForward(usize, @max(memory.len, 1), page));
}

/// How far apart two addresses may be and still be reached by `adrp`, less a margin.
pub const reach = 0xf000_0000;

pub const Kind = enum {
    /// Read and written; never run.
    data,
    /// Code: written while `writable(true)`, run otherwise (`MAP_JIT`).
    code,
};

/// `len` bytes of zeros at `hint`, or wherever after it the kernel has room.
pub fn map(len: usize, kind: Kind, hint: usize) ![]u8 {
    const size = std.mem.alignForward(usize, @max(len, 1), page);
    const prot: c_int = if (kind == .code) prot_read | prot_write | prot_exec else prot_read | prot_write;
    const flags: c_int = if (kind == .code) map_private | map_anon | map_jit else map_private | map_anon;
    const got = mmap(@ptrFromInt(std.mem.alignForward(usize, hint, page)), size, prot, flags, -1, 0);
    if (got == null or @intFromPtr(got) == std.math.maxInt(usize)) return error.OutOfMemory;
    return @as([*]u8, @ptrCast(got.?))[0..size];
}

extern "c" var mach_task_self_: u32;
extern "c" fn mach_vm_allocate(task: u32, addr: *u64, size: u64, flags: c_int) c_int;

/// `len` bytes of zeros at exactly `addr`, or nothing when any of it is taken.
fn mapAt(len: usize, addr: usize) ?[]u8 {
    var at: u64 = addr;
    // No flags: at this address, and never over what is there.
    if (mach_vm_allocate(mach_task_self_, &at, len, 0) != 0) return null;
    return @as([*]u8, @ptrFromInt(addr))[0..len];
}

/// How far apart the places tried for data are.
const stride = 16 << 20;

/// `len` bytes for data that all of `code` reaches: after it, or the
/// nearest room on either side. The kernel is not asked where: a hint only
/// helps while the place it names is free, and in an app that has run a
/// while the room after its code often is not. So each place in reach is
/// tried in turn, nearest first.
pub fn mapBeside(len: usize, code: []const u8) ![]u8 {
    const size = std.mem.alignForward(usize, @max(len, 1), page);
    const start = @intFromPtr(code.ptr);
    const end = std.mem.alignForward(usize, start + code.len, page);
    // Nothing is ever below the program's first page (4 GB).
    const floor = 1 << 32;
    var up = end;
    var down = if (start >= floor + size) start - size else 0;
    while (true) {
        const above = reaches(code, up + size);
        const below = down >= floor and reaches(code, down);
        if (!above and !below) return error.OutOfReach;
        if (above) {
            if (mapAt(size, up)) |got| return got;
            up += stride;
        }
        if (below) {
            if (mapAt(size, down)) |got| return got;
            down = if (down >= floor + stride) down - stride else 0;
        }
    }
}

/// Whether an `adrp` anywhere in `code` reaches `to`.
pub fn reaches(code: []const u8, to: usize) bool {
    const start = @intFromPtr(code.ptr);
    const distance = if (to > start) to - start else start - to;
    return distance + code.len < reach;
}

pub fn unmap(memory: []u8) void {
    _ = munmap(memory.ptr, memory.len);
}

/// Lets this thread write code (`true`) or run it (`false`): Apple silicon
/// never allows both at once. Other threads keep running code meanwhile.
pub fn writable(on: bool) void {
    if (comptime builtin.cpu.arch == .aarch64) pthread_jit_write_protect_np(if (on) 0 else 1);
}

/// Code just written is what the processor runs from here on.
pub fn flush(code: []u8) void {
    sys_icache_invalidate(code.ptr, code.len);
}

test "far pages are far" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const b = try far.alloc(u8, 3 * page + 1);
    defer far.free(b);
    b[b.len - 1] = 1;
    try std.testing.expect(@intFromPtr(b.ptr) >= 1 << 36);
}

test "data goes in the nearest room that the code reaches" {
    if (comptime !(builtin.os.tag == .macos and builtin.cpu.arch == .aarch64)) return error.SkipZigTest;
    const code = try map(4 * page, .code, 0);
    defer unmap(code);
    const after = @intFromPtr(code.ptr) + code.len;
    // Free room right after the code: there.
    const first = try mapBeside(page, code);
    defer unmap(first);
    try std.testing.expect(reaches(code, @intFromPtr(first.ptr)) and reaches(code, @intFromPtr(first.ptr) + first.len));
    // That place is now taken (by `first`, or by whatever was there already):
    // the next is somewhere else in reach, and no part of it is in use.
    const second = try mapBeside(3 * page, code);
    defer unmap(second);
    try std.testing.expect(reaches(code, @intFromPtr(second.ptr)) and reaches(code, @intFromPtr(second.ptr) + second.len));
    try std.testing.expect(@intFromPtr(second.ptr) != after);
    const a = @intFromPtr(first.ptr);
    const b = @intFromPtr(second.ptr);
    try std.testing.expect(b >= a + first.len or b + second.len <= a);
    for (second) |byte| try std.testing.expectEqual(0, byte);
    second[0] = 1;
}
