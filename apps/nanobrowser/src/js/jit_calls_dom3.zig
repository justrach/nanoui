//! C-ABI helpers for Wave 22 DOM setters, getters, DOM/`$`/Map/Set JIT intrinsics.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = @import("value.zig").Value;
const Frame = @import("frame.zig").Frame;
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const dom_calls = @import("jit_calls_dom.zig");
const dom2 = @import("jit_calls_dom2.zig");
const b_coll = @import("b_collections.zig");
const objmod = @import("object.zig");
const dom = @import("../dom.zig");
const page_input = @import("../page_input.zig");
const bind = @import("../web/bind.zig");
const mutate = @import("../web/mutate.zig");
const api_collections = @import("../web/api_collections.zig");
const api_element = @import("../web/api_element.zig");
const api_node = @import("../web/api_node.zig");
const api_document = @import("../web/api_document.zig");
const api_forms = @import("../web/api_forms.zig");
const api_internals = @import("../web/api_internals.zig");

const GetterFn = fn (*Vm, Value, []const Value) Error!Value;
const SetterFn = fn (*Vm, Value, []const Value) Error!Value;
const MethodFn = fn (*Vm, Value, []const Value) Error!Value;

inline fn forwardSetter(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, func: SetterFn) JitResult {
    f.pc = pc;
    vm.sp = sp;
    dom2.enterDomCall(vm) catch |e| return jit.errRes(vm, sp, e);
    defer vm.depth -= 1;
    const args: []const Value = &.{(sp - 1)[0]};
    _ = func(vm, (sp - 2)[0], args) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

inline fn forwardMethod(
    vm: *Vm,
    caller_sp: [*]Value,
    ret_sp: [*]Value,
    this_bits: u64,
    args_ptr: [*]const Value,
    argc: usize,
    comptime enter: bool,
    func: MethodFn,
) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    if (enter) {
        dom2.enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    }
    defer if (enter) {
        vm.depth -= 1;
    };
    const r = func(vm, .{ .bits = this_bits }, args_ptr[0..argc]) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}

inline fn forwardGetter(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, func: GetterFn) JitResult {
    f.pc = pc;
    vm.sp = sp;
    const r = func(vm, (sp - 1)[0], &.{}) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = 0 };
}

inline fn coerceNullEmpty(vm: *Vm, v: Value, buf: *[64]u8) Error![]const u8 {
    if (v.isNull()) return "";
    return dom2.fastValSlice(vm, v, buf);
}

fn setAttrStr(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node, attr_name: []const u8) JitResult {
    f.pc = pc;
    vm.sp = sp;
    dom2.enterDomCall(vm) catch |e| return jit.errRes(vm, sp, e);
    defer vm.depth -= 1;
    if (n.kind != .element or n.is_shadow) return jit.errRes(vm, sp, bind.illegal(vm));
    var buf: [64]u8 = undefined;
    const s = dom2.fastValSlice(vm, (sp - 1)[0], &buf) catch |e| return jit.errRes(vm, sp, e);
    mutate.setAttr(bind.world(vm), n, attr_name, s) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitDomSetId(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    return setAttrStr(vm, f, sp, pc, n, "id");
}

pub fn jitDomSetClassName(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    return setAttrStr(vm, f, sp, pc, n, "class");
}

pub fn jitDomSetTextContent(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    if (n.kind == .document or n.kind == .doctype) return .{ .bits = 0, .err = 0 };
    f.pc = pc;
    vm.sp = sp;
    dom2.enterDomCall(vm) catch |e| return jit.errRes(vm, sp, e);
    defer vm.depth -= 1;
    var buf: [64]u8 = undefined;
    const s = coerceNullEmpty(vm, (sp - 1)[0], &buf) catch |e| return jit.errRes(vm, sp, e);
    const w = bind.world(vm);
    const res = if (n.kind == .text or n.kind == .comment) mutate.setData(w, n, s) else mutate.replaceWithText(w, n, s);
    res catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitDomSetNodeValue(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    if (n.kind != .text and n.kind != .comment) return .{ .bits = 0, .err = 0 };
    return jitDomSetCharData(vm, f, sp, pc, n);
}

pub fn jitDomSetCharData(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    f.pc = pc;
    vm.sp = sp;
    dom2.enterDomCall(vm) catch |e| return jit.errRes(vm, sp, e);
    defer vm.depth -= 1;
    var buf: [64]u8 = undefined;
    const s = coerceNullEmpty(vm, (sp - 1)[0], &buf) catch |e| return jit.errRes(vm, sp, e);
    mutate.setData(bind.world(vm), n, s) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitDomSetInnerHtml(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, _: *dom.Node) callconv(.c) JitResult {
    return forwardSetter(vm, f, sp, pc, api_element.setInnerHTML);
}

pub fn jitDomSetInputValue(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, _: *dom.Node) callconv(.c) JitResult {
    return forwardSetter(vm, f, sp, pc, api_forms.setInputValue);
}

pub fn jitDomSetInputChecked(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, _: *dom.Node) callconv(.c) JitResult {
    return forwardSetter(vm, f, sp, pc, api_forms.setChecked);
}

pub fn jitDomTagName(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    f.pc = pc;
    vm.sp = sp;
    if (n.ns != .html) {
        const r = (if (n.tag.len <= 32) vm.internString(n.tag) else vm.newString(n.tag)) catch |e| return jit.errRes(vm, sp, e);
        return .{ .bits = r.bits, .err = 0 };
    }
    var buf: [128]u8 = undefined;
    const r = (if (n.tag.len <= 32)
        vm.internString(std.ascii.upperString(&buf, n.tag))
    else if (n.tag.len <= buf.len)
        vm.newString(std.ascii.upperString(&buf, n.tag))
    else
        vm.newString(n.tag)) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = 0 };
}

pub fn jitDomNodeData(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    if (n.data.len == 0) return .{ .bits = Value.fromString(vm.empty).bits, .err = 0 };
    f.pc = pc;
    vm.sp = sp;
    const r = vm.newString(n.data) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = 0 };
}

pub fn jitDomTextContent(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    if (n.kind == .document or n.kind == .doctype) return .{ .bits = Value.null.bits, .err = 0 };
    if (n.kind == .text or n.kind == .comment) return jitDomNodeData(vm, f, sp, pc, n);
    const fc = bind.firstChild(n) orelse return .{ .bits = Value.fromString(vm.empty).bits, .err = 0 };
    if (fc.next == null and fc.kind == .text) return jitDomNodeData(vm, f, sp, pc, fc);
    return forwardGetter(vm, f, sp, pc, api_node.textContent);
}

pub fn jitDomInputValue(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, _: *dom.Node) callconv(.c) JitResult {
    return forwardGetter(vm, f, sp, pc, api_forms.inputValue);
}

pub fn jitDomInputChecked(_: *Vm, _: *Frame, _: [*]Value, _: [*]const u8, n: *dom.Node) callconv(.c) JitResult {
    return .{ .bits = Value.fromBool(page_input.isChecked(n)).bits, .err = 0 };
}

pub fn jitDomTokenAdd(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_collections.tokensAdd);
}

