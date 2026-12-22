//! Shared ARM64 Baseline JIT out-of-line stubs for property get/put IC misses,
//! polymorphic/megamorphic probes, primitive receivers, `module_ns`, and transitions.

const std = @import("std");
const bc = @import("bytecode.zig");
const heap = @import("heap.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const JSString = @import("string.zig").JSString;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const MegaICEntry = vm_mod.MegaICEntry;
const jit = @import("jit.zig");
const stub_mod = @import("jit_arm64_stub.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

comptime {
    if (@sizeOf(objmod.Class) != 1 or
        @sizeOf(MegaICEntry) != 40 or
        @offsetOf(MegaICEntry, "shape") != 0 or
        @offsetOf(MegaICEntry, "key_bits") != 8 or
        @offsetOf(MegaICEntry, "holder") != 16 or
        @offsetOf(MegaICEntry, "holder_shape") != 24 or
        @offsetOf(MegaICEntry, "slot") != 32 or
        @offsetOf(MegaICEntry, "epoch") != 36 or
        @offsetOf(bc.IC, "key") % 8 != 0 or
        @sizeOf(heap.Env) % 8 != 0 or
        @sizeOf(heap.Env) >= 4096)
    {
        @compileError("IC / MegaICEntry / Env layout mismatch for ARM64 IC stub");
    }
}

const str_proto_off = @offsetOf(Vm, "protos") + @offsetOf(@FieldType(Vm, "protos"), "string");
const num_proto_off = @offsetOf(Vm, "protos") + @offsetOf(@FieldType(Vm, "protos"), "number");
const bool_proto_off = @offsetOf(Vm, "protos") + @offsetOf(@FieldType(Vm, "protos"), "boolean");
const sym_proto_off = @offsetOf(Vm, "protos") + @offsetOf(@FieldType(Vm, "protos"), "symbol");

var cached_get_field_stub: ?*const anyopaque = null;
var cached_get_field_reg_stub: ?*const anyopaque = null;
var cached_put_field_stub: ?*const anyopaque = null;

pub fn getFastGetFieldStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_get_field_stub) |s| return s;
    cached_get_field_stub = buildGetFieldStub(false);
    return cached_get_field_stub;
}

pub fn getFastGetFieldRegStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_get_field_reg_stub) |s| return s;
    cached_get_field_reg_stub = buildGetFieldStub(true);
    return cached_get_field_reg_stub;
}

pub fn getFastPutFieldStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_put_field_stub) |s| return s;
    cached_put_field_stub = buildPutFieldStub();
    return cached_put_field_stub;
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

fn allocStub(e: *Emitter) ?*const anyopaque {
    if (e.overflow) return null;
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, stub_mod.stub_words_buf[0..e.len]) orelse return null;
    return @ptrCast(jfn);
}

