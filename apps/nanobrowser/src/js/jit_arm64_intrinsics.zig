//! ARM64 inline intrinsics for hot native builtins (`jitFastCallStub`) and DOM
//! getters (`getFastGetterStub`), bypassing C-ABI dispatch on hit.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Protos = vm_mod.Protos;
const objmod = @import("object.zig");
const Object = objmod.Object;
const NativeData = objmod.NativeData;
const Intrinsic = objmod.Intrinsic;
const Flags = objmod.Flags;
const Class = objmod.Class;
const Value = @import("value.zig").Value;
const JSString = @import("string.zig").JSString;
const Shape = @import("shape.zig").Shape;
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;
const ops = @import("jit_arm64_ops.zig");
const dom = @import("../dom.zig");
const bind = @import("../web/bind.zig");

comptime {
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@offsetOf(Object, "shape") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "payload") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "elems") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "elems_len") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "elems_cap") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "arr_len") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "host") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "host_tag") % 4 == 0);
    std.debug.assert(@offsetOf(NativeData, "intrinsic") % 4 == 0);
    std.debug.assert(@sizeOf(dom.Kind) == 1);
    std.debug.assert(@backingInt(dom.Kind.document) == 0);
    std.debug.assert(@backingInt(dom.Kind.fragment) == 1);
    std.debug.assert(@backingInt(dom.Kind.element) == 2);
    std.debug.assert(@backingInt(dom.Kind.text) == 3);
    std.debug.assert(@backingInt(dom.Kind.comment) == 4);
    std.debug.assert(@backingInt(dom.Kind.doctype) == 5);
    std.debug.assert(@sizeOf(@FieldType(dom.Node, "is_shadow")) == 1);
    std.debug.assert(@offsetOf(dom.Node, "doc") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "parent") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "first_child") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "last_child") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "prev") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "next") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "js_object") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "js_style") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "js_class_list") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "js_child_nodes") % 8 == 0);
    std.debug.assert(@offsetOf(dom.Node, "js_children") % 8 == 0);
    std.debug.assert(@typeInfo(@FieldType(dom.Document, "node")) == .pointer);
    std.debug.assert(@offsetOf(dom.Document, "node") % 8 == 0);
    std.debug.assert(@sizeOf(@FieldType(JSString, "is_ascii")) == 1);
    std.debug.assert(@sizeOf(@FieldType(JSString, "is_rope")) == 1);
    std.debug.assert(@offsetOf(JSString, "len16") % 4 == 0);
    std.debug.assert(@offsetOf(JSString, "ptr") % 8 == 0);
}

const arr_proto_off = @offsetOf(Vm, "protos") + @offsetOf(Protos, "array");
const obj_proto_off = @offsetOf(Vm, "protos") + @offsetOf(Protos, "object");

const push_bad_flags: u16 = blk: {
    var f: Flags = @bitCast(@as(u16, 0));
    f.exotic = true;
    f.elems_frozen = true;
    f.elems_sealed = true;
    f.length_readonly = true;
    f.is_proto = true;
    f.has_sparse = true;
    break :blk @bitCast(f);
};

fn PatchList(comptime cap: usize) type {
    return struct {
        buf: [cap]u32 = undefined,
        len: usize = 0,

        pub fn mark(self: *@This(), e: *const Emitter) void {
            self.buf[self.len] = e.len;
            self.len += 1;
        }
        pub fn cond(self: *@This(), e: *Emitter, c: enc.Cond) void {
            self.mark(e);
            e.bCond(c, 0);
        }
        pub fn jmp(self: *@This(), e: *Emitter) void {
            self.mark(e);
            e.bImm(0);
        }
        pub fn cbz32(self: *@This(), e: *Emitter, r: u5) void {
            self.mark(e);
            e.cbz32(r, 0);
        }
        pub fn cbnz32(self: *@This(), e: *Emitter, r: u5) void {
            self.mark(e);
            e.cbnz32(r, 0);
        }
        pub fn cbz64(self: *@This(), e: *Emitter, r: u5) void {
            self.mark(e);
            e.cbz64(r, 0);
        }
        pub fn cbnz64(self: *@This(), e: *Emitter, r: u5) void {
            self.mark(e);
            e.cbnz64(r, 0);
        }
        fn resolve(self: *const @This(), e: *Emitter, target: u32) void {
            for (self.buf[0..self.len]) |br| {
                if ((e.buf[br] & 0xFC00_0000) == 0x1400_0000) patch26(e, br, target) else patch19(e, br, target);
            }
        }
    };
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

inline fn patch14(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x3FFF) << 5;
}

