//! Shared ARM64 Baseline JIT tight batch loops for `Array.prototype.forEach`,
//! `Array.prototype.map`, and `Array.prototype.filter` callbacks, bypassing
//! per-element C<->JIT frames.

const std = @import("std");
const bc = @import("bytecode.zig");
const fr = @import("frame.zig");
const Frame = fr.Frame;
const objmod = @import("object.zig");
const Object = objmod.Object;
const Value = @import("value.zig").Value;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const jit = @import("jit.zig");
const stub_mod = @import("jit_arm64_stub.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

comptime {
    std.debug.assert(@offsetOf(bc.FuncProto, "code") % 8 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "jit_fast_fn") % 8 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "nlocals") % 4 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "nparams") % 2 == 0);
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@offsetOf(Object, "elems_len") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "elems_cap") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "arr_len") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "elems") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "env") % 8 == 0);
    std.debug.assert(@offsetOf(Frame, "fp") % 8 == 0);
    std.debug.assert(@offsetOf(Frame, "pc") % 8 == 0);
    std.debug.assert(@offsetOf(Frame, "env") % 8 == 0);
    std.debug.assert(@offsetOf(Frame, "func") % 8 == 0);
    std.debug.assert(@offsetOf(Vm, "budget") % 4 == 0);
    std.debug.assert(@offsetOf(Vm, "sp") % 8 == 0);
}

pub const ArrayCbStubFn = *const fn (
    vm: *Vm,
    f: *Frame,
    bp: [*]Value,
    sp_in: [*]Value,
    o: *Object,
    n: usize,
    out_arr: ?*Object,
    o_val_bits: u64,
) callconv(.c) jit.JitResult;

const Mode = enum { for_each, map, filter };

var cached_for_each_stub: ?*const anyopaque = null;
var cached_map_stub: ?*const anyopaque = null;
var cached_filter_stub: ?*const anyopaque = null;

pub fn getFastForEachStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_for_each_stub) |s| return s;
    cached_for_each_stub = buildArrayCbStub(.for_each);
    return cached_for_each_stub;
}

pub fn getFastMapStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_map_stub) |s| return s;
    cached_map_stub = buildArrayCbStub(.map);
    return cached_map_stub;
}

pub fn getFastFilterStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_filter_stub) |s| return s;
    cached_filter_stub = buildArrayCbStub(.filter);
    return cached_filter_stub;
}

inline fn patch14(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x3FFF) << 5;
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

