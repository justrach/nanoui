//! Hot reloading: an edit to the app's code shows in the running app, which
//! keeps its windows and its state. macOS on Apple silicon.
//!
//! The app's code is compiled again as an object file (`b.addObject` of the
//! program's own root module, installed where `--nanoui-hot=PATH` or
//! `NANOUI_HOT` says). Each time that file changes it is linked into the
//! running program (`hot/link.zig`): its functions are new, its variables
//! are the program's own, by name. Every window's view is then pointed at
//! its newest version and drawn again, and as a view is built from the top
//! on every frame, everything it calls is the new code.
//!
//! The first reload loads the whole object; each one after it only the
//! functions and constants that changed, and the copy of a changed function
//! loaded before is sent on to the new one.
//!
//! What it cannot do: change a type that values already alive have (a field
//! added to the state: restart), or add a thread-local variable. A function
//! pointer the app stored before the first reload still runs the program's
//! code, which stays as it is; `remap` gives its newest version.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui/ui.zig");
const rt = @import("rt.zig");

/// Whether this build can reload (elsewhere the flag is accepted and ignored).
pub const supported = builtin.os.tag == .macos and builtin.cpu.arch == .aarch64;

const core = if (supported) @import("hot/reloader.zig") else struct {};
const objc = if (supported) @import("objc.zig") else struct {};
const App = if (supported) @import("app.zig").App else opaque {};

/// The linker itself, for tests.
pub const Reloader = if (supported) core.Reloader else void;

const State = struct {
    gpa: std.mem.Allocator,
    reloader: core.Reloader,
    app: ?*App,
    path: [:0]u8,
    /// Views outside a window (a `ui.Tester`'s), re-pointed too.
    views: std.ArrayList(*ui.View) = .empty,
    /// The object file and its directory, watched.
    file: ?Source = null,
    dir: ?Source = null,
    /// The directory is not there (a first build makes it, or it was
    /// deleted): `dir` is the nearest one above it that is, until it appears.
    above: bool = false,
    /// Counts changes: a load waits until the file has been quiet a moment.
    seq: usize = 0,
};

var state: ?*State = null;

/// Watches the object at `path` and reloads from it whenever it changes.
/// `App.create` calls this for `--nanoui-hot=PATH` and `NANOUI_HOT`.
pub fn start(app: anytype, path: []const u8) void {
    if (!supported) return;
    if (rt.enabled) {
        const Ext = struct {
            extern fn nanoui_rt_hot_start(app: *anyopaque, path: [*]const u8, len: usize) callconv(.c) void;
        };
        return Ext.nanoui_rt_hot_start(@ptrCast(app), path.ptr, path.len);
    }
    startImpl(app, path) catch |e| std.debug.print("nanoui: hot reloading is off: {s}\n", .{@errorName(e)});
}

pub fn startImpl(app: ?*App, path: []const u8) !void {
    if (!supported) return;
    if (state) |s| {
        // The app before this one is gone (`detachImpl`): the same object,
        // still watched, is this app's now.
        if (s.app != null or !std.mem.eql(u8, s.path, path)) return error.AlreadyStarted;
        s.app = app;
        return;
    }
    const gpa = std.heap.c_allocator;
    const s = try gpa.create(State);
    errdefer gpa.destroy(s);
    s.* = .{ .gpa = gpa, .reloader = try .init(gpa), .app = app, .path = try gpa.dupeSentinel(u8, path, 0) };
    state = s;
    watch(s);
    // An object newer than the program is an edit made since it was built.
    if (newerThanProgram(s.path)) attempt(s) else s.reloader.prime(s.path);
    std.debug.print("nanoui: hot reloading from {s}\n", .{s.path});
}

/// The app is about to be freed (`App.destroy`): reloads go on, since code
/// already loaded stays and a tester's views may still follow it, but none
/// touches the app's windows again. The watch and what it has queued keep
/// the state, which is never freed.
pub fn detachImpl(app: *App) void {
    if (!supported) return;
    const s = state orelse return;
    if (s.app == app) s.app = null;
}

