//! The JS heap: the cell header, the counting allocator that enforces the hard
//! heap limit, and the precise stop-the-world mark-sweep collector. Collection
//! is only legal between tasks, with no JS or native on the stack, so natives
//! never need handle scopes and the value stack is never scanned.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const PropKey = @import("value.zig").PropKey;
const Vm = @import("vm.zig").Vm;
const str = @import("string.zig");
const JSString = str.JSString;
const Symbol = str.Symbol;
const Shape = @import("shape.zig").Shape;
const objmod = @import("object.zig");
const Object = objmod.Object;
const bc = @import("bytecode.zig");
const coroutine = @import("coroutine.zig");
const module = @import("module.zig");
const big = std.math.big.int;

pub const CellKind = enum(u8) { object, string, symbol, bigint, shape, env, accessor, proto, coroutine, module, source, aux };

pub const Cell = struct {
    next: ?*Cell = null,
    kind: CellKind,
    marked: bool = false,
    slab_only: bool = false,
};

/// Slab-only 48-byte inline auxiliary block for small object payloads (`NativeData`, `BoundData`, `ProxyData`, `IterData`).
pub const AuxCell = struct {
    cell: Cell,
    bytes: [48]u8 align(8),
};

pub inline fn auxCellOf(ptr: *const anyopaque) *AuxCell {
    return @ptrFromInt(@intFromPtr(ptr) - @offsetOf(AuxCell, "bytes"));
}

/// A scope's captured variables, heap allocated so closures and generators keep them.
pub const Env = struct {
    cell: Cell,
    parent: ?*Env,
    len: u32,

    pub inline fn slots(e: *Env) [*]Value {
        return @ptrFromInt(@intFromPtr(e) + @sizeOf(Env));
    }
    pub fn allocSize(n: usize) usize {
        return @sizeOf(Env) + n * @sizeOf(Value);
    }
};

/// A getter/setter pair; the property's slot holds this as an internal value.
pub const Accessor = struct {
    cell: Cell,
    get: Value,
    set: Value,
};

pub const BigInt = struct {
    cell: Cell,
    v: big.Managed,
};

/// std.mem.Allocator wrapper that counts live bytes and refuses to pass the limit.
pub const Counting = struct {
    gpa: Allocator,
    bytes: usize = 0,
    limit: usize = 2 * 1024 * 1024 * 1024,

    pub fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.bytes + len > self.limit) return null;
        const p = self.gpa.rawAlloc(len, a, ra) orelse return null;
        self.bytes += len;
        return p;
    }
    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and self.bytes + (new_len - mem.len) > self.limit) return false;
        if (!self.gpa.rawResize(mem, a, new_len, ra)) return false;
        self.bytes = self.bytes + new_len - mem.len;
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and self.bytes + (new_len - mem.len) > self.limit) return null;
        const p = self.gpa.rawRemap(mem, a, new_len, ra) orelse return null;
        self.bytes = self.bytes + new_len - mem.len;
        return p;
    }
    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.gpa.rawFree(mem, a, ra);
        self.bytes -= mem.len;
    }
};

/// The marker handed to the host's root callback.
pub const Marker = struct {
    vm: *Vm,
    stack: std.ArrayList(*Cell) = .empty,
    /// Live weak containers discovered during marking.
    weak: std.ArrayList(*Object) = .empty,
    /// Live function prototypes whose ICs need weak sweeping after marking.
    protos: std.ArrayList(*bc.FuncProto) = .empty,

    pub fn mark(m: *Marker, v: Value) void {
        if (v.heapCell()) |c| m.markCell(c);
    }
    pub inline fn markCell(m: *Marker, c: *Cell) void {
        if (c.marked) return;
        c.marked = true;
        m.stack.append(m.vm.raw_gpa, c) catch @panic("gc: out of memory");
    }
    pub fn markObj(m: *Marker, o: ?*Object) void {
        if (o) |p| m.markCell(&p.cell);
    }
    pub fn markStr(m: *Marker, s: ?*JSString) void {
        if (s) |p| m.markCell(&p.cell);
    }
    pub fn markKey(m: *Marker, k: PropKey) void {
        if (k.isAtom()) {
            m.markCell(&k.atom().cell);
        } else if (k.isSymbol()) {
            m.markCell(&k.symbol().cell);
        }
    }
    pub fn markValues(m: *Marker, vs: []const Value) void {
        for (vs) |v| m.mark(v);
    }

    fn drain(m: *Marker) void {
        while (m.stack.pop()) |c| trace(m, c);
    }
};

