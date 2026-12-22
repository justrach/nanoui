//! Shared ARM64 Baseline JIT trampoline for accessor setters (`getFastSetterStub`)
//! and inline DOM setter intrinsics (`emitSetterIntrinsics`).

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const heap = @import("heap.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const NativeData = objmod.NativeData;
const Intrinsic = objmod.Intrinsic;
const jit = @import("jit.zig");
const jit_calls = @import("jit_calls.zig");
const jit_calls_dom3 = @import("jit_calls_dom3.zig");
const stub_mod = @import("jit_arm64_stub.zig");
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;
const bind = @import("../web/bind.zig");

comptime {
    std.debug.assert(@offsetOf(heap.Accessor, "cell") == 0);
    std.debug.assert(@offsetOf(heap.Accessor, "set") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@offsetOf(Object, "payload") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "host") % 8 == 0);
    std.debug.assert(@offsetOf(Object, "host_tag") % 4 == 0);
    std.debug.assert(@offsetOf(NativeData, "intrinsic") % 4 == 0);
}

var cached_setter_stub: ?*const anyopaque = null;

inline fn patch14(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x3FFF) << 5;
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

/// Emits DOM setter intrinsics inside `getFastSetterStub`.
/// Entry: `x7` = setter `*Object` (`.native`, `!host_class`), `x3` = `pc_addr`,
/// `[x22, #-16]` = recv, `[x22, #-8]` = val. Preserves `x0`, `x3`, `x7`, `x19..x27` on fallthrough.
fn emitSetterIntrinsics(e: *Emitter) void {
    var falls_buf: [8]u32 = undefined;
    var falls_len: usize = 0;

    e.ldrImm64(8, 7, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm32(9, 8, @intCast(@offsetOf(NativeData, "intrinsic") / 4));
    falls_buf[falls_len] = e.len;
    falls_len += 1;
    e.cbz32(9, 0);

    e.ldur64(10, 22, -16);
    e.eorReg64(10, 10, 27);
    e.lsrImm64(11, 10, 48);
    falls_buf[falls_len] = e.len;
    falls_len += 1;
    e.cbnz64(11, 0);

    e.ldrImm32(11, 10, @intCast(@offsetOf(Object, "host_tag") / 4));
    e.movImm64(12, bind.tag_node);
    e.cmpReg32(11, 12);
    falls_buf[falls_len] = e.len;
    falls_len += 1;
    e.bCond(.ne, 0);

    e.ldrImm64(8, 10, @intCast(@offsetOf(Object, "host") / 8));
    falls_buf[falls_len] = e.len;
    falls_len += 1;
    e.cbz64(8, 0);

    // Do NOT reject `n.is_shadow`: `ShadowRoot.innerHTML` sets shadow tree content.
    const Spec = struct { intr: Intrinsic, addr: usize };
    const specs = [_]Spec{
        .{ .intr = .dom_set_id, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetId) },
        .{ .intr = .dom_set_class_name, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetClassName) },
        .{ .intr = .dom_set_text_content, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetTextContent) },
        .{ .intr = .dom_set_node_value, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetNodeValue) },
        .{ .intr = .dom_set_char_data, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetCharData) },
        .{ .intr = .dom_set_inner_html, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetInnerHtml) },
        .{ .intr = .dom_set_input_value, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetInputValue) },
        .{ .intr = .dom_set_input_checked, .addr = @intFromPtr(&jit_calls_dom3.jitDomSetInputChecked) },
    };
    var disps: [specs.len]u32 = undefined;
    for (specs, 0..) |s, i| {
        e.cmpImm64(9, @intCast(@backingInt(s.intr)));
        disps[i] = e.len;
        e.bCond(.eq, 0);
    }
    const b_fall_end = e.len;
    e.bImm(0);

    var tail_jumps: [specs.len - 1]u32 = undefined;
    for (specs, 0..) |s, i| {
        patch19(e, disps[i], e.len);
        e.movImm64(9, s.addr);
        if (i + 1 < specs.len) {
            tail_jumps[i] = e.len;
            e.bImm(0);
        }
    }
    const tail_idx = e.len;
    for (tail_jumps) |j| patch26(e, j, tail_idx);
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.mov64(4, 8);
    e.br(9);

    for (falls_buf[0..falls_len]) |br| patch19(e, br, e.len);
    patch26(e, b_fall_end, e.len);
}