/// Ends the watch, for a test: what was loaded stays, and so does the
/// state, which a change already on its way may still be handed.
pub fn stopImpl() void {
    if (!supported) return;
    const s = state orelse return;
    drop(&s.file);
    drop(&s.dir);
    s.seq += 1;
    state = null;
}

/// How many times new code has been loaded since the app started.
pub fn generation() usize {
    if (!supported) return 0;
    if (rt.enabled) {
        const Ext = struct {
            extern fn nanoui_rt_hot_generation() callconv(.c) usize;
        };
        return Ext.nanoui_rt_hot_generation();
    }
    return generationImpl();
}

pub fn generationImpl() usize {
    if (!supported) return 0;
    return if (state) |s| s.reloader.generation() else 0;
}

/// Whether an object is being watched.
pub fn activeImpl() bool {
    return supported and state != null;
}

/// The newest version of `f`, a pointer to a function: `f` itself when
/// nothing newer is loaded. For pointers kept across a reload (a callback
/// in the app's state); what a view calls directly needs none of this.
pub fn remap(f: anytype) @TypeOf(f) {
    if (!supported) return f;
    const addr = remapAddress(@intFromPtr(f));
    return if (addr == 0) f else @ptrFromInt(addr);
}

fn remapAddress(addr: usize) usize {
    if (rt.enabled) {
        const Ext = struct {
            extern fn nanoui_rt_hot_remap(addr: usize) callconv(.c) usize;
        };
        return Ext.nanoui_rt_hot_remap(addr);
    }
    return remapImpl(addr);
}

pub fn remapImpl(addr: usize) usize {
    if (!supported) return 0;
    const s = state orelse return 0;
    return s.reloader.remap(addr) orelse 0;
}

/// `view` on the newest code: a window made after a reload, by code from
/// before it, starts there.
pub fn newest(view: ui.View) ui.View {
    var v = view;
    if (supported) if (state) |s| if (s.reloader.generation() > 0) {
        _ = point(s, &v);
    };
    return v;
}

/// Has a view that no window holds (a `ui.Tester`'s) follow reloads.
pub fn track(view: *ui.View) void {
    if (!supported) return;
    const s = state orelse return;
    s.views.append(s.gpa, view) catch {};
    // Loaded before the view was made: it is still the program's first.
    if (s.reloader.generation() > 0) _ = point(s, view);
}

pub fn untrack(view: *ui.View) void {
    if (!supported) return;
    const s = state orelse return;
    for (s.views.items, 0..) |v, i| if (v == view) {
        _ = s.views.swapRemove(i);
        return;
    };
}

/// Looks at the object now rather than when it next changes: true when new
/// code was loaded. For tests and for a build that tells the app itself.
pub fn reloadNow() bool {
    if (!supported or rt.enabled) return false;
    const s = state orelse return false;
    const before = s.reloader.generation();
    attempt(s);
    return s.reloader.generation() != before;
}

const Pointed = enum {
    /// On the newest code now.
    new,
    /// Where it was: already the newest, or not the object's code (nanoui's
    /// own views in a linked runtime, a function without a name).
    kept,
    /// On code an earlier reload brought, whose name the newest has not.
    orphan,
};

/// Points a view at the newest version of what it builds.
fn point(s: *State, view: *ui.View) Pointed {
    if (view.after_frame) |f| {
        if (s.reloader.remap(@intFromPtr(f))) |a| view.after_frame = @ptrFromInt(a);
    }
    // A view written out by hand has no target: `build` is the function itself.
    const at = if (view.target) |target| @intFromPtr(target) else @intFromPtr(view.build);
    const a = s.reloader.remap(at) orelse return if (s.reloader.orphaned(at)) .orphan else .kept;
    if (view.target != null) view.target = @ptrFromInt(a);
    // The function takes the state's own pointer type where `build` has
    // `*anyopaque`: the same register.
    view.build = @ptrFromInt(a);
    return .new;
}