fn trace(m: *Marker, c: *Cell) void {
    switch (c.kind) {
        .object => objmod.trace(m, @fieldParentPtr("cell", c)),
        .string => {
            const s: *JSString = @fieldParentPtr("cell", c);
            if (s.left) |l| m.markCell(&l.cell);
            if (s.right) |r| m.markCell(&r.cell);
            if (s.key.isAtom()) m.markCell(&s.key.atom().cell);
        },
        .symbol => {
            const s: *Symbol = @fieldParentPtr("cell", c);
            m.markStr(s.description);
        },
        .bigint => {},
        .shape => @as(*Shape, @fieldParentPtr("cell", c)).trace(m),
        .env => {
            const e: *Env = @fieldParentPtr("cell", c);
            if (e.parent) |p| m.markCell(&p.cell);
            m.markValues(e.slots()[0..e.len]);
        },
        .accessor => {
            const a: *Accessor = @fieldParentPtr("cell", c);
            m.mark(a.get);
            m.mark(a.set);
        },
        .proto => @as(*bc.FuncProto, @fieldParentPtr("cell", c)).trace(m),
        .coroutine => @as(*coroutine.Coroutine, @fieldParentPtr("cell", c)).trace(m),
        .module => @as(*module.Module, @fieldParentPtr("cell", c)).trace(m),
        .source, .aux => {},
    }
}

fn sizeOfKind(kind: CellKind) usize {
    return switch (kind) {
        .object => @sizeOf(Object),
        .string => @sizeOf(JSString),
        .symbol => @sizeOf(Symbol),
        .bigint => @sizeOf(BigInt),
        .shape => @sizeOf(Shape),
        .env => @sizeOf(Env),
        .accessor => @sizeOf(Accessor),
        .proto => @sizeOf(bc.FuncProto),
        .coroutine => @sizeOf(coroutine.Coroutine),
        .module => @sizeOf(module.Module),
        .source => @sizeOf(bc.Source),
        .aux => @sizeOf(AuxCell),
    };
}

fn freeCell(vm: *Vm, c: *Cell, all: bool) void {
    const gpa = vm.gpa;
    switch (c.kind) {
        .object => {
            const o: *Object = @fieldParentPtr("cell", c);
            objmod.finalize(vm, o);
        },
        .string => {
            const s: *JSString = @fieldParentPtr("cell", c);
            if (!all and s.is_atom) _ = vm.atoms.remove(s.ptr[0..s.byte_len]);
            s.finalize(gpa);
        },
        .symbol => {},
        .bigint => {
            const b: *BigInt = @fieldParentPtr("cell", c);
            b.v.deinit();
        },
        .shape => {
            const s: *Shape = @fieldParentPtr("cell", c);
            if (!all) s.unlink(vm);
            s.finalize(gpa);
        },
        .env => {
            const e: *Env = @fieldParentPtr("cell", c);
            const size = Env.allocSize(e.len);
            if (e.len <= Heap.max_pooled_env) {
                vm.counting.bytes -= size;
                if (!all) {
                    c.next = vm.heap.env_free[e.len];
                    vm.heap.env_free[e.len] = c;
                }
            } else {
                const bytes: [*]align(8) u8 = @ptrCast(e);
                gpa.free(bytes[0..size]);
            }
            return;
        },
        .accessor => {},
        .proto => {
            const p: *bc.FuncProto = @fieldParentPtr("cell", c);
            p.finalize(gpa);
        },
        .coroutine => {
            const co: *coroutine.Coroutine = @fieldParentPtr("cell", c);
            co.finalize(gpa);
        },
        .module => {
            const mo: *module.Module = @fieldParentPtr("cell", c);
            mo.finalize(gpa);
        },
        .source => {
            const so: *bc.Source = @fieldParentPtr("cell", c);
            so.finalize(gpa);
        },
        .aux => {},
    }
    vm.counting.bytes -= sizeOfKind(c.kind);
    if (!all) {
        const idx = @backingInt(c.kind);
        c.next = vm.heap.free_list[idx];
        vm.heap.free_list[idx] = c;
    }
}