/// Entry: `x0 = slot_bits` (`T_INTERNAL | *Accessor`), `x3 = pc_addr`,
/// `[x22, #-16] = recv`, `[x22, #-8] = val`. Preserves `[x22, #-16]`, `[x22, #-8]`, `x19..x27`.
/// Returns `x1 = err` (sets `vm.sp = orig_x22` on error).
pub fn getFastSetterStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_setter_stub) |s| return s;
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };

    e.ubfm64(5, 0, 0, 47);
    e.ldrImm64(6, 5, @intCast(@offsetOf(heap.Accessor, "set") / 8));
    e.subImm64(7, 26, 2);
    e.cmpReg64(6, 7);
    const b_undef = e.len;
    e.bCond(.eq, 0);

    e.eorReg64(7, 6, 27);
    e.lsrImm64(8, 7, 48);
    const b_slow = e.len;
    e.cbnz64(8, 0);
    e.ldrbImm(8, 7, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(8, @backingInt(objmod.Class.native));
    const b_not_native = e.len;
    e.bCond(.ne, 0);
    e.ldrhImm(8, 7, @intCast(@offsetOf(Object, "flags") / 2));
    const b_host_class = e.len;
    e.tbnz32(8, @bitOffsetOf(objmod.Flags, "host_class"), 0);
    emitSetterIntrinsics(&e);
    e.mov64(4, 7);
    e.mov64(2, 22);
    e.mov64(1, 20);
    e.mov64(0, 19);
    e.movImm64(9, @intFromPtr(&jit_calls.jitCallNativeSetter));
    e.br(9);

    patch19(&e, b_not_native, e.len);
    e.addImm64(9, 22, 24);
    e.ldrImm64(10, 19, @intCast(@offsetOf(Vm, "stack_end") / 8));
    e.cmpReg64(9, 10);
    const b_stack_ovf = e.len;
    e.bCond(.hi, 0);
    e.ldur64(8, 22, -16);
    e.ldur64(10, 22, -8);
    e.stpOffset64(8, 6, 22, 0);
    e.strImm64(10, 22, 2);
    e.stpPre64(29, 30, 31, -4);
    e.addImm64(29, 31, 0);
    e.strImm64(22, 31, 2);
    e.mov64(22, 9);
    e.addImm64(3, 3, 5);
    e.movz(4, 1, 0);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_call_stub") / 8));
    e.blr(9);
    e.ldrImm64(22, 31, 2);
    e.ldpPost64(29, 30, 31, 4);
    const b_err = e.len;
    e.cbnz64(1, 0);
    e.ret();
    patch19(&e, b_err, e.len);
    e.strImm64(22, 19, @intCast(@offsetOf(Vm, "sp") / 8));
    e.ret();

    const slow_idx = e.len;
    patch19(&e, b_undef, slow_idx);
    patch19(&e, b_slow, slow_idx);
    patch14(&e, b_host_class, slow_idx);
    patch19(&e, b_stack_ovf, slow_idx);
    e.mov64(4, 0);
    e.mov64(2, 22);
    e.mov64(1, 20);
    e.mov64(0, 19);
    e.movImm64(9, @intFromPtr(&jit.jitCallSetter));
    e.br(9);

    if (e.overflow) return null;
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, stub_mod.stub_words_buf[0..e.len]) orelse return null;
    cached_setter_stub = @ptrCast(jfn);
    return cached_setter_stub;
}
