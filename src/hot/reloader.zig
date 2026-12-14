//! Generations of the program's code: the program as it started, then each
//! object linked into it since. The newest generation's functions are the
//! ones to call; `remap` finds them by name.
const std = @import("std");
const object = @import("object.zig");
const host_mod = @import("host.zig");
const linker = @import("link.zig");
const fresh = @import("fresh.zig");
const atoms_mod = @import("atoms.zig");
const mem = @import("mem.zig");

pub const Host = host_mod.Host;
pub const Image = linker.Image;
pub const Diag = linker.Diag;

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;

pub const Reloader = struct {
    gpa: std.mem.Allocator,
    host: Host,
    /// Oldest first. Never unloaded: their code may be running, and what
    /// they made may still be pointed at.
    images: std.ArrayList(*Image) = .empty,
    /// The last object given to the linker, by its bytes: the same file
    /// again is nothing new, whether it linked or not. One that did not is
    /// never tried twice: its tables are the history by then, and read
    /// against themselves none of its relocations would be applied.
    last: u64 = 0,
    /// That object's relocation tables: one a compiler keeps up to date is
    /// read against them (`fresh.zig`).
    history: fresh.History = .{},
    diag: Diag = .{},
    /// Every function and constant of the newest object, by identity
    /// (`atoms.zig`): what it was and where it is now.
    known: std.AutoHashMapUnmanaged(u64, Known) = .empty,
    /// The newest object's functions by name, and where each is now. Of
    /// several of one name (an object a compiler keeps up to date lists its
    /// earlier versions too), the last in its symbol table.
    funcs: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    /// The newest object's errors, by name, in the order of their numbers.
    errors: std.ArrayList(u64) = .empty,

    /// Where a function or constant is, and what it was when put there.
    pub const Known = struct {
        hash: u64,
        /// Its copy, in image `image`.
        addr: usize,
        image: u32,
        /// Its island in that image (`Image.island`).
        island: u32 = atoms_mod.none,
        /// The generation whose object had it last.
        gen: u32,
        code: bool,
        /// The bytes its copy has: a constant needs at least as many as its
        /// newest atom.
        room: u64 = std.math.maxInt(u64),
    };

    pub fn init(gpa: std.mem.Allocator) !Reloader {
        return .{ .gpa = gpa, .host = try .program(gpa) };
    }

    pub const Outcome = enum {
        /// New code is linked: `remap` gives its functions.
        loaded,
        /// The file is what was linked last, or what failed to link last.
        unchanged,
    };

    /// Links the object at `path`: what differs from the code the program
    /// runs now. A file that is not (yet) a whole object is
    /// `error.NotReady`: a compiler may still be writing it. On
    /// `error.HotLink`, `r.diag.message()` says what the object needs that
    /// the program cannot give.
    pub fn load(r: *Reloader, path: [*:0]const u8) !Outcome {
        // Read whole, not mapped: the file may be written again while its
        // code runs, and a mapping would change under the link.
        const bytes = readFile(path) orelse return error.NotReady;
        defer mem.far.free(bytes);
        const obj = object.Object.parse(bytes) catch return error.NotReady;
        const hash = atoms_mod.hashBytes(bytes);
        if (hash == r.last) return .unchanged;
        r.diag = .{};
        r.last = hash;
        // Far from the program, and back to the system after: a load reads
        // a lot once.
        var arena_state: std.heap.ArenaAllocator = .init(mem.far);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const linked = r.linkChanges(arena, obj);
        // Linked or not, the next object goes on from this one's tables:
        // on pages of their own, as they are large and replaced every load.
        r.history.remember(mem.far, obj) catch {};
        const done = try linked;
        errdefer done.placed.image.destroy();
        try r.images.append(r.gpa, done.placed.image);
        r.commit(arena, obj, &done.atoms, done.sel, done.placed) catch |e| {
            _ = r.images.pop();
            return e;
        };
        return .loaded;
    }

    const Linked = struct { atoms: atoms_mod.Atoms, sel: linker.Selection, placed: linker.Placed };

    fn linkChanges(r: *Reloader, arena: std.mem.Allocator, obj: object.Object) !Linked {
        const atoms = try atoms_mod.Atoms.split(arena, obj, &r.history);
        const sel = try r.select(arena, obj, &atoms);
        const near = if (r.images.items.len == 0) r.host.hi else r.images.items[r.images.items.len - 1].end();
        const placed = try linker.link(r.gpa, arena, &r.host, obj, &atoms, sel, .{ .near = near, .earlier = r.images.items }, &r.diag);
        return .{ .atoms = atoms, .sel = sel, .placed = placed };
    }

    /// Takes the object at `path` as the code the program already runs:
    /// only a change to it is loaded.
    pub fn prime(r: *Reloader, path: [*:0]const u8) void {
        const bytes = readFile(path) orelse return;
        defer mem.far.free(bytes);
        r.last = atoms_mod.hashBytes(bytes);
        if (object.Object.parse(bytes)) |obj| r.history.remember(mem.far, obj) catch {} else |_| {}
    }

    /// How many objects have been linked since the program started.
    pub fn generation(r: *const Reloader) usize {
        return r.images.items.len;
    }

    /// Whether the copy `k` has room for `size` bytes: a constant's atom may
    /// be longer in a newer object by zeros (the room an object gives it
    /// varies), and what reads it reads the same if the bytes after the
    /// copy are zeros of other constants. Taken as its room from then on.
    fn roomy(r: *const Reloader, k: *Known, size: u64) bool {
        if (k.room >= size) return true;
        const img = r.images.items[k.image];
        const end = k.addr + size;
        if (end > img.constants_end) return false;
        const after: [*]const u8 = @ptrFromInt(k.addr + k.room);
        for (after[0 .. end - k.addr - k.room]) |b| if (b != 0) return false;
        k.room = size;
        return true;
    }

    /// Where atom `a` is, when a copy of it as it is now is loaded: by its
    /// identity, or else by its name (a version of several of one name was
    /// known by its name when it was the only one).
    fn unchanged(r: *Reloader, obj: object.Object, a: *const atoms_mod.Atom) !?usize {
        const gen = r.generation();
        if (r.known.getPtr(a.key)) |k| {
            if (k.hash == a.hash and k.gen == gen and r.roomy(k, a.size)) return k.addr;
        }
        if (!a.anonymous or a.sym == atoms_mod.none) return null;
        const name = obj.symbolName(obj.symbols[a.sym]);
        if (atoms_mod.madeUp(name)) return null;
        const k = r.known.getPtr(nameKey(name)) orelse return null;
        if (k.hash != a.hash or k.gen != gen or !r.roomy(k, a.size)) return null;
        const copy = k.*;
        try r.known.put(r.gpa, a.key, copy);
        return copy.addr;
    }

    /// Which atoms of `obj` to load: those that changed, and those whose
    /// copy now cannot reach the new ones. A function in an earlier image
    /// is sent on to its new version (`commit`), so what calls it need not
    /// change; a constant cannot be, so what refers to it is loaded too.
    /// Every other atom the loaded ones refer to stays where it is.
    ///
    /// The first load is all of the object: the program is a compilation of
    /// its own, which numbers Zig's errors its own way, so the new code
    /// never calls the program's. Nor an image's from an object of another
    /// compilation (`errors`).
    fn select(r: *Reloader, arena: std.mem.Allocator, obj: object.Object, atoms: *const atoms_mod.Atoms) !linker.Selection {
        const n = atoms.list.len;
        const wanted = try arena.alloc(bool, n);
        @memset(wanted, false);
        const current = try arena.alloc(usize, n);
        @memset(current, 0);
        const refs = try atoms.referrers(arena, obj);
        const errors = try errorNames(arena, obj, atoms);
        const whole = r.images.items.len == 0 or !std.mem.startsWith(u64, errors, r.errors.items);
        const sel: linker.Selection = .{ .load = wanted, .current = current, .whole = whole };
        if (whole) {
            r.diag.whole = true;
            r.diag.renumbered = r.images.items.len != 0;
        }
        var work: std.ArrayList(u32) = .empty;
        for (atoms.list, 0..) |*a, i| {
            if (!a.loadable() or !a.live) continue;
            if (!whole) if (try r.unchanged(obj, a)) |addr| {
                current[i] = addr;
                continue;
            };
            wanted[i] = true;
            try work.append(arena, @intCast(i));
        }
        // What refers to a changed constant is loaded too.
        var at: usize = 0;
        if (!whole) while (at < work.items.len) : (at += 1) {
            const x = work.items[at];
            // Only a constant that changed: a new one has no copy anything
            // refers to, one loaded again for room leaves the old copy right
            // for what uses it, and a function's copy is sent on.
            const k = r.known.get(atoms.list[x].key) orelse continue;
            if (k.code or atoms.list[x].kind == .code or k.hash == atoms.list[x].hash) continue;
            for (refs.of(x)) |ref| {
                if (wanted[ref] or !atoms.list[ref].loadable()) continue;
                wanted[ref] = true;
                try work.append(arena, ref);
            }
        };
        // Whatever the loaded atoms refer to is where it was, or loaded.
        at = 0;
        while (at < work.items.len) : (at += 1) {
            const a = &atoms.list[work.items[at]];
            for (atoms.relocsOf(a)) |rel| {
                const t = atoms.target(obj, a, rel) orelse continue;
                if (wanted[t.atom] or current[t.atom] != 0 or !atoms.list[t.atom].loadable()) continue;
                if (!whole) if (try r.unchanged(obj, &atoms.list[t.atom])) |addr| {
                    current[t.atom] = addr;
                    continue;
                };
                wanted[t.atom] = true;
                try work.append(arena, t.atom);
            }
        }
        for (wanted, current) |l, c| {
            if (!l and c != 0) r.diag.reused += 1;
        }
        return sel;
    }

    /// Takes what `link` placed as where each atom is now, and sends the
    /// earlier copies of every function loaded again on to the new one.
    fn commit(r: *Reloader, arena: std.mem.Allocator, obj: object.Object, atoms: *const atoms_mod.Atoms, sel: linker.Selection, placed: linker.Placed) !void {
        const gen: u32 = @intCast(r.generation());
        const index: u32 = gen - 1;
        try r.known.ensureUnusedCapacity(r.gpa, @intCast(atoms.list.len));
        r.errors.clearRetainingCapacity();
        try r.errors.appendSlice(r.gpa, try errorNames(arena, obj, atoms));
        mem.writable(true);
        defer mem.writable(false);
        for (atoms.list, sel.load, placed.atom_addr, placed.island_of) |*a, l, addr, island| {
            if (!a.loadable()) continue;
            if (!l) {
                // Where it was, if it is anywhere: not one nothing refers to.
                if (addr != 0) if (r.known.getPtr(a.key)) |k| {
                    k.gen = gen;
                };
                continue;
            }
            const entry = r.known.getOrPutAssumeCapacity(a.key);
            // Constants known by what they hold may be several of one key
            // (zeros, mostly): the copy with the most room serves them all.
            if (entry.found_existing and a.anonymous and a.kind == .constant and entry.value_ptr.hash == a.hash and entry.value_ptr.room >= a.size) {
                entry.value_ptr.gen = gen;
                continue;
            }
            if (entry.found_existing) {
                const old = entry.value_ptr.*;
                // Not code of another compilation's: it numbers errors otherwise.
                if (!sel.whole and a.kind == .code and old.code and old.addr != addr) {
                    if (linker.forward(r.images.items[old.image], old.island, old.addr, addr)) {
                        r.diag.patched += 1;
                    } else |_| {}
                }
            }
            entry.value_ptr.* = .{ .hash = a.hash, .addr = addr, .image = index, .island = island, .gen = gen, .code = a.kind == .code, .room = if (a.kind == .code) std.math.maxInt(u64) else a.size };
        }
        // Functions by name: the last symbol of each name is the newest version.
        r.funcs.clearRetainingCapacity();
        try r.funcs.ensureTotalCapacity(r.gpa, @intCast(atoms.list.len));
        for (obj.symbols, 0..) |n, i| {
            const a = atoms.of_sym[i];
            if (a == atoms_mod.none or atoms.list[a].kind != .code) continue;
            const addr = placed.atom_addr[a];
            if (addr != 0) r.funcs.putAssumeCapacity(nameKey(obj.symbolName(n)), addr);
        }
    }

    /// The newest version of the function at `addr`, which may be the
    /// program's own or an earlier generation's. Null when nothing newer
    /// has that name (it was renamed or removed), or `addr` is no function's.
    pub fn remap(r: *const Reloader, addr: usize) ?usize {
        if (r.images.items.len == 0) return null;
        for (r.host.symbolsAt(addr)) |sym| {
            if (r.funcs.get(nameKey(sym.name))) |a| return if (a == addr) null else a;
        }
        for (r.images.items) |img| {
            const name = img.nameOf(addr) orelse continue;
            const found = r.funcs.get(nameKey(name)) orelse return null;
            return if (found == addr) null else found;
        }
        return null;
    }

    /// Whether the function at `addr` is one an earlier object brought and
    /// the newest has none of its name: it was renamed or removed since.
    pub fn orphaned(r: *const Reloader, addr: usize) bool {
        if (r.images.items.len < 2) return false;
        for (r.images.items) |img| {
            const name = img.nameOf(addr) orelse continue;
            return !r.funcs.contains(nameKey(name));
        }
        return false;
    }
};

