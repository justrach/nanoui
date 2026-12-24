//! Precompiled runtime library (`libnanoui-rt.a`).
//!
//! Built once as a static library linked to the `nanoui` module, so editing an
//! app's view (`src/app.zig`) does not re-analyze or re-codegen the windowing
//! backend, GPU renderer, text shaper, layout/paint passes, or hash maps.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui.zig");
const ui = nanoui.ui;
const types = @import("ui/types.zig");
const Content = @import("ui/content.zig").Content;
const hooks = @import("ui/context_hooks.zig");

pub const desktop = builtin.os.tag == .macos;
pub const enabled = desktop and !@import("build_options").in_rt and !builtin.is_test;

/// The `Io` for nanoui's own work with an app's files, given the app's
/// (`App.io`). The runtime library needs one of its own: errors are numbered
/// apart in the app and here, so what the app's `Io` returns is another
/// error in this copy, and std's own code, which switches on them, goes
/// astray (`Dir.deleteTree` left the folder it was to delete).
pub fn ownIo(app_io: std.Io) std.Io {
    if (comptime desktop and @import("build_options").in_rt) return std.Io.Threaded.global_single_threaded.io();
    return app_io;
}

comptime {
    if (desktop and @import("build_options").in_rt) {
        @export(&nanoui_rt_panic, .{ .name = "nanoui_rt_panic" });
        @export(&nanoui_rt_app_create, .{ .name = "nanoui_rt_app_create" });
        @export(&nanoui_rt_gpa, .{ .name = "nanoui_rt_gpa" });
        @export(&nanoui_rt_gpa_deinit, .{ .name = "nanoui_rt_gpa_deinit" });
        @export(&nanoui_rt_app_destroy, .{ .name = "nanoui_rt_app_destroy" });
        @export(&nanoui_rt_app_new_window, .{ .name = "nanoui_rt_app_new_window" });
        @export(&nanoui_rt_app_run, .{ .name = "nanoui_rt_app_run" });
        @export(&nanoui_rt_ctx_open, .{ .name = "nanoui_rt_ctx_open" });
        @export(&nanoui_rt_ctx_end, .{ .name = "nanoui_rt_ctx_end" });
        @export(&nanoui_rt_ctx_leaf, .{ .name = "nanoui_rt_ctx_leaf" });
        @export(&nanoui_rt_ctx_interact, .{ .name = "nanoui_rt_ctx_interact" });
        @export(&nanoui_rt_ctx_animate, .{ .name = "nanoui_rt_ctx_animate" });
        @export(&nanoui_rt_ctx_alloc, .{ .name = "nanoui_rt_ctx_alloc" });
        @export(&nanoui_rt_ctx_print_i64, .{ .name = "nanoui_rt_ctx_print_i64" });
        @export(&nanoui_rt_widget_button, .{ .name = "nanoui_rt_widget_button" });
        @export(&nanoui_rt_tester_init, .{ .name = "nanoui_rt_tester_init" });
        @export(&nanoui_rt_tester_deinit, .{ .name = "nanoui_rt_tester_deinit" });
        @export(&nanoui_rt_tester_frame, .{ .name = "nanoui_rt_tester_frame" });
        @export(&nanoui_rt_set_font_smoothing, .{ .name = "nanoui_rt_set_font_smoothing" });
        @export(&nanoui_rt_set_inline_predictions, .{ .name = "nanoui_rt_set_inline_predictions" });
        @export(&nanoui_rt_suspend_menu_key_equivalents, .{ .name = "nanoui_rt_suspend_menu_key_equivalents" });
        @export(&nanoui_rt_register_icons, .{ .name = "nanoui_rt_register_icons" });
    }
}

const safe_mode = builtin.mode == .debug or builtin.mode == .safe;
var safe_alloc: std.heap.SafeAllocator = undefined;

