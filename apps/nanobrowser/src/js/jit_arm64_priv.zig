//! Baseline JIT ARM64 emitters for private fields, coercion, spread, import, and misc ops.

const std = @import("std");
const bc = @import("bytecode.zig");
const PropKey = @import("value.zig").PropKey;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const objmod = @import("object.zig");
const Object = objmod.Object;
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;
const ops_jit = @import("jit_arm64_ops.zig");
const slow_calls = @import("jit_calls_slow.zig");

comptime {
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@bitOffsetOf(objmod.Flags, "is_proto") < 16);
    std.debug.assert(@offsetOf(Object, "shape") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "slots") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "slot_cap") % 4 == 0);
    std.debug.assert(@offsetOf(Shape, "single") % 8 == 0);
    std.debug.assert(@offsetOf(Shape, "count") % 4 == 0);
    std.debug.assert((@offsetOf(Shape, "key") + @offsetOf(PropKey, "bits")) % 8 == 0);
    std.debug.assert(vm_mod.mega_ic_size == 16384);
    std.debug.assert(@sizeOf(vm_mod.MegaICEntry) == 40);
    std.debug.assert(@offsetOf(vm_mod.MegaICEntry, "holder") == 16);
    std.debug.assert(@offsetOf(vm_mod.MegaICEntry, "holder_shape") == 24);
    std.debug.assert(@offsetOf(vm_mod.MegaICEntry, "slot") == 32);
    std.debug.assert(@offsetOf(vm_mod.MegaICEntry, "epoch") == 36);
    std.debug.assert(@typeInfo(@TypeOf(@as(Vm, undefined).char_strs)) == .array);
    std.debug.assert(@offsetOf(Vm, "char_strs") % 8 == 0);
    std.debug.assert((@offsetOf(Vm, "char_strs") / 8) + '9' < 4096);
}

inline fn patch19(e: *Emitter, idx: u32, target: u32) void {
    e.buf[idx] |= (@as(u32, @intCast(target - idx)) & 0x7FFFF) << 5;
}

inline fn patch14(e: *Emitter, idx: u32, target: u32) void {
    e.buf[idx] |= (@as(u32, @intCast(target - idx)) & 0x3FFF) << 5;
}

inline fn patch26(e: *Emitter, idx: u32, target: u32) void {
    e.buf[idx] |= @as(u32, @intCast(target - idx)) & 0x03FF_FFFF;
}

inline fn loadIcPtr(e: *Emitter, ic_off: u32) void {
    if (ic_off < 4096) {
        e.addImm64(4, 24, @intCast(ic_off));
    } else {
        e.movImm64(4, ic_off);
        e.addReg64(4, 24, 4);
    }
}

const MissPatches = struct {
    b19: [6]u32 = undefined,
    n19: usize = 0,
    b14: ?u32 = null,

    inline fn add19(self: *MissPatches, idx: u32) void {
        self.b19[self.n19] = idx;
        self.n19 += 1;
    }

    inline fn patchAll(self: *const MissPatches, e: *Emitter, target: u32) void {
        for (self.b19[0..self.n19]) |idx| patch19(e, idx, target);
        if (self.b14) |idx| patch14(e, idx, target);
    }
};

fn megaPrivateProbe(e: *Emitter, for_put: bool) MissPatches {
    var p: MissPatches = .{};
    e.eorReg64(2, 0, 27);
    e.lsrImm64(3, 2, 48);
    p.add19(e.len);
    e.cbnz64(3, 0);
    if (for_put) {
        e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
        p.b14 = e.len;
        e.tbnz32(3, @bitOffsetOf(objmod.Flags, "is_proto"), 0);
    }
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ubfm64(6, 6, 0, 47);
    e.addImm64(6, 6, 1);

    e.lsrImm64(5, 3, 4);
    e.eorRegLsr64(5, 5, 3, 12);
    e.eorRegLsr64(5, 5, 6, 3);
    e.eorRegLsr64(5, 5, 6, 11);
    e.ubfm64(5, 5, 0, 12);
    e.addRegLsl64(5, 5, 5, 2);
    e.ldrImm64(7, 19, @intCast(@offsetOf(Vm, "mega_ic") / 8));
    e.addRegLsl64(7, 7, 5, 4);
    e.ldpOffset64(5, 8, 7, 0);
    e.cmpReg64(3, 5);
    const b_w0_sh = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(6, 8);
    const b_w0_key = e.len;
    e.bCond(.ne, 0);
    const b_m_hit0 = e.len;
    e.bImm(0);
    patch19(e, b_w0_sh, e.len);
    patch19(e, b_w0_key, e.len);
    e.addImm64(7, 7, @sizeOf(vm_mod.MegaICEntry));
    e.ldpOffset64(5, 8, 7, 0);
    e.cmpReg64(3, 5);
    p.add19(e.len);
    e.bCond(.ne, 0);
    e.cmpReg64(6, 8);
    p.add19(e.len);
    e.bCond(.ne, 0);
    patch26(e, b_m_hit0, e.len);
    e.ldpOffset64(6, 8, 7, 2);
    p.add19(e.len);
    e.cbnz64(6, 0);
    e.ldrImm32(5, 7, 8);
    e.addsImm32(3, 5, 1);
    p.add19(e.len);
    e.bCond(.eq, 0);
    if (for_put) {
        e.ldrImm32(3, 7, 9);
        p.add19(e.len);
        e.cbz32(3, 0);
    }
    return p;
}

