//! Shared ARM64 Baseline JIT out-of-line stubs for `get_elem` and `put_elem`.
//! Callers handle dense non-exotic in-bounds array access inline and branch here
//! for appends, holes, out-of-bounds clean arrays, TypedArrays, strings, and `vm.mega_ic`.

const std = @import("std");
const objmod = @import("object.zig");
const Object = objmod.Object;
const JSString = @import("string.zig").JSString;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const MegaICEntry = vm_mod.MegaICEntry;
const jit = @import("jit.zig");
const stub_mod = @import("jit_arm64_stub.zig");
const typed = @import("jit_arm64_typed.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

const arr_proto_off = @offsetOf(Vm, "protos") + @offsetOf(@FieldType(Vm, "protos"), "array");
const obj_proto_off = @offsetOf(Vm, "protos") + @offsetOf(@FieldType(Vm, "protos"), "object");

const bad_append_flags: u16 = @bitCast(objmod.Flags{
    .extensible = false,
    .has_sparse = true,
    .exotic = true,
    .elems_frozen = true,
    .elems_sealed = true,
    .length_readonly = true,
    .is_proto = true,
});

var cached_get_elem_stub: ?*const anyopaque = null;
var cached_put_elem_stub: ?*const anyopaque = null;

pub fn getFastGetElemStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_get_elem_stub) |s| return s;
    cached_get_elem_stub = buildGetElemStub();
    return cached_get_elem_stub;
}

pub fn getFastPutElemStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_put_elem_stub) |s| return s;
    cached_put_elem_stub = buildPutElemStub();
    return cached_put_elem_stub;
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

