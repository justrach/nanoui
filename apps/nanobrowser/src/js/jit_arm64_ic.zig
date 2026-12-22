//! Inline cache ARM64 emitters for Baseline JIT (`get_field`, `put_field`,
//! `get_length`, `get_elem`, `put_elem`). Monomorphic and 2-way own-slot hits
//! run inline; polymorphic, megamorphic, transition, primitive, `module_ns`, and
//! accessor paths branch to shared runtime stubs (`jit_arm64_ic_stub.zig`).

const bc = @import("bytecode.zig");
const Op = bc.Op;
const objmod = @import("object.zig");
const Object = objmod.Object;
const Vm = @import("vm.zig").Vm;
const Emitter = @import("jit_arm64_enc.zig").Emitter;
const elem = @import("jit_arm64_elem.zig");
const std = @import("std");

comptime {
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@bitOffsetOf(objmod.Flags, "extensible") < 16);
    std.debug.assert(@bitOffsetOf(objmod.Flags, "is_proto") < 16);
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

pub const emitGetLength = elem.emitGetLength;
pub const emitGetLengthReg = elem.emitGetLengthReg;
pub const emitGetElem = elem.emitGetElem;
pub const emitPutElem = elem.emitPutElem;
pub const emitPutElemDiscard = elem.emitPutElemDiscard;

inline fn loadIcPtr(e: *Emitter, ic_off: u32) void {
    if (ic_off < 4096) {
        e.addImm64(4, 24, @intCast(ic_off));
    } else {
        e.movImm64(4, ic_off);
        e.addReg64(4, 24, 4);
    }
}

pub fn emitGetField(e: *Emitter, op: Op, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitGetFieldCore(e, op, ic_off, pc_addr, epilogue_idx, pass, false);
}

pub fn emitGetFieldReg(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitGetFieldCore(e, .get_field, ic_off, pc_addr, epilogue_idx, pass, true);
}

fn emitGetFieldCore(e: *Emitter, op: Op, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1, comptime recv_in_x0: bool) void {
    if (!recv_in_x0) e.ldur64(0, 22, -8);
    loadIcPtr(e, ic_off);
    e.eorReg64(2, 0, 27);
    e.lsrImm64(3, 2, 48);
    const b_stub_nonobj = e.len;
    e.cbnz64(3, 0);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "shape") / 8));
    e.cmpReg64(3, 5);
    const b_poly = e.len;
    e.bCond(.ne, 0);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "fast_own_data")));
    const b_try_proto = e.len;
    e.cbz32(5, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    const load_own_idx = e.len;
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 3, 5);
    const b_done = e.len;
    e.bImm(0);

    // Monomorphic prototype data hit (`fast_proto_data != 0` guarantees `ic.holder != null`).
    patch19(e, b_try_proto, e.len);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "fast_proto_data")));
    const b_stub_nonfast = e.len;
    e.cbz32(5, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "epoch") / 4));
    e.ldrImm32(7, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 7);
    const b_stub_ep = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(7, 4, @intCast(@offsetOf(bc.IC, "holder") / 8));
    e.ldrImm64(5, 7, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(3, 4, @intCast(@offsetOf(bc.IC, "holder_shape") / 8));
    e.cmpReg64(5, 3);
    const b_stub_hsh = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.ldrImm64(3, 7, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 3, 5);
    const b_done_proto = e.len;
    e.bImm(0);

    patch19(e, b_poly, e.len);
    const b_stub_uninit = e.len;
    e.cbz64(5, 0);
    inline for (0..2) |k| {
        e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "own_shapes") / 8 + k));
        e.cmpReg64(3, 5);
        const b_next = e.len;
        e.bCond(.ne, 0);
        e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "own_slots") / 4 + k));
        e.bImm(@as(i32, @intCast(load_own_idx)) - @as(i32, @intCast(e.len)));
        patch19(e, b_next, e.len);
    }

    const stub_call_idx = e.len;
    for ([_]u32{ b_stub_nonobj, b_stub_nonfast, b_stub_ep, b_stub_hsh, b_stub_uninit }) |br| {
        patch19(e, br, stub_call_idx);
    }
    e.movImm64(3, pc_addr);
    const stub_off = if (recv_in_x0) @offsetOf(Vm, "fast_get_field_reg_stub") else @offsetOf(Vm, "fast_get_field_stub");
    e.ldrImm64(9, 19, @intCast(stub_off / 8));
    e.blr(9);
    e.emitCbnzTo(1, epilogue_idx, pass);

    patch26(e, b_done, e.len);
    patch26(e, b_done_proto, e.len);
    if (!recv_in_x0) {
        if (op == .get_field) {
            e.stur64(0, 22, -8);
        } else {
            e.strImm64(0, 22, 0);
            e.addImm64(22, 22, 8);
        }
    }
}