fn attempt(s: *State) void {
    const clock = @import("ui/clock.zig");
    const began = clock.now();
    const outcome = s.reloader.load(s.path) catch |e| switch (e) {
        // Half written: its last write brings us back.
        error.NotReady => return,
        error.HotLink => return std.debug.print("nanoui: hot reload failed: {s}\n", .{s.reloader.diag.message()}),
        else => return std.debug.print("nanoui: hot reload failed: {s}\n", .{@errorName(e)}),
    };
    if (outcome == .unchanged) return;
    var count: [3]usize = @splat(0);
    if (s.app) |app| for (app.windows.items) |w| {
        const surface = w.surface orelse continue;
        count[@backingInt(point(s, &surface.view))] += 1;
        surface.requestFrame();
    };
    for (s.views.items) |v| count[@backingInt(point(s, v))] += 1;
    const views = count[@backingInt(Pointed.new)];
    const stale = count[@backingInt(Pointed.orphan)];
    const d = &s.reloader.diag;
    std.debug.print("nanoui: hot reload {d} in {d:.0} ms: {d} views re-pointed", .{ s.reloader.generation(), (clock.now() - began) * 1000, views });
    const mb = @as(f64, @floatFromInt(d.code_bytes + d.constant_bytes)) / (1 << 20);
    if (d.whole) {
        std.debug.print(", all of its code loaded ({d:.1} MB)", .{mb});
        if (d.renumbered) std.debug.print(" as the object is another compilation's (a restarted build?)", .{});
    } else {
        std.debug.print(", {d} functions and constants loaded ({d:.2} MB), {d} earlier copies sent on to them", .{ d.atoms, mb, d.patched });
    }
    if (stale != 0) std.debug.print(", {d} left on old code (no function of that name now)", .{stale});
    if (d.fresh != 0) std.debug.print(", {d} new variables", .{d.fresh});
    if (d.inexact) std.debug.print(", relocations of earlier builds told apart by guess ({d} left out: restart the build that writes the object if this misbehaves)", .{d.stale});
    if (d.resized != 0) std.debug.print(", {d} variables may have changed type ({s}): restart if so", .{ d.resized, d.firstResized() });
    std.debug.print("\n", .{});
}

// The object's file and its directory, by libdispatch: a compiler writes
// the file in place, or writes another and renames it over this one.
const Source = struct { source: *anyopaque, watched: *Watched };

/// What a source's handlers are given. The descriptor is closed only once
/// the source is done with it (`closed`): closed any sooner, its number
/// goes to the next file opened, and the old source's end takes the new
/// source's events with it.
const Watched = struct { state: *State, fd: c_int };