/// Shared element-get secondary fast-path stub (`x0=obj, x1=key, x2=x0^x27, x3=pc_addr`).
/// Leaves `x22` untouched; returns `x0 = value`, `x1 = err` (`0` on success).
fn buildGetElemStub() ?*const anyopaque {
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };
    e.mov64(15, 3);

    e.eorReg64(3, 1, 25);
    e.orrReg64(3, 2, 3);
    e.lsrImm64(3, 3, 48);
    const b1 = e.len;
    e.cbnz64(3, 0);

    e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b2 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "exotic"), 0);

    const elem_read_idx = e.len;
    e.ldrImm32(4, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(1, 4);
    const b_oob = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.mov32(5, 1);
    e.ldrRegScaled64(0, 4, 5);
    e.addImm64(5, 26, 2);
    e.cmpReg64(0, 5);
    const b_hole = e.len;
    e.bCond(.eq, 0);
    const b_done = e.len;
    e.bImm(0);

    // Out-of-bounds or hole on clean plain Array -> `undefined`:
    const oob_idx = e.len;
    patch19(&e, b_oob, oob_idx);
    patch19(&e, b_hole, oob_idx);
    const b_neg = e.len;
    e.tbnz32(1, 31, 0);
    const b_sparse = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "has_sparse"), 0);
    e.ldrbImm(4, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(4, @backingInt(objmod.Class.array));
    const b_not_arr = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(5, 19, @intCast(@offsetOf(Vm, "array_root") / 8));
    e.cmpReg64(4, 5);
    const b_arr_sh = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(4, 19, @intCast(arr_proto_off / 8));
    e.ldrhImm(4, 4, @intCast(@offsetOf(Object, "flags") / 2));
    e.ldrImm64(5, 19, @intCast(obj_proto_off / 8));
    e.ldrhImm(5, 5, @intCast(@offsetOf(Object, "flags") / 2));
    e.orrReg64(4, 4, 5);
    const b_arr_dirty = e.len;
    e.tbnz32(4, @bitOffsetOf(objmod.Flags, "proto_dirty"), 0);
    e.subImm64(0, 26, 2);
    const b_done_oob = e.len;
    e.bImm(0);

    // `T_OBJECT + T_STRING` via inline `vm.mega_ic`, or `T_STRING + T_INT` ASCII char lookup:
    patch19(&e, b1, e.len);
    e.lsrImm64(4, 2, 48);
    const b_not_obj = e.len;
    e.cbnz64(4, 0);
    e.lsrImm64(4, 1, 48);
    e.movz(5, 0xFFFC, 0);
    e.cmpReg64(4, 5);
    const b_not_str_key = e.len;
    e.bCond(.ne, 0);
    e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_exotic2 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    const b_lazy2 = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "lazy_fn"), 0);
    e.ubfm64(4, 1, 0, 47);
    e.ldrImm64(6, 4, @intCast(@offsetOf(JSString, "key") / 8));
    const b_no_pk = e.len;
    e.cbz64(6, 0);
    const b_not_idx_pk = e.len;
    e.tbz32(6, 1, 0);
    e.lsrImm64(1, 6, 3);
    e.bImm(@as(i32, @intCast(elem_read_idx)) - @as(i32, @intCast(e.len)));

    patch14(&e, b_not_idx_pk, e.len);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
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
    const w1_idx = e.len;
    patch19(&e, b_w0_sh, w1_idx);
    patch19(&e, b_w0_key, w1_idx);
    e.addImm64(7, 7, @sizeOf(MegaICEntry));
    e.ldpOffset64(5, 8, 7, 0);
    e.cmpReg64(3, 5);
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
    e.addsImm32(3, 5, 1);
    const b_m_miss_slot = e.len;
    e.bCond(.eq, 0);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 3, 5);
    const b_done_mown = e.len;
    e.bImm(0);

    patch19(&e, b_m_miss_slot, e.len);
    e.ldrImm32(5, 7, 9);
    e.ldrImm32(3, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(5, 3);
    const b_m_mep = e.len;
    e.bCond(.ne, 0);
    e.subImm64(0, 26, 2);
    const b_done_mmiss = e.len;
    e.bImm(0);

    patch19(&e, b_m_has_h, e.len);
    e.ldrImm32(3, 7, 9);
    e.ldrImm32(9, 19, @intCast(@offsetOf(Vm, "proto_epoch") / 4));
    e.cmpReg32(3, 9);
    const b_m_hep = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(3, 6, @intCast(@offsetOf(Object, "shape") / 8));
    e.cmpReg64(3, 8);
    const b_m_hsh = e.len;
    e.bCond(.ne, 0);
    const b_m_acc = e.len;
    e.tbnz32(5, 31, 0);
    e.ldrImm64(3, 6, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 3, 5);
    const b_done_mproto = e.len;
    e.bImm(0);

    patch19(&e, b_not_obj, e.len);
    e.cmpImm64(4, 7);
    const b_s1 = e.len;
    e.bCond(.ne, 0);
    e.eorReg64(4, 1, 25);
    e.lsrImm64(4, 4, 48);
    const b_s2 = e.len;
    e.cbnz64(4, 0);
    e.ubfm64(2, 0, 0, 47);
    e.ldrbImm(3, 2, @intCast(@offsetOf(JSString, "is_ascii")));
    const b_s3 = e.len;
    e.cbz32(3, 0);
    e.ldrbImm(3, 2, @intCast(@offsetOf(JSString, "is_rope")));
    const b_s4 = e.len;
    e.cbnz32(3, 0);
    e.ldrImm32(3, 2, @intCast(@offsetOf(JSString, "len16") / 4));
    e.cmpReg32(1, 3);
    const b_s5 = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(3, 2, @intCast(@offsetOf(JSString, "ptr") / 8));
    e.mov32(4, 1);
    e.ldrbReg(4, 3, 4);
    const char_off = @offsetOf(Vm, "char_strs");
    if (char_off < 4096) e.addImm64(3, 19, @intCast(char_off)) else {
        e.movz(3, @intCast(char_off), 0);
        e.addReg64(3, 19, 3);
    }
    e.ldrRegScaled64(0, 3, 4);
    e.movz(4, 0xFFFC, 3);
    e.orrReg64(0, 0, 4);
    const b_done_str = e.len;
    e.bImm(0);

    patch14(&e, b2, e.len);
    const ta = typed.emitTypedGet(&e);

    const hit_idx = e.len;
    inline for (.{ b_done, b_done_oob, b_done_mown, b_done_mmiss, b_done_mproto, b_done_str }) |bi| {
        patch26(&e, bi, hit_idx);
    }
    e.movz(1, 0, 0);
    e.ret();

    const slow_idx = e.len;
    for ([_]u32{
        b_s1,        b_s2,     b_s3,          b_s4,    b_s5,
        b_not_arr,   b_arr_sh, b_not_str_key, b_no_pk, b_m_sh,
        b_m_key,     b_m_mep,  b_m_hep,       b_m_hsh, ta.not_ta,
        ta.not_kind,
    }) |bi| patch19(&e, bi, slow_idx);
    for ([_]u32{ ta.ta_neg, b_neg, b_sparse, b_arr_dirty, b_exotic2, b_lazy2, b_m_acc }) |bi| {
        patch14(&e, bi, slow_idx);
    }
    e.stpPre64(29, 30, 31, -2);
    e.addImm64(29, 31, 0);
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.mov64(3, 15);
    e.movImm64(9, @intFromPtr(&jit.jitGetElem));
    e.blr(9);
    e.ldpPost64(29, 30, 31, 2);
    e.ret();
    return allocStub(&e);
}