/// The names of the object's errors in the order of their numbers, by
/// fingerprint: the table Zig keeps for `@errorName`, empty when there is
/// none. An object whose list starts with the one before it numbers the
/// errors they share alike: the same compilation, kept up to date.
fn errorNames(arena: std.mem.Allocator, obj: object.Object, atoms: *const atoms_mod.Atoms) ![]u64 {
    var names: std.ArrayList(u64) = .empty;
    // The newest, of several: an object kept up to date lists earlier ones.
    var table: ?*const atoms_mod.Atom = null;
    for (atoms.list) |*a| {
        if (a.kind != .constant or !a.live) continue;
        if (!std.mem.endsWith(u8, atoms.name(obj, a), "__zig_error_name_table")) continue;
        if (table == null or a.sym > table.?.sym) table = a;
    }
    if (table) |a| {
        const Entry = struct { offset: u32, name: u64 };
        var entries: std.ArrayList(Entry) = .empty;
        for (atoms.relocsOf(a)) |rel| {
            const t = atoms.target(obj, a, rel) orelse continue;
            try entries.append(arena, .{ .offset = rel.offset, .name = atoms.list[t.atom].hash +% t.delta });
        }
        std.mem.sort(Entry, entries.items, {}, struct {
            fn less(_: void, x: Entry, y: Entry) bool {
                return x.offset < y.offset;
            }
        }.less);
        for (entries.items) |e| try names.append(arena, e.name);
    }
    return names.items;
}

fn nameKey(name: []const u8) u64 {
    return atoms_mod.nameHash(1, name);
}

/// The whole file: an object can be hundreds of megabytes.
fn readFile(path: [*:0]const u8) ?[]u8 {
    const fd = open(path, 0);
    if (fd < 0) return null;
    defer _ = close(fd);
    const size = lseek(fd, 0, 2);
    if (size <= 0 or lseek(fd, 0, 0) != 0) return null;
    const bytes = mem.far.alloc(u8, @intCast(size)) catch return null;
    var done: usize = 0;
    while (done < bytes.len) {
        const n = read(fd, bytes.ptr + done, bytes.len - done);
        if (n <= 0) break;
        done += @intCast(n);
    }
    // Shorter or longer than it was: still being written.
    var one: [1]u8 = undefined;
    if (done != bytes.len or read(fd, &one, 1) != 0) {
        mem.far.free(bytes);
        return null;
    }
    return bytes;
}