/// Shared property-get slow/poly/mega/primitive/`module_ns` stub.
/// Entry: `x0` = recv (`[x22, #-8]` if `!recv_in_x0`), `x3` = `pc_addr`, `x4` = `&ics[ic_off]`.
/// Returns `x0` = value, `x1` = err (`0` on success). Preserves `x3` and `x10` until call/slow.
fn buildGetFieldStub(comptime recv_in_x0: bool) ?*const anyopaque {
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };
    if (recv_in_x0) e.mov64(10, 0);

    e.eorReg64(2, 0, 27);
    e.lsrImm64(11, 2, 48);
    const b_non_obj = e.len;
    e.cbnz64(11, 0);

    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "shape") / 8));
    e.cmpReg64(11, 5);
    const b_mono_nonfast = e.len;
    e.bCond(.eq, 0);

    e.ldrbImm(12, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(12, @backingInt(objmod.Class.proxy));
    const b_proxy = e.len;
    e.bCond(.eq, 0);

    const b_shape_null = e.len;
    e.cbz64(5, 0);
    var own_hit_brs: [2]u32 = undefined;
    inline for (2..4) |k| {
        e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "own_shapes") / 8 + k));
        e.cmpReg64(11, 5);
        const b_next = e.len;
        e.bCond(.ne, 0);
        e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "own_slots") / 4 + k));
        own_hit_brs[k - 2] = e.len;
        e.bImm(0);
        patch19(&e, b_next, e.len);
    }

    e.eorRegLsr64(5, 11, 11, 6);
    e.ubfm64(5, 5, 4, 6);
    e.addRegLsl64(5, 4, 5, 4);
    e.ldpOffset64(6, 7, 5, @intCast(@offsetOf(bc.IC, "proto_shapes") / 8));
    e.cmpReg64(11, 6);
    const b_ps_hit0 = e.len;
    e.bCond(.eq, 0);
    e.cmpReg64(11, 7);
    const b_ps_hit1 = e.len;
    e.bCond(.eq, 0);

    // VM-wide 2-way megamorphic secondary cache probe.
    const mega_probe_idx = e.len;
    e.ldrImm64(6, 4, @intCast(@offsetOf(bc.IC, "key") / 8));
    e.lsrImm64(5, 11, 4);
    e.eorRegLsr64(5, 5, 11, 12);
    e.eorRegLsr64(5, 5, 6, 3);
    e.eorRegLsr64(5, 5, 6, 11);
    e.ubfm64(5, 5, 0, 12);
    e.addRegLsl64(5, 5, 5, 2);
    e.ldrImm64(7, 19, @intCast(@offsetOf(Vm, "mega_ic") / 8));
    e.addRegLsl64(7, 7, 5, 4);
    e.ldpOffset64(5, 8, 7, 0);
    e.cmpReg64(11, 5);
    const b_w0_sh = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(6, 8);
    const b_w0_key = e.len;
    e.bCond(.ne, 0);
    const b_m_hit0 = e.len;
    e.bImm(0);
    const w1_idx = e.len;
    patch19(&e, b_w0_sh, w1_idx);
    patch19(&e, b_w0_key, w1_idx);
    e.addImm64(7, 7, @sizeOf(MegaICEntry));
    e.ldpOffset64(5, 8, 7, 0);
    e.cmpReg64(11, 5);
    const b_m_sh = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(6, 8);
    const b_m_key = e.len;
    e.bCond(.ne, 0);
    patch26(&e, b_m_hit0, e.len);
    e.ldpOffset64(6, 8, 7, 2);
    e.ldrImm32(5, 7, 8);
    const b_m_has_h = e.len;
    e.cbnz64(6, 0);
    e.addsImm32(12, 5, 1);
    const b_mega_own = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 7, 9);
    e.ldrImm32(12, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 12);
    const b_m_mep = e.len;
    e.bCond(.ne, 0);
    e.subImm64(0, 26, 2);
    e.movz(1, 0, 0);
    e.ret();

    patch19(&e, b_m_has_h, e.len);
    e.ldrImm32(12, 7, 9);
    e.ldrImm32(9, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(12, 9);
    const b_m_hep = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(12, 6, @intCast(@offsetOf(Object, "shape") / 8));
    e.cmpReg64(12, 8);
    const b_m_hsh = e.len;
    e.bCond(.ne, 0);
    e.ubfm64(9, 5, 0, 30);
    e.ldrImm64(12, 6, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 12, 9);
    const b_m_acc = e.len;
    e.tbnz32(5, 31, 0);
    e.movz(1, 0, 0);
    e.ret();

    const load_own_idx = e.len;
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 11, 5);
    e.movz(1, 0, 0);
    e.ret();

    for (own_hit_brs) |br| patch26(&e, br, load_own_idx);
    patch19(&e, b_mega_own, load_own_idx);

    const non_fast_idx = e.len;
    patch19(&e, b_mono_nonfast, non_fast_idx);
    patch19(&e, b_ps_hit0, non_fast_idx);
    patch19(&e, b_ps_hit1, non_fast_idx);
    e.ldrImm64(6, 4, @intCast(@offsetOf(bc.IC, "holder") / 8));
    const b_no_holder = e.len;
    e.cbz64(6, 0);

    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "epoch") / 4));
    e.ldrImm32(12, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 12);
    const b_ep_miss = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(12, 6, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(bc.IC, "holder_shape") / 8));
    e.cmpReg64(12, 5);
    const b_hs_miss = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.addsImm32(12, 5, 1);
    const b_p_mslot = e.len;
    e.bCond(.eq, 0);
    e.ldrImm64(12, 6, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 12, 5);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_accessor")));
    const b_proto_acc = e.len;
    e.cbnz32(5, 0);
    e.movz(1, 0, 0);
    e.ret();

    patch19(&e, b_no_holder, e.len);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.addsImm32(12, 5, 1);
    const b_own_acc = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "epoch") / 4));
    e.ldrImm32(12, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 12);
    const b_miss_ep = e.len;
    e.bCond(.ne, 0);
    e.subImm64(0, 26, 2);
    e.movz(1, 0, 0);
    e.ret();

    patch19(&e, b_own_acc, e.len);
    e.ldrbImm(12, 4, @intCast(@offsetOf(bc.IC, "is_accessor")));
    const b_not_acc = e.len;
    e.cbz32(12, 0);
    e.ldrImm64(12, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 12, 5);

    patch19(&e, b_proto_acc, e.len);
    patch14(&e, b_m_acc, e.len);
    e.stpPre64(29, 30, 31, -2);
    e.addImm64(29, 31, 0);
    if (recv_in_x0) {
        e.strImm64(10, 22, 0);
        e.addImm64(22, 22, 8);
    }
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_getter_stub") / 8));
    e.blr(9);
    e.ldpPost64(29, 30, 31, 2);
    if (recv_in_x0) {
        const b_g_err = e.len;
        e.cbnz64(1, 0);
        e.subImm64(22, 22, 8);
        patch19(&e, b_g_err, e.len);
    }
    e.ret();

    // `ic.shape == null`: check `module_ns` cached binding/missing export; skip `mega_ic` for exotic receivers.
    patch19(&e, b_shape_null, e.len);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_mod_ns")));
    const b_is_mod = e.len;
    e.cbnz32(5, 0);
    e.ldrhImm(5, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_exotic_null = e.len;
    e.tbnz32(5, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    e.bImm(@as(i32, @intCast(mega_probe_idx)) - @as(i32, @intCast(e.len)));
    patch19(&e, b_is_mod, e.len);
    e.ldrImm64(6, 4, @intCast(@offsetOf(bc.IC, "holder") / 8));
    e.cmpReg64(2, 6);
    const b_mod_miss = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(6, 4, @intCast(@offsetOf(bc.IC, "ns_env") / 8));
    const b_mod_undef = e.len;
    e.cbz64(6, 0);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.addImm64(6, 6, @intCast(@sizeOf(heap.Env)));
    e.ldrRegScaled64(0, 6, 5);
    e.addImm64(11, 26, 2);
    e.cmpReg64(0, 11);
    const b_mod_tdz = e.len;
    e.bCond(.eq, 0);
    e.movz(1, 0, 0);
    e.ret();

    patch19(&e, b_mod_undef, e.len);
    e.ldrImm32(5, 4, @intCast(@offsetOf(bc.IC, "slot") / 4));
    e.addsImm32(11, 5, 1);
    const b_mod_not_missing = e.len;
    e.bCond(.ne, 0);
    e.subImm64(0, 26, 2);
    e.movz(1, 0, 0);
    e.ret();

    // Primitive receivers (`string`, `number`, `boolean`, `symbol`).
    patch19(&e, b_non_obj, e.len);
    e.cmpImm64(11, 7);
    const b_not_str = e.len;
    e.bCond(.ne, 0);
    e.ldrbImm(5, 4, @intCast(@offsetOf(bc.IC, "is_str_len")));
    const b_str_proto = e.len;
    e.cbz32(5, 0);
    e.ubfm64(2, 0, 0, 47);
    e.ldrImm32(0, 2, @intCast(@offsetOf(JSString, "len16") / 4));
    e.orrReg64(0, 0, 25);
    e.movz(1, 0, 0);
    e.ret();

    patch19(&e, b_str_proto, e.len);
    e.ldrImm64(2, 19, @intCast(str_proto_off / 8));
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.bImm(@as(i32, @intCast(mega_probe_idx)) - @as(i32, @intCast(e.len)));

    patch19(&e, b_not_str, e.len);
    e.lsrImm64(11, 0, 48);
    e.movz(5, 0xFFF9, 0);
    e.cmpReg64(11, 5);
    const b_not_num = e.len;
    e.bCond(.hi, 0);
    e.ldrImm64(2, 19, @intCast(num_proto_off / 8));
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.bImm(@as(i32, @intCast(mega_probe_idx)) - @as(i32, @intCast(e.len)));

    patch19(&e, b_not_num, e.len);
    e.eorReg64(11, 0, 26);
    e.lsrImm64(11, 11, 1);
    const b_not_bool = e.len;
    e.cbnz64(11, 0);
    e.ldrImm64(2, 19, @intCast(bool_proto_off / 8));
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.bImm(@as(i32, @intCast(mega_probe_idx)) - @as(i32, @intCast(e.len)));

    patch19(&e, b_not_bool, e.len);
    e.lsrImm64(11, 0, 48);
    e.movz(5, 0xFFFD, 0);
    e.cmpReg64(11, 5);
    const b_not_sym = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(2, 19, @intCast(sym_proto_off / 8));
    e.ldrImm64(11, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.bImm(@as(i32, @intCast(mega_probe_idx)) - @as(i32, @intCast(e.len)));

    const slow_idx = e.len;
    for ([_]u32{
        b_proxy,   b_mod_miss, b_mod_tdz, b_mod_not_missing,
        b_m_sh,    b_m_key,    b_m_mep,   b_m_hep,
        b_m_hsh,   b_ep_miss,  b_hs_miss, b_p_mslot,
        b_miss_ep, b_not_acc,  b_not_sym,
    }) |br| patch19(&e, br, slow_idx);
    patch14(&e, b_exotic_null, slow_idx);

    e.stpPre64(29, 30, 31, -2);
    e.addImm64(29, 31, 0);
    if (recv_in_x0) {
        e.strImm64(10, 22, 0);
        e.addImm64(22, 22, 8);
    }
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.movImm64(9, @intFromPtr(&jit.jitGetField));
    e.blr(9);
    e.ldpPost64(29, 30, 31, 2);
    if (recv_in_x0) {
        const b_s_err = e.len;
        e.cbnz64(1, 0);
        e.subImm64(22, 22, 8);
        patch19(&e, b_s_err, e.len);
    }
    e.ret();
    return allocStub(&e);
}

const buildPutFieldStub = @import("jit_arm64_ic_put_stub.zig").buildPutFieldStub;