const slab_bytes = 64 * 1024;
const Slab = struct {
    next: ?*Slab,
    buf: [slab_bytes - @sizeOf(?*anyopaque)]u8 align(16),
};
pub const slab_buf_offset = @offsetOf(Slab, "buf");
pub const slab_buf_cap = @sizeOf(@FieldType(Slab, "buf"));

/// Theorem 64 (`NanoUI.Speedometer3Apex.slab_cell_freelist_and_inline_string_equiv`):
/// Fixed-size cells and small `Env` (`<= 8` slots) allocate from 64 KB slabs and recycle
/// via per-kind free-lists while maintaining exact `Counting.bytes` and `Counting.limit`.
pub const ExtraU16 = struct {
    str: *JSString,
    slice: []u16,
};

pub const Heap = struct {
    pub const max_pooled_env = 8;
    const num_kinds = @typeInfo(CellKind).@"enum".field_names.len;

    gpa: Allocator,
    head: ?*Cell = null,
    slab_only_head: ?*Cell = null,
    slab_only_bytes: usize = 0,
    count: usize = 0,
    slab: ?*Slab = null,
    slab_used: usize = slab_bytes,
    free_list: [num_kinds]?*Cell = @splat(null),
    env_free: [max_pooled_env + 1]?*Cell = @splat(null),
    extra_u16s: std.ArrayList(ExtraU16) = .empty,
    ext_objs: std.ArrayList(*Object) = .empty,

    pub inline fn link(h: *Heap, c: *Cell) void {
        c.next = h.head;
        h.head = c;
        h.count += 1;
    }

    pub inline fn linkSlabOnly(h: *Heap, c: *Cell, size: usize) void {
        c.slab_only = true;
        c.next = h.slab_only_head;
        h.slab_only_head = c;
        h.slab_only_bytes += size;
        h.count += 1;
    }

    inline fn allocSlabBytes(h: *Heap, counting: *Counting, size: usize) Allocator.Error![*]align(8) u8 {
        const aligned = (size + 7) & ~@as(usize, 7);
        const cap = @sizeOf(@FieldType(Slab, "buf"));
        if (h.slab == null or h.slab_used + aligned > cap) return h.allocSlabSlow(counting, size, aligned);
        const ptr: [*]align(8) u8 = @ptrCast(@alignCast(h.slab.?.buf[h.slab_used..].ptr));
        h.slab_used += aligned;
        counting.bytes += size;
        return ptr;
    }

    noinline fn allocSlabSlow(h: *Heap, counting: *Counting, size: usize, aligned: usize) Allocator.Error![*]align(8) u8 {
        const s = try counting.gpa.create(Slab);
        s.next = h.slab;
        h.slab = s;
        h.slab_used = aligned;
        counting.bytes += size;
        return @ptrCast(@alignCast(&s.buf));
    }

    /// Allocates one fixed-size cell; the first field of T must be `cell: Cell`.
    pub fn create(h: *Heap, comptime T: type, kind: CellKind) Allocator.Error!*T {
        const counting: *Counting = @ptrCast(@alignCast(h.gpa.ptr));
        if (counting.bytes + @sizeOf(T) > counting.limit) return error.OutOfMemory;
        const p: *T = if (h.free_list[@backingInt(kind)]) |c| blk: {
            h.free_list[@backingInt(kind)] = c.next;
            counting.bytes += @sizeOf(T);
            break :blk @fieldParentPtr("cell", c);
        } else @ptrCast(try h.allocSlabBytes(counting, @sizeOf(T)));
        p.cell = .{ .kind = kind };
        if (kind == .accessor or kind == .symbol) h.linkSlabOnly(&p.cell, @sizeOf(T)) else h.link(&p.cell);
        return p;
    }

    /// Allocates a fixed-size cell guaranteed to own no external `gpa` buffers.
    pub fn createSlabOnly(h: *Heap, comptime T: type, kind: CellKind) Allocator.Error!*T {
        const counting: *Counting = @ptrCast(@alignCast(h.gpa.ptr));
        if (counting.bytes + @sizeOf(T) > counting.limit) return error.OutOfMemory;
        const p: *T = if (h.free_list[@backingInt(kind)]) |c| blk: {
            h.free_list[@backingInt(kind)] = c.next;
            counting.bytes += @sizeOf(T);
            break :blk @fieldParentPtr("cell", c);
        } else @ptrCast(try h.allocSlabBytes(counting, @sizeOf(T)));
        p.cell = .{ .kind = kind };
        h.linkSlabOnly(&p.cell, @sizeOf(T));
        return p;
    }

    /// Allocates a 48-byte slab-only payload block inside an `AuxCell`.
    pub fn allocAux(h: *Heap, comptime T: type) Allocator.Error!*T {
        comptime std.debug.assert(@sizeOf(T) <= 48 and @alignOf(T) <= 8);
        const aux = try h.createSlabOnly(AuxCell, .aux);
        return @ptrCast(@alignCast(&aux.bytes));
    }

    pub fn newEnv(h: *Heap, parent: ?*Env, n: usize) Allocator.Error!*Env {
        const size = Env.allocSize(n);
        if (n <= max_pooled_env) {
            const counting: *Counting = @ptrCast(@alignCast(h.gpa.ptr));
            if (counting.bytes + size > counting.limit) return error.OutOfMemory;
            const e: *Env = if (h.env_free[n]) |c| blk: {
                h.env_free[n] = c.next;
                counting.bytes += size;
                break :blk @fieldParentPtr("cell", c);
            } else @ptrCast(try h.allocSlabBytes(counting, size));
            e.* = .{ .cell = .{ .kind = .env }, .parent = parent, .len = @intCast(n) };
            h.linkSlabOnly(&e.cell, size);
            return e;
        }
        const bytes = try h.gpa.alignedAlloc(u8, .of(Env), size);
        const e: *Env = @ptrCast(bytes.ptr);
        e.* = .{ .cell = .{ .kind = .env }, .parent = parent, .len = @intCast(n) };
        h.link(&e.cell);
        return e;
    }

    pub fn newAccessor(h: *Heap, get: Value, set: Value) Allocator.Error!*Accessor {
        const a = try h.create(Accessor, .accessor);
        a.get = get;
        a.set = set;
        return a;
    }
};

