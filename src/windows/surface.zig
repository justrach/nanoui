//! Native UI on Windows: the window's client area shows frames the CPU
//! renderer draws (only what changed, in bands across threads: ui.Canvas),
//! presented through a Direct3D 11 flip swap chain
//! (d3d.zig; GDI copies them where there's no Direct3D), fed the mouse,
//! the wheel, keys and typed characters from the window procedure. Frames
//! run on input and while something animates, on the display's beat
//! (`surface_pace.zig`: a thread waiting for each vertical blank, moves
//! between beats gathered into one frame); idle, nothing runs.
const std = @import("std");
const w = @import("win32.zig");
const ui = @import("../ui/ui.zig");
const types = @import("../ui/types.zig");
const gpu = @import("../ui/gpu.zig");
const canvas = @import("../ui/canvas.zig");
const text = @import("../ui/text.zig");
const frame_mod = @import("../ui/frame.zig");
const ctx_mod = @import("../ui/context.zig");
const clock = @import("../ui/clock.zig");
const Theme = @import("../ui/theme.zig").Theme;
const sameChoice = @import("../ui/theme.zig").sameChoice;
const Context = ctx_mod.Context;
const Window = @import("window.zig").Window;
const d3d = @import("d3d.zig");
const d3d11 = @import("../ui/d3d11.zig");
const gpu_side = @import("surface_gpu.zig");
const ime = @import("ime.zig");
const keys = @import("surface_win_keys.zig");
const mouse = @import("surface_win_mouse.zig");
const pen_side = @import("surface_win_pen.zig");
const pace_side = @import("surface_pace.zig");
const display = @import("surface_display.zig");
const vblank = @import("vblank.zig");
const frame_log = @import("../ui/frame_log.zig");

/// Posted for a frame requested from outside the view.
pub const WM_FRAME = w.WM_APP + 1;
const tick_timer = pace_side.tick_timer;
/// A frame asked for later (`frameIn`).
const later_timer: usize = 2;

/// Called when the display under a window changes (`Surface.on_display_change`).
pub const DisplayChange = struct { ctx: ?*anyopaque, func: *const fn (ctx: ?*anyopaque, s: *Surface) void };

