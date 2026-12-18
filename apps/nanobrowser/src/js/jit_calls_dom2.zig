//! Additional C-ABI helpers for DOM mutation/creation JIT intrinsics.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = @import("value.zig").Value;
const conv = @import("conv.zig");
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const dom_calls = @import("jit_calls_dom.zig");
const bind = @import("../web/bind.zig");
const mutate = @import("../web/mutate.zig");
const custom = @import("../web/custom.zig");
const api_document = @import("../web/api_document.zig");
const api_node = @import("../web/api_node.zig");

pub inline fn enterDomCall(vm: *Vm) Error!void {
    vm.depth += 1;
    if ((vm.depth & 7) == 0) try vm.checkNativeStack();
}

pub inline fn fastValSlice(vm: *Vm, v: Value, buf: *[64]u8) Error![]const u8 {
    if (v.isString()) return v.asString().flat(vm);
    if (v.isInt()) return std.fmt.bufPrint(buf, "{d}", .{v.asInt()}) catch unreachable;
    if (v.isNumber()) return conv.formatNumber(v.asNumber(), buf);
    if (v.isBool()) return if (v.asBool()) "true" else "false";
    if (v.isUndefined()) return "undefined";
    if (v.isNull()) return "null";
    return vm.toStringSlice(v);
}

pub fn jitDomSetAttr(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const n = dom_calls.fastElement(vm, this_bits) catch |e| return jit.errRes(vm, caller_sp, e);
    if (argc < 2) return jit.errRes(vm, caller_sp, vm.throwError(.TypeError, "setAttribute: 2 arguments required"));
    const w = bind.world(vm);
    var nbuf0: [64]u8 = undefined;
    const raw = fastValSlice(vm, args_ptr[0], &nbuf0) catch |e| return jit.errRes(vm, caller_sp, e);
    if (raw.len == 0 or std.mem.indexOfAny(u8, raw, " \t\r\n\x0c/>=") != null) {
        return jit.errRes(vm, caller_sp, bind.throwDom(vm, "InvalidCharacterError", "'setAttribute': the name is not a valid attribute name."));
    }
    var abuf: [128]u8 = undefined;
    var name = dom_calls.resolveAttrName(w, n, raw, &abuf) catch |e| return jit.errRes(vm, caller_sp, e);
    // Keep non-string object coercions alive if coercing the value triggers GC.
    if (!args_ptr[0].isString() and !args_ptr[1].isString() and name.ptr != &abuf and name.ptr != &nbuf0) {
        if (name.len <= abuf.len) {
            @memcpy(abuf[0..name.len], name);
            name = abuf[0..name.len];
        } else {
            name = n.doc.arena.dupe(u8, name) catch |e| return jit.errRes(vm, caller_sp, e);
        }
    }
    var vbuf: [64]u8 = undefined;
    const val = fastValSlice(vm, args_ptr[1], &vbuf) catch |e| return jit.errRes(vm, caller_sp, e);
    mutate.setAttr(w, n, name, val) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, Value.undefined);
}

pub fn jitDomRemoveAttr(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const n = dom_calls.fastElement(vm, this_bits) catch |e| return jit.errRes(vm, caller_sp, e);
    const w = bind.world(vm);
    var nbuf: [64]u8 = undefined;
    const raw = if (argc > 0) (fastValSlice(vm, args_ptr[0], &nbuf) catch |e| return jit.errRes(vm, caller_sp, e)) else "undefined";
    var abuf: [128]u8 = undefined;
    const name = dom_calls.resolveAttrName(w, n, raw, &abuf) catch |e| return jit.errRes(vm, caller_sp, e);
    mutate.removeAttr(w, n, name) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, Value.undefined);
}

pub fn jitDomCreateElement(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const doc_node = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const d = doc_node.doc;
    const w = bind.world(vm);
    var tbuf: [64]u8 = undefined;
    const name = if (argc > 0) (fastValSlice(vm, args_ptr[0], &tbuf) catch |e| return jit.errRes(vm, caller_sp, e)) else "undefined";
    if (!api_document.validName(name)) {
        return jit.errRes(vm, caller_sp, bind.throwDom(vm, "InvalidCharacterError", "The tag name provided is not a valid name."));
    }
    const n = d.createElement(name) catch |e| return jit.errRes(vm, caller_sp, e);
    if (custom.isCustomName(n.tag)) {
        custom.created(w, n) catch |e| return jit.errRes(vm, caller_sp, e);
    }
    const r = bind.wrap(vm, n) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}

pub fn jitDomCreateElementNS(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const doc_node = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const d = doc_node.doc;
    const w = bind.world(vm);
    var ubuf: [64]u8 = undefined;
    const uri = if (argc == 0) "undefined" else if (args_ptr[0].isNull()) "" else (fastValSlice(vm, args_ptr[0], &ubuf) catch |e| return jit.errRes(vm, caller_sp, e));
    const ns = api_document.nsFrom(uri);
    var nbuf: [64]u8 = undefined;
    const name = if (argc > 1) (fastValSlice(vm, args_ptr[1], &nbuf) catch |e| return jit.errRes(vm, caller_sp, e)) else "undefined";
    if (!api_document.validName(name)) {
        return jit.errRes(vm, caller_sp, bind.throwDom(vm, "InvalidCharacterError", "The qualified name provided is not a valid name."));
    }
    const local = if (std.mem.indexOfScalar(u8, name, ':')) |idx| name[idx + 1 ..] else name;
    const n = d.createElementNs(local, ns) catch |e| return jit.errRes(vm, caller_sp, e);
    if (ns == .html and custom.isCustomName(n.tag)) {
        custom.created(w, n) catch |e| return jit.errRes(vm, caller_sp, e);
    }
    const r = bind.wrap(vm, n) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}

