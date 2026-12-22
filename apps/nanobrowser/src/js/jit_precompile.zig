//! Batch JIT precompilation for cached scripts and ES modules.
//! Walks child `FuncProto`s after `script_cache.buildProtoTemplate` has moved bytecode
//! into permanent cache memory, compiling eligible reusable functions inside a single
//! `JitPool` icache-flush batch before measured execution begins.

const bc = @import("bytecode.zig");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const jit = @import("jit.zig");
const arm64 = @import("jit_arm64.zig");

const max_precompile_bc_len: usize = 262_144;

/// Batch-precompiles all eligible child `FuncProto`s under `root` into `global_jit_pool`,
/// updating both live `FuncProto` fields and persistent `jit_cache_slot` entries.
pub fn precompileTree(vm: *Vm, root: *bc.FuncProto) void {
    if (comptime !jit.enabled) return;
    jit.global_jit_pool.beginBatch();
    defer jit.global_jit_pool.endBatch();
    for (root.protos) |child| precompileNode(vm, child);
}

fn precompileNode(vm: *Vm, fp: *bc.FuncProto) void {
    for (fp.protos) |child| precompileNode(vm, child);
    if (!fp.borrowed_code) return;
    if (fp.jit_fn != null or fp.jit_disabled) return;
    if (fp.jit_cache_slot) |slot| {
        if (slot.jit_fn) |p| {
            fp.catch_map = slot.catch_map;
            fp.resume_map = slot.resume_map;
            fp.setJitFn(p);
            return;
        }
        if (slot.jit_disabled) {
            fp.jit_disabled = true;
            return;
        }
    }
    if (fp.is_once) return;
    if (fp.is_generator or fp.is_async) return;
    if (!fp.has_loop or fp.code.len == 0 or fp.code.len > 8192) return;
    if (arm64.compile(vm, fp)) |jfn| {
        fp.setJitFn(@ptrCast(jfn));
        if (fp.jit_cache_slot) |slot| {
            slot.catch_map = fp.catch_map;
            slot.resume_map = fp.resume_map;
            slot.jit_fn = @ptrCast(jfn);
        }
    } else {
        fp.jit_disabled = true;
        if (fp.jit_cache_slot) |slot| slot.jit_disabled = true;
    }
}