pub const Surface = struct {
    gpa: std.mem.Allocator,
    window: *Window,
    text: text.TextSystem,
    ctx: Context,
    automation: ?*@import("automation.zig").State = null,
    view: ui.View,
    instances: std.ArrayList(gpu.Instance) = .empty,
    pixels: canvas.Canvas = .{},
    /// A transparent window's frames go to the screen through this.
    layered: @import("layered.zig").Layered = .{},
    size: types.Size = .{},
    scale: f32 = 1,
    last_frame_time: f64 = 0,
    /// A frame is being built: a second one asked for meanwhile is queued, not
    /// run. Windows dispatches messages from inside calls the view makes
    /// (`ShellExecuteW` pumps its own), so a timer can reach `frame` while the
    /// view is still building the Context, and the Context is not re-entrant.
    in_frame: bool = false,
    /// A frame was asked for while one was building: run one more after it.
    frame_again: bool = false,
    start_time: f64,
    ticking: bool = false,
    frame_posted: bool = false,
    tracking: bool = false,
    theme_override: ?Theme = null,
    /// The system's appearance as last read: a window that names no theme of
    /// its own follows it, and `WM_SETTINGCHANGE` says when it changed.
    system_theme_dark: bool = false,
    /// The theme the view asked for with `c.theme`, which outranks the system's
    /// appearance until the view resets it to null.
    theme_chosen: ?Theme = null,
    cursor: ctx_mod.Cursor = .arrow,
    /// The app's cursor (`ui.makeCursor`) shown with `.custom`.
    shown_custom: ?*anyopaque = null,
    /// A UTF-16 high surrogate waiting for its other half.
    high: u16 = 0,
    /// Alt was part of a gesture (a click, a combination the view took)
    /// since it went down: its release must not open the window menu.
    alt_used: bool = false,
    /// The view took the last WM_SYSKEYDOWN: its WM_SYSCHAR is not a menu
    /// mnemonic for DefWindowProc to beep at (surface_win_keys.zig).
    sys_taken: bool = false,
    /// The IME's state for this window: a composition running, the guard that
    /// keeps a placement from echoing into a freeze, and the caret last told
    /// about. `ime.zig` says why each one exists.
    ime: ime.State = .{},
    chars: [8]u8 = undefined,
    /// Where `NANOUI_DUMP` writes the frames it compares.
    path_buf: [64]u8 = undefined,
    /// Frames go to the screen through this, once made; GDI if it can't be.
    presenter: ?d3d.Presenter = null,
    no_d3d: bool = false,
    /// The frame drawn by the GPU, on the swap chain's own device. Absent
    /// until the first frame, and after the device is lost.
    gpu: ?d3d11.Renderer = null,
    /// Set when there is no Direct3D 11 renderer to draw with, so that the
    /// canvas is not kept trying.
    no_gpu: bool = false,
    /// How many times a swap chain has been asked for and refused. A creation
    /// that fails is retried by the next frame — that is what makes a material
    /// switched off and on again come back — but a window that can never have
    /// one must stop asking, or it retries at frame rate and fills the log with
    /// the same line. Past the limit the window is left to the canvas and the
    /// failure was already reported once.
    chain_tries: u8 = 0,
    /// A size arrived that no frame has been built for yet.
    size_dirty: bool = false,
    /// The client area is being worked out again: the call that does it can
    /// send the size messages that would ask for it again.
    repairing: bool = false,
    /// A drag is moving the window's edge (`WM_ENTERSIZEMOVE` .. `WM_EXITSIZEMOVE`).
    dragging: bool = false,
    /// `NANOUI_DUMP`: F12 writes the canvas beside the same frame drawn whole.
    dump_enabled: bool = false,
    dumps: usize = 0,
    /// `NANOUI_TRACE`: every size, frame and paint is printed to stderr, to
    /// see a window that stopped showing what its view built.
    trace_on: bool = false,
    /// The frames built, and the paints done: the trace's frame number.
    frames: u64 = 0,
    paints: u64 = 0,
    /// The display's beat (`vblank.zig`), made when frames are first paced;
    /// `no_vclock` once it couldn't be (the 16 ms timer stands in).
    vclock: ?*vblank.Clock = null,
    no_vclock: bool = false,
    pace: @import("../ui/frame_pace.zig").Pace = .{},
    /// The last frame changed what is hot: keep the beat for its hover.
    hot_moving: bool = false,
    /// `NANOUI_FRAMES` / `recordFrames`: every frame's timings.
    frame_log: ?frame_log.FrameLog = null,
    frame_kind: frame_log.Kind = .input,
    log_index: ?usize = null,
    /// Called after each frame is built, with its layout (`ctx.rects`)
    /// current: where an app places native views over its boxes (a docked
    /// page's `setFrame`), as macOS's surface calls it. Its result says
    /// native views moved; here they move with the window's next paint.
    after_frame_ctx: ?*anyopaque = null,
    after_frame: ?*const fn (ctx: ?*anyopaque, s: *Surface) bool = null,
    /// What the app asked the window to show (`setColour`), the display
    /// under it as last read, the monitor it was on, and who is told when
    /// that changes (`surface_display.zig`).
    colour: gpu.SurfaceColour = .sdr_srgb,
    /// Reconcile the swap chain with `colour` on the next GPU paint (cleared
    /// once tried, so an SDR monitor does not retry `setExtended` every frame).
    colour_dirty: bool = false,
    display_info: gpu.DisplayInfo = .{},
    monitor: ?*anyopaque = null,
    on_display_change: ?DisplayChange = null,

    pub const setColour = display.setColour;
    pub const displayInfo = display.displayInfo;

    pub fn create(window: *Window, view: ui.View, theme_override: ?Theme) !*Surface {
        const gpa = window.app.gpa;
        const self = try gpa.create(Surface);
        self.* = .{ .gpa = gpa, .window = window, .text = .init(gpa), .ctx = undefined, .view = view, .theme_override = theme_override, .start_time = clock.now() };
        if (window.app.gui and !window.app.flags.hidden) self.text.enablePersistence(window.app.options.name);
        // Text defaults to 2x, but the DPI update skips setScale at 96 DPI
        // because the surface is already at 1x.
        self.text.setScale(self.scale);
        self.ctx = .init(gpa, &self.text);
        self.ctx.input.window_active = window.isFocused();
        // WM_KEYUP and WM_SYSKEYUP reach the view (surface_win_keys.zig).
        self.ctx.key_up_supported = true;
        // No theme background under a transparent window's view.
        self.ctx.transparent_root = window.transparent or window.composition;
        // Diagnostics, off unless asked for: which presenter draws the frame,
        // how many threads draw it, and F12 dumping the canvas.
        self.no_d3d = envFlag("NANOUI_NO_D3D");
        self.dump_enabled = envFlag("NANOUI_DUMP");
        self.trace_on = envFlag("NANOUI_TRACE");
        if (envFlag("NANOUI_ONE_THREAD")) @import("../ui/raster.zig").threads = 1;
        // Frames come from Direct3D 11 here (`paintGpu`), so the view names it
        // from the first frame; if no device can be made, `paintGpu` says CPU
        // and the next frame reads that instead.
        if (!self.no_d3d) self.ctx.renderer = "Direct3D 11";
        pace_side.openLog(self);
        // The system's appearance now, and again if it changes while the app
        // runs (a window without a theme of its own follows it).
        self.system_theme_dark = @import("desktop.zig").isDark();
        return self;
    }

    pub fn destroy(self: *Surface) void {
        if (self.automation) |state| state.close();
        pace_side.deinit(self);
        gpu_side.release(self);
        // The IME's scratch buffers: three ArrayLists that outlive a frame.
        self.ime.deinit(self.gpa);
        self.instances.deinit(self.gpa);
        self.pixels.deinit(self.gpa);
        self.layered.deinit();
        self.ctx.deinit();
        self.text.deinit();
        self.gpa.destroy(self);
    }

    fn hwnd(self: *Surface) ?w.HWND {
        return self.window.hwnd;
    }

    /// The native view the surface draws into (its window's HWND): the
    /// parent a docked page goes in, as macOS's `nsview`.
    pub fn nativeHandle(self: *Surface) ?*anyopaque {
        return if (self.window.hwnd) |h| @ptrCast(h) else null;
    }

    /// The theme the frame is drawn with: a window's own when it named one,
    /// else the one the view chose (`c.theme`), else the system's appearance.
    fn theme(self: *Surface) Theme {
        if (self.theme_override) |t| return t;
        if (self.theme_chosen) |t| return t;
        return if (self.system_theme_dark) Theme.dark_theme else Theme.light;
    }

    /// `NANOUI_TRACE`: what the surface is doing, to stderr.
    pub fn trace(self: *Surface, comptime fmt: []const u8, args: anytype) void {
        if (!self.trace_on) return;
        std.debug.print("nanoui trace {d:.3} [#{d}/{d}]: " ++ fmt ++ "\n", .{ clock.now() - self.start_time, self.paints, self.frames } ++ args);
    }

    /// Builds the view for the current state and asks for it to be drawn: the
    /// one entry point for everything that changes what the window shows.
    pub fn frame(self: *Surface) void {
        if (self.in_frame) {
            // Building the view called something that pumped messages (the
            // shell, a dialog), and a timer or input arrived: the frame it asks
            // for runs once the one being built is done.
            self.frame_again = true;
            return;
        }
        self.in_frame = true;
        defer {
            self.in_frame = false;
            if (self.automation != null) @import("automation.zig").afterFrame(self);
        }
        // A view that asks for a frame every time it builds one would spin
        // here; a handful is what a queued timer or a click needs.
        var passes: u8 = 0;
        while (passes < 4) : (passes += 1) {
            self.frame_again = false;
            self.buildFrame();
            gpu_side.invalidate(self);
            if (!self.frame_again) break;
        }
        self.frames += 1;
        self.trace("frame built: {d:.0}x{d:.0} {d} draws, {d} passes, again={}", .{ self.size.w, self.size.h, self.instances.items.len, passes + 1, self.frame_again });
        self.frame_again = false;
        // The size a WM_SIZE between frames brought is built here: a WM_PAINT
        // still to come has nothing left to build.
        self.size_dirty = false;
    }

    /// Builds one frame: layout, paint, and the timers animations and later
    /// frames need, without asking for a paint. `frame` adds that; `paint` is
    /// already drawing.
    pub fn buildFrame(self: *Surface) void {
        if (self.size.w <= 0 or self.size.h <= 0) return;
        const c = &self.ctx;
        // A backdrop's cover can change between frames (a slider), and it is
        // the view's own background alpha, not the DWM's: read it per frame.
        //
        // Only a composition window can have its root vanish into the DWM's
        // layer at all. Any other window paints the theme's background, so
        // `transparent_root` false is what makes `root_alpha` moot — and both
        // are set here, together, so they cannot drift.
        c.transparent_root = self.window.transparent or self.window.composition;
        // How much of the theme's own background sits over the DWM's material,
        // 0 to 1: at 0 the material is the whole background, at 1 the window is
        // an ordinary opaque surface. One number, one meaning — the window's
        // own `opacity` does not enter it. A material window has no alpha of
        // its own to give: the system draws the material, and the only thing
        // this window can do is cover it with its own background.
        c.root_alpha = if (self.window.backdrop.isMaterial()) self.window.backdrop_tint.opacity else 0;
        const now = clock.now();
        const raw_dt: f32 = if (self.last_frame_time > 0) @floatCast(@min(now - self.last_frame_time, 1.0)) else 1.0 / 60.0;
        const dt: f32 = if (self.last_frame_time > 0) @floatCast(@min(now - self.last_frame_time, 0.1)) else 1.0 / 60.0;
        self.last_frame_time = now;
        // The theme the view picked last frame, and the one it picks now: a
        // view that picks a theme has the frame rebuilt with it in this same
        // frame, so a change shows at once and the first frame is right too.
        var drawn_theme = self.theme();
        c.display_info = self.display_info;
        c.surface_colour = display.shownColour(self);
        var r = frame_mod.run(c, self.view, &self.text, &self.instances, self.size, self.scale, drawn_theme, dt, now - self.start_time);
        if (!sameChoice(self.theme_chosen, c.theme_chosen)) {
            self.theme_chosen = c.theme_chosen;
            drawn_theme = self.theme();
            r = frame_mod.run(c, self.view, &self.text, &self.instances, self.size, self.scale, drawn_theme, dt, now - self.start_time);
        }
        self.window.setTitleBarDark(drawn_theme.dark);
        // The real gap, for a view that reports its frame rate: `dt` above is
        // clamped so an animation cannot jump. The rate is what it is.
        c.frame_time = raw_dt;
        // The caret may have moved: the IME's windows follow it.
        if (c.focused_text != null) if (self.hwnd()) |h| ime.followIfMoved(h, c, self.scale, &self.ime);
        if (c.close_request) {
            c.close_request = false;
            self.window.close();
        }
        self.updateCursor();
        // Native views over the view's boxes (a docked page) follow this
        // frame's layout, whichever path built it (an input, a resize's paint).
        const t_af = clock.now();
        if (self.after_frame) |af| _ = af(self.after_frame_ctx, self);
        pace_side.logFrame(self, now, raw_dt, (clock.now() - t_af) * 1000);
        const more = c.animating or r.hot_changed;
        self.hot_moving = r.hot_changed;
        if (more and !self.ticking) pace_side.startTicking(self);
        // Cancel superseded caret deadlines, even on blur or selection.
        if (self.hwnd()) |h| _ = w.KillTimer(h, later_timer);
        // Something changes now and then: one frame, that much later.
        if (!more) if (c.frame_in) |s| if (self.hwnd()) |h| {
            _ = w.SetTimer(h, later_timer, @intFromFloat(@max(1, s * 1000)), null);
            self.trace("later timer {d} ms", .{@as(u32, @intFromFloat(@max(1, s * 1000)))});
        };
        self.trace("built: {d:.0}x{d:.0} scale {d:.2}, {d} draws, anim={} hot={} in={?d:.2} ticking={}", .{ self.size.w, self.size.h, self.scale, self.instances.items.len, c.animating, r.hot_changed, c.frame_in, self.ticking });
    }

    /// The frame log, recording from now on (`NANOUI_FRAMES` opens one
    /// that writes a file).
    pub fn recordFrames(self: *Surface, gpa: std.mem.Allocator) !*frame_log.FrameLog {
        if (self.frame_log == null) self.frame_log = try frame_log.FrameLog.init(gpa, null);
        return &self.frame_log.?;
    }

    pub fn requestFrame(self: *Surface) void {
        if (self.frame_posted) return;
        const h = self.hwnd() orelse return;
        self.frame_posted = true;
        _ = w.PostMessageW(h, WM_FRAME, 0, 0);
    }

    fn updateCursor(self: *Surface) void {
        const was = self.cursor;
        const was_custom = self.shown_custom;
        self.cursor = self.ctx.cursor orelse if (self.ctx.cursor_text) .text else if (self.ctx.cursor_hand) .hand else .arrow;
        self.shown_custom = if (self.cursor == .custom) self.ctx.custom_cursor else null;
        // A cursor that changed under a pointer that is still over the
        // client: shown now, not at the next move (WM_SETCURSOR comes
        // only with one).
        if ((was != self.cursor or was_custom != self.shown_custom) and self.tracking) self.setCursor();
    }

    fn setCursor(self: *Surface) void {
        // IDC_ARROW, IDC_HAND, IDC_IBEAM, IDC_SIZEWE, IDC_SIZENS, IDC_SIZEALL, IDC_NO.
        if (self.cursor == .custom) if (self.ctx.custom_cursor) |cur| {
            _ = w.SetCursor(@ptrCast(cur));
            return;
        };
        const id: usize = switch (self.cursor) {
            .arrow, .custom => 32512,
            .hand => 32649,
            .text => 32513,
            .resize_left_right => 32644,
            .resize_up_down => 32645,
            .open_hand, .closed_hand => 32646,
            .not_allowed => 32648,
            .crosshair => 32515,
        };
        _ = w.SetCursor(w.LoadCursorW(null, id));
    }

    /// The window's client size and DPI, read into the surface (`client_size.zig`).
    pub const updateSize = @import("client_size.zig").updateSize;

    pub fn setMouse(self: *Surface, lp: w.LPARAM) void {
        const x: i16 = @truncate(lp);
        const y: i16 = @truncate(lp >> 16);
        self.ctx.input.mouse = .{ .x = @as(f32, @floatFromInt(x)) / self.scale, .y = @as(f32, @floatFromInt(y)) / self.scale };
        keys.readMods(self);
    }

    /// The window procedure's part for native UI; null for messages it
    /// leaves to the default.
    pub fn handle(self: *Surface, h: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        switch (msg) {
            w.WM_PAINT => gpu_side.paint(self, h),
            w.WM_ERASEBKGND => return 1,
            w.WM_SETFOCUS, w.WM_KILLFOCUS, w.WM_ACTIVATEAPP => {
                self.ctx.input.window_active = if (msg == w.WM_ACTIVATEAPP) wp != 0 and self.window.isFocused() else msg == w.WM_SETFOCUS;
                if (self.ctx.input.window_active) keys.readMods(self) else keys.releaseKeys(self);
                self.frame();
            },
            w.WM_ENTERMENULOOP, w.WM_CANCELMODE => {
                keys.releaseKeys(self);
                self.frame();
                return null;
            },
            w.WM_SHOWWINDOW => if (wp != 0) self.requestFrame(),
            w.WM_DISPLAYCHANGE => {
                pace_side.updateOutput(self);
                display.displayChanged(self, h, false);
            },
            w.WM_SETTINGCHANGE => {
                // The system's appearance may have changed under
                // Personalization > Colors: a window that follows it is redrawn.
                if (self.theme_override == null) {
                    const dark = @import("desktop.zig").isDark();
                    if (dark != self.system_theme_dark) {
                        self.system_theme_dark = dark;
                        self.frame();
                    }
                }
            },
            w.WM_DPICHANGED => {
                // The window has moved or been scaled onto a monitor with
                // another DPI: the system suggests a rect that keeps its
                // physical size, and WM_SIZE from that reads the new scale.
                const r: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                _ = w.SetWindowPos(h, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x0004 | 0x0010); // no z-order, no activate
                return 0;
            },
            w.WM_MOVE => {
                // A window moved onto another monitor has a client area there.
                // One left at the old monitor's would never be painted again,
                // and a move is not always a resize: read it here too.
                pace_side.updateOutput(self);
                display.displayChanged(self, h, true);
                if (w.IsIconic(h) == 0 and self.updateSize(h)) {
                    self.size_dirty = true;
                    _ = w.InvalidateRect(h, null, 0);
                    self.requestFrame();
                }
            },
            w.WM_SIZE => {
                // A resize is many messages a second, and laying the view out
                // for each is wasted: the size is read now, the frame built once
                // when the queue is empty. Except before the first frame: a
                // hidden window never receives WM_PAINT, so deferring it leaves
                // every rect zero and clicks landing nowhere.
                // A minimized window's client area is the icon's: reading it
                // would lay the view out for the icon, and size the swap chain
                // for it, leaving the window showing that until a resize sized
                // it back. The size it had stands, and the restore's WM_SIZE
                // (or the paint's own read) picks up the real one again.
                // A size arriving during the modal loop is a resize, not the
                // move that opened it: the presenter defers its swap chain to
                // the loop's end and drops vsync for the duration.
                //
                // `dragging` is the whole condition, and it has to be: the
                // modal loop is the only thing that ends a resize, and a
                // `WM_SIZE` from anywhere else — a maximise, a `SetWindowPos`,
                // a restore — never enters one. Setting the flag outside the
                // loop left it raised for good, which deferred `ResizeBuffers`
                // forever and kept vsync off: the stretched last frame is the
                // trail that followed the window.
                if (self.presenter) |*p| p.resizing = d3d.deferResize(self.dragging);
                if (w.IsIconic(h) == 0) _ = self.updateSize(h);
                self.trace("WM_SIZE wp={d}: {d:.0}x{d:.0} at {d:.2}", .{ wp, self.size.w, self.size.h, self.scale });
                if (self.last_frame_time == 0) {
                    self.buildFrame();
                    self.requestFrame();
                } else {
                    self.size_dirty = true;
                    // A transparent window gets no WM_PAINT to build it in.
                    // A window with no redirection surface gets no `WM_PAINT`
                    // worth having: `InvalidateRect` marks a surface that is not
                    // there, so the frame would never be drawn. It is the
                    // window's way of presenting that decides this, not the
                    // material — a composition window without one still has
                    // nowhere for GDI to put a frame.
                    if (self.window.transparent or self.window.composition) self.requestFrame() else if (self.hwnd()) |hh| _ = w.InvalidateRect(hh, null, 0);
                }
            },
            // A drag resize begins and ends: between them frames present at
            // once instead of one per vblank, so the sizes the drag passes
            // through are not each a refresh behind the pointer.
            w.WM_ENTERSIZEMOVE, w.WM_EXITSIZEMOVE => {
                // The surface keeps it as well as the presenter: the drag may
                // begin before the first frame made one.
                const begin = msg == w.WM_ENTERSIZEMOVE;
                self.dragging = begin;
                // `WM_ENTERSIZEMOVE` covers a move as well as a resize, and
                // only a resize should turn vsync off and defer the swap
                // chain: a move reshapes nothing. `WM_SIZE` is what tells the
                // two apart, so it is there that the presenter is told.
                if (self.presenter) |*p| if (!begin) p.endResize();
                if (!begin) self.requestFrame();
            },
            w.WM_TIMER => if (wp == later_timer) {
                _ = w.KillTimer(h, later_timer);
                self.trace("later timer fired", .{});
                self.frame();
            } else if (wp == tick_timer) pace_side.onTimer(self),
            vblank.WM_VBLANK => pace_side.onBeat(self),
            WM_FRAME => {
                self.frame_posted = false;
                self.frame();
            },
            w.WM_SETCURSOR => {
                // Over the client area only: the frame keeps its own.
                if (lp & 0xffff != 1) return null;
                self.setCursor();
                return 1;
            },
            // A pen's pressure and tilt, before the mouse message it becomes.
            pen_side.WM_POINTERUPDATE, pen_side.WM_POINTERDOWN, pen_side.WM_POINTERUP, pen_side.WM_POINTERENTER, pen_side.WM_POINTERLEAVE => return pen_side.pointerMessage(self, msg, wp),
            w.WM_MOUSEMOVE => {
                pen_side.mouseMessage(self);
                if (!self.tracking) {
                    var t: w.TRACKMOUSEEVENT = .{ .dwFlags = 2, .hwndTrack = h };
                    _ = w.TrackMouseEvent(&t);
                    self.tracking = true;
                }
                self.setMouse(lp);
                const before = self.ctx.hot;
                self.ctx.updateHot();
                if (self.ctx.input.down or self.ctx.hot != before or self.ctx.wants_moves) {
                    // On the beat: the moves between two refreshes are one frame.
                    pace_side.onInput(self);
                } else if (self.ctx.pointerOverText() != self.ctx.cursor_text) {
                    // Onto or off text that selects: the cursor only.
                    self.ctx.cursor_text = !self.ctx.cursor_text;
                    self.updateCursor();
                }
            },
            w.WM_MOUSELEAVE => {
                self.tracking = false;
                self.ctx.input.mouse = .{ .x = -1e6, .y = -1e6 };
                if (self.ctx.hot != 0) {
                    self.ctx.updateHot();
                    self.frame();
                }
            },
            // The buttons, and the capture lost mid-press: `surface_win_mouse.zig`.
            w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONUP, w.WM_RBUTTONDOWN, w.WM_RBUTTONDBLCLK, w.WM_RBUTTONUP, w.WM_MBUTTONDOWN, w.WM_MBUTTONDBLCLK, w.WM_MBUTTONUP => {
                pen_side.mouseMessage(self);
                return mouse.message(self, h, msg, wp, lp);
            },
            w.WM_CAPTURECHANGED => return mouse.message(self, h, msg, wp, lp),
            w.WM_MOUSEWHEEL => {
                var p: w.POINT = .{ .x = @as(i16, @truncate(lp)), .y = @as(i16, @truncate(lp >> 16)) };
                _ = w.ScreenToClient(h, &p);
                self.ctx.input.mouse = .{ .x = @as(f32, @floatFromInt(p.x)) / self.scale, .y = @as(f32, @floatFromInt(p.y)) / self.scale };
                keys.readMods(self);
                const notches: f32 = @as(f32, @floatFromInt(@as(i16, @truncate(@as(isize, @bitCast(wp)) >> 16)))) / 120;
                const delta = notches * 48;
                // Turns between two refreshes are one frame: a scroll box's
                // offset moves at once, a view's wheel adds up until built.
                if (self.ctx.applyScroll(delta)) {
                    pace_side.onInput(self);
                    self.ctx.updateHot();
                } else if (self.ctx.wants_wheel) {
                    self.ctx.input.scroll.y += delta;
                    pace_side.onInput(self);
                }
            },
            // The sideways wheel (tilt, trackpads): the same as the vertical
            // one, along x. Windows' delta is positive to the right.
            w.WM_MOUSEHWHEEL => {
                var p: w.POINT = .{ .x = @as(i16, @truncate(lp)), .y = @as(i16, @truncate(lp >> 16)) };
                _ = w.ScreenToClient(h, &p);
                self.ctx.input.mouse = .{ .x = @as(f32, @floatFromInt(p.x)) / self.scale, .y = @as(f32, @floatFromInt(p.y)) / self.scale };
                keys.readMods(self);
                const notches: f32 = @as(f32, @floatFromInt(@as(i16, @truncate(@as(isize, @bitCast(wp)) >> 16)))) / 120;
                self.ctx.input.scroll.x += notches * 48;
                pace_side.onInput(self);
            },
            w.WM_KEYDOWN, w.WM_SYSKEYDOWN, w.WM_KEYUP, w.WM_SYSKEYUP, w.WM_SYSCHAR => {
                // F12, with NANOUI_DUMP set: what the canvas holds, and what
                // drawing the same frame whole makes of it.
                if (msg == w.WM_KEYDOWN and wp == 0x7B and self.dump_enabled) {
                    gpu_side.verify(self);
                    return 0;
                }
                return keys.message(self, h, msg, wp, lp);
            },
            w.WM_CHAR, w.WM_IME_CHAR => {
                // A held key's characters repeat too (bit 30, as WM_KEYDOWN's).
                self.ctx.input.repeat = msg == w.WM_CHAR and keys.names.isRepeat(lp);
                ime.char(self, @truncate(wp));
                self.ctx.input.repeat = false;
            },
            // The input method and its windows: `ime.zig` has the lot.
            else => if (ime.handle(self, h, msg, wp, lp)) |r| return r else return null,
        }
        return 0;
    }
};

/// Whether the environment variable `name` is set to something but "0":
/// `NANOUI_NO_D3D` (draw with GDI), `NANOUI_ONE_THREAD` (one raster thread),
/// `NANOUI_DUMP` (F12 dumps the canvas). All off unless set.
fn envFlag(name: []const u8) bool {
    if (name.len == 0 or name.len > 120) return false;
    var key: [128]u16 = undefined;
    for (name, 0..) |ch, i| key[i] = ch;
    key[name.len] = 0;
    var value: [64]u16 = undefined;
    const n = w.GetEnvironmentVariableW(@ptrCast(&key), &value, value.len);
    return n > 0 and n < value.len and value[0] != '0';
}