extern "c" var _dispatch_source_type_vnode: opaque {};
extern "c" fn dispatch_source_create(kind: *anyopaque, handle: usize, mask: usize, queue: *anyopaque) ?*anyopaque;
extern "c" fn dispatch_set_context(obj: *anyopaque, ctx: ?*anyopaque) void;
extern "c" fn dispatch_source_set_event_handler_f(src: *anyopaque, handler: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_source_set_registration_handler_f(src: *anyopaque, handler: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_source_set_cancel_handler_f(src: *anyopaque, handler: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_resume(obj: *anyopaque) void;
extern "c" fn dispatch_source_cancel(src: *anyopaque) void;
extern "c" fn dispatch_release(obj: *anyopaque) void;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn stat(path: [*:0]const u8, buf: *[144]u8) c_int;
extern "c" fn fstat(fd: c_int, buf: *[144]u8) c_int;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, len: *u32) c_int;

/// `O_EVTONLY`: to be told of changes, without keeping the file from being replaced.
const event_only = 0x8000;
/// Deleted, written, extended, attributes, renamed.
const vnode_events = 0x1 | 0x2 | 0x4 | 0x8 | 0x20;

fn watch(s: *State) void {
    watchDir(s);
    s.file = source(s, s.path, fileChanged);
}

/// Watches the object's directory, or while there is none the nearest
/// directory above it that exists: what makes the rest shows there.
fn watchDir(s: *State) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // A directory found may be gone before it is opened (a folder being
    // deleted, file by file): then from the names again, further up.
    for (0..8) |_| {
        const pick = nearest(s, &buf) orelse return;
        s.dir = source(s, pick.path, dirChanged) orelse continue;
        s.above = pick.above;
        return;
    }
}

const Nearest = struct { path: [*:0]const u8, above: bool };

/// The object's directory, or the nearest above it that there is.
fn nearest(s: *const State, buf: *[std.fs.max_path_bytes]u8) ?Nearest {
    const own = std.fs.path.dirname(s.path) orelse ".";
    var dir = own;
    while (dir.len < buf.len) {
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = 0;
        if (named(@ptrCast(buf)) != null) return .{ .path = @ptrCast(buf), .above = dir.len != own.len };
        dir = std.fs.path.dirname(dir) orelse if (std.fs.path.isAbsolute(dir) or std.mem.eql(u8, dir, ".")) return null else ".";
    }
    return null;
}

/// Which file or directory it is: its device and its number there.
const Identity = struct { dev: i32, ino: u64 };

fn identity(st: *const [144]u8) Identity {
    // `st_dev` and `st_ino`, in macOS's 64-bit `struct stat`.
    return .{ .dev = std.mem.readInt(i32, st[0..4], .little), .ino = std.mem.readInt(u64, st[8..16], .little) };
}

/// What `path` names now, if anything.
fn named(path: [*:0]const u8) ?Identity {
    var st: [144]u8 = undefined;
    return if (stat(path, &st) == 0) identity(&st) else null;
}

/// What a watch is on.
fn held(src: ?Source) ?Identity {
    const it = src orelse return null;
    var st: [144]u8 = undefined;
    return if (fstat(it.watched.fd, &st) == 0) identity(&st) else null;
}

/// Whether the watches are on what the object's path names now.
fn holds(s: *const State) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const pick = nearest(s, &buf);
    const dir: ?Identity = if (pick) |p| named(p.path) else null;
    return std.meta.eql(dir, held(s.dir)) and (pick == null or pick.?.above == s.above) and std.meta.eql(named(s.path), held(s.file));
}

fn source(s: *State, path: [*:0]const u8, handler: *const fn (?*anyopaque) callconv(.c) void) ?Source {
    const fd = open(path, event_only);
    if (fd < 0) return null;
    const watched = s.gpa.create(Watched) catch {
        _ = close(fd);
        return null;
    };
    watched.* = .{ .state = s, .fd = fd };
    const src = dispatch_source_create(@ptrCast(&_dispatch_source_type_vnode), @intCast(fd), vnode_events, @ptrCast(objc.mainQueue())) orelse {
        _ = close(fd);
        s.gpa.destroy(watched);
        return null;
    };
    dispatch_set_context(src, watched);
    dispatch_source_set_event_handler_f(src, handler);
    dispatch_source_set_registration_handler_f(src, registered);
    dispatch_source_set_cancel_handler_f(src, closed);
    dispatch_resume(src);
    return .{ .source = src, .watched = watched };
}

/// A watch is in place a moment after it is asked for, and what happens to
/// its file or directory before that is never told (a folder deleted right
/// after its file: the watch would be on a directory that is gone, for
/// good). So once it is in place the names are looked at again.
fn registered(ctx: ?*anyopaque) callconv(.c) void {
    const watched: *Watched = @ptrCast(@alignCast(ctx.?));
    const s = watched.state;
    const current = (s.dir != null and s.dir.?.watched == watched) or (s.file != null and s.file.?.watched == watched);
    if (!current) return;
    if (!holds(s)) {
        drop(&s.dir);
        drop(&s.file);
        watch(s);
    }
    // What the file holds may be newer than what was last read, too.
    schedule(s);
}

/// Ends a watch. Its descriptor is closed when the source lets go of it.
fn drop(src: *?Source) void {
    const it = src.* orelse return;
    dispatch_source_cancel(it.source);
    dispatch_release(it.source);
    src.* = null;
}