pub fn emitGetPrivate(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -16);
    e.ldur64(6, 22, -8);
    const p = megaPrivateProbe(e, false);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 3, 5);
    const b_done = e.len;
    e.bImm(0);
    p.patchAll(e, e.len);
    e.callHelper4(@intFromPtr(&slow_calls.jitGetPrivate), pc_addr, epilogue_idx, pass);
    patch26(e, b_done, e.len);
    e.stur64(0, 22, -16);
    e.subImm64(22, 22, 8);
}

pub fn emitPutPrivate(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -24);
    e.ldur64(6, 22, -16);
    const p = megaPrivateProbe(e, true);
    e.ldur64(1, 22, -8);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(1, 3, 5);
    e.stur64(1, 22, -24);
    const b_done = e.len;
    e.bImm(0);
    p.patchAll(e, e.len);
    e.callHelper4(@intFromPtr(&slow_calls.jitPutPrivate), pc_addr, epilogue_idx, pass);
    patch26(e, b_done, e.len);
    e.subImm64(22, 22, 16);
}

pub fn emitDefinePrivate(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    const priv_fbits: u8 = @bitCast(shape_mod.PropFlags{ .enumerable = false, .configurable = false });
    e.ldur64(0, 22, -24);
    e.ldur64(6, 22, -16);
    e.eorReg64(2, 0, 27);
    e.lsrImm64(3, 2, 48);
    const b_no_obj = e.len;
    e.cbnz64(3, 0);
    e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_proto = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "is_proto"), 0);
    e.ubfm64(6, 6, 0, 47);
    e.addImm64(6, 6, 1);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrbImm(5, 3, @intCast(@offsetOf(Shape, "is_dict")));
    const b_dict = e.len;
    e.cbnz32(5, 0);
    e.ldrImm64(4, 3, @intCast(@offsetOf(Shape, "single") / 8));
    const b_nosingle = e.len;
    e.cbz64(4, 0);
    e.ldrImm64(5, 4, @intCast((@offsetOf(Shape, "key") + @offsetOf(PropKey, "bits")) / 8));
    e.cmpReg64(5, 6);
    const b_k = e.len;
    e.bCond(.ne, 0);
    e.ldrbImm(5, 4, @intCast(@offsetOf(Shape, "flags")));
    e.cmpImm64(5, priv_fbits);
    const b_f = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 3, @intCast(@offsetOf(Shape, "count") / 4));
    e.ldrImm32(7, 2, @intCast(@offsetOf(Object, "slot_cap") / 4));
    e.cmpReg32(5, 7);
    const b_cap = e.len;
    e.bCond(.hs, 0);
    e.strImm64(4, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldur64(6, 22, -8);
    e.ldrImm64(7, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(6, 7, 5);
    const b_done = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    for ([_]u32{ b_no_obj, b_dict, b_nosingle, b_k, b_f, b_cap }) |bi| patch19(e, bi, slow_idx);
    patch14(e, b_proto, slow_idx);
    e.callHelper4(@intFromPtr(&slow_calls.jitDefinePrivate), pc_addr, epilogue_idx, pass);
    patch26(e, b_done, e.len);
    e.subImm64(22, 22, 16);
}

pub fn emitToStr(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -8);
    e.subReg64(3, 0, 25);
    e.lsrImm64(2, 3, 48);
    e.cmpImm64(2, 3);
    const b_is_str = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(3, 9);
    const b_not_digit = e.len;
    e.bCond(.hi, 0);
    e.addRegLsl64(2, 19, 3, 3);
    e.ldrImm64(0, 2, @intCast(@offsetOf(Vm, "char_strs") / 8 + '0'));
    e.movz(2, 0xFFFC, 3);
    e.orrReg64(0, 0, 2);
    e.stur64(0, 22, -8);
    const b_done = e.len;
    e.bImm(0);

    patch19(e, b_not_digit, e.len);
    e.callHelper4(@intFromPtr(&slow_calls.jitToStr), pc_addr, epilogue_idx, pass);
    patch19(e, b_is_str, e.len);
    patch26(e, b_done, e.len);
}

