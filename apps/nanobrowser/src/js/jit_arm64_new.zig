//! Shared ARM64 JIT allocation and constructor call trampolines:
//!   - `jitFastNewObjStub`: inline slab/free-list allocation for `Op.new_object`
//!   - `jitFastNewStub`: direct `new` / `super_call` into JIT constructors with inline `this` allocation

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const bc = @import("bytecode.zig");
const fr = @import("frame.zig");
const Frame = fr.Frame;
const heap = @import("heap.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const shape_mod = @import("shape.zig");
const jit = @import("jit.zig");
const jit_calls = @import("jit_calls.zig");
const arm64_stub = @import("jit_arm64_stub.zig");
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;

const bytes_off = @offsetOf(Vm, "counting") + @offsetOf(heap.Counting, "bytes");
const limit_off = @offsetOf(Vm, "counting") + @offsetOf(heap.Counting, "limit");
const fl_obj_off = @offsetOf(Vm, "heap") + @offsetOf(heap.Heap, "free_list") + @backingInt(heap.CellKind.object) * @sizeOf(?*heap.Cell);
const slab_off = @offsetOf(Vm, "heap") + @offsetOf(heap.Heap, "slab");
const slab_used_off = @offsetOf(Vm, "heap") + @offsetOf(heap.Heap, "slab_used");
const slab_head_off = @offsetOf(Vm, "heap") + @offsetOf(heap.Heap, "slab_only_head");
const slab_bytes_off = @offsetOf(Vm, "heap") + @offsetOf(heap.Heap, "slab_only_bytes");
const heap_count_off = @offsetOf(Vm, "heap") + @offsetOf(heap.Heap, "count");
const obj_size = @sizeOf(Object);
const obj_aligned = (obj_size + 7) & ~@as(usize, 7);

comptime {
    std.debug.assert(@offsetOf(Object, "cell") == 0);
    std.debug.assert(obj_size > 0 and obj_size < 4096 and obj_size % 8 == 0);
    std.debug.assert(heap.slab_buf_offset < 4096 and heap.slab_buf_cap <= 65535);
    std.debug.assert(bytes_off % 8 == 0 and bytes_off / 8 < 4096);
    std.debug.assert(limit_off % 8 == 0 and limit_off / 8 < 4096);
    std.debug.assert(fl_obj_off % 8 == 0 and fl_obj_off / 8 < 4096);
    std.debug.assert(slab_off % 8 == 0 and slab_off / 8 < 4096);
    std.debug.assert(slab_used_off % 8 == 0 and slab_used_off / 8 < 4096);
    std.debug.assert(slab_head_off % 8 == 0 and slab_head_off / 8 < 4096);
    std.debug.assert(slab_bytes_off % 8 == 0 and slab_bytes_off / 8 < 4096);
    std.debug.assert(heap_count_off % 8 == 0 and heap_count_off / 8 < 4096);
    std.debug.assert(@offsetOf(Vm, "object_root") % 8 == 0 and @offsetOf(Vm, "object_root") / 8 < 4096);
    std.debug.assert(@offsetOf(heap.Cell, "next") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@offsetOf(Object, "host_tag") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "shape") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "slots") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "slot_cap") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "elems_cap") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "elems_len") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "arr_len") % 4 == 0);
    std.debug.assert(@offsetOf(Object, "payload") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "env") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "host") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "inline_store") < 4096);
    std.debug.assert(@offsetOf(objmod.FnExtra, "inst_shape") % 8 == 0);
    std.debug.assert(@offsetOf(objmod.FnExtra, "proto_shape") % 8 == 0);
    std.debug.assert(@offsetOf(objmod.FnExtra, "proto_slot") % 4 == 0);
    std.debug.assert(@offsetOf(shape_mod.Shape, "proto") % 8 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "jit_ctor_fast_fn") % 8 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "stack_need_bytes") % 4 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "nparams") % 2 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "nlocals") % 4 == 0);
    std.debug.assert(@offsetOf(bc.FuncProto, "code") % 8 == 0);
}

var cached_new_obj_stub: ?*const anyopaque = null;
var cached_new_stub: ?*const anyopaque = null;