pub fn jitDomTokenRemove(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_collections.tokensRemove);
}

pub fn jitDomTokenToggle(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_collections.tokensToggle);
}

pub fn jitDomQuerySelector(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_element.querySelector);
}

pub fn jitDomQuerySelectorAll(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_element.querySelectorAll);
}

pub fn jitDomMatches(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_element.matches);
}

pub fn jitDomClosest(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_element.closest);
}

pub fn jitDomReplaceChild(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_node.replaceChild);
}

pub fn jitDomCloneNode(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_node.cloneNode);
}

pub fn jitDomContains(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const n = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const o = (if (argc > 0) bind.asNode(args_ptr[0]) else null) orelse return dom_calls.finishCall(ret_sp, Value.false);
    var at: ?*const dom.Node = o;
    while (at) |x| : (at = x.parent) {
        if (x == n) return dom_calls.finishCall(ret_sp, Value.true);
        if (x.is_shadow) return dom_calls.finishCall(ret_sp, Value.false);
    }
    return dom_calls.finishCall(ret_sp, Value.false);
}

pub fn jitDomHasChildNodes(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const n = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, Value.fromBool(bind.firstChild(n) != null));
}

pub fn jitDomCreateComment(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_document.createComment);
}

pub fn jitDomCreateFragment(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_document.createDocumentFragment);
}

pub fn jitIntMarkTarget(_: *Vm, _: [*]Value, ret_sp: [*]Value, _: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    if (argc > 0) if (bind.asNode(args_ptr[0])) |n| {
        n.has_js_listeners = true;
    };
    return dom_calls.finishCall(ret_sp, Value.undefined);
}

pub fn jitIntPushPath(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return forwardMethod(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, true, api_internals.pushPath);
}

pub fn jitIntPopPath(vm: *Vm, _: [*]Value, ret_sp: [*]Value, _: u64, _: [*]const Value, _: usize) callconv(.c) JitResult {
    const w = bind.world(vm);
    if (w.dispatch_depth > 0) w.dispatch_depth -= 1;
    return dom_calls.finishCall(ret_sp, Value.undefined);
}

pub fn jitIntIsNode(_: *Vm, _: [*]Value, ret_sp: [*]Value, _: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return dom_calls.finishCall(ret_sp, Value.fromBool(argc > 0 and bind.asNode(args_ptr[0]) != null));
}

pub fn jitMapGet(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const d = b_coll.thisData(vm, .{ .bits = this_bits }, .map) catch |e| return jit.errRes(vm, caller_sp, e);
    const k = if (argc > 0) args_ptr[0] else Value.undefined;
    const h = b_coll.hashValue(vm, k) catch |e| return jit.errRes(vm, caller_sp, e);
    const idx = d.find(vm, k, h) orelse return dom_calls.finishCall(ret_sp, Value.undefined);
    return dom_calls.finishCall(ret_sp, d.entries.items[idx].value);
}

pub fn jitMapSet(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const d = b_coll.thisData(vm, .{ .bits = this_bits }, .map) catch |e| return jit.errRes(vm, caller_sp, e);
    const k = if (argc > 0) args_ptr[0] else Value.undefined;
    const v = if (argc > 1) args_ptr[1] else Value.undefined;
    d.put(vm, k, v) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, .{ .bits = this_bits });
}

inline fn mapOrSetHas(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize, comptime class: objmod.Class) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const d = b_coll.thisData(vm, .{ .bits = this_bits }, class) catch |e| return jit.errRes(vm, caller_sp, e);
    const k = if (argc > 0) args_ptr[0] else Value.undefined;
    const h = b_coll.hashValue(vm, k) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, Value.fromBool(d.find(vm, k, h) != null));
}

pub fn jitMapHas(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return mapOrSetHas(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, .map);
}

pub fn jitSetHas(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    return mapOrSetHas(vm, caller_sp, ret_sp, this_bits, args_ptr, argc, .set);
}

pub fn jitSetAdd(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const d = b_coll.thisData(vm, .{ .bits = this_bits }, .set) catch |e| return jit.errRes(vm, caller_sp, e);
    const k = if (argc > 0) args_ptr[0] else Value.undefined;
    d.put(vm, k, k) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, .{ .bits = this_bits });
}

pub fn jitDomGetBoundingClientRect(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    dom2.enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const r = @import("../web/api_geometry.zig").elemBoundingRect(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}