/// A cancelled source has let go: no handler of it runs after this.
fn closed(ctx: ?*anyopaque) callconv(.c) void {
    const watched: *Watched = @ptrCast(@alignCast(ctx.?));
    _ = close(watched.fd);
    watched.state.gpa.destroy(watched);
}

fn fileChanged(ctx: ?*anyopaque) callconv(.c) void {
    const watched: *Watched = @ptrCast(@alignCast(ctx.?));
    schedule(watched.state);
}

/// Something in the directory came, went or was renamed: the file may be
/// another one now.
fn dirChanged(ctx: ?*anyopaque) callconv(.c) void {
    const watched: *Watched = @ptrCast(@alignCast(ctx.?));
    const s = watched.state;
    // The watch is on a directory, not on its name: one on the way to the
    // object's may be there now, or the one watched may be gone (a build
    // folder deleted, to be made again). Either way, from its name again.
    drop(&s.dir);
    watchDir(s);
    drop(&s.file);
    s.file = source(s, s.path, fileChanged);
    schedule(s);
}

/// A load once the file has been quiet for a moment: a compiler writes it
/// in many pieces.
fn schedule(s: *State) void {
    s.seq += 1;
    objc.dispatchAfter(150 * std.time.ns_per_ms, @ptrFromInt(s.seq), quiet);
}

fn quiet(ctx: ?*anyopaque) callconv(.c) void {
    const s = state orelse return;
    // Changed again since: that change's own wait is still to come.
    if (@intFromPtr(ctx) != s.seq) return;
    attempt(s);
}

/// Whether the file at `path` was written after the program's own.
fn newerThanProgram(path: [*:0]const u8) bool {
    var exe: [std.fs.max_path_bytes]u8 = undefined;
    var len: u32 = exe.len;
    if (_NSGetExecutablePath(&exe, &len) != 0) return false;
    const a = modified(path) orelse return false;
    const b = modified(@ptrCast(&exe)) orelse return true;
    return a > b;
}

/// A file's time of last change, in nanoseconds.
fn modified(path: [*:0]const u8) ?i128 {
    var st: [144]u8 = undefined;
    if (stat(path, &st) != 0) return null;
    // `st_mtimespec`, in macOS's 64-bit `struct stat`.
    const sec = std.mem.readInt(i64, st[48..56], .little);
    const nsec = std.mem.readInt(i64, st[56..64], .little);
    return @as(i128, sec) * std.time.ns_per_s + nsec;
}

test "an object whose directory comes later is still watched" {
    if (!supported) return error.SkipZigTest;
    const c = struct {
        extern "c" fn getpid() c_int;
        extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
        extern "c" fn rmdir(path: [*:0]const u8) c_int;
        extern "c" fn unlink(path: [*:0]const u8) c_int;
    };
    var names: [4][96]u8 = undefined;
    const root = try testPath(&names[0], "/tmp/nanoui-hot-{d}", .{c.getpid()});
    const out = try testPath(&names[1], "{s}/out", .{root});
    const dir = try testPath(&names[2], "{s}/hot", .{out});
    const file = try testPath(&names[3], "{s}/app.o", .{dir});
    try std.testing.expectEqual(0, c.mkdir(root, 0o755));
    defer _ = c.rmdir(root);
    try startImpl(null, file);
    defer stopImpl();
    const s = state.?;
    // Neither `out` nor `out/hot` is there: the watch is on what is.
    try std.testing.expect(s.dir != null and s.above and s.file == null);

    const platform = @import("platform.zig");
    var never: std.atomic.Value(bool) = .init(false);
    try std.testing.expectEqual(0, c.mkdir(out, 0o755));
    defer _ = c.rmdir(out);
    platform.runUntil(0.1, &never);
    try std.testing.expect(s.above);
    try std.testing.expectEqual(0, c.mkdir(dir, 0o755));
    defer _ = c.rmdir(dir);
    platform.runUntil(0.1, &never);
    try std.testing.expect(s.dir != null and !s.above and s.file == null);
    // The file itself, which is not an object: watched, and nothing loaded.
    const fd = open(file, 0x0200 | 0x1, @as(c_uint, 0o644));
    try std.testing.expect(fd >= 0);
    _ = close(fd);
    defer _ = c.unlink(file);
    platform.runUntil(0.4, &never);
    try std.testing.expect(s.file != null);
    try std.testing.expectEqual(0, s.reloader.generation());

    // The folder deleted while the app runs, then made again: the watch
    // steps back up, and comes down to the new one.
    _ = c.unlink(file);
    try std.testing.expectEqual(0, c.rmdir(dir));
    platform.runUntil(0.1, &never);
    try std.testing.expect(s.dir != null and s.above and s.file == null);
    try std.testing.expectEqual(0, c.mkdir(dir, 0o755));
    platform.runUntil(0.1, &never);
    try std.testing.expect(s.dir != null and !s.above);
    const again = open(file, 0x0200 | 0x1, @as(c_uint, 0o644));
    try std.testing.expect(again >= 0);
    _ = close(again);
    platform.runUntil(0.1, &never);
    try std.testing.expect(s.file != null);
}

