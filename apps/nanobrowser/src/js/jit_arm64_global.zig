//! Global, field-definition, and array-literal append ARM64 JIT emitters.
//! Split from `jit_arm64_ic.zig` to keep every file well under 600 lines.

const bc = @import("bytecode.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const Vm = @import("vm.zig").Vm;
const jit = @import("jit.zig");
const slow_calls = @import("jit_calls_slow.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

comptime {
    if (@offsetOf(Object, "elems_len") % 4 != 0 or
        @offsetOf(Object, "elems_cap") % 4 != 0 or
        @offsetOf(Object, "arr_len") % 4 != 0 or
        @offsetOf(Object, "elems") % 8 != 0 or
        @offsetOf(bc.IC, "fast_own_data") >= 4096)
    {
        @compileError("Object / IC layout mismatch for jit_arm64_global");
    }
}

inline fn loadIcPtr(e: *Emitter, ic_off: u32) void {
    if (ic_off < 4096) {
        e.addImm64(4, 24, @intCast(ic_off));
    } else {
        e.movImm64(4, ic_off);
        e.addReg64(4, 24, 4);
    }
}

pub fn emitDefineField(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -16);
    e.ldur64(6, 22, -8);
    e.eorReg64(2, 0, 27);
    loadIcPtr(e, ic_off);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "shape") / 8));
    e.cmpReg64(3, 5);
    const b1 = e.len;
    e.bCond(.ne, 0);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_transition")));
    const b2 = e.len;
    e.cbz32(5, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.ldrImm32(3, 2, @intCast(@offsetOf(Object, "slot_cap") / 4));
    e.cmpReg32(5, 3);
    const b3 = e.len;
    e.bCond(.hs, 0);
    e.ldrbImm(3, 2, @intCast(@offsetOf(Object, "flags") + 1));
    const b4 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "is_proto") - 8, 0);
    e.ldrImm64(3, 4, @intCast(@offsetOf(bc.IC, "holder_shape") / 8));
    e.strImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(6, 3, 5);
    const b_done = e.len;
    e.bImm(0);
    const slow_idx = e.len;
    e.buf[b1] |= (@as(u32, @intCast(slow_idx - b1)) & 0x7FFFF) << 5;
    e.buf[b2] |= (@as(u32, @intCast(slow_idx - b2)) & 0x7FFFF) << 5;
    e.buf[b3] |= (@as(u32, @intCast(slow_idx - b3)) & 0x7FFFF) << 5;
    e.buf[b4] |= (@as(u32, @intCast(slow_idx - b4)) & 0x3FFF) << 5;
    e.callHelper4(@intFromPtr(&jit.jitDefineField), pc_addr, epilogue_idx, pass);
    e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
    e.subImm64(22, 22, 8);
}

pub fn emitGetGlobal(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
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
    e.buf[b1] |= (@as(u32, @intCast(slow_idx - b1)) & 0x7FFFF) << 5;
    e.buf[b2] |= (@as(u32, @intCast(slow_idx - b2)) & 0x7FFFF) << 5;
    e.buf[b3] |= (@as(u32, @intCast(slow_idx - b3)) & 0x7FFFF) << 5;
    e.buf[b4] |= (@as(u32, @intCast(slow_idx - b4)) & 0x7FFFF) << 5;
    e.buf[b5] |= (@as(u32, @intCast(slow_idx - b5)) & 0x7FFFF) << 5;
    e.callHelper4(@intFromPtr(&jit.jitGetGlobal), pc_addr, epilogue_idx, pass);
    e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
    e.strImm64(0, 22, 0);
    e.addImm64(22, 22, 8);
}

pub fn emitPutGlobal(e: *Emitter, ic_off: u32, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(6, 22, -8);
    loadIcPtr(e, ic_off);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "fast_own_data")));
    const b0 = e.len;
    e.cbz32(5, 0);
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
    e.addImm64(7, 26, 2);
    e.cmpReg64(0, 7);
    const b5 = e.len;
    e.bCond(.eq, 0);
    e.strRegScaled64(6, 3, 5);
    const b_done = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    e.buf[b0] |= (@as(u32, @intCast(slow_idx - b0)) & 0x7FFFF) << 5;
    e.buf[b1] |= (@as(u32, @intCast(slow_idx - b1)) & 0x7FFFF) << 5;
    e.buf[b2] |= (@as(u32, @intCast(slow_idx - b2)) & 0x7FFFF) << 5;
    e.buf[b3] |= (@as(u32, @intCast(slow_idx - b3)) & 0x7FFFF) << 5;
    e.buf[b4] |= (@as(u32, @intCast(slow_idx - b4)) & 0x7FFFF) << 5;
    e.buf[b5] |= (@as(u32, @intCast(slow_idx - b5)) & 0x7FFFF) << 5;
    e.callHelper4(@intFromPtr(&jit.jitPutGlobal), pc_addr, epilogue_idx, pass);
    e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
}

pub fn emitArrayAppend(e: *Emitter, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -16);
    e.ldur64(6, 22, -8);
    e.eorReg64(2, 0, 27);
    e.ldrImm32(3, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.ldrImm32(4, 2, @intCast(@offsetOf(Object, "elems_cap") / 4));
    e.cmpReg32(3, 4);
    const b_full = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(5, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.strRegScaled64(6, 5, 3);
    e.addImm64(3, 3, 1);
    e.strImm32(3, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.strImm32(3, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    const b_done = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    e.buf[b_full] |= (@as(u32, @intCast(slow_idx - b_full)) & 0x7FFFF) << 5;
    e.callHelper4(@intFromPtr(&slow_calls.jitArrayAppend), pc_addr, epilogue_idx, pass);
    e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
    e.subImm64(22, 22, 8);
}