inline fn patchB(e: *Emitter, idx: u32, target: u32) void {
    e.buf[idx] |= (@as(u32, @intCast(target - idx)) & 0x7FFFF) << 5;
}

inline fn patchUImm(e: *Emitter, idx: u32, target: u32) void {
    e.buf[idx] |= @as(u32, @intCast(target - idx)) & 0x03FF_FFFF;
}

/// Emits inline `objmod.alloc(vm, shape_reg, .object)` using only `s0..s3` as scratch.
/// Jumps to `bails[0..2]` BEFORE mutating `vm.counting`, `vm.heap`, or `dst_reg`.
fn emitAllocPlain(e: *Emitter, shape_reg: u5, dst_reg: u5, s0: u5, s1: u5, s2: u5, s3: u5, bails: *[3]u32) void {
    e.ldrImm64(s0, 19, @intCast(bytes_off / 8));
    e.addImm64(s1, s0, @intCast(obj_size));
    e.ldrImm64(s2, 19, @intCast(limit_off / 8));
    e.cmpReg64(s1, s2);
    bails[0] = e.len;
    e.bCond(.hi, 0);

    e.ldrImm64(dst_reg, 19, @intCast(fl_obj_off / 8));
    const b_try_slab = e.len;
    e.cbz64(dst_reg, 0);
    e.ldrImm64(s2, dst_reg, @intCast(@offsetOf(heap.Cell, "next") / 8));
    e.strImm64(s2, 19, @intCast(fl_obj_off / 8));
    e.strImm64(s1, 19, @intCast(bytes_off / 8));
    const b_got_ptr = e.len;
    e.bImm(0);

    patchB(e, b_try_slab, e.len);
    e.ldrImm64(s2, 19, @intCast(slab_off / 8));
    bails[1] = e.len;
    e.cbz64(s2, 0);
    e.ldrImm64(s3, 19, @intCast(slab_used_off / 8));
    e.addImm64(s0, s3, @intCast(obj_aligned));
    e.movz(dst_reg, @intCast(heap.slab_buf_cap), 0);
    e.cmpReg64(s0, dst_reg);
    bails[2] = e.len;
    e.bCond(.hi, 0);
    e.addImm64(dst_reg, s2, @intCast(heap.slab_buf_offset));
    e.addReg64(dst_reg, dst_reg, s3);
    e.strImm64(s0, 19, @intCast(slab_used_off / 8));
    e.strImm64(s1, 19, @intCast(bytes_off / 8));

    patchUImm(e, b_got_ptr, e.len);
    e.ldrImm64(s0, 19, @intCast(slab_head_off / 8));
    e.strImm64(s0, dst_reg, @intCast(@offsetOf(heap.Cell, "next") / 8));
    e.strImm64(dst_reg, 19, @intCast(slab_head_off / 8));
    e.ldrImm64(s0, 19, @intCast(slab_bytes_off / 8));
    e.addImm64(s0, s0, @intCast(obj_size));
    e.strImm64(s0, 19, @intCast(slab_bytes_off / 8));
    e.ldrImm64(s0, 19, @intCast(heap_count_off / 8));
    e.addImm64(s0, s0, 1);
    e.strImm64(s0, 19, @intCast(heap_count_off / 8));

    e.movz(s0, @backingInt(heap.CellKind.object), 0);
    e.strbImm(s0, dst_reg, @intCast(@offsetOf(heap.Cell, "kind")));
    e.strbImm(31, dst_reg, @intCast(@offsetOf(heap.Cell, "marked")));
    e.movz(s0, 1, 0);
    e.strbImm(s0, dst_reg, @intCast(@offsetOf(heap.Cell, "slab_only")));

    if (@backingInt(objmod.Class.object) == 0) {
        e.strbImm(31, dst_reg, @intCast(@offsetOf(Object, "class")));
    } else {
        e.movz(s0, @backingInt(objmod.Class.object), 0);
        e.strbImm(s0, dst_reg, @intCast(@offsetOf(Object, "class")));
    }
    const default_flags: u16 = @bitCast(objmod.Flags{});
    e.movz(s0, default_flags, 0);
    e.strhImm(s0, dst_reg, @intCast(@offsetOf(Object, "flags") / 2));
    e.strImm32(31, dst_reg, @intCast(@offsetOf(Object, "host_tag") / 4));
    e.strImm64(shape_reg, dst_reg, @intCast(@offsetOf(Object, "shape") / 8));
    e.addImm64(s0, dst_reg, @intCast(@offsetOf(Object, "inline_store")));
    e.strImm64(s0, dst_reg, @intCast(@offsetOf(Object, "slots") / 8));
    e.movz(s0, objmod.inline_slots, 0);
    e.strImm32(s0, dst_reg, @intCast(@offsetOf(Object, "slot_cap") / 4));
    e.strImm32(31, dst_reg, @intCast(@offsetOf(Object, "elems_cap") / 4));
    e.strImm32(31, dst_reg, @intCast(@offsetOf(Object, "elems_len") / 4));
    e.strImm32(31, dst_reg, @intCast(@offsetOf(Object, "arr_len") / 4));
    e.strImm64(31, dst_reg, @intCast(@offsetOf(Object, "payload") / 8));
    e.strImm64(31, dst_reg, @intCast(@offsetOf(Object, "env") / 8));
    e.strImm64(31, dst_reg, @intCast(@offsetOf(Object, "host") / 8));
}

