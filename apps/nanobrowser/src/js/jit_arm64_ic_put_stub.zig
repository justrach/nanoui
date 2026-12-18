//! Shared ARM64 Baseline JIT out-of-line stub for property-put IC misses,
//! polymorphic/megamorphic probes, transitions, and setters.

const std = @import("std");
const bc = @import("bytecode.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const MegaICEntry = vm_mod.MegaICEntry;
const jit = @import("jit.zig");
const stub_mod = @import("jit_arm64_stub.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

inline fn patch14(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x3FFF) << 5;
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

/// Shared property-put slow/poly/mega/transition/accessor stub.
/// Entry: `x0` = recv (`[x22, #-16]`), `x6` = val (`[x22, #-8]`), `x3` = `pc_addr`, `x4` = `&ics[ic_off]`.
/// Returns `x1` = err (`0` on success). Preserves `x3` until call/slow.
pub fn buildPutFieldStub() ?*const anyopaque {
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };
    e.eorReg64(2, 0, 27);
    e.lsrImm64(11, 2, 48);
    const b1 = e.len;
    e.cbnz64(11, 0);
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "shape") / 8));
    e.cmpReg64(11, 5);
    const b_mono_acc = e.len;
    e.bCond(.eq, 0);

    e.ldrbImm(12, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(12, @backingInt(objmod.Class.proxy));
    const b_proxy = e.len;
    e.bCond(.eq, 0);

    var put_hit_brs: [2]u32 = undefined;
    inline for (2..4) |k| {
        e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "own_shapes") / 8 + k));
        e.cmpReg64(11, 5);
        const b_next = e.len;
        e.bCond(.ne, 0);
        e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "own_slots") / 4 + k));
        put_hit_brs[k - 2] = e.len;
        e.bImm(0);
        patch19(&e, b_next, e.len);
    }
    e.eorRegLsr64(5, 11, 11, 6);
    e.ubfm64(5, 5, 4, 6);
    e.addRegLsl64(5, 4, 5, 4);
    e.ldpOffset64(7, 8, 5, @intCast(@offsetOf(bc.IC, "proto_shapes") / 8));
    e.cmpReg64(11, 7);
    const b_ps_hit0 = e.len;
    e.bCond(.eq, 0);
    e.cmpReg64(11, 8);
    const b_poly_miss = e.len;
    e.bCond(.ne, 0);

    patch19(&e, b_ps_hit0, e.len);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_accessor")));
    const b_ps_not_acc = e.len;
    e.cbz32(5, 0);
    e.ldrImm64(7, 4, @intCast(@offsetOf(bc.IC, "holder") / 8));
    const b_ps_no_h = e.len;
    e.cbz64(7, 0);
    const b_to_proto_acc = e.len;
    e.bImm(0);

    patch19(&e, b_mono_acc, e.len);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_accessor")));
    const b_not_acc = e.len;
    e.cbz32(5, 0);
    e.ldrImm64(7, 4, @intCast(@offsetOf(bc.IC, "holder") / 8));
    const b_has_h = e.len;
    e.cbnz64(7, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.ldrImm64(12, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(4, 12, 5);
    const b_to_call_set = e.len;
    e.bImm(0);

    const proto_acc_idx = e.len;
    patch26(&e, b_to_proto_acc, proto_acc_idx);
    patch19(&e, b_has_h, proto_acc_idx);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "epoch") / 4));
    e.ldrImm32(12, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 12);
    const b_acc_ep = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(12, 7, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "holder_shape") / 8));
    e.cmpReg64(12, 5);
    const b_acc_hs = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.ldrImm64(12, 7, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(4, 12, 5);

    patch26(&e, b_to_call_set, e.len);
    e.stpPre64(29, 30, 31, -2);
    e.addImm64(29, 31, 0);
    e.mov64(0, 4);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_setter_stub") / 8));
    e.blr(9);
    e.ldpPost64(29, 30, 31, 2);
    e.ret();

    const store_own_idx = e.len;
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(6, 11, 5);
    e.movz(1, 0, 0);
    e.ret();

    for (put_hit_brs) |br| patch26(&e, br, store_own_idx);

    patch19(&e, b_poly_miss, e.len);
    e.ldrhImm(5, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_m_ex = e.len;
    e.tbnz32(5, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    const b_m_pr = e.len;
    e.tbnz32(5, @bitOffsetOf(objmod.Flags, "is_proto"), 0);
    e.ldrImm64(7, 4, @intCast(@offsetOf(bc.IC, "key") / 8));
    e.lsrImm64(5, 11, 4);
    e.eorRegLsr64(5, 5, 11, 12);
    e.eorRegLsr64(5, 5, 7, 3);
    e.eorRegLsr64(5, 5, 7, 11);
    e.ubfm64(5, 5, 0, 12);
    e.addRegLsl64(5, 5, 5, 2);
    e.ldrImm64(8, 19, @intCast(@offsetOf(Vm, "mega_ic") / 8));
    e.addRegLsl64(8, 8, 5, 4);
    e.ldpOffset64(5, 9, 8, 0);
    e.cmpReg64(11, 5);
    const b_pw0_sh = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(7, 9);
    const b_pw0_key = e.len;
    e.bCond(.ne, 0);
    const b_pm_hit0 = e.len;
    e.bImm(0);
    const pw1_idx = e.len;
    patch19(&e, b_pw0_sh, pw1_idx);
    patch19(&e, b_pw0_key, pw1_idx);
    e.addImm64(8, 8, @sizeOf(MegaICEntry));
    e.ldpOffset64(5, 9, 8, 0);
    e.cmpReg64(11, 5);
    const b_m_psh = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(7, 9);
    const b_m_pkey = e.len;
    e.bCond(.ne, 0);
    patch26(&e, b_pm_hit0, e.len);
    e.ldrImm64(5, 8, 2);
    const b_m_ph = e.len;
    e.cbnz64(5, 0);
    e.ldrImm32(5, 8, 8);
    e.addsImm32(9, 5, 1);
    const b_m_pmiss = e.len;
    e.bCond(.eq, 0);
    e.ldrImm32(9, 8, 9);
    const b_m_pnw = e.len;
    e.cbz32(9, 0);
    e.bImm(@as(i32, @intCast(store_own_idx)) - @as(i32, @intCast(e.len)));

    const slow_idx = e.len;
    for ([_]u32{
        b1,        b_proxy,  b_m_psh,      b_m_pkey,  b_m_ph,
        b_m_pmiss, b_m_pnw,  b_ps_not_acc, b_ps_no_h, b_not_acc,
        b_acc_ep,  b_acc_hs,
    }) |br| patch19(&e, br, slow_idx);
    for ([_]u32{ b_m_ex, b_m_pr }) |br| patch14(&e, br, slow_idx);

    e.stpPre64(29, 30, 31, -2);
    e.addImm64(29, 31, 0);
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.movImm64(9, @intFromPtr(&jit.jitPutField));
    e.blr(9);
    e.ldpPost64(29, 30, 31, 2);
    e.ret();
    if (e.overflow) return null;
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, stub_mod.stub_words_buf[0..e.len]) orelse return null;
    return @ptrCast(jfn);
}