fn buildArrayCbStub(comptime mode: Mode) ?*const anyopaque {
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };

    // C-ABI prologue with 160B frame: save x29..x30, x19..x28, and 8 spill slots.
    e.stpPre64(29, 30, 31, -20);
    e.addImm64(29, 31, 0);
    e.stpOffset64(19, 20, 31, 2);
    e.stpOffset64(21, 22, 31, 4);
    e.stpOffset64(23, 24, 31, 6);
    e.stpOffset64(25, 26, 31, 8);
    e.stpOffset64(27, 28, 31, 10);

    e.mov64(19, 0); // vm
    e.mov64(20, 1); // f
    e.mov64(21, 2); // bp
    e.mov64(23, 3); // sp_in
    e.movz(24, 0, 0); // i = 0
    e.movz(25, 0xFFF9, 3); // T_INT
    e.movz(26, 2, 0);
    e.movk(26, 0xFFFA, 3); // Value.false
    e.movz(27, 0xFFFB, 3); // T_OBJECT
    e.mov64(28, 5); // n

    e.strImm64(4, 31, 12); // o
    e.strImm64(6, 31, 13); // out_arr
    e.strImm64(7, 31, 14); // o_val_bits

    e.ldrImm64(8, 20, @intCast(@offsetOf(Frame, "fp") / 8));
    e.ldrImm64(9, 8, @intCast(@offsetOf(bc.FuncProto, "jit_fast_fn") / 8));
    const b_no_jfast = e.len;
    e.cbz64(9, 0);
    e.strImm64(9, 31, 15);

    // Bail immediately if vm.budget <= 0; otherwise clamp iterations to budget.
    e.ldrImm32(9, 19, @intCast(@offsetOf(Vm, "budget") / 4));
    e.cmpReg32(9, 31);
    const b_budget = e.len;
    e.bCond(.le, 0);
    e.cmpReg64(28, 9);
    e.csel64(28, 28, 9, .lo);

    // Hoist loop-invariant callback metadata into spill slots 16..19.
    e.ldrImm64(10, 8, @intCast(@offsetOf(bc.FuncProto, "code") / 8));
    e.strImm64(10, 31, 16);
    e.ldrImm64(10, 20, @intCast(@offsetOf(Frame, "func") / 8));
    e.ldrImm64(10, 10, @intCast(@offsetOf(Object, "env") / 8));
    e.strImm64(10, 31, 17);
    e.ldrImm32(10, 8, @intCast(@offsetOf(bc.FuncProto, "nlocals") / 4));
    e.strImm64(10, 31, 18);
    e.ldrhImm(11, 8, @intCast(@offsetOf(bc.FuncProto, "nparams") / 2));
    e.strImm64(11, 31, 19);

    const loop_top = e.len;
    e.cmpReg64(24, 28);
    const b_done = e.len;
    e.bCond(.hs, 0);

    // Re-read o.flags/elems_len/elems each iteration in case cb mutates o.
    e.ldrImm64(10, 31, 12);
    e.ldrhImm(11, 10, @intCast(@offsetOf(Object, "flags") / 2));
    const b_exotic = e.len;
    e.tbnz32(11, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    e.ldrImm32(11, 10, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg64(24, 11);
    const b_oob = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(10, 10, @intCast(@offsetOf(Object, "elems") / 8));
    e.ldrRegScaled64(12, 10, 24);
    e.addImm64(13, 26, 2);
    e.cmpReg64(12, 13);
    const b_hole = e.len;
    e.bCond(.eq, 0);

    var b_cap: u32 = 0;
    if (mode == .map) {
        e.ldrImm64(10, 31, 13);
        e.ldrImm32(11, 10, @intCast(@offsetOf(Object, "elems_cap") / 4));
        e.cmpReg64(24, 11);
        b_cap = e.len;
        e.bCond(.hs, 0);
    } else if (mode == .filter) {
        e.ldrImm64(10, 31, 13);
        e.ldrImm32(11, 10, @intCast(@offsetOf(Object, "elems_len") / 4));
        e.ldrImm32(13, 10, @intCast(@offsetOf(Object, "elems_cap") / 4));
        e.cmpReg32(11, 13);
        b_cap = e.len;
        e.bCond(.hs, 0);
        // Save element `v` in scratch slot below `base` (`bp[-3]`).
        e.stur64(12, 21, -24);
    }

    // Fill bp[0..filled] with (v, i, o) and bp[filled..nlocals] with undefined.
    e.ldrImm64(10, 31, 18);
    e.ldrImm64(11, 31, 19);
    const b_zero_locals = e.len;
    e.cbz32(10, 0);
    e.subImm64(13, 26, 2);
    const b_p0 = e.len;
    e.cbz32(11, 0);
    e.strImm64(12, 21, 0);
    e.cmpImm64(11, 1);
    const b_p1 = e.len;
    e.bCond(.eq, 0);
    e.orrReg64(14, 24, 25);
    e.strImm64(14, 21, 1);
    e.cmpImm64(11, 2);
    const b_p2 = e.len;
    e.bCond(.eq, 0);
    e.ldrImm64(14, 31, 14);
    e.strImm64(14, 21, 2);
    e.movz(14, 3, 0);
    const b_to_cl1 = e.len;
    e.bImm(0);

    patch19(&e, b_p0, e.len);
    e.movz(14, 0, 0);
    const b_to_cl2 = e.len;
    e.bImm(0);
    patch19(&e, b_p1, e.len);
    e.movz(14, 1, 0);
    const b_to_cl3 = e.len;
    e.bImm(0);
    patch19(&e, b_p2, e.len);
    e.movz(14, 2, 0);

    const cl_loop = e.len;
    patch26(&e, b_to_cl1, cl_loop);
    patch26(&e, b_to_cl2, cl_loop);
    patch26(&e, b_to_cl3, cl_loop);
    e.cmpReg32(14, 10);
    const b_cl_done = e.len;
    e.bCond(.hs, 0);
    e.strRegScaled64(13, 21, 14);
    e.addImm64(14, 14, 1);
    e.bImm(@as(i32, @intCast(cl_loop)) - @as(i32, @intCast(e.len)));

    const clear_done = e.len;
    patch19(&e, b_zero_locals, clear_done);
    patch19(&e, b_cl_done, clear_done);

    // Reset f.pc, f.env, vm.sp, x22, x8 (= f.fp), then call fp.jit_fast_fn.
    e.ldrImm64(10, 31, 16);
    e.strImm64(10, 20, @intCast(@offsetOf(Frame, "pc") / 8));
    e.ldrImm64(10, 31, 17);
    e.strImm64(10, 20, @intCast(@offsetOf(Frame, "env") / 8));
    e.strImm64(23, 19, @intCast(@offsetOf(Vm, "sp") / 8));
    e.mov64(22, 23);
    e.ldrImm64(8, 20, @intCast(@offsetOf(Frame, "fp") / 8));
    e.ldrImm64(9, 31, 15);
    e.blr(9);

    const b_err = e.len;
    e.cbnz64(1, 0);

    if (mode == .map) {
        e.ldrImm64(10, 31, 13);
        e.ldrImm64(11, 10, @intCast(@offsetOf(Object, "elems") / 8));
        e.strRegScaled64(0, 11, 24);
        e.addImm64(11, 24, 1);
        e.strImm32(11, 10, @intCast(@offsetOf(Object, "elems_len") / 4));
        e.strImm32(11, 10, @intCast(@offsetOf(Object, "arr_len") / 4));
    } else if (mode == .filter) {
        e.emitTruthyTest();
        const b_skip_append = e.len;
        e.cbz64(2, 0);
        e.ldrImm64(10, 31, 13);
        e.ldrImm32(11, 10, @intCast(@offsetOf(Object, "elems_len") / 4));
        e.ldrImm64(13, 10, @intCast(@offsetOf(Object, "elems") / 8));
        e.ldur64(12, 21, -24);
        e.strRegScaled64(12, 13, 11);
        e.addImm64(11, 11, 1);
        e.strImm32(11, 10, @intCast(@offsetOf(Object, "elems_len") / 4));
        e.strImm32(11, 10, @intCast(@offsetOf(Object, "arr_len") / 4));
        patch19(&e, b_skip_append, e.len);
    }
    e.addImm64(24, 24, 1);
    e.bImm(@as(i32, @intCast(loop_top)) - @as(i32, @intCast(e.len)));

    const bail_idx = e.len;
    patch19(&e, b_no_jfast, bail_idx);
    patch19(&e, b_done, bail_idx);
    patch19(&e, b_budget, bail_idx);
    patch14(&e, b_exotic, bail_idx);
    patch19(&e, b_oob, bail_idx);
    patch19(&e, b_hole, bail_idx);
    if (mode != .for_each) patch19(&e, b_cap, bail_idx);
    e.ldrImm32(9, 19, @intCast(@offsetOf(Vm, "budget") / 4));
    e.subsReg32(9, 9, 24);
    e.strImm32(9, 19, @intCast(@offsetOf(Vm, "budget") / 4));
    e.movz(1, 0, 0);
    const b_ret = e.len;
    e.bImm(0);

    patch19(&e, b_err, e.len);
    e.ldrImm32(9, 19, @intCast(@offsetOf(Vm, "budget") / 4));
    e.addImm64(10, 24, 1);
    e.subsReg32(9, 9, 10);
    e.strImm32(9, 19, @intCast(@offsetOf(Vm, "budget") / 4));

    patch26(&e, b_ret, e.len);
    e.mov64(0, 24);

    e.ldpOffset64(27, 28, 31, 10);
    e.ldpOffset64(25, 26, 31, 8);
    e.ldpOffset64(23, 24, 31, 6);
    e.ldpOffset64(21, 22, 31, 4);
    e.ldpOffset64(19, 20, 31, 2);
    e.ldpPost64(29, 30, 31, 20);
    e.ret();

    if (e.overflow) return null;
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, stub_mod.stub_words_buf[0..e.len]) orelse return null;
    return @ptrCast(jfn);
}