pub fn jitDomCreateTextNode(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const doc_node = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    var tbuf: [64]u8 = undefined;
    const text = if (argc > 0) (fastValSlice(vm, args_ptr[0], &tbuf) catch |e| return jit.errRes(vm, caller_sp, e)) else "undefined";
    const n = doc_node.doc.createText(text) catch |e| return jit.errRes(vm, caller_sp, e);
    const r = bind.wrap(vm, n) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}

pub fn jitDomAppendChild(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const p = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const c = bind.nodeArg(vm, args_ptr[0..argc], 0, "appendChild") catch |e| return jit.errRes(vm, caller_sp, e);
    api_node.checkInsert(vm, p, c, null) catch |e| return jit.errRes(vm, caller_sp, e);
    mutate.insert(bind.world(vm), p, c, null) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, args_ptr[0]);
}

pub fn jitDomInsertBefore(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const p = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const c = bind.nodeArg(vm, args_ptr[0..argc], 0, "insertBefore") catch |e| return jit.errRes(vm, caller_sp, e);
    const ref = if (argc > 1) bind.asNode(args_ptr[1]) else null;
    api_node.checkInsert(vm, p, c, ref) catch |e| return jit.errRes(vm, caller_sp, e);
    const at = if (ref == c) c.next else ref;
    mutate.insert(bind.world(vm), p, c, at) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, args_ptr[0]);
}

pub fn jitDomRemoveChild(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const p = bind.thisNode(vm, .{ .bits = this_bits }) catch |e| return jit.errRes(vm, caller_sp, e);
    const c = bind.nodeArg(vm, args_ptr[0..argc], 0, "removeChild") catch |e| return jit.errRes(vm, caller_sp, e);
    if (c.parent != p) {
        return jit.errRes(vm, caller_sp, bind.throwDom(vm, "NotFoundError", "The node to be removed is not a child of this node."));
    }
    mutate.remove(bind.world(vm), p, c) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, args_ptr[0]);
}

pub fn jitObjHasOwnProp(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    const tv = Value{ .bits = this_bits };
    if (tv.isObject() and argc > 0 and args_ptr[0].isString()) {
        const o = tv.asObject();
        const ks = args_ptr[0].asString();
        if (!o.flags.exotic and !o.flags.lazy_fn and o.class != .string) {
            const pk = (@import("string.zig").findExistingKey(vm, ks) catch |e| return jit.errRes(vm, caller_sp, e)) orelse
                return dom_calls.finishCall(ret_sp, Value.false);
            if (pk.isIndex()) {
                const idx = pk.index();
                if (idx < o.elems_len and !o.elems[idx].isHole()) return dom_calls.finishCall(ret_sp, Value.true);
                if (!o.flags.has_sparse) return dom_calls.finishCall(ret_sp, Value.false);
                return dom_calls.finishCall(ret_sp, Value.fromBool(o.shape.find(pk) != null));
            }
            if (o.class == .array and pk.eql(vm.k.length)) return dom_calls.finishCall(ret_sp, Value.true);
            if (!o.shape.is_dict) {
                if (vm.megaLookup(o.shape, pk.bits)) |me| {
                    return dom_calls.finishCall(ret_sp, Value.fromBool(me.holder == null and me.slot != @import("bytecode.zig").IC.missing_slot));
                }
                if (o.shape.find(pk)) |slot| {
                    if (!o.shape.flagsAt(slot).accessor) {
                        vm.megaWrite(o.shape, pk.bits, .{
                            .shape = o.shape,
                            .key_bits = pk.bits,
                            .holder = null,
                            .holder_shape = null,
                            .slot = slot,
                            .epoch = @intFromBool(o.shape.flagsAt(slot).writable),
                        });
                    }
                    return dom_calls.finishCall(ret_sp, Value.true);
                }
                return dom_calls.finishCall(ret_sp, Value.false);
            }
            return dom_calls.finishCall(ret_sp, Value.fromBool(o.shape.find(pk) != null));
        }
    }
    const r = @import("b_object.zig").hasOwnProperty(vm, tv, args_ptr[0..argc]) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}

pub fn jitRegExpTest(vm: *Vm, caller_sp: [*]Value, ret_sp: [*]Value, this_bits: u64, args_ptr: [*]const Value, argc: usize) callconv(.c) JitResult {
    dom_calls.setCallSp(vm, caller_sp, args_ptr, argc);
    enterDomCall(vm) catch |e| return jit.errRes(vm, caller_sp, e);
    defer vm.depth -= 1;
    const tv = Value{ .bits = this_bits };
    const re = @import("b_regexp.zig");
    if (tv.isObject() and argc > 0 and args_ptr[0].isString()) {
        const o = tv.asObject();
        if (re.hasBuiltinExec(vm, o)) {
            const ok = re.builtinTest(vm, o, args_ptr[0].asString()) catch |e| return jit.errRes(vm, caller_sp, e);
            return dom_calls.finishCall(ret_sp, Value.fromBool(ok));
        }
    }
    const r = re.testFn(vm, tv, args_ptr[0..argc]) catch |e| return jit.errRes(vm, caller_sp, e);
    return dom_calls.finishCall(ret_sp, r);
}