/// Entry from JIT for `Op.new_object`: `x19=vm, x20=caller_f, x22=caller_sp, x27=TAG_OBJ, x3=pc_addr`.
/// Returns `(x0 = Value.fromObject(o).bits, x1 = err)` with `x19..x27` preserved.
pub fn getFastNewObjStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_new_obj_stub) |s| return s;
    var e = Emitter{ .buf = &arm64_stub.stub_words_buf };
    var bails: [3]u32 = undefined;
    e.ldrImm64(15, 19, @intCast(@offsetOf(Vm, "object_root") / 8));
    emitAllocPlain(&e, 15, 13, 0, 1, 2, 6, &bails);
    e.orrReg64(0, 13, 27);
    e.movz(1, 0, 0);
    e.ret();

    const slow_idx = e.len;
    for (bails) |b| patchB(&e, b, slow_idx);
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.movImm64(9, @intFromPtr(&jit.jitNewObject));
    e.br(9);

    if (e.overflow) return null;
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, arm64_stub.stub_words_buf[0..e.len]) orelse return null;
    cached_new_obj_stub = @ptrCast(jfn);
    return cached_new_obj_stub;
}

/// Entry from JIT for `Op.new_` (`x5=0`) and `Op.super_call` (`x5=1`):
/// `x19=vm, x20=caller_f, x21=caller_bp, x22=caller_sp, x25..x27=tags, x3=next_pc, x4=argc, x5=is_super`.
/// Returns `(x0 = new_sp, x1 = err)` with `x19, x20, x21, x23..x27` preserved.
pub fn getFastNewStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_new_stub) |s| return s;
    var e = Emitter{ .buf = &arm64_stub.stub_words_buf };

    e.mov64(17, 5);
    e.subRegLsl64(16, 22, 4, 3);
    e.subImm64(10, 16, 16);
    e.ldur64(6, 16, -8);
    e.mov64(14, 6);
    const b_not_super = e.len;
    e.cbz32(17, 0);
    e.ldrImm64(14, 10, 0);
    patchB(&e, b_not_super, e.len);

    // Callee must be an object closure marked `.constructor`, with compiled `jit_ctor_fast_fn`.
    e.eorReg64(7, 6, 27);
    e.lsrImm64(0, 7, 48);
    const b_not_obj = e.len;
    e.cbnz64(0, 0);
    e.ldrbImm(0, 7, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(0, @backingInt(objmod.Class.closure));
    const b_not_closure = e.len;
    e.bCond(.ne, 0);
    e.ldrhImm(1, 7, @intCast(@offsetOf(Object, "flags") / 2));
    const b_not_ctor = e.len;
    e.tbz32(1, @bitOffsetOf(objmod.Flags, "constructor"), 0);
    e.ldrImm64(8, 7, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm64(9, 8, @intCast(@offsetOf(bc.FuncProto, "jit_ctor_fast_fn") / 8));
    const b_no_fast = e.len;
    e.cbz64(9, 0);

    // Child bp (`x5`) sits after args when `fp.needs_args and argc > 0` so `arguments` keeps them live.
    e.mov64(5, 16);
    e.ldrbImm(0, 8, @intCast(@offsetOf(bc.FuncProto, "needs_args")));
    const b_no_shift1 = e.len;
    e.cbz32(0, 0);
    const b_no_shift2 = e.len;
    e.cbz32(4, 0);
    e.mov64(5, 22);
    patchB(&e, b_no_shift1, e.len);
    patchB(&e, b_no_shift2, e.len);

    // Check frame depth, native stack headroom, JS operand stack headroom, and interrupt budget:
    e.ldrImm32(11, 19, @intCast(@offsetOf(Vm, "frame_top") / 4));
    e.movz(0, vm_mod.max_frames, 0);
    e.cmpReg32(11, 0);
    const b_frame_ovf = e.len;
    e.bCond(.hs, 0);

    e.addImm64(0, 31, 0);
    e.ldrImm64(1, 19, @intCast(@offsetOf(Vm, "stack_limit") / 8));
    e.addImm64(1, 1, 256);
    e.cmpReg64(0, 1);
    const b_nat_ovf = e.len;
    e.bCond(.lo, 0);

    e.ldrImm32(0, 8, @intCast(@offsetOf(bc.FuncProto, "stack_need_bytes") / 4));
    e.addReg64(0, 5, 0);
    e.ldrImm64(1, 19, @intCast(@offsetOf(Vm, "stack_end") / 8));
    e.cmpReg64(0, 1);
    const b_js_ovf = e.len;
    e.bCond(.hi, 0);

    e.ldrImm32(12, 19, @intCast(@offsetOf(Vm, "budget") / 4));
    e.subsImm32(12, 12, 1);
    const b_budget = e.len;
    e.bCond(.le, 0);

    // Resolve `this` (`x13`): Value.hole for derived ctors, cached `inst_shape` alloc otherwise.
    e.ldrhImm(1, 7, @intCast(@offsetOf(Object, "flags") / 2));
    const b_derived = e.len;
    e.tbnz32(1, @bitOffsetOf(objmod.Flags, "derived_ctor"), 0);

    e.eorReg64(2, 14, 27);
    e.lsrImm64(0, 2, 48);
    const b_nt_not_obj = e.len;
    e.cbnz64(0, 0);
    e.ldrbImm(0, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(0, @backingInt(objmod.Class.closure));
    const b_nt_not_clos = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(0, 2, @intCast(@offsetOf(Object, "host") / 8));
    const b_no_extra = e.len;
    e.cbz64(0, 0);
    e.ldrImm64(15, 0, @intCast(@offsetOf(objmod.FnExtra, "inst_shape") / 8));
    const b_no_shape = e.len;
    e.cbz64(15, 0);

    e.ldrhImm(1, 2, @intCast(@offsetOf(Object, "flags") / 2));
    const b_class_ctor = e.len;
    e.tbnz32(1, @bitOffsetOf(objmod.Flags, "class_ctor"), 0);
    e.ldrImm64(1, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm64(6, 0, @intCast(@offsetOf(objmod.FnExtra, "proto_shape") / 8));
    e.cmpReg64(1, 6);
    const b_proto_shape_ne = e.len;
    e.bCond(.ne, 0);
    e.ldrbImm(6, 1, @intCast(@offsetOf(shape_mod.Shape, "is_dict")));
    const b_nt_dict = e.len;
    e.cbnz32(6, 0);
    e.ldrImm64(6, 15, @intCast(@offsetOf(shape_mod.Shape, "proto") / 8));
    const b_no_proto = e.len;
    e.cbz64(6, 0);
    e.orrReg64(6, 6, 27);
    e.ldrImm32(1, 0, @intCast(@offsetOf(objmod.FnExtra, "proto_slot") / 4));
    e.ldrImm64(0, 2, @intCast(@offsetOf(Object, "slots") / 8));
    e.ldrRegScaled64(0, 0, 1);
    e.cmpReg64(0, 6);
    const b_proto_slot_ne = e.len;
    e.bCond(.ne, 0);

    const alloc_base = e.len;
    e.buf[b_class_ctor] |= (@as(u32, @intCast(alloc_base - b_class_ctor)) & 0x3FFF) << 5;
    var alloc_bails: [3]u32 = undefined;
    emitAllocPlain(&e, 15, 13, 0, 1, 2, 6, &alloc_bails);
    e.orrReg64(13, 13, 27);
    const b_have_base_this = e.len;
    e.bImm(0);

    e.buf[b_derived] |= (@as(u32, @intCast(e.len - b_derived)) & 0x3FFF) << 5;
    e.addImm64(13, 26, 2);

    // Committed! Update caller_f.pc & vm.budget, copy params / fill locals, populate Frame:
    patchUImm(&e, b_have_base_this, e.len);
    e.strImm64(3, 20, @intCast(@offsetOf(Frame, "pc") / 8));
    e.strImm32(12, 19, @intCast(@offsetOf(Vm, "budget") / 4));

    e.ldrhImm(0, 8, @intCast(@offsetOf(bc.FuncProto, "nparams") / 2));
    e.ldrImm32(1, 8, @intCast(@offsetOf(bc.FuncProto, "nlocals") / 4));
    e.cmpReg32(4, 0);
    e.csel32(0, 4, 0, .lo);
    e.addRegLsl64(15, 5, 1, 3);
    e.cmpReg64(5, 16);
    const b_no_copy = e.len;
    e.bCond(.eq, 0);
    e.movz(1, 0, 0);
    const copy_loop = e.len;
    e.cmpReg32(1, 0);
    const b_copy_done = e.len;
    e.bCond(.hs, 0);
    e.ldrRegScaled64(2, 16, 1);
    e.strRegScaled64(2, 5, 1);
    e.addImm64(1, 1, 1);
    e.bImm(@as(i32, @intCast(copy_loop)) - @as(i32, @intCast(e.len)));

    const after_copy = e.len;
    patchB(&e, b_no_copy, after_copy);
    patchB(&e, b_copy_done, after_copy);
    e.addRegLsl64(0, 5, 0, 3);
    e.subImm64(2, 26, 2);
    e.subImm64(1, 15, 8);
    const init_pair_loop = e.len;
    e.cmpReg64(0, 1);
    const b_init_tail = e.len;
    e.bCond(.hs, 0);
    e.stpOffset64(2, 2, 0, 0);
    e.addImm64(0, 0, 16);
    e.bImm(@as(i32, @intCast(init_pair_loop)) - @as(i32, @intCast(e.len)));
    patchB(&e, b_init_tail, e.len);
    e.cmpReg64(0, 15);
    const b_init_done = e.len;
    e.bCond(.hs, 0);
    e.strImm64(2, 0, 0);
    patchB(&e, b_init_done, e.len);

    const storePair = struct {
        inline fn emit(em: *Emitter, r1: u5, r2: u5, base: u5, comptime f1: []const u8, comptime f2: []const u8) void {
            const o1 = @offsetOf(Frame, f1);
            const o2 = @offsetOf(Frame, f2);
            if (o2 == o1 + 8 and o1 / 8 < 64) {
                em.stpOffset64(r1, r2, base, @intCast(o1 / 8));
            } else if (o1 == o2 + 8 and o2 / 8 < 64) {
                em.stpOffset64(r2, r1, base, @intCast(o2 / 8));
            } else {
                em.strImm64(r1, base, @intCast(o1 / 8));
                em.strImm64(r2, base, @intCast(o2 / 8));
            }
        }
    }.emit;
    e.ldrImm64(0, 19, @intCast(@offsetOf(Vm, "frames") / 8));
    e.movz(1, @intCast(@sizeOf(Frame)), 0);
    e.madd64(6, 11, 1, 0);
    e.ldrImm64(0, 8, @intCast(@offsetOf(bc.FuncProto, "code") / 8));
    storePair(&e, 8, 0, 6, "fp", "pc");
    storePair(&e, 5, 10, 6, "bp", "ret_sp");
    e.ldrImm64(0, 7, @intCast(@offsetOf(Object, "env") / 8));
    storePair(&e, 0, 7, 6, "env", "func");
    storePair(&e, 13, 14, 6, "this", "new_target");
    storePair(&e, 16, 31, 6, "args", "co");
    e.strImm32(4, 6, @intCast(@offsetOf(Frame, "argc") / 4));
    e.strbImm(31, 6, @intCast(@offsetOf(Frame, "is_entry")));
    e.movz(0, 1, 0);
    e.strbImm(0, 6, @intCast(@offsetOf(Frame, "is_construct")));
    e.addImm64(11, 11, 1);
    e.strImm32(11, 19, @intCast(@offsetOf(Vm, "frame_top") / 4));
    e.strImm64(15, 19, @intCast(@offsetOf(Vm, "sp") / 8));

    // Push 48-byte native stack frame, switch VM regs to child, and invoke fp.jit_ctor_fast_fn (x9):
    e.stpPre64(29, 30, 31, -6);
    e.addImm64(29, 31, 0);
    e.stpOffset64(20, 21, 31, 2);
    e.stpOffset64(22, 10, 31, 4);
    e.mov64(20, 6);
    e.mov64(21, 5);
    e.mov64(22, 15);
    e.blr(9);
    const b_child_err = e.len;
    e.cbnz64(1, 0);

    // Construct return coercion: if (!r.isObject()) r = child_f.this.
    e.eorReg64(2, 0, 27);
    e.lsrImm64(2, 2, 48);
    const b_ret_obj = e.len;
    e.cbz64(2, 0);
    e.ldrImm64(0, 20, @intCast(@offsetOf(Frame, "this") / 8));
    patchB(&e, b_ret_obj, e.len);
    e.ldrImm32(2, 19, @intCast(@offsetOf(Vm, "frame_top") / 4));
    e.subImm64(2, 2, 1);
    e.strImm32(2, 19, @intCast(@offsetOf(Vm, "frame_top") / 4));
    e.ldrImm64(2, 31, 5);
    e.strImm64(0, 2, 0);
    e.addImm64(0, 2, 8);
    e.ldpOffset64(20, 21, 31, 2);
    e.ldpPost64(29, 30, 31, 6);
    e.ret();

    patchB(&e, b_child_err, e.len);
    e.mov64(3, 1);
    e.mov64(0, 19);
    e.ldrImm64(1, 31, 4);
    e.mov64(2, 20);
    e.ldpOffset64(20, 21, 31, 2);
    e.ldpPost64(29, 30, 31, 6);
    e.movImm64(9, @intFromPtr(&jit_calls.handleChildErr));
    e.br(9);

    // Pre-commit fallback: `x3 = next_pc` and `x4 = argc` remain intact; `x17 = is_super`.
    const slow_idx = e.len;
    for ([_]u32{ b_not_obj, b_not_closure, b_no_fast, b_frame_ovf, b_nat_ovf, b_js_ovf, b_budget, b_nt_not_obj, b_nt_not_clos, b_no_extra, b_no_shape, b_proto_shape_ne, b_nt_dict, b_no_proto, b_proto_slot_ne, alloc_bails[0], alloc_bails[1], alloc_bails[2] }) |b| {
        patchB(&e, b, slow_idx);
    }
    e.buf[b_not_ctor] |= (@as(u32, @intCast(slow_idx - b_not_ctor)) & 0x3FFF) << 5;
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    const b_slow_super = e.len;
    e.cbnz32(17, 0);
    e.movImm64(9, @intFromPtr(&jit.jitNew));
    e.br(9);
    patchB(&e, b_slow_super, e.len);
    e.movImm64(9, @intFromPtr(&jit.jitSuperCall));
    e.br(9);

    if (e.overflow) return null;
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, arm64_stub.stub_words_buf[0..e.len]) orelse return null;
    cached_new_stub = @ptrCast(jfn);
    return cached_new_stub;
}