pub fn emitPutField(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitPutFieldCore(e, ic_off, pc_addr, epilogue_idx, pass, false);
}

pub fn emitPutFieldDiscard(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitPutFieldCore(e, ic_off, pc_addr, epilogue_idx, pass, true);
}

fn emitPutFieldCore(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1, comptime discard: bool) void {
    e.ldur64(0, 22, -16);
    e.ldur64(6, 22, -8);
    loadIcPtr(e, ic_off);
    e.eorReg64(2, 0, 27);
    e.lsrImm64(3, 2, 48);
    const b_stub_nonobj = e.len;
    e.cbnz64(3, 0);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "shape") / 8));
    e.cmpReg64(3, 5);
    const b_poly = e.len;
    e.bCond(.ne, 0);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "fast_own_data")));
    const b_try_trans = e.len;
    e.cbz32(5, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    const store_own_idx = e.len;
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(6, 3, 5);
    const b_done = e.len;
    e.bImm(0);

    // Inline monomorphic transitioning store (`ic.shape -> ic.holder_shape`).
    patch19(e, b_try_trans, e.len);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_transition")));
    const b_stub_nonfast = e.len;
    e.cbz32(5, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "epoch") / 4));
    e.ldrImm32(7, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 7);
    const b_stub_t_ep = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.ldrImm32(7, 2, @intCast(@offsetOf(Object, "slot_cap") / 4));
    e.cmpReg32(5, 7);
    const b_stub_t_cap = e.len;
    e.bCond(.hs, 0);
    e.ldrhImm(7, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_stub_t_ext = e.len;
    e.tbz32(7, @bitOffsetOf(objmod.Flags, "extensible"), 0);
    const b_stub_t_proto = e.len;
    e.tbnz32(7, @bitOffsetOf(objmod.Flags, "is_proto"), 0);
    e.ldrImm64(7, 4, @intCast(@offsetOf(bc.IC, "holder_shape") / 8));
    e.strImm64(7, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(7, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(6, 7, 5);
    const b_done_trans = e.len;
    e.bImm(0);

    patch19(e, b_poly, e.len);
    const b_stub_uninit = e.len;
    e.cbz64(5, 0);
    inline for (0..2) |k| {
        e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "own_shapes") / 8 + k));
        e.cmpReg64(3, 5);
        const b_next = e.len;
        e.bCond(.ne, 0);
        e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "own_slots") / 4 + k));
        e.bImm(@as(i32, @intCast(store_own_idx)) - @as(i32, @intCast(e.len)));
        patch19(e, b_next, e.len);
    }

    const stub_call_idx = e.len;
    for ([_]u32{ b_stub_nonobj, b_stub_nonfast, b_stub_t_ep, b_stub_t_cap, b_stub_uninit }) |br| {
        patch19(e, br, stub_call_idx);
    }
    patch14(e, b_stub_t_ext, stub_call_idx);
    patch14(e, b_stub_t_proto, stub_call_idx);
    e.movImm64(3, pc_addr);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_put_field_stub") / 8));
    e.blr(9);
    e.emitCbnzTo(1, epilogue_idx, pass);

    patch26(e, b_done, e.len);
    patch26(e, b_done_trans, e.len);
    if (discard) {
        e.subImm64(22, 22, 16);
    } else {
        e.ldur64(0, 22, -8);
        e.stur64(0, 22, -16);
        e.subImm64(22, 22, 8);
    }
}