/// What `nanoui.Init` leaves for `App.create` to make. A macOS app makes it
/// in its own copy, not the runtime library's: the app uses `App.io`, and
/// has to know its errors (`ownIo`).
const minimal = struct {
    var arena: std.heap.ArenaAllocator = undefined;
    var threaded: std.Io.Threaded = undefined;
    var environ_map: std.process.Environ.Map = undefined;
    /// `deinit` once an app holds these. A pointer, so that an app which
    /// never asked for them isn't compiled with them.
    var end: ?*const fn () void = null;

    fn deinit() void {
        environ_map.deinit();
        threaded.deinit();
        arena.deinit();
        gpaDeinit();
    }
};

pub fn createFromMinimal(min: std.process.Init.Minimal, options: nanoui.AppOptions) !*nanoui.App {
    // One app at a time: a second would take these from the first.
    // (`App.destroy` gives them back on macOS only.)
    if (comptime desktop) if (minimal.end != null) return error.AppExists;
    const gpa = gpaInit();
    errdefer gpaDeinit();
    minimal.arena = .init(std.heap.page_allocator);
    errdefer minimal.arena.deinit();
    minimal.threaded = .init(gpa, .{
        .argv0 = .init(min.args),
        .environ = min.environ,
    });
    errdefer minimal.threaded.deinit();
    minimal.environ_map = try std.process.Environ.createMap(min.environ, gpa);
    errdefer minimal.environ_map.deinit();
    const app = try nanoui.App.create(std.process.Init{
        .minimal = min,
        .arena = &minimal.arena,
        .gpa = gpa,
        .io = minimal.threaded.io(),
        .environ_map = &minimal.environ_map,
        .preopens = try std.process.Preopens.init(minimal.arena.allocator()),
    }, options);
    minimal.end = &minimal.deinit;
    return app;
}

/// Frees what `createFromMinimal` made, if it did. After the app.
pub fn endMinimal() void {
    const end = minimal.end orelse return;
    minimal.end = null;
    end();
}

/// The allocator that comes with `nanoui.Init`: libc's in release builds.
/// Elsewhere it finds leaks and misuse, and a macOS app has the runtime
/// library's, whose reports have stack traces (`nanoui.std_options` leaves
/// those out of the app).
fn gpaInit() std.mem.Allocator {
    if (comptime !safe_mode) return std.heap.c_allocator;
    if (comptime enabled) {
        const Ext = struct {
            extern fn nanoui_rt_gpa(out: *std.mem.Allocator) callconv(.c) void;
        };
        var gpa: std.mem.Allocator = undefined;
        Ext.nanoui_rt_gpa(&gpa);
        return gpa;
    }
    safe_alloc = .init(std.heap.page_allocator, .{});
    return safe_alloc.allocator();
}

fn gpaDeinit() void {
    if (comptime !safe_mode) return;
    if (comptime enabled) {
        const Ext = struct {
            extern fn nanoui_rt_gpa_deinit() callconv(.c) void;
        };
        return Ext.nanoui_rt_gpa_deinit();
    }
    _ = safe_alloc.deinit();
}

fn nanoui_rt_gpa(out: *std.mem.Allocator) callconv(.c) void {
    out.* = gpaInit();
}

fn nanoui_rt_gpa_deinit() callconv(.c) void {
    gpaDeinit();
}

fn nanoui_rt_panic(ptr: [*]const u8, len: usize, addr: usize, has_addr: u8) callconv(.c) noreturn {
    std.debug.defaultPanic(ptr[0..len], if (has_addr != 0) addr else null);
}

// The app's settings that live in globals: this library's copy of each is
// its own, so the app's setter forwards here as well (`ui.setFontSmoothing`,
// `ui.setInlinePredictions`, `ui.suspendMenuKeyEquivalents`,
// `ui.registerIcons`).
fn nanoui_rt_set_font_smoothing(on: u8) callconv(.c) void {
    ui.setFontSmoothing(on != 0);
}

fn nanoui_rt_set_inline_predictions(on: u8) callconv(.c) void {
    ui.setInlinePredictions(on != 0);
}

fn nanoui_rt_suspend_menu_key_equivalents(on: u8) callconv(.c) void {
    ui.suspendMenuKeyEquivalents(on != 0);
}