/// The full stop-the-world collection. Only legal between tasks.
pub fn collect(vm: *Vm) void {
    var m = Marker{ .vm = vm };
    defer m.stack.deinit(vm.raw_gpa);
    defer m.weak.deinit(vm.raw_gpa);
    defer m.protos.deinit(vm.raw_gpa);
    vm.markRoots(&m);
    m.drain();
    // Ephemerons: a WeakMap value is live only if its key is; iterate to a fixed point.
    var again = true;
    while (again) {
        again = false;
        var i: usize = 0;
        while (i < m.weak.items.len) : (i += 1) {
            if (objmod.traceWeak(&m, m.weak.items[i])) again = true;
        }
        m.drain();
    }
    for (m.weak.items) |o| objmod.sweepWeak(vm, o);
    for (m.protos.items) |p| p.sweepICs();
    vm.clearMegaIC();
    var w: usize = 0;
    for (vm.heap.extra_u16s.items) |e| {
        if (e.str.cell.marked) {
            vm.heap.extra_u16s.items[w] = e;
            w += 1;
        } else {
            vm.gpa.free(e.slice);
        }
    }
    vm.heap.extra_u16s.items.len = w;
    var wo: usize = 0;
    for (vm.heap.ext_objs.items) |o| {
        if (o.cell.marked) {
            vm.heap.ext_objs.items[wo] = o;
            wo += 1;
        } else {
            objmod.finalize(vm, o);
        }
    }
    vm.heap.ext_objs.items.len = wo;
    sweep(vm, false);
    sweepSlabOnly(vm);
    vm.counting.limit = vm.heap_limit;
}