pub fn emitPow(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -16);
    e.ldur64(1, 22, -8);
    e.addImm64(2, 25, 2);
    e.cmpReg64(1, 2);
    const b_not_two = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(0, 25);
    const b_a_f64 = e.len;
    e.bCond(.lo, 0);
    e.eorReg64(2, 0, 25);
    e.lsrImm64(2, 2, 48);
    const b_not_int = e.len;
    e.cbnz64(2, 0);
    e.smull64(2, 0, 0);
    e.sxtw64(3, 2);
    e.cmpReg64(2, 3);
    const b_ovf = e.len;
    e.bCond(.ne, 0);
    e.ubfm64(0, 2, 0, 31);
    e.orrReg64(0, 0, 25);
    const b_done1 = e.len;
    e.bImm(0);

    patch19(e, b_ovf, e.len);
    e.scvtf32(0, 0);
    const b_to_fmul = e.len;
    e.bImm(0);

    patch19(e, b_a_f64, e.len);
    e.fmovToD(0, 0);
    patch26(e, b_to_fmul, e.len);
    e.fmulD(0, 0, 0);
    ops_jit.emitBoxNumberFromD0(e);
    const b_done2 = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    patch19(e, b_not_two, slow_idx);
    patch19(e, b_not_int, slow_idx);
    e.callHelper4(@intFromPtr(&slow_calls.jitPow), pc_addr, epilogue_idx, pass);
    patch26(e, b_done1, e.len);
    patch26(e, b_done2, e.len);
    e.stur64(0, 22, -16);
    e.subImm64(22, 22, 8);
}

pub fn emitDeleteElem(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.callHelper4(@intFromPtr(&slow_calls.jitDeleteElem), pc_addr, epilogue_idx, pass);
    e.stur64(0, 22, -16);
    e.subImm64(22, 22, 8);
}

pub fn emitObjectSpread(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -8);
    e.subReg64(2, 0, 26);
    e.addImm64(2, 2, 2);
    e.cmpImm64(2, 1);
    const b_nullish = e.len;
    e.bCond(.ls, 0);
    e.callHelper4(@intFromPtr(&slow_calls.jitObjectSpread), pc_addr, epilogue_idx, pass);
    patch19(e, b_nullish, e.len);
    e.subImm64(22, 22, 8);
}

pub fn emitArraySpread(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.callHelper4(@intFromPtr(&slow_calls.jitArraySpread), pc_addr, epilogue_idx, pass);
    e.subImm64(22, 22, 8);
}

pub fn emitGetImport(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.callHelper4(@intFromPtr(&slow_calls.jitGetImport), pc_addr, epilogue_idx, pass);
    e.strImm64(0, 22, 0);
    e.addImm64(22, 22, 8);
}

pub fn emitGetGlobalTypeof(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    loadIcPtr(e, ic_off);
    e.ldrImm64(2, 4, @intCast(@offsetOf(bc.IC, "holder") / 8));
    const b1 = e.len;
    e.cbz64(2, 0);
    e.ldrImm64(3, 19, @intCast(@offsetOf(Vm, "global_lex") / 8));
    e.ldrImm64(3, 3, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "shape") / 8));
    e.cmpReg64(3, 5);
    const b2 = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(3, 19, @intCast(@offsetOf(Vm, "global_obj") / 8));
    e.ldrImm64(3, 3, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "holder_shape") / 8));
    e.cmpReg64(3, 5);
    const b3 = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(3, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "epoch") / 4));
    e.cmpReg32(3, 5);
    const b4 = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 3, 5);
    e.addImm64(5, 26, 2);
    e.cmpReg64(0, 5);
    const b5 = e.len;
    e.bCond(.eq, 0);
    const b_done = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    for ([_]u32{ b1, b2, b3, b4, b5 }) |bi| patch19(e, bi, slow_idx);
    e.callHelper4(@intFromPtr(&slow_calls.jitGetGlobalTypeof), pc_addr, epilogue_idx, pass);
    patch26(e, b_done, e.len);
    e.strImm64(0, 22, 0);
    e.addImm64(22, 22, 8);
}