fn nanoui_rt_register_icons(set: *const []const ui.IconSource, opts: *const ui.IconSetOptions) callconv(.c) void {
    ui.registerIcons(set.*, opts.*);
}

fn installSignalHandlers(options: nanoui.AppOptions) void {
    if (options.runtime_segfault_handler and std.debug.default_enable_segfault_handler)
        std.debug.attachSegfaultHandler();
}

fn nanoui_rt_app_create(init_ptr: *const std.process.Init, opts_ptr: *const nanoui.AppOptions, out: **nanoui.App) callconv(.c) u8 {
    installSignalHandlers(opts_ptr.*);
    out.* = nanoui.App.createImpl(init_ptr.*, opts_ptr.*) catch return 1;
    return 0;
}

fn nanoui_rt_app_destroy(app: *nanoui.App) callconv(.c) void {
    app.destroyImpl();
}

fn nanoui_rt_app_new_window(app: *nanoui.App, opts_ptr: *const nanoui.WindowOptions, out: **nanoui.Window) callconv(.c) u8 {
    out.* = app.newWindowImpl(opts_ptr.*) catch return 1;
    return 0;
}

fn nanoui_rt_app_run(app: *nanoui.App) callconv(.c) u8 {
    app.runImpl() catch return 1;
    return 0;
}

fn nanoui_rt_ctx_open(c: *ui.Context, style_ptr: *const types.Style, key_ptr: ?[*]const u8, key_len: usize) callconv(.c) u32 {
    const k: ?[]const u8 = if (key_ptr) |p| p[0..key_len] else null;
    return c.openImpl(style_ptr.*, k);
}

fn nanoui_rt_ctx_end(c: *ui.Context) callconv(.c) void {
    c.endImpl();
}

fn nanoui_rt_ctx_leaf(c: *ui.Context, style_ptr: *const types.Style, content_ptr: *const Content, key_ptr: ?[*]const u8, key_len: usize) callconv(.c) u32 {
    const k: ?[]const u8 = if (key_ptr) |p| p[0..key_len] else null;
    return c.leafImpl(style_ptr.*, content_ptr.*, k);
}

fn nanoui_rt_ctx_interact(c: *ui.Context, index: u32, opts_ptr: *const hooks.InteractOptions, out: *ui.Interaction) callconv(.c) void {
    out.* = hooks.interactImpl(c, index, opts_ptr.*);
}

fn nanoui_rt_ctx_animate(c: *ui.Context, id: u64, salt: u32, target: f32, speed: f32) callconv(.c) f32 {
    return hooks.animateImpl(c, id, salt, target, speed);
}

fn nanoui_rt_ctx_alloc(c: *ui.Context, out: *std.mem.Allocator) callconv(.c) void {
    out.* = c.arena.allocator();
}

fn nanoui_rt_ctx_print_i64(c: *ui.Context, val: i64, out_ptr: *[*]const u8, out_len: *usize) callconv(.c) void {
    const s = std.fmt.allocPrint(c.arena.allocator(), "{d}", .{val}) catch "…";
    out_ptr.* = s.ptr;
    out_len.* = s.len;
}

fn nanoui_rt_widget_button(c: *ui.Context, lbl_ptr: [*]const u8, lbl_len: usize, opts_ptr: *const ui.ButtonOptions, out: *ui.Interaction) callconv(.c) void {
    out.* = @import("ui/widgets.zig").buttonImpl(c, lbl_ptr[0..lbl_len], opts_ptr.*);
}

fn nanoui_rt_tester_init(t: *ui.Tester, gpa_ptr: *const std.mem.Allocator, view_ptr: *const ui.View, opts_ptr: *const ui.TesterOptions) callconv(.c) u8 {
    t.initImpl(gpa_ptr.*, view_ptr.*, opts_ptr.*) catch return 1;
    return 0;
}

fn nanoui_rt_tester_deinit(t: *ui.Tester) callconv(.c) void {
    t.deinitImpl();
}

fn nanoui_rt_tester_frame(t: *ui.Tester) callconv(.c) void {
    t.frameImpl();
}
