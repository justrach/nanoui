//! The setup half of a `Surface`: its view, layer, observers and first
//! frame. Split from `surface.zig` so a surface can be told where it lives
//! (`Host`): a window of its own, or a view some host already shows (a
//! frame's content view, a plugin host's pane).
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const metal = @import("metal.zig");
const text = @import("text.zig");
const Theme = @import("theme.zig").Theme;
const ui = @import("ui.zig");
const Window = @import("../window.zig").Window;
const Surface = @import("surface.zig").Surface;
const events = @import("surface_events.zig");
const wake = @import("surface_wake.zig");
const thread_wake = @import("surface_thread_wake.zig");
const frame_log_mod = @import("frame_log.zig");
const FrameLog = frame_log_mod.FrameLog;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// Where a surface lives. `view` set: inside a view the host already shows,
/// at `x y w h` there (bottom-left origin, points), with the host keeping
/// the first responder; null: the window's own content view, which the
/// surface then takes over. `window` is still the surface's window -- backing
/// scale, visibility and display notifications come from it -- and the host's
/// view must be in that window.
pub const Host = struct {
    view: ?objc.Object = null,
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
};

pub fn create(window: *Window, view: ui.View, theme_override: ?Theme, host: Host) !*Surface {
    const gpa = window.app.gpa;
    const self = try gpa.create(Surface);
    errdefer gpa.destroy(self);
    var renderer = try metal.Renderer.init();
    errdefer renderer.deinit();

    const view_class = objc.defineClass(.{
        .name = "NanoUIView",
        .superclass = "NSView",
        .protocols = &.{"NSTextInputClient"},
        .methods = &events.methods,
    });
    const hosted = host.view != null;
    const content = host.view orelse objc.msg(objc.Object, window.nswindow, "contentView", .{});
    const bounds: objc.CGRect = if (hosted)
        .{ .origin = .{ .x = host.x, .y = host.y }, .size = .{ .width = host.w, .height = host.h } }
    else
        objc.msg(objc.CGRect, content, "bounds", .{});
    const nsview = objc.msg(objc.Object, objc.msg(objc.Object, view_class, "alloc", .{}), "initWithFrame:", .{bounds});

    self.* = .{
        .gpa = gpa,
        .window = window,
        .nsview = nsview,
        .renderer = renderer,
        .text = if (text.portable) .init(gpa) else .init(gpa, renderer.device),
        .ctx = undefined,
        .view = view,
        .in_host = hosted,
        .text_queue = .init(gpa),
        .theme_override = theme_override,
        // Before anything can run a frame: setContentView: resizes the view.
        .start_time = cf.CACurrentMediaTime(),
    };
    // Before anything can queue a tick or a wake, which find it by id.
    wake.register(self);
    errdefer wake.unregister(self);
    if (text.portable and !window.app.flags.hidden) self.text.enablePersistence(window.app.options.name);
    self.ctx = .init(gpa, &self.text);
    self.ctx.waker = .{ .ctx = self, .wake = thread_wake.fromContext };
    // `keyUp:` reaches the view (surface_keys.zig).
    self.ctx.key_up_supported = true;
    // Pictures go straight to the GPU before any view callback can run a frame.
    self.text.images.sink = .{ .ctx = &self.renderer, .upload = @import("metal.zig").Renderer.uploadImage, .reuse = @import("metal.zig").Renderer.reuseImages };
    self.refreshAppearance();
    if (getenv("NANOUI_FRAMES")) |raw| {
        const p = std.mem.span(raw);
        if (p.len > 0) self.frame_log = FrameLog.init(gpa, p) catch null;
        if (self.frame_log) |*log| log.include_held = if (getenv("NANOUI_FRAMES_HELD")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
    }
    self.pacing_log = .open();
    objc.setZig(nsview, self);
    self.text_services.attach(self);
    // A layer-hosting view: the Metal layer is ours.
    objc.msg(void, nsview, "setLayer:", .{renderer.layer});
    objc.msg(void, nsview, "setWantsLayer:", .{objc.YES});
    if (hosted) {
        // The host places it (its own rect) and keeps the first responder.
        objc.msg(void, renderer.layer, "setAutoresizingMask:", .{@as(c_uint, 0)});
        objc.msg(void, content, "addSubview:", .{nsview});
    } else {
        objc.msg(void, renderer.layer, "setAutoresizingMask:", .{@as(c_uint, 2 | 16)}); // width, height sizable
        objc.msg(void, window.nswindow, "setContentView:", .{nsview});
        objc.msg(void, window.nswindow, "setAcceptsMouseMovedEvents:", .{objc.YES});
        _ = objc.msg(objc.BOOL, window.nswindow, "makeFirstResponder:", .{nsview});
    }
    @import("surface_keys.zig").watch(nsview);
    {
        const pool = objc.Pool.push();
        defer pool.pop();
        const arr = objc.msg(objc.Object, objc.class("NSMutableArray"), "array", .{});
        for (events.drag_types) |t| objc.msg(void, arr, "addObject:", .{objc.nsString(t)});
        objc.msg(void, nsview, "registerForDraggedTypes:", .{arr});
    }
    self.startLink();
    {
        const ws = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
        self.reduce_motion = objc.msg(objc.BOOL, ws, "accessibilityDisplayShouldReduceMotion", .{});
        const center = objc.msg(objc.Object, ws, "notificationCenter", .{});
        objc.msg(void, center, "addObserver:selector:name:object:", .{ nsview, objc.sel("accessibilityChanged:"), objc.nsString("NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification"), @as(?objc.Object, null) });
        // The display under the window: another screen, or its parameters.
        const dc = objc.msg(objc.Object, objc.class("NSNotificationCenter"), "defaultCenter", .{});
        objc.msg(void, dc, "addObserver:selector:name:object:", .{ nsview, objc.sel("nanouiDisplayChanged:"), objc.nsString("NSApplicationDidChangeScreenParametersNotification"), @as(?objc.Object, null) });
        objc.msg(void, dc, "addObserver:selector:name:object:", .{ nsview, objc.sel("nanouiDisplayChanged:"), objc.nsString("NSWindowDidChangeScreenNotification"), window.nswindow });
    }
    self.readDisplay();
    self.refreshAppearance();
    self.is_visible = objc.msg(objc.BOOL, window.nswindow, "isVisible", .{}) and (objc.msg(objc.NSUInteger, window.nswindow, "occlusionState", .{}) & 2 != 0);
    self.updateGeometry();
    self.frame();
    return self;
}

/// Moves or resizes a hosted surface in its host's view: `x y w h`,
/// bottom-left origin, points. Does nothing for a surface that owns its
/// window's content view.
pub fn setHostRect(self: *Surface, x: f64, y: f64, w: f64, h: f64) void {
    if (!self.in_host) return;
    objc.msg(void, self.nsview, "setFrame:", .{objc.CGRect{
        .origin = .{ .x = x, .y = y },
        .size = .{ .width = w, .height = h },
    }});
}
