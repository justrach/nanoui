//! Element and length ARM64 emitters for Baseline JIT (`get_length`, `get_elem`, `put_elem`).

const bc = @import("bytecode.zig");
const Op = bc.Op;
const objmod = @import("object.zig");
const Object = objmod.Object;
const JSString = @import("string.zig").JSString;
const Vm = @import("vm.zig").Vm;
const typed = @import("jit_arm64_typed.zig");
const jit = @import("jit.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

pub fn emitGetLength(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitGetLengthReg(e, 0, true, pc_addr, epilogue_idx, pass);
}

pub fn emitGetLengthReg(e: *Emitter, reg: u5, on_stack: bool, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    if (on_stack) {
        e.ldur64(0, 22, -8);
    } else if (reg != 0) {
        e.mov64(0, reg);
    }
    e.eorReg64(2, 0, 27);
    e.lsrImm64(3, 2, 48);
    const b_non_obj = e.len;
    e.cbnz64(3, 0);
    e.ldrbImm(3, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(3, @backingInt(objmod.Class.array));
    const b_not_arr = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(3, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    const b3 = e.len;
    e.tbnz32(3, 31, 0);
    e.orrReg64(0, 3, 25);
    const b_done1 = e.len;
    e.bImm(0);

    e.buf[b_not_arr] |= (@as(u32, @intCast(e.len - b_not_arr)) & 0x7FFFF) << 5;
    const ta = typed.emitTypedLength(e, 3);

    e.buf[b_non_obj] |= (@as(u32, @intCast(e.len - b_non_obj)) & 0x7FFFF) << 5;
    e.cmpImm64(3, 7);
    const b_not_str = e.len;
    e.bCond(.ne, 0);
    e.ubfm64(2, 0, 0, 47);
    e.ldrImm32(0, 2, @intCast(@offsetOf(JSString, "len16") / 4));
    e.orrReg64(0, 0, 25);
    const b_done2 = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    inline for (.{ b_not_str, ta.not_ta, ta.slow_own, ta.slow_big }) |bi| {
        e.buf[bi] |= (@as(u32, @intCast(slow_idx - bi)) & 0x7FFFF) << 5;
    }
    e.buf[b3] |= (@as(u32, @intCast(slow_idx - b3)) & 0x3FFF) << 5;
    if (!on_stack) {
        e.strImm64(0, 22, 0);
        e.addImm64(22, 22, 8);
    }
    e.callHelper4(@intFromPtr(&jit.jitGetLength), pc_addr, epilogue_idx, pass);
    if (!on_stack) e.subImm64(22, 22, 8);
    inline for (.{ b_done1, b_done2, ta.done }) |bi| {
        e.buf[bi] |= @as(u32, @intCast(e.len - bi)) & 0x03FF_FFFF;
    }
    if (on_stack) e.stur64(0, 22, -8);
}

pub fn emitGetElem(e: *Emitter, op: Op, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -16);
    e.ldur64(1, 22, -8);
    e.eorReg64(2, 0, 27);
    e.eorReg64(3, 1, 25);
    e.orrReg64(3, 2, 3);
    e.lsrImm64(3, 3, 48);
    const b1 = e.len;
    e.cbnz64(3, 0);
    e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b2 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    e.ldrImm32(4, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(1, 4);
    const b_oob = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.mov32(5, 1);
    e.ldrRegScaled64(6, 4, 5);
    e.addImm64(5, 26, 2);
    e.cmpReg64(6, 5);
    const b_hole = e.len;
    e.bCond(.eq, 0);
    e.mov64(0, 6);
    const b_done = e.len;
    e.bImm(0);

    const stub_idx = e.len;
    e.buf[b1] |= (@as(u32, @intCast(stub_idx - b1)) & 0x7FFFF) << 5;
    e.buf[b_oob] |= (@as(u32, @intCast(stub_idx - b_oob)) & 0x7FFFF) << 5;
    e.buf[b_hole] |= (@as(u32, @intCast(stub_idx - b_hole)) & 0x7FFFF) << 5;
    e.buf[b2] |= (@as(u32, @intCast(stub_idx - b2)) & 0x3FFF) << 5;
    e.movImm64(3, pc_addr);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_get_elem_stub") / 8));
    e.blr(9);
    e.emitCbnzTo(1, epilogue_idx, pass);

    e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
    if (op == .get_elem) {
        e.stur64(0, 22, -16);
        e.subImm64(22, 22, 8);
    } else {
        e.stur64(0, 22, -8);
    }
}

pub fn emitPutElem(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitPutElemOpt(e, false, pc_addr, epilogue_idx, pass);
}

pub fn emitPutElemDiscard(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    emitPutElemOpt(e, true, pc_addr, epilogue_idx, pass);
}

fn emitPutElemOpt(e: *Emitter, discard: bool, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -24);
    e.ldur64(1, 22, -16);
    e.ldur64(6, 22, -8);
    e.eorReg64(2, 0, 27);
    e.eorReg64(3, 1, 25);
    e.orrReg64(3, 2, 3);
    e.lsrImm64(3, 3, 48);
    const b1 = e.len;
    e.cbnz64(3, 0);
    e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b2 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    const b3 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "elems_frozen"), 0);
    e.ldrImm32(4, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(1, 4);
    const b_oob = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.mov32(5, 1);
    e.ldrRegScaled64(7, 4, 5);
    e.addImm64(8, 26, 2);
    e.cmpReg64(7, 8);
    const b_hole = e.len;
    e.bCond(.eq, 0);
    e.strRegScaled64(6, 4, 5);
    if (discard) {
        e.subImm64(22, 22, 24);
    } else {
        e.stur64(6, 22, -24);
        e.subImm64(22, 22, 16);
    }
    const b_done = e.len;
    e.bImm(0);

    const stub_idx = e.len;
    e.buf[b1] |= (@as(u32, @intCast(stub_idx - b1)) & 0x7FFFF) << 5;
    e.buf[b_oob] |= (@as(u32, @intCast(stub_idx - b_oob)) & 0x7FFFF) << 5;
    e.buf[b_hole] |= (@as(u32, @intCast(stub_idx - b_hole)) & 0x7FFFF) << 5;
    e.buf[b2] |= (@as(u32, @intCast(stub_idx - b2)) & 0x3FFF) << 5;
    e.buf[b3] |= (@as(u32, @intCast(stub_idx - b3)) & 0x3FFF) << 5;
    e.movImm64(3, pc_addr);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_put_elem_stub") / 8));
    e.blr(9);
    e.emitCbnzTo(1, epilogue_idx, pass);
    if (discard) {
        e.subImm64(22, 22, 24);
    } else {
        e.ldur64(0, 22, -8);
        e.stur64(0, 22, -24);
        e.subImm64(22, 22, 16);
    }
    e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
}