/// Emits DOM getter intrinsics inside `getFastGetterStub`.
/// Entry: `x7` = getter `*Object` (`.native`, `!host_class`), `[x22, #-8]` = recv.
/// Preserves `x7` and `x19..x27` if falling through to `jitCallNativeGetter` at end.
pub fn emitGetterIntrinsics(e: *Emitter) void {
    var falls = PatchList(64){};
    var nulls = PatchList(32){};
    var wraps = PatchList(32){};

    e.ldrImm64(8, 7, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm32(9, 8, @intCast(@offsetOf(NativeData, "intrinsic") / 4));
    falls.cbz32(e, 9);

    e.ldur64(10, 22, -8);
    e.eorReg64(10, 10, 27);
    e.lsrImm64(11, 10, 48);
    falls.cbnz64(e, 11);

    e.ldrImm32(11, 10, @intCast(@offsetOf(Object, "host_tag") / 4));
    e.movImm64(12, bind.tag_node);
    e.cmpReg32(11, 12);
    const b_not_node = e.len;
    e.bCond(.ne, 0);

    e.ldrImm64(8, 10, @intCast(@offsetOf(Object, "host") / 8));
    falls.cbz64(e, 8);

    const intr2 = @import("jit_arm64_intrinsics2.zig");
    e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "is_shadow")));
    falls.cbnz32(e, 11);

    const cases = [_]Intrinsic{
        .dom_first_child,      .dom_last_child,        .dom_next_sibling,      .dom_prev_sibling,
        .dom_parent_node,      .dom_parent_element,    .dom_node_type,         .dom_owner_document,
        .dom_first_elem_child, .dom_next_elem_sibling, .dom_prev_elem_sibling, .dom_el_style,
        .dom_el_class_list,
    };
    var jt = intr2.JumpTable.emit(e, 9, 11, &falls);
    intr2.emitGetterIntrinsics2(e, &jt, &falls, &nulls, &wraps);

    const link_offs = [_]usize{
        @offsetOf(dom.Node, "first_child"), @offsetOf(dom.Node, "last_child"),
        @offsetOf(dom.Node, "next"),        @offsetOf(dom.Node, "prev"),
        @offsetOf(dom.Node, "parent"),
    };
    for (link_offs, 0..) |off, i| {
        jt.bind(cases[i], e.len);
        e.ldrImm64(10, 8, @intCast(off / 8));
        wraps.jmp(e);
    }

    // 5: parentElement
    jt.bind(cases[5], e.len);
    e.ldrImm64(10, 8, @intCast(@offsetOf(dom.Node, "parent") / 8));
    nulls.cbz64(e, 10);
    e.ldrbImm(11, 10, @intCast(@offsetOf(dom.Node, "kind")));
    e.cmpImm64(11, @backingInt(dom.Kind.element));
    nulls.cond(e, .ne);
    e.ldrbImm(11, 10, @intCast(@offsetOf(dom.Node, "is_shadow")));
    nulls.cbnz32(e, 11);
    wraps.jmp(e);

    // 6: nodeType (kind 0..5 -> 9,11,1,3,8,10 via packed 0x00A831B9)
    jt.bind(cases[6], e.len);
    e.ldrbImm(10, 8, @intCast(@offsetOf(dom.Node, "kind")));
    e.cmpImm64(10, 5);
    falls.cond(e, .hi);
    e.addReg64(10, 10, 10);
    e.addReg64(10, 10, 10);
    e.movImm64(11, 0x00A831B9);
    e.lsrvReg32(0, 11, 10);
    e.movz(11, 0xF, 0);
    e.andReg32(0, 0, 11);
    e.orrReg64(0, 0, 25);
    e.movz(1, 0, 0);
    e.ret();

    // 7: ownerDocument
    jt.bind(cases[7], e.len);
    e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "kind")));
    e.cmpImm64(11, @backingInt(dom.Kind.document));
    nulls.cond(e, .eq);
    e.ldrImm64(10, 8, @intCast(@offsetOf(dom.Node, "doc") / 8));
    e.ldrImm64(10, 10, @intCast(@offsetOf(dom.Document, "node") / 8));
    wraps.jmp(e);

    // 8..10: firstElementChild / nextElementSibling / previousElementSibling
    inline for (.{
        .{ 8, true, @offsetOf(dom.Node, "first_child"), @offsetOf(dom.Node, "next") },
        .{ 9, false, @offsetOf(dom.Node, "next"), @offsetOf(dom.Node, "next") },
        .{ 10, false, @offsetOf(dom.Node, "prev"), @offsetOf(dom.Node, "prev") },
    }) |spec| {
        jt.bind(cases[spec[0]], e.len);
        if (spec[1]) {
            e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "kind")));
            e.cmpImm64(11, @backingInt(dom.Kind.element));
            falls.cond(e, .hi);
        }
        e.ldrImm64(10, 8, @intCast(spec[2] / 8));
        const loop = e.len;
        nulls.cbz64(e, 10);
        e.ldrbImm(11, 10, @intCast(@offsetOf(dom.Node, "kind")));
        e.cmpImm64(11, @backingInt(dom.Kind.element));
        wraps.cond(e, .eq);
        e.ldrImm64(10, 10, @intCast(spec[3] / 8));
        e.bImm(@as(i32, @intCast(loop)) - @as(i32, @intCast(e.len)));
    }

    // 11..12: el.style / el.classList cached object pointers
    inline for (.{ @offsetOf(dom.Node, "js_style"), @offsetOf(dom.Node, "js_class_list") }, 0..) |field_off, idx| {
        jt.bind(cases[11 + idx], e.len);
        e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "kind")));
        e.cmpImm64(11, @backingInt(dom.Kind.element));
        falls.cond(e, .ne);
        e.ldrImm64(10, 8, @intCast(field_off / 8));
        falls.cbz64(e, 10);
        e.orrReg64(0, 10, 27);
        e.movz(1, 0, 0);
        e.ret();
    }

    wraps.resolve(e, e.len);
    nulls.cbz64(e, 10);
    e.ldrImm64(10, 10, @intCast(@offsetOf(dom.Node, "js_object") / 8));
    falls.cbz64(e, 10);
    e.orrReg64(0, 10, 27);
    e.movz(1, 0, 0);
    e.ret();

    nulls.resolve(e, e.len);
    e.subImm64(0, 26, 1);
    e.movz(1, 0, 0);
    e.ret();

    patch19(e, b_not_node, e.len);
    intr2.emitNonNodeGetters(e, &falls);

    const fall_idx = e.len;
    falls.resolve(e, fall_idx);
    jt.finish(e, fall_idx);
}