/// Shared element-put secondary fast-path stub (`x0=obj, x1=key, x6=val, x2=x0^x27, x3=pc_addr`).
/// Leaves `x22` untouched; returns `x1 = err` (`0` on success).
fn buildPutElemStub() ?*const anyopaque {
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };
    e.mov64(15, 3);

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
    const elem_write_idx = e.len;
    e.ldrImm32(4, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(1, 4);
    const b_append = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.mov32(5, 1);
    e.ldrRegScaled64(7, 4, 5);
    e.addImm64(8, 26, 2);
    e.cmpReg64(7, 8);
    const b5 = e.len;
    e.bCond(.eq, 0);
    e.strRegScaled64(6, 4, 5);
    const b_done = e.len;
    e.bImm(0);

    // Dense array append (`i == elems_len and i < elems_cap`) or hole fill on clean Array:
    patch19(&e, b_append, e.len);
    const b_not_eq = e.len;
    e.bCond(.ne, 0);
    e.ldrImm32(5, 2, @intCast(@offsetOf(Object, "elems_cap") / 4));
    e.cmpReg32(1, 5);
    const b_full = e.len;
    e.bCond(.hs, 0);
    const hole_fill_idx = e.len;
    patch19(&e, b5, hole_fill_idx);
    e.ldrbImm(5, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(5, @backingInt(objmod.Class.array));
    const b_not_arr = e.len;
    e.bCond(.ne, 0);
    e.movz(5, bad_append_flags, 0);
    e.andReg32(5, 3, 5);
    const b_bad_fl = e.len;
    e.cbnz32(5, 0);
    const b_not_ext = e.len;
    e.tbz32(3, @bitOffsetOf(objmod.Flags, "extensible"), 0);
    e.ldrImm64(5, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(7, 5, @intCast(@offsetOf(@import("shape.zig").Shape, "proto") / 8));
    e.ldrImm64(8, 19, @intCast(arr_proto_off / 8));
    e.cmpReg64(7, 8);
    const b_bad_pr = e.len;
    e.bCond(.ne, 0);
    e.ldrhImm(7, 8, @intCast(@offsetOf(Object, "flags") / 2));
    e.ldrImm64(8, 19, @intCast(obj_proto_off / 8));
    e.ldrhImm(8, 8, @intCast(@offsetOf(Object, "flags") / 2));
    e.orrReg64(7, 7, 8);
    const b_dirty = e.len;
    e.tbnz32(7, @bitOffsetOf(objmod.Flags, "proto_dirty"), 0);
    e.ldrImm64(5, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.mov32(7, 1);
    e.strRegScaled64(6, 5, 7);
    e.addImm64(7, 7, 1);
    e.ldrImm32(8, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(7, 8);
    e.csel32(8, 7, 8, .hi);
    e.strImm32(8, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.ldrImm32(8, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    e.cmpReg32(7, 8);
    e.csel32(7, 7, 8, .hi);
    e.strImm32(7, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    const b_done_app = e.len;
    e.bImm(0);

    // `T_OBJECT + T_STRING` write via canonical index or `vm.mega_ic` own writable slot:
    patch19(&e, b1, e.len);
    e.lsrImm64(4, 2, 48);
    const b_p_not_obj = e.len;
    e.cbnz64(4, 0);
    e.lsrImm64(4, 1, 48);
    e.movz(5, 0xFFFC, 0);
    e.cmpReg64(4, 5);
    const b_p_not_str = e.len;
    e.bCond(.ne, 0);
    e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_p_exotic = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "exotic"), 0);
    const b_p_lazy = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "lazy_fn"), 0);
    e.ubfm64(4, 1, 0, 47);
    e.ldrImm64(7, 4, @intCast(@offsetOf(JSString, "key") / 8));
    const b_p_no_pk = e.len;
    e.cbz64(7, 0);
    const b_p_not_idx = e.len;
    e.tbz32(7, 1, 0);
    const b_p_frz = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "elems_frozen"), 0);
    e.lsrImm64(1, 7, 3);
    e.bImm(@as(i32, @intCast(elem_write_idx)) - @as(i32, @intCast(e.len)));

    patch14(&e, b_p_not_idx, e.len);
    const b_p_proto = e.len;
    e.tbnz32(3, @bitOffsetOf(objmod.Flags, "is_proto"), 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.lsrImm64(5, 4, 4);
    e.eorRegLsr64(5, 5, 4, 12);
    e.eorRegLsr64(5, 5, 7, 3);
    e.eorRegLsr64(5, 5, 7, 11);
    e.ubfm64(5, 5, 0, 12);
    e.addRegLsl64(5, 5, 5, 2);
    e.ldrImm64(8, 19, @intCast(@offsetOf(Vm, "mega_ic") / 8));
    e.addRegLsl64(8, 8, 5, 4);
    e.ldpOffset64(5, 9, 8, 0);
    e.cmpReg64(4, 5);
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
    e.cmpReg64(4, 5);
    const b_p_msh = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(7, 9);
    const b_p_mkey = e.len;
    e.bCond(.ne, 0);
    patch26(&e, b_pm_hit0, e.len);
    e.ldrImm64(5, 8, 2);
    const b_p_mh = e.len;
    e.cbnz64(5, 0);
    e.ldrImm32(5, 8, 8);
    e.addsImm32(9, 5, 1);
    const b_p_mmiss = e.len;
    e.bCond(.eq, 0);
    e.ldrImm32(9, 8, 9);
    const b_p_mnw = e.len;
    e.cbz32(9, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.strRegScaled64(6, 4, 5);
    const b_done_mput = e.len;
    e.bImm(0);

    patch14(&e, b2, e.len);
    const ta = typed.emitTypedPut(&e);

    const hit_idx = e.len;
    inline for (.{ b_done, b_done_app, b_done_mput }) |bi| {
        patch26(&e, bi, hit_idx);
    }
    e.movz(1, 0, 0);
    e.ret();

    const slow_idx = e.len;
    for ([_]u32{
        b_p_not_obj, b_p_not_str, b_p_no_pk, b_p_msh,  b_p_mkey,
        b_p_mh,      b_p_mmiss,   b_p_mnw,   b_not_eq, b_full,
        b_not_arr,   b_bad_fl,    b_bad_pr,
    }) |bi| patch19(&e, bi, slow_idx);
    for (ta.slow19) |bi| patch19(&e, bi, slow_idx);
    patch26(&e, ta.slow_kind, slow_idx);
    for ([_]u32{ b_p_exotic, b_p_lazy, b_p_frz, b_p_proto, ta.ta_neg, b3, b_not_ext, b_dirty }) |bi| {
        patch14(&e, bi, slow_idx);
    }
    e.stpPre64(29, 30, 31, -2);
    e.addImm64(29, 31, 0);
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.mov64(3, 15);
    e.movImm64(9, @intFromPtr(&jit.jitPutElem));
    e.blr(9);
    e.ldpPost64(29, 30, 31, 2);
    e.ret();
    return allocStub(&e);
}