fn testPath(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]const u8 {
    const text = try std.fmt.bufPrint(buf, fmt ++ "\x00", args);
    return text[0 .. text.len - 1 :0];
}

test "a folder deleted and made again while its watch is being moved" {
    if (!supported) return error.SkipZigTest;
    const c = struct {
        extern "c" fn getpid() c_int;
        extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
        extern "c" fn rmdir(path: [*:0]const u8) c_int;
        extern "c" fn unlink(path: [*:0]const u8) c_int;
        extern "c" fn usleep(us: c_uint) c_int;
        /// What a build or `rm -r` does, from another thread: the second
        /// step lands while the first is being answered.
        const Job = struct {
            dir: [*:0]const u8,
            file: [*:0]const u8,
            make: bool,
            gap: c_uint,
            fn run(j: *const @This()) void {
                _ = usleep(2000);
                if (j.make) _ = mkdir(j.dir, 0o755) else _ = unlink(j.file);
                if (j.gap != 0) _ = usleep(j.gap);
                if (j.make) _ = close(open(j.file, 0x0200 | 0x1, @as(c_uint, 0o644))) else _ = rmdir(j.dir);
            }
        };
    };
    var names: [4][96]u8 = undefined;
    const root = try testPath(&names[0], "/tmp/nanoui-hot-moved-{d}", .{c.getpid()});
    const out = try testPath(&names[1], "{s}/out", .{root});
    const dir = try testPath(&names[2], "{s}/hot", .{out});
    const file = try testPath(&names[3], "{s}/app.o", .{dir});
    try std.testing.expectEqual(0, c.mkdir(root, 0o755));
    defer _ = c.rmdir(root);
    try std.testing.expectEqual(0, c.mkdir(out, 0o755));
    defer _ = c.rmdir(out);
    defer _ = c.rmdir(dir);
    defer _ = c.unlink(file);
    try startImpl(null, file);
    defer stopImpl();
    const s = state.?;
    const platform = @import("platform.zig");
    const clock = @import("ui/clock.zig");
    var never: std.atomic.Value(bool) = .init(false);
    for (0..60) |i| {
        const job: c.Job = .{ .dir = dir, .file = file, .make = i % 2 == 0, .gap = @intCast(((i / 2) * 53) % 400) };
        const thread = try std.Thread.spawn(.{}, c.Job.run, .{&job});
        // Until the watches are on what is there now: never, if one was lost.
        const end = clock.now() + 5;
        var settled = false;
        while (!settled and clock.now() < end) {
            platform.runUntil(0.01, &never);
            const there = named(file) != null;
            settled = there == job.make and holds(s) and s.dir != null and s.above != there and (s.file != null) == there;
        }
        thread.join();
        try std.testing.expect(settled);
    }
}