/// Emits native call intrinsics inside `jitFastCallStub` (`callee.class == .native`).
/// Preserves `x3..x5, x7, x10, x13..x17, x19..x27` on every exit to `normal_native`.
pub fn emitCallIntrinsics(e: *Emitter, b_is_fncall_out: *u32, b_is_fnapply_out: *u32) void {
    var norms = PatchList(96){};
    var rets = PatchList(24){};
    var nans = PatchList(8){};

    const intr2 = @import("jit_arm64_intrinsics2.zig");
    e.ldrImm64(0, 7, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm32(8, 0, @intCast(@offsetOf(NativeData, "intrinsic") / 4));
    norms.cbz32(e, 8);

    const cases = [_]Intrinsic{
        .array_is_array, .object_is,  .math_abs,         .math_floor,
        .math_ceil,      .math_trunc, .math_min,         .math_max,
        .array_push,     .array_pop,  .str_char_code_at,
    };
    var jt = intr2.JumpTable.emit(e, 8, 9, &norms);
    b_is_fncall_out.* = jt.slot(.fn_call);
    b_is_fnapply_out.* = jt.slot(.fn_apply);
    intr2.emitCallIntrinsics2(e, &jt);

    // 0: Array.isArray
    jt.bind(cases[0], e.len);
    const b_ia_f1 = e.len;
    e.cbz32(4, 0);
    e.ldrImm64(0, 16, 0);
    e.eorReg64(2, 0, 27);
    e.lsrImm64(1, 2, 48);
    const b_ia_f2 = e.len;
    e.cbnz64(1, 0);
    e.ldrbImm(1, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(1, @backingInt(Class.proxy));
    norms.cond(e, .eq);
    e.cmpImm64(1, @backingInt(Class.array));
    e.cset64(0, .eq);
    e.orrReg64(0, 0, 26);
    rets.jmp(e);
    patch19(e, b_ia_f1, e.len);
    patch19(e, b_ia_f2, e.len);
    e.mov64(0, 26);
    rets.jmp(e);

    // 1: Object.is
    jt.bind(cases[1], e.len);
    e.subImm64(0, 26, 2);
    e.mov64(1, 0);
    const b_ois_0 = e.len;
    e.cbz32(4, 0);
    e.ldrImm64(0, 16, 0);
    e.cmpImm64(4, 1);
    const b_ois_1 = e.len;
    e.bCond(.eq, 0);
    e.ldrImm64(1, 16, 1);
    patch19(e, b_ois_0, e.len);
    patch19(e, b_ois_1, e.len);
    e.subReg64(2, 0, 25);
    e.lsrImm64(2, 2, 48);
    e.subReg64(6, 1, 25);
    e.lsrImm64(6, 6, 48);
    e.cmpImm64(2, 2);
    const b_ois_hi = e.len;
    e.bCond(.hi, 0);
    e.cmpImm64(6, 2);
    norms.cond(e, .hi);
    e.cmpReg64(0, 1);
    e.cset64(0, .eq);
    e.orrReg64(0, 0, 26);
    rets.jmp(e);
    patch19(e, b_ois_hi, e.len);
    e.cmpImm64(2, 3);
    norms.cond(e, .ne);
    e.cmpReg64(0, 1);
    norms.cond(e, .ne);
    e.addImm64(0, 26, 1);
    rets.jmp(e);

    // 2: Math.abs
    jt.bind(cases[2], e.len);
    nans.cbz32(e, 4);
    e.ldrImm64(0, 16, 0);
    e.eorReg64(2, 0, 25);
    e.lsrImm64(2, 2, 48);
    const b_abs_ni = e.len;
    e.cbnz64(2, 0);
    e.cmpReg32(0, 31);
    rets.cond(e, .ge);
    e.subsReg32(2, 31, 0);
    const b_abs_ovf = e.len;
    e.bCond(.vs, 0);
    e.orrReg64(0, 2, 25);
    rets.jmp(e);
    patch19(e, b_abs_ovf, e.len);
    e.movz(0, 0x41E0, 3);
    rets.jmp(e);
    patch19(e, b_abs_ni, e.len);
    e.cmpReg64(0, 25);
    norms.cond(e, .hs);
    e.fmovToD(0, 0);
    e.emit(0x1E60C000);
    ops.emitBoxNumberFromD0(e);
    rets.jmp(e);

    // 3..5: Math.floor / Math.ceil / Math.trunc
    for ([_]u32{ 0x1E654000, 0x1E64C000, 0x1E65C000 }, 0..) |insn, idx| {
        jt.bind(cases[3 + idx], e.len);
        nans.cbz32(e, 4);
        e.ldrImm64(0, 16, 0);
        e.eorReg64(2, 0, 25);
        e.lsrImm64(2, 2, 48);
        rets.cbz64(e, 2);
        e.cmpReg64(0, 25);
        norms.cond(e, .hs);
        e.fmovToD(0, 0);
        e.emit(insn);
        ops.emitBoxNumberFromD0(e);
        rets.jmp(e);
    }

    // 6..10
    jt.bind(cases[6], e.len);
    emitMathMinMax(e, true, &norms, &rets, &nans);
    jt.bind(cases[7], e.len);
    emitMathMinMax(e, false, &norms, &rets, &nans);
    jt.bind(cases[8], e.len);
    emitArrayPush(e, &norms, &rets);
    jt.bind(cases[9], e.len);
    emitArrayPop(e, &norms, &rets);
    jt.bind(cases[10], e.len);
    emitStrCharCodeAt(e, &norms, &rets, &nans);

    nans.resolve(e, e.len);
    e.movz(0, 0x7FF8, 3);

    rets.resolve(e, e.len);
    e.strImm64(0, 10, 0);
    e.addImm64(0, 10, 8);
    e.movz(1, 0, 0);
    e.ret();

    const norm_idx = e.len;
    norms.resolve(e, norm_idx);
    jt.finish(e, norm_idx);
}

fn emitMathMinMax(e: *Emitter, is_min: bool, norms: anytype, rets: anytype, nans: anytype) void {
    e.cmpImm64(4, 2);
    norms.cond(e, .ne);
    e.ldrImm64(0, 16, 0);
    e.ldrImm64(1, 16, 1);
    e.eorReg64(8, 0, 25);
    e.eorReg64(9, 1, 25);
    e.orrReg64(2, 8, 9);
    e.lsrImm64(2, 2, 48);
    const b_not_ints = e.len;
    e.cbnz64(2, 0);
    e.cmpReg32(0, 1);
    e.csel32(0, 0, 1, if (is_min) .lt else .gt);
    e.orrReg64(0, 0, 25);
    rets.jmp(e);

    patch19(e, b_not_ints, e.len);
    e.lsrImm64(8, 8, 48);
    const b_a_ni = e.len;
    e.cbnz64(8, 0);
    e.scvtf32(0, 0);
    const b_a_ok = e.len;
    e.bImm(0);
    patch19(e, b_a_ni, e.len);
    e.cmpReg64(0, 25);
    norms.cond(e, .hs);
    e.fmovToD(0, 0);

    patch26(e, b_a_ok, e.len);
    e.lsrImm64(9, 9, 48);
    const b_b_ni = e.len;
    e.cbnz64(9, 0);
    e.scvtf32(1, 1);
    const b_b_ok = e.len;
    e.bImm(0);
    patch19(e, b_b_ni, e.len);
    e.cmpReg64(1, 25);
    norms.cond(e, .hs);
    e.fmovToD(1, 1);

    patch26(e, b_b_ok, e.len);
    e.fcmpD(0, 1);
    nans.cond(e, .vs);
    norms.cond(e, .eq);
    const b_keep = e.len;
    e.bCond(if (is_min) .lt else .gt, 0);
    e.emit(0x1E604020);
    patch19(e, b_keep, e.len);
    ops.emitBoxNumberFromD0(e);
    rets.jmp(e);
}

fn emitArrayPush(e: *Emitter, norms: anytype, rets: anytype) void {
    e.cmpImm64(4, 1);
    norms.cond(e, .ne);
    e.eorReg64(2, 13, 27);
    e.lsrImm64(0, 2, 48);
    norms.cbnz64(e, 0);
    e.ldrbImm(0, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(0, @backingInt(Class.array));
    norms.cond(e, .ne);
    e.ldrhImm(1, 2, @intCast(@offsetOf(Object, "flags") / 2));
    e.movz(6, push_bad_flags, 0);
    e.andReg32(6, 1, 6);
    norms.cbnz32(e, 6);
    const b_no_ext = e.len;
    e.tbz32(1, @bitOffsetOf(Flags, "extensible"), 0);
    e.ldrImm32(8, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    e.ldrImm32(9, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(8, 9);
    norms.cond(e, .ne);
    e.ldrImm32(9, 2, @intCast(@offsetOf(Object, "elems_cap") / 4));
    e.cmpReg32(8, 9);
    norms.cond(e, .hs);
    e.addImm64(11, 8, 1);
    const b_neg_len = e.len;
    e.tbnz32(11, 31, 0);
    e.ldrImm64(6, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(6, 6, @intCast(@offsetOf(Shape, "proto") / 8));
    e.ldrImm64(9, 19, @intCast(arr_proto_off / 8));
    e.cmpReg64(6, 9);
    norms.cond(e, .ne);
    e.ldrhImm(6, 9, @intCast(@offsetOf(Object, "flags") / 2));
    e.ldrImm64(9, 19, @intCast(obj_proto_off / 8));
    e.ldrhImm(9, 9, @intCast(@offsetOf(Object, "flags") / 2));
    e.orrReg64(6, 6, 9);
    const b_dirty = e.len;
    e.tbnz32(6, @bitOffsetOf(Flags, "proto_dirty"), 0);
    e.ldrImm64(6, 16, 0);
    e.ldrImm64(9, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.mov32(8, 8);
    e.strRegScaled64(6, 9, 8);
    e.strImm32(11, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.strImm32(11, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    e.orrReg64(0, 11, 25);
    rets.jmp(e);

    patch14(e, b_no_ext, e.len);
    patch14(e, b_neg_len, e.len);
    patch14(e, b_dirty, e.len);
    norms.jmp(e);
}

fn emitArrayPop(e: *Emitter, norms: anytype, rets: anytype) void {
    e.eorReg64(2, 13, 27);
    e.lsrImm64(0, 2, 48);
    norms.cbnz64(e, 0);
    e.ldrbImm(0, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(0, @backingInt(Class.array));
    norms.cond(e, .ne);
    e.ldrhImm(1, 2, @intCast(@offsetOf(Object, "flags") / 2));
    e.movz(6, push_bad_flags, 0);
    e.andReg32(6, 1, 6);
    norms.cbnz32(e, 6);
    const b_no_ext = e.len;
    e.tbz32(1, @bitOffsetOf(Flags, "extensible"), 0);
    e.ldrImm32(8, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    e.ldrImm32(9, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.cmpReg32(8, 9);
    norms.cond(e, .ne);
    const b_empty = e.len;
    e.cbz32(8, 0);
    e.subImm64(8, 8, 1);
    e.ldrImm64(9, 2, @intCast(@offsetOf(Object, "elems") / 8));
    e.ldrRegScaled64(0, 9, 8);
    e.addImm64(11, 26, 2);
    e.cmpReg64(0, 11);
    norms.cond(e, .eq);
    e.strRegScaled64(11, 9, 8);
    e.strImm32(8, 2, @intCast(@offsetOf(Object, "arr_len") / 4));
    e.strImm32(8, 2, @intCast(@offsetOf(Object, "elems_len") / 4));
    rets.jmp(e);

    patch19(e, b_empty, e.len);
    e.subImm64(0, 26, 2);
    rets.jmp(e);

    patch14(e, b_no_ext, e.len);
    norms.jmp(e);
}

fn emitStrCharCodeAt(e: *Emitter, norms: anytype, rets: anytype, nans: anytype) void {
    e.subReg64(0, 13, 25);
    e.lsrImm64(0, 0, 48);
    e.cmpImm64(0, 3);
    norms.cond(e, .ne);
    e.ubfm64(2, 13, 0, 47);
    e.movz(8, 0, 0);
    const b_zero = e.len;
    e.cbz32(4, 0);
    e.ldrImm64(1, 16, 0);
    e.eorReg64(0, 1, 25);
    e.lsrImm64(0, 0, 48);
    norms.cbnz64(e, 0);
    e.mov32(8, 1);
    patch19(e, b_zero, e.len);
    e.ldrImm32(9, 2, @intCast(@offsetOf(JSString, "len16") / 4));
    e.cmpReg32(8, 9);
    nans.cond(e, .hs);
    e.ldrbImm(9, 2, @intCast(@offsetOf(JSString, "is_ascii")));
    norms.cbz32(e, 9);
    e.ldrbImm(9, 2, @intCast(@offsetOf(JSString, "is_rope")));
    norms.cbnz32(e, 9);
    e.ldrImm64(9, 2, @intCast(@offsetOf(JSString, "ptr") / 8));
    e.ldrbReg(0, 9, 8);
    e.orrReg64(0, 0, 25);
    rets.jmp(e);
}
