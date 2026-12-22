//! Fast C-ABI helpers for DOM property/method and `Reflect` JIT intrinsics.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = @import("value.zig").Value;
const Frame = @import("frame.zig").Frame;
const Object = @import("object.zig").Object;
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const b_proxy = @import("b_proxy.zig");
const dom = @import("../dom.zig");
const bind = @import("../web/bind.zig");
const collections = @import("../web/api_collections.zig");

pub inline fn finishCall(ret_sp: [*]Value, r: Value) JitResult {
    ret_sp[0] = r;
    return .{ .bits = @intFromPtr(ret_sp + 1), .err = 0 };
}

pub inline fn setCallSp(vm: *Vm, caller_sp: [*]Value, args_ptr: [*]const Value, argc: usize) void {
    vm.sp = if (@intFromPtr(args_ptr + argc) > @intFromPtr(caller_sp)) @constCast(args_ptr + argc) else caller_sp;
}

pub inline fn fastArgSlice(vm: *Vm, args_ptr: [*]const Value, argc: usize) Error![]const u8 {
    if (argc == 0) return "undefined";
    const v = args_ptr[0];
    if (v.isString()) return v.asString().flat(vm);
    return vm.toStringSlice(v);
}

pub inline fn fastElement(vm: *Vm, this_bits: u64) Error!*dom.Node {
    const n = bind.asNode(.{ .bits = this_bits }) orelse return bind.illegal(vm);
    if (n.kind != .element or n.is_shadow) return bind.illegal(vm);
    return n;
}

pub inline fn resolveAttrName(w: *bind.World, n: *const dom.Node, raw: []const u8, buf: *[128]u8) Error![]const u8 {
    if (n.ns != .html) return raw;
    for (raw, 0..) |c, i| {
        if (c >= 'A' and c <= 'Z') {
            if (raw.len <= buf.len) {
                if (i > 0) @memcpy(buf[0..i], raw[0..i]);
                for (raw[i..], i..) |ch, j| {
                    buf[j] = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
                }
                return buf[0..raw.len];
            }
            return bind.lower(w, raw);
        }
    }
    return raw;
}

inline fn nodeAttrStr(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, s_opt: ?[]const u8) JitResult {
    const s = s_opt orelse "";
    if (s.len == 0) return .{ .bits = Value.fromString(vm.empty).bits, .err = 0 };
    f.pc = pc;
    vm.sp = sp;
    const r = vm.newString(s) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = 0 };
}

pub fn jitDomId(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    return nodeAttrStr(vm, f, sp, pc, n.id_attr);
}

pub fn jitDomClassName(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    return nodeAttrStr(vm, f, sp, pc, n.class_attr);
}

pub fn jitDomGetAttr(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    setCallSp(vm, caller_sp, args_ptr, argc);
    const n = fastElement(vm, this_bits) catch |e| return jit.errRes(vm, caller_sp, e);
    const raw = fastArgSlice(vm, args_ptr, argc) catch |e| return jit.errRes(vm, caller_sp, e);
    var buf: [128]u8 = undefined;
    const name = resolveAttrName(bind.world(vm), n, raw, &buf) catch |e| return jit.errRes(vm, caller_sp, e);
    const val = n.attr(name) orelse return finishCall(ret_sp, Value.null);
    if (val.len == 0) return finishCall(ret_sp, Value.fromString(vm.empty));
    const r = vm.newString(val) catch |e| return jit.errRes(vm, caller_sp, e);
    return finishCall(ret_sp, r);
}

pub fn jitDomHasAttr(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    setCallSp(vm, caller_sp, args_ptr, argc);
    const n = fastElement(vm, this_bits) catch |e| return jit.errRes(vm, caller_sp, e);
    const raw = fastArgSlice(vm, args_ptr, argc) catch |e| return jit.errRes(vm, caller_sp, e);
    var buf: [128]u8 = undefined;
    const name = resolveAttrName(bind.world(vm), n, raw, &buf) catch |e| return jit.errRes(vm, caller_sp, e);
    return finishCall(ret_sp, Value.fromBool(n.hasAttr(name)));
}

pub fn jitDomTokenContains(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    setCallSp(vm, caller_sp, args_ptr, argc);
    const this_v = Value{ .bits = this_bits };
    const o = this_v.objectOrNull() orelse return jit.errRes(vm, caller_sp, bind.illegal(vm));
    if (o.host_tag != collections.tag_tokens) return jit.errRes(vm, caller_sp, bind.illegal(vm));
    const t: *collections.Tokens = @ptrCast(@alignCast(o.host));
    const tok = fastArgSlice(vm, args_ptr, argc) catch |e| return jit.errRes(vm, caller_sp, e);
    const hit = if (t.attr.len == 5 and t.attr[0] == 'c' and std.mem.eql(u8, t.attr, "class"))
        t.node.hasClass(tok)
    else
        collections.hasToken(t.node.attr(t.attr) orelse "", tok);
    return finishCall(ret_sp, Value.fromBool(hit));
}

pub fn jitDomGetElementById(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    setCallSp(vm, caller_sp, args_ptr, argc);
    const n = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const name = fastArgSlice(vm, args_ptr, argc) catch |e| return jit.errRes(vm, caller_sp, e);
    if (n.kind == .document) {
        const hit = n.doc.getElementById(name) orelse return finishCall(ret_sp, Value.null);
        if (hit.js_object) |jo| {
            const o: *Object = @ptrCast(@alignCast(jo));
            return finishCall(ret_sp, o.value());
        }
        const r = bind.wrap(vm, hit) catch |e| return jit.errRes(vm, caller_sp, e);
        return finishCall(ret_sp, r);
    }
    var at = n.first_child;
    while (at) |x| : (at = x.nextInTree(n)) {
        if (x.kind == .element) if (x.attr("id")) |v| if (std.mem.eql(u8, v, name)) {
            const r = bind.wrap(vm, x) catch |e| return jit.errRes(vm, caller_sp, e);
            return finishCall(ret_sp, r);
        };
    }
    return finishCall(ret_sp, Value.null);
}

pub fn jitReflectGet(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, _: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    setCallSp(vm, caller_sp, args_ptr, argc);
    vm.depth += 1;
    defer vm.depth -= 1;
    if ((vm.depth & 7) == 0) {
        vm.checkNativeStack() catch |e| return jit.errRes(vm, caller_sp, e);
    }
    const r = b_proxy.rGet(vm, Value.undefined, args_ptr[0..argc]) catch |e| return jit.errRes(vm, caller_sp, e);
    return finishCall(ret_sp, r);
}

pub fn jitReflectSet(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, _: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    setCallSp(vm, caller_sp, args_ptr, argc);
    vm.depth += 1;
    defer vm.depth -= 1;
    if ((vm.depth & 7) == 0) {
        vm.checkNativeStack() catch |e| return jit.errRes(vm, caller_sp, e);
    }
    const r = b_proxy.rSet(vm, Value.undefined, args_ptr[0..argc]) catch |e| return jit.errRes(vm, caller_sp, e);
    return finishCall(ret_sp, r);
}
