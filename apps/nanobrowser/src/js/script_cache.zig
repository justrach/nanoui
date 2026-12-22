//! Process-wide zero-copy bytecode, atom-table, and native JIT cache for scripts and ES modules.
//!
//! Theorem 76 (`NanoUI.Speedometer3Apex.script_bytecode_template_cache_sound`):
//! Parsing (`parser.parseProgram`), lexical scope analysis (`scope.analyze`), and
//! bytecode emission (`compiler.compileProgram`) are deterministic pure functions of
//! `(source, mode)`. Deduplicating unique atoms per cached script/module into an
//! immortal `PrehashedStr` table and borrowing `cache_arena` bytes directly (`owns = false`)
//! eliminates redundant hashing, UTF-8 scanning, heap copies, and per-cell `Vm.deinit` sweeps.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Managed = std.math.big.int.Managed;
const Limb = std.math.big.Limb;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const value = @import("value.zig");
const Value = value.Value;
const PropKey = value.PropKey;
const heap = @import("heap.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const props = @import("props.zig");
const props_define = @import("props_define.zig");
const shape = @import("shape.zig");
const str = @import("string.zig");
const JSString = str.JSString;
const bc = @import("bytecode.zig");
const ast = @import("ast.zig");
const compiler = @import("compiler.zig");
const interp_object = @import("interp_object.zig");
const module = @import("module.zig");
const Module = module.Module;

const ConstTemplate = union(enum) {
    imm: u64,
    atom_idx: u32,
    non_atom_str: str.PrehashedStr,
    bigint: struct {
        positive: bool,
        limbs: []const Limb,
    },
    template_obj: struct {
        cooked: []const ?str.PrehashedStr,
        raw: []const str.PrehashedStr,
    },
};

const ICKeyTemplate = union(enum) {
    index: u32,
    atom_idx: u32,
};

const ProtoTemplate = struct {
    code: []u8,
    lines: []bc.LineEntry,
    constants: []ConstTemplate,
    ics: []ICKeyTemplate,
    protos: []ProtoTemplate,
    name_atom_idx: u32 = 0,
    name_str: str.PrehashedStr = undefined,
    name_is_atom: bool,
    src_start: u32,
    src_end: u32,
    length: u32,
    nparams: u16,
    nlocals: u32,
    max_stack: u32,
    strict: bool,
    is_arrow: bool,
    is_async: bool,
    is_generator: bool,
    has_prototype: bool,
    is_class_ctor: bool,
    is_derived: bool,
    coerce_this: bool,
    needs_home: bool,
    is_method: bool,
    needs_args: bool,
    has_loop: bool,
    is_once: bool,
    jit_cache: bc.JitCacheSlot = .{},
};

const ScriptEntry = struct {
    source: []u8,
    atoms: []str.PrehashedStr,
    main: ProtoTemplate,
};

const ExportTemplate = struct {
    exported: ?u32,
    local: ?u32,
    imported: ?u32,
    request: ?u32,
};

const ImportTemplate = struct {
    imported: ?u32,
    local: u32,
    request: u32,
};

const BindingTemplate = struct {
    name: u32,
    slot: u32,
};

const ModuleEntry = struct {
    source: []u8,
    atoms: []str.PrehashedStr,
    has_tla: bool,
    env_size: u32,
    main: ProtoTemplate,
    init: ProtoTemplate,
    requests: []u32,
    exports: []ExportTemplate,
    imports: []ImportTemplate,
    bindings: []BindingTemplate,
};

const AtomBuilder = struct {
    arena: Allocator,
    scratch: Allocator,
    list: std.ArrayList(str.PrehashedStr) = .empty,
    map: std.StringHashMapUnmanaged(u32) = .empty,

    fn deinit(b: *AtomBuilder) void {
        b.list.deinit(b.scratch);
        b.map.deinit(b.scratch);
    }

    fn add(b: *AtomBuilder, raw: []const u8) !u32 {
        if (b.map.get(raw)) |idx| return idx;
        const p = try str.prepareImmortal(b.arena, raw);
        if (b.map.get(p.bytes)) |idx| return idx;
        const idx: u32 = @intCast(b.list.items.len);
        try b.list.append(b.scratch, p);
        try b.map.put(b.scratch, p.bytes, idx);
        return idx;
    }

    fn finish(b: *AtomBuilder) ![]str.PrehashedStr {
        return b.arena.dupe(str.PrehashedStr, b.list.items);
    }
};

const max_cache_entries = 1024;

var cache_arena: ?std.heap.ArenaAllocator = null;
var script_map: std.StringHashMapUnmanaged(*ScriptEntry) = .empty;
var eval_map: std.StringHashMapUnmanaged(*ScriptEntry) = .empty;
var module_map: std.StringHashMapUnmanaged(*ModuleEntry) = .empty;

pub fn permanentAlloc() Allocator {
    return cacheAlloc();
}

fn cacheAlloc() Allocator {
    if (cache_arena == null) {
        cache_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }
    return cache_arena.?.allocator();
}

fn newBorrowedSource(vm: *Vm, borrowed_text: []u8, name: []const u8) Error!*bc.Source {
    const nm = try vm.gpa.dupe(u8, name);
    errdefer vm.gpa.free(nm);
    const s = try vm.heap.create(bc.Source, .source);
    s.* = .{
        .cell = s.cell,
        .text = borrowed_text,
        .name = nm,
        .line_starts = &.{},
        .borrowed_text = true,
    };
    return s;
}

fn instantiateAtoms(vm: *Vm, atoms: []const str.PrehashedStr) Error![]*JSString {
    if (atoms.len == 0) return &.{};
    try vm.atoms.ensureUnusedCapacity(vm.gpa, @intCast(atoms.len));
    const out = try vm.raw_gpa.alloc(*JSString, atoms.len);
    errdefer vm.raw_gpa.free(out);
    for (atoms, out) |p, *dst| {
        dst.* = try str.internImmortal(vm, p);
    }
    return out;
}

fn buildProtoTemplate(vm: *Vm, a: Allocator, ab: *AtomBuilder, p: *bc.FuncProto, out_t: *ProtoTemplate) !void {
    const code = try a.dupe(u8, p.code);
    const lines = try a.dupe(bc.LineEntry, p.lines);
    const name_bytes = try p.name.flat(vm);
    var name_atom_idx: u32 = 0;
    var name_str: str.PrehashedStr = undefined;
    if (p.name.is_atom) {
        name_atom_idx = try ab.add(name_bytes);
    } else {
        name_str = try str.prepareImmortal(a, name_bytes);
    }

    const constants = try a.alloc(ConstTemplate, p.constants.len);
    for (p.constants, constants) |v, *out| {
        if (v.heapCell() == null) {
            out.* = .{ .imm = v.bits };
        } else if (v.isString()) {
            const s = v.asString();
            const flat = try s.flat(vm);
            if (s.is_atom) {
                out.* = .{ .atom_idx = try ab.add(flat) };
            } else {
                out.* = .{ .non_atom_str = try str.prepareImmortal(a, flat) };
            }
        } else if (v.isBigInt()) {
            const c = v.asBigInt().v.toConst();
            out.* = .{ .bigint = .{
                .positive = c.positive,
                .limbs = try a.dupe(Limb, c.limbs),
            } };
        } else if (v.isObject()) {
            const cooked_obj = v.asObject();
            const raw_val = try props.get(vm, cooked_obj, vm.k.raw);
            if (!raw_val.isObject()) return error.Uncacheable;
            const raw_obj = raw_val.asObject();
            const clen = cooked_obj.elems_len;
            const rlen = raw_obj.elems_len;
            const cooked = try a.alloc(?str.PrehashedStr, clen);
            for (cooked_obj.elems[0..clen], cooked) |cv, *co| {
                co.* = if (cv.isString()) try str.prepareImmortal(a, try cv.asString().flat(vm)) else null;
            }
            const raw = try a.alloc(str.PrehashedStr, rlen);
            for (raw_obj.elems[0..rlen], raw) |rv, *ro| {
                if (!rv.isString()) return error.Uncacheable;
                ro.* = try str.prepareImmortal(a, try rv.asString().flat(vm));
            }
            out.* = .{ .template_obj = .{ .cooked = cooked, .raw = raw } };
        } else {
            return error.Uncacheable;
        }
    }

    const ics = try a.alloc(ICKeyTemplate, p.ics.len);
    for (p.ics, ics) |ic, *out| {
        if (ic.key.isIndex()) {
            out.* = .{ .index = ic.key.index() };
        } else if (ic.key.isAtom()) {
            out.* = .{ .atom_idx = try ab.add(try ic.key.atom().flat(vm)) };
        } else {
            return error.Uncacheable;
        }
    }

    const protos = try a.alloc(ProtoTemplate, p.protos.len);
    for (p.protos, protos) |child, *child_out| {
        try buildProtoTemplate(vm, a, ab, child, child_out);
    }

    const catch_copy: []bc.CatchEntry = if (p.catch_map.len > 0) try a.dupe(bc.CatchEntry, p.catch_map) else &.{};
    const resume_copy: []bc.CatchEntry = if (p.resume_map.len > 0) try a.dupe(bc.CatchEntry, p.resume_map) else &.{};
    if (!p.borrowed_code) {
        vm.gpa.free(p.code);
        vm.gpa.free(p.lines);
        if (p.catch_map.len > 0) vm.gpa.free(p.catch_map);
        if (p.resume_map.len > 0) vm.gpa.free(p.resume_map);
        p.code = code;
        p.lines = lines;
        p.catch_map = catch_copy;
        p.resume_map = resume_copy;
        p.borrowed_code = true;
    }

    out_t.* = .{
        .code = code,
        .lines = lines,
        .constants = constants,
        .ics = ics,
        .protos = protos,
        .name_atom_idx = name_atom_idx,
        .name_str = name_str,
        .name_is_atom = p.name.is_atom,
        .src_start = p.src_start,
        .src_end = p.src_end,
        .length = p.length,
        .nparams = p.nparams,
        .nlocals = p.nlocals,
        .max_stack = p.max_stack,
        .strict = p.strict,
        .is_arrow = p.is_arrow,
        .is_async = p.is_async,
        .is_generator = p.is_generator,
        .has_prototype = p.has_prototype,
        .is_class_ctor = p.is_class_ctor,
        .is_derived = p.is_derived,
        .coerce_this = p.coerce_this,
        .needs_home = p.needs_home,
        .is_method = p.is_method,
        .needs_args = p.needs_args,
        .has_loop = p.has_loop,
        .is_once = p.is_once,
        .jit_cache = .{ .jit_fn = p.jit_fn, .catch_map = catch_copy, .resume_map = resume_copy, .hot_count = p.hot_count, .jit_disabled = p.jit_disabled },
    };
    p.jit_cache_slot = &out_t.jit_cache;
}

fn instantiateProto(vm: *Vm, t: *ProtoTemplate, src: *bc.Source, atoms: []const *JSString) Error!*bc.FuncProto {
    try vm.checkNativeStack();
    const gpa = vm.gpa;

    const constants = try gpa.alloc(Value, t.constants.len);
    errdefer gpa.free(constants);
    for (t.constants, constants) |ct, *out| {
        switch (ct) {
            .imm => |bits| out.* = .{ .bits = bits },
            .atom_idx => |idx| out.* = Value.fromString(atoms[idx]),
            .non_atom_str => |pstr| out.* = Value.fromString(try str.fromImmortal(vm, pstr)),
            .bigint => |bg| {
                var m = try Managed.init(gpa);
                errdefer m.deinit();
                try m.copy(.{ .limbs = bg.limbs, .positive = bg.positive });
                const b = try vm.heap.create(heap.BigInt, .bigint);
                b.v = m;
                out.* = Value.fromBigInt(b);
            },
            .template_obj => |to| {
                const cooked = try objmod.newArray(vm, &.{});
                const raw = try objmod.newArray(vm, &.{});
                for (to.cooked, to.raw) |ck, r| {
                    try objmod.arrayPush(vm, cooked, if (ck) |s| Value.fromString(try str.fromImmortal(vm, s)) else Value.undefined);
                    try objmod.arrayPush(vm, raw, Value.fromString(try str.fromImmortal(vm, r)));
                }
                try props_define.setIntegrityFast(vm, raw, true);
                try props.addProp(vm, cooked, vm.k.raw, raw.value(), shape.PropFlags.readonly);
                try props_define.setIntegrityFast(vm, cooked, true);
                out.* = cooked.value();
            },
        }
    }

    const ics = try gpa.alloc(bc.IC, t.ics.len);
    errdefer gpa.free(ics);
    for (t.ics, ics) |kt, *out| {
        const key: PropKey = switch (kt) {
            .index => |idx| PropKey.fromIndex(idx),
            .atom_idx => |idx| atoms[idx].key,
        };
        out.* = .{ .key = key };
    }

    const protos = try gpa.alloc(*bc.FuncProto, t.protos.len);
    errdefer gpa.free(protos);
    for (t.protos, protos) |*child_t, *out| {
        out.* = try instantiateProto(vm, child_t, src, atoms);
    }

    const name = if (t.name_is_atom) atoms[t.name_atom_idx] else try str.fromImmortal(vm, t.name_str);
    const p = try vm.heap.create(bc.FuncProto, .proto);
    const cell = p.cell;
    p.* = .{
        .cell = cell,
        .code = t.code,
        .constants = constants,
        .protos = protos,
        .ics = ics,
        .lines = t.lines,
        .name = name,
        .source = src,
        .src_start = t.src_start,
        .src_end = t.src_end,
        .length = t.length,
        .nparams = t.nparams,
        .nlocals = t.nlocals,
        .max_stack = t.max_stack,
        .stack_need_bytes = (t.nlocals + t.max_stack + 64) * @sizeOf(Value),
        .strict = t.strict,
        .is_arrow = t.is_arrow,
        .is_async = t.is_async,
        .is_generator = t.is_generator,
        .has_prototype = t.has_prototype,
        .is_class_ctor = t.is_class_ctor,
        .is_derived = t.is_derived,
        .coerce_this = t.coerce_this,
        .needs_home = t.needs_home,
        .is_method = t.is_method,
        .needs_args = t.needs_args,
        .has_loop = t.has_loop,
        .is_once = t.is_once,
        .borrowed_code = true,
        .catch_map = t.jit_cache.catch_map,
        .resume_map = t.jit_cache.resume_map,
        .jit_cache_slot = &t.jit_cache,
        .hot_count = t.jit_cache.hot_count,
        .jit_disabled = t.jit_cache.jit_disabled,
    };
    p.setJitFn(t.jit_cache.jit_fn);
    return p;
}

pub fn lookupAndInstantiateScript(vm: *Vm, source: []const u8, filename: []const u8, is_eval: bool) Error!?*Object {
    const map = if (is_eval) &eval_map else &script_map;
    const entry = map.get(source) orelse return null;
    const src = try newBorrowedSource(vm, entry.source, filename);
    const atoms = try instantiateAtoms(vm, entry.atoms);
    defer if (atoms.len > 0) vm.raw_gpa.free(atoms);
    const main = try instantiateProto(vm, &entry.main, src, atoms);
    return try interp_object.makeClosure(vm, main, null);
}

pub fn recordScript(vm: *Vm, source: []const u8, filename: []const u8, main: *bc.FuncProto, is_eval: bool) void {
    const map = if (is_eval) &eval_map else &script_map;
    if (map.count() >= max_cache_entries) return;
    const a = cacheAlloc();
    const src_copy = a.dupe(u8, source) catch return;
    const entry = a.create(ScriptEntry) catch return;
    var ab = AtomBuilder{ .arena = a, .scratch = vm.raw_gpa };
    defer ab.deinit();
    buildProtoTemplate(vm, a, &ab, main, &entry.main) catch return;
    entry.atoms = ab.finish() catch return;
    entry.source = src_copy;
    if (!main.source.borrowed_text) {
        vm.gpa.free(main.source.text);
        main.source.text = src_copy;
        main.source.borrowed_text = true;
    }
    map.put(a, src_copy, entry) catch {};
    if (!is_eval and !std.mem.startsWith(u8, filename, "prelude:")) @import("jit_precompile.zig").precompileTree(vm, main);
}

fn setModuleOnProtos(p: *bc.FuncProto, m: *Module) void {
    p.module = m;
    for (p.protos) |c| setModuleOnProtos(c, m);
}

pub fn lookupAndInstantiateModule(vm: *Vm, source: []const u8, url: []const u8) Error!?*Module {
    const entry = module_map.get(source) orelse return null;
    const src = try newBorrowedSource(vm, entry.source, url);
    const atoms = try instantiateAtoms(vm, entry.atoms);
    defer if (atoms.len > 0) vm.raw_gpa.free(atoms);
    const main = try instantiateProto(vm, &entry.main, src, atoms);
    const init_p = try instantiateProto(vm, &entry.init, src, atoms);
    const gpa = vm.gpa;
    const m = try vm.heap.create(Module, .module);
    const cell = m.cell;
    m.* = .{
        .cell = cell,
        .url = try str.fromUtf8(vm, url),
        .has_tla = entry.has_tla,
        .main = main,
        .init = init_p,
    };
    m.requests = try gpa.alloc(*JSString, entry.requests.len);
    for (entry.requests, m.requests) |r, *o| o.* = atoms[r];
    m.resolved = try gpa.alloc(?*Module, entry.requests.len);
    @memset(m.resolved, null);
    m.exports = try gpa.alloc(ast.ExportEntry, entry.exports.len);
    for (entry.exports, m.exports) |e, *o| {
        o.* = .{
            .exported = if (e.exported) |idx| atoms[idx] else null,
            .local = if (e.local) |idx| atoms[idx] else null,
            .imported = if (e.imported) |idx| atoms[idx] else null,
            .request = e.request,
        };
    }
    m.imports = try gpa.alloc(module.ImportRec, entry.imports.len);
    for (entry.imports, m.imports) |i, *o| {
        o.* = .{
            .imported = if (i.imported) |idx| atoms[idx] else null,
            .local = atoms[i.local],
            .request = i.request,
        };
    }
    m.bindings = try gpa.alloc(module.Binding, entry.bindings.len);
    for (entry.bindings, m.bindings) |b, *o| {
        o.* = .{ .name = atoms[b.name], .slot = b.slot };
    }
    const env = try vm.heap.newEnv(null, entry.env_size);
    @memset(env.slots()[0..entry.env_size], Value.hole);
    m.env = env;
    setModuleOnProtos(main, m);
    setModuleOnProtos(init_p, m);
    try vm.modules.append(vm.gpa, m);
    return m;
}

pub fn recordModule(vm: *Vm, source: []const u8, prog: *const ast.Program, c: *const compiler.Compiled) void {
    if (module_map.count() >= max_cache_entries) return;
    const a = cacheAlloc();
    const src_copy = a.dupe(u8, source) catch return;
    const entry = a.create(ModuleEntry) catch return;
    var ab = AtomBuilder{ .arena = a, .scratch = vm.raw_gpa };
    defer ab.deinit();
    buildProtoTemplate(vm, a, &ab, c.main, &entry.main) catch return;
    buildProtoTemplate(vm, a, &ab, c.module_init.?, &entry.init) catch return;

    const requests = a.alloc(u32, prog.requests.len) catch return;
    for (prog.requests, requests) |r, *o| o.* = ab.add(r.flat(vm) catch return) catch return;

    const exports = a.alloc(ExportTemplate, prog.exports.len) catch return;
    for (prog.exports, exports) |e, *o| {
        o.* = .{
            .exported = if (e.exported) |s| (ab.add(s.flat(vm) catch return) catch return) else null,
            .local = if (e.local) |s| (ab.add(s.flat(vm) catch return) catch return) else null,
            .imported = if (e.imported) |s| (ab.add(s.flat(vm) catch return) catch return) else null,
            .request = e.request,
        };
    }

    const imports = a.alloc(ImportTemplate, prog.imports.len) catch return;
    for (prog.imports, imports) |i, *o| {
        o.* = .{
            .imported = if (i.imported) |s| (ab.add(s.flat(vm) catch return) catch return) else null,
            .local = ab.add(i.local.flat(vm) catch return) catch return,
            .request = i.request,
        };
    }

    const s = c.scope.?;
    const bindings = a.alloc(BindingTemplate, s.vars.items.len) catch return;
    for (s.vars.items, bindings) |v, *o| {
        o.* = .{
            .name = ab.add(v.name.flat(vm) catch return) catch return,
            .slot = v.index,
        };
    }

    entry.atoms = ab.finish() catch return;
    entry.source = src_copy;
    entry.has_tla = prog.has_tla;
    entry.env_size = c.env_size;
    entry.requests = requests;
    entry.exports = exports;
    entry.imports = imports;
    entry.bindings = bindings;
    if (!c.main.source.borrowed_text) {
        vm.gpa.free(c.main.source.text);
        c.main.source.text = src_copy;
        c.main.source.borrowed_text = true;
    }
    module_map.put(a, src_copy, entry) catch {};
    const precompile = @import("jit_precompile.zig");
    precompile.precompileTree(vm, c.main);
    if (c.module_init) |init_fp| precompile.precompileTree(vm, init_fp);
}
