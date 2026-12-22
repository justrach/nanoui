//! Thread-local stack/frame page caches and root marking for `Vm`.

const std = @import("std");
const Value = @import("value.zig").Value;
const heap = @import("heap.zig");
const Object = @import("object.zig").Object;
const frames = @import("frame.zig");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Names = vm_mod.Names;
const WellKnown = vm_mod.WellKnown;
const Protos = vm_mod.Protos;

threadlocal var cached_stacks: [2]?[]Value = .{ null, null };
threadlocal var cached_frames: [2]?[]frames.Frame = .{ null, null };

/// Whole pages straight from the OS, left untouched so they commit only when reached.
fn pages(comptime T: type, n: usize) Error![]T {
    const a = std.heap.page_allocator;
    const raw = a.rawAlloc(n * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    const p: [*]T = @ptrCast(@alignCast(raw));
    return p[0..n];
}

pub fn allocStack() Error![]Value {
    for (&cached_stacks) |*slot| {
        if (slot.*) |s| {
            slot.* = null;
            return s;
        }
    }
    return pages(Value, vm_mod.stack_slots);
}

pub fn freeStack(s: []Value) void {
    if (s.len == 0) return;
    for (&cached_stacks) |*slot| {
        if (slot.* == null) {
            slot.* = s;
            return;
        }
    }
    std.heap.page_allocator.free(s);
}

pub fn allocFrames() Error![]frames.Frame {
    for (&cached_frames) |*slot| {
        if (slot.*) |f| {
            slot.* = null;
            return f;
        }
    }
    return pages(frames.Frame, vm_mod.max_frames);
}

pub fn freeFrames(f: []frames.Frame) void {
    if (f.len == 0) return;
    for (&cached_frames) |*slot| {
        if (slot.* == null) {
            slot.* = f;
            return;
        }
    }
    std.heap.page_allocator.free(f);
}

/// Marks everything the VM itself keeps alive.
pub fn markRoots(vm: *Vm, m: *heap.Marker) void {
    m.markObj(vm.global_obj);
    m.markObj(vm.global_lex);
    m.mark(vm.exception);
    m.markStr(vm.empty);
    for (vm.char_strs) |s| m.markStr(s);
    for (vm.kw_atoms) |s| if (s) |a| m.markStr(a);
    inline for (@typeInfo(Names).@"struct".field_names) |n| m.markKey(@field(vm.k, n));
    inline for (@typeInfo(WellKnown).@"struct".field_names) |n| m.markCell(&@field(vm.sym, n).cell);
    inline for (@typeInfo(Protos).@"struct".field_names) |n| {
        const f = @field(vm.protos, n);
        if (@TypeOf(f) == *Object) {
            m.markObj(f);
        } else {
            for (f) |o| m.markObj(o);
        }
    }
    m.markCell(&vm.object_root.cell);
    m.markCell(&vm.array_root.cell);
    m.markCell(&vm.fn_root.cell);
    m.markObj(vm.function_has_instance);
    for (vm.intl_protos) |o| m.markObj(o);
    for (vm.pending_rejections.items) |o| m.markObj(o);
    m.markCell(&vm.iter_result_shape.cell);
    m.markCell(&vm.args_strict_shape.cell);
    m.markCell(&vm.args_sloppy_shape.cell);
    m.markCell(&vm.regexp_shape.cell);
    m.markCell(&vm.regexp_match_shape.cell);
    var it = vm.symbol_registry.valueIterator();
    while (it.next()) |s| m.markCell(&s.*.cell);
    var pi = vm.protected.keyIterator();
    while (pi.next()) |k| m.mark(.{ .bits = k.* });
    for (vm.jobs.items[vm.jobs_head..]) |*j| j.trace(m);
    for (vm.modules.items) |mo| m.markCell(&mo.cell);
    if (vm.roots_fn) |f| f(vm.roots_ctx, m);
}