fn sweep(vm: *Vm, all: bool) void {
    var link: *?*Cell = &vm.heap.head;
    while (link.*) |c| {
        if (c.marked and !all) {
            c.marked = false;
            link = &c.next;
        } else {
            link.* = c.next;
            vm.heap.count -= 1;
            freeCell(vm, c, all);
        }
    }
}

fn sweepAll(vm: *Vm) void {
    var cur = vm.heap.head;
    vm.heap.head = null;
    vm.heap.count = 0;
    while (cur) |c| {
        const next = c.next;
        freeCell(vm, c, true);
        cur = next;
    }
}

fn sweepSlabOnly(vm: *Vm) void {
    var link: *?*Cell = &vm.heap.slab_only_head;
    while (link.*) |c| {
        if (c.marked) {
            c.marked = false;
            link = &c.next;
        } else {
            link.* = c.next;
            vm.heap.count -= 1;
            switch (c.kind) {
                .string => {
                    const s: *JSString = @fieldParentPtr("cell", c);
                    if (s.is_atom) _ = vm.atoms.remove(s.ptr[0..s.byte_len]);
                    const sz = @sizeOf(JSString);
                    vm.counting.bytes -= sz;
                    vm.heap.slab_only_bytes -= sz;
                    const idx = @backingInt(CellKind.string);
                    c.next = vm.heap.free_list[idx];
                    vm.heap.free_list[idx] = c;
                },
                .env => {
                    const e: *Env = @fieldParentPtr("cell", c);
                    const sz = Env.allocSize(e.len);
                    vm.counting.bytes -= sz;
                    vm.heap.slab_only_bytes -= sz;
                    c.next = vm.heap.env_free[e.len];
                    vm.heap.env_free[e.len] = c;
                },
                else => {
                    if (c.kind == .object) if (vm.host_finalizer) |hf| {
                        const o: *Object = @fieldParentPtr("cell", c);
                        if (!o.flags.has_ext_alloc and o.host != null and o.class != .closure) hf(o);
                    };
                    const sz = sizeOfKind(c.kind);
                    vm.counting.bytes -= sz;
                    vm.heap.slab_only_bytes -= sz;
                    const idx = @backingInt(c.kind);
                    c.next = vm.heap.free_list[idx];
                    vm.heap.free_list[idx] = c;
                },
            }
        }
    }
}

/// Frees every cell; used by vm.deinit(). Slab-only cells own no external buffers,
/// so dropping all slabs reclaims them in O(1) without walking `slab_only_head`.
pub fn freeAll(vm: *Vm) void {
    for (vm.heap.extra_u16s.items) |e| vm.gpa.free(e.slice);
    vm.heap.extra_u16s.deinit(vm.raw_gpa);
    for (vm.heap.ext_objs.items) |o| objmod.finalize(vm, o);
    vm.heap.ext_objs.deinit(vm.raw_gpa);
    if (vm.host_finalizer) |hf| {
        var cur = vm.heap.slab_only_head;
        while (cur) |c| : (cur = c.next) {
            if (c.kind == .object) {
                const o: *Object = @fieldParentPtr("cell", c);
                if (!o.flags.has_ext_alloc and o.host != null and o.class != .closure) hf(o);
            }
        }
    }
    vm.counting.bytes -= vm.heap.slab_only_bytes;
    vm.heap.slab_only_bytes = 0;
    vm.heap.slab_only_head = null;
    sweepAll(vm);
    var s = vm.heap.slab;
    while (s) |cur| {
        s = cur.next;
        vm.raw_gpa.destroy(cur);
    }
    vm.heap.slab = null;
    vm.heap.slab_used = slab_bytes;
}
