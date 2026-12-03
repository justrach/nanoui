//! The Direct3D 11 side of a Windows surface: drawing the frame on the GPU,
//! presenting the CPU renderer's pixels through the same swap chain, and the
//! dump that compares the two — plus the paint that chooses between them and
//! GDI. `surface.zig` keeps the events and the frame.
const std = @import("std");
const w = @import("win32.zig");
const d3d = @import("d3d.zig");
const canvas = @import("../ui/canvas.zig");
const d3d11 = @import("../ui/d3d11.zig");
const gpu = @import("../ui/gpu.zig");
const raster = @import("../ui/raster.zig");
const types = @import("../ui/types.zig");
const surface = @import("surface.zig");
const Surface = surface.Surface;
const clock = @import("../ui/clock.zig");

/// Whether this frame may go through D3D at all.
///
/// Two windows always take it: one that presents through DirectComposition,
/// which has no redirection surface for the canvas to draw into, and one that
/// is not translucent. A layered window's alpha (`opacity` below 1) is lost on
/// a flip-model swap chain, so below 1 an ordinary window stands down for GDI —
/// draw *and* present.
pub fn wantsGpu(self: *Surface) bool {
    // A composition window presents through the GPU for its whole life: it has
    // no redirection surface, so the canvas has nowhere to put a frame. That is
    // a property of the window, not of the material, which can be switched off
    // and on without the chain ever being remade.
    if (self.window.composition) return !self.no_d3d and !self.no_gpu;
    return self.window.opacity >= 1 and !self.window.transparent and !self.no_d3d and !self.no_gpu;
}

/// Whether the window's frames keep their alpha, so the DWM's material shows
/// behind the client area. A chain made with `CreateSwapChainForHwnd` was
/// measured refusing a premultiplied desc with `DXGI_ERROR_INVALID_CALL`, so
/// such a window gets its chain from
/// `CreateSwapChainForComposition` and a DirectComposition visual
/// (`dcomp.zig`) — still the GPU, unlike `transparent`, which is the CPU's
/// `UpdateLayeredWindow`.
/// What a frame is cleared to before anything is drawn into it.
///
/// A composition chain carries alpha, so this colour is what the DWM's layer
/// shows through — and it is the only place a window with a material can be
/// translucent at all. Three cases, and they are total:
///
///   * a material is on: nothing, so the DWM's layer is the background;
///   * a composition window without one: the theme's background at the
///     window's own `opacity`, which is how `setOpacity` reaches a window whose
///     frames carry alpha (`SetLayeredWindowAttributes` cannot touch a chain);
///   * anything else: the theme's background, opaque.
pub fn clearColour(self: *const Surface) types.Color {
    if (!alphaClient(self)) return self.ctx.theme.background;
    // With a material the frame is cleared to NOTHING: the DWM draws behind
    // the client area and an opaque clear would cover it. This is not where a
    // window's opacity goes — clearing to `alpha(opacity)` here painted a
    // black sheet over the material, which is exactly what "the material
    // stopped working" looked like.
    if (self.window.backdrop.isMaterial()) return types.Color.transparent;
    // Premultiplied, like the chain: `DXGI_ALPHA_MODE_PREMULTIPLIED` scales
    // each colour by the alpha, and a channel that is greater than the alpha
    // makes source-over add instead of blend. `Color.alpha` scales only the
    // alpha, so a half-opaque theme background handed to this chain would write
    // bright-and-washed-out rather than faded. Every channel is scaled here.
    const o: f32 = @floatCast(self.window.opacity);
    const b = self.ctx.theme.background;
    return .{ .r = b.r * o, .g = b.g * o, .b = b.b * o, .a = o };
}

/// Whether the window's frames keep their alpha, so the DWM's layer shows
/// behind the client area. A chain made with `CreateSwapChainForHwnd` was
/// measured refusing a premultiplied desc with `DXGI_ERROR_INVALID_CALL`, so
/// such a window gets its chain from `CreateSwapChainForComposition` and a
/// DirectComposition visual (`dcomp.zig`) — still the GPU, unlike
/// `transparent`, which is the CPU's `UpdateLayeredWindow`.
///
/// A fact about the window, not about the material, which can change at any
/// moment: this is fixed at creation and cannot move.
pub fn alphaClient(self: *const Surface) bool {
    return self.window.composition;
}

/// The frame drawn by Direct3D 11 straight into the swap chain's back buffer,
/// from the instances `frame.zig` made. False when there is no renderer: the
/// canvas then draws the frame instead.
/// How many swap chains a window may fail to make before the retrying stops.
/// Enough to ride out a transient failure — a chain that did not fit the
/// window's state, a device busy — and few enough that a permanent one is said
/// once instead of once per frame.
const chain_tries_before_giving_up: u8 = 8;

/// How long to wait between attempts at a swap chain. Long enough that a
/// window which can never have one holds the frame loop instead of spinning it,
/// short enough that a transient failure — a device being reset, a chain that
/// did not fit the window's previous state — is retried by the time a person
/// would notice.
const retry_backoff_seconds: f32 = 0.16;

/// What to do after a swap chain could not be made.
pub const ChainFailure = enum {
    /// Try again, after a pause: the condition may settle.
    retry,
    /// Said once, and then nothing until the window itself changes.
    give_up,
    /// Already given up on — nothing to say, and no frame asked for.
    silent,
};

pub fn chainFailureAction(tries: u8) ChainFailure {
    if (tries <= chain_tries_before_giving_up) return .retry;
    if (tries == chain_tries_before_giving_up + 1) return .give_up;
    return .silent;
}

pub fn paintGpu(self: *Surface, h: w.HWND) bool {
    if (self.no_d3d or self.no_gpu) return false;
    const pw: u32 = @intFromFloat(@max(1, @round(self.size.w * self.scale)));
    const ph: u32 = @intFromFloat(@max(1, @round(self.size.h * self.scale)));
    if (self.presenter == null) {
        self.presenter = d3d.Presenter.initAlpha(h, pw, ph, alphaClient(self)) catch |e| {
            // Not `no_d3d`: that is "this build cannot use Direct3D at all", and
            // it is permanent. This is one failed creation, and the window's own
            // style is what most often causes it — a chain made for a window
            // with no redirection surface does not fit the same window after
            // `setBackdrop` takes the material away, and the next frame's
            // attempt is exactly the one that should succeed. Latching the
            // failure here is what made a material that was switched off and
            // back on stay gone: the frame that would have rebuilt the chain
            // never ran.
            // A failure is worth retrying — a chain made for the wrong window
            // state is the usual cause, and the next frame may fit the right
            // one. But a window that can never have a chain (no DirectComposition
            // device: some RDP sessions, some VMs) would retry at frame rate
            // forever, one warning per frame. The count is what makes a
            // permanent failure settle instead of filling the log; `release`
            // resets it, so a real change to the window gets a fresh attempt.
            self.chain_tries +|= 1;
            switch (chainFailureAction(self.chain_tries)) {
                .retry => {
                    std.log.warn("nanoui: no swap chain for {d}x{d} yet ({d} of {d}): {t}", .{ pw, ph, self.chain_tries, chain_tries_before_giving_up, e });
                    // Backed off, not asked for at once: the retries are for a
                    // condition that settles, and eight frames at refresh rate
                    // is 130 ms. Spacing them means a window that cannot have a
                    // chain either way holds the frame loop rather than spinning
                    // it, and `release` — a material switched off, a device lost
                    // and remade — starts the count again.
                    self.ctx.frameIn(retry_backoff_seconds);
                },
                .give_up => std.log.err("nanoui: this window cannot have a swap chain; its frames have nowhere to go, and it is not retried until the window changes: {t}", .{e}),
                .silent => {},
            }
            nameCpu(self);
            return false;
        };
        // The beat is this swap chain's monitor's from now on.
        @import("surface_pace.zig").updateOutput(self);
        self.display_info = self.presenter.?.displayInfo();
        self.colour_dirty = self.colour != .sdr_srgb;
    }
    const p = &self.presenter.?;
    // The drag state is set before the size is given to the swap chain: a drag
    // that just began defers its first size too, instead of resizing once and
    // then holding still for the rest of the drag.
    p.resizing = self.dragging;
    p.resize(pw, ph) catch |e| {
        std.log.warn("nanoui: the swap chain could not be sized for {d}x{d}: {t}", .{ pw, ph, e });
        // Asked again for the next frame: nothing else will. A failure here is
        // often the previous chain's teardown still being processed, and the
        // next frame is the retry. Without this the window keeps the frame it
        // last managed, and the material never comes back.
        self.requestFrame();
        return false;
    };
    if (self.gpu == null) {
        // The app's cache folder: the shaders' bytecode is kept there
        // (`ui/d3d11_shader_cache.zig`), as the app's other caches are.
        const cache_root = @import("desktop.zig").path(self.gpa, .cache, self.window.app.options.name) catch null;
        defer if (cache_root) |dir| self.gpa.free(dir);
        self.gpu = d3d11.Renderer.initOn(@ptrCast(d3d.Presenter.deviceOf(p)), @ptrCast(d3d.Presenter.contextOf(p)), cache_root) catch {
            self.no_gpu = true;
            nameCpu(self);
            // Asked again for the next frame: `no_gpu` is cleared by `release`,
            // and a composition window has no other path to the screen — a
            // renderer that could not be made once settles into a blank window
            // if nothing is ever asked again.
            self.requestFrame();
            return false;
        };
    }
    const g = &self.gpu.?;
    // A material is drawn by the DWM behind the client area, so the frame is
    // cleared to transparent while one is on: an opaque clear would cover it.
    // Without a material the same chain is cleared to the theme's background —
    // the window still presents through composition, it just has nothing of
    // the DWM's to show through, so `.none` needs no new chain and no style.
    const bg = clearColour(self);
    p.setBackground(bg.r, bg.g, bg.b);
    g.sync(self.text.atlas.mask(), self.text.atlas.generation, self.text.images.pictures(), self.text.images.generation);
    // What the app asked the window to show (`setColour`), at this frame's
    // boundary: no back buffer is held yet (`ResizeBuffers` needs none).
    if (self.colour_dirty) {
        self.colour_dirty = false;
        const display = @import("surface_display.zig");
        switch (display.syncAction(self.colour, p.extended, true, self.display_info.hdr_output)) {
            .set_extended => {
                const was = p.extended;
                _ = p.setExtended(true);
                self.display_info = p.displayInfo();
                if (p.extended != was) self.ctx.changed = true;
            },
            .set_sdr => {
                const was = p.extended;
                _ = p.setExtended(false);
                self.display_info = p.displayInfo();
                if (p.extended != was) self.ctx.changed = true;
            },
            .none => {},
        }
    }
    g.extended = p.extended;
    g.sdr_white_scale = self.display_info.sdr_white_scale;
    // The back buffer is a COM reference: released before the swap chain may
    // be resized, or ResizeBuffers fails with DXGI_ERROR_INVALID_CALL
    // (0x887A0001) because a reference is still held.
    const back = p.backBuffer() catch return false;
    defer back.release();
    // A drag keeps the swap chain at the size it had: the frame is drawn to fit
    // it (the view is laid out for the window, and the part past the buffer is
    // not drawn), so the strip the window grew into shows the clear colour until
    // the drag ends and one ResizeBuffers catches up.
    const draw_w: f32 = @as(f32, @floatFromInt(p.width)) / self.scale;
    const draw_h: f32 = @as(f32, @floatFromInt(p.height)) / self.scale;
    const draw_size: types.Size = .{ .w = @min(self.size.w, draw_w), .h = @min(self.size.h, draw_h) };
    // The frame's textures (`ui.texture`) and multi-stop gradients: uploaded into
    // their slots and sampled during drawing, as the CPU path draws them.
    g.textures = self.ctx.textures.items;
    g.gradients = self.ctx.gradients.items;
    const t_draw = clock.now();
    g.draw(self.instances.items, draw_size, self.scale, bg, @ptrCast(back));
    const t_present = clock.now();
    // The view asks for the present mode; it can change between frames.
    p.vsync = self.ctx.vsync;
    if (self.dump_enabled and self.dumps == 0) {
        // NANOUI_DUMP: the first frame as the GPU drew it, beside the same
        // frame drawn by the CPU, to see that they agree.
        self.dumps += 1;
        dumpGpuFrame(self, g);
    }
    const ok = p.present();
    @import("surface_pace.zig").logDraw(self, (t_present - t_draw) * 1000, (clock.now() - t_present) * 1000, p.vsync);
    self.trace("gpu paint: {d}x{d} px, chain {d}x{d}, {d} draws, present 0x{x:0>8} ok={}", .{ pw, ph, p.width, p.height, self.instances.items.len, p.last_hr, ok });
    if (!ok) {
        // The device was lost: both go, and a new pair gets the frame.
        std.log.warn("nanoui: present failed (0x{x:0>8}): the device and swap chain are made again", .{p.last_hr});
        release(self);
        @import("../ui/d3d11_device.zig").checkLost();
        _ = w.InvalidateRect(h, null, 0);
    }
    return true;
}

/// Writes the GPU's frame and the CPU's of the same instances, for
/// `NANOUI_DUMP`, and says how far apart they are.
fn dumpGpuFrame(self: *Surface, g: *d3d11.Renderer) void {
    const gpa = self.gpa;
    const shot = g.read(gpa) catch return;
    defer shot.deinit(gpa);
    var whole: canvas.Canvas = .{};
    defer whole.deinit(gpa);
    whole.draw(gpa, shown(self));
    const io = self.window.app.io;
    std.log.info("nanoui: GPU frame {d}x{d}", .{ shot.width, shot.height });
    @import("../ui/png.zig").writePng(gpa, io, std.fmt.bufPrint(&self.path_buf, "nanoui-gpu-{d}.png", .{self.dumps}) catch return, shot) catch |e| {
        std.log.warn("nanoui: could not write the GPU frame: {t}", .{e});
        return;
    };
    @import("../ui/png.zig").writePng(gpa, io, std.fmt.bufPrint(&self.path_buf, "nanoui-cpu-{d}.png", .{self.dumps}) catch return, .{ .bytes = whole.bytes, .width = whole.width, .height = whole.height }) catch {};
}

pub fn release(self: *Surface) void {
    if (self.gpu) |*g| g.deinit();
    self.gpu = null;
    if (self.presenter) |*p| p.deinit();
    self.presenter = null;
    // A renderer that could not be made is retried by the next frame that
    // wants one. Latching it is what made one failed creation outlive the
    // reason for it — a device lost at the wrong moment disabled the GPU path
    // for the rest of the window's life, and a composition window has no
    // other path at all.
    self.no_gpu = false;
    // A fresh attempt after a change to the window, even if the last chain
    // could not be made: the reason may be gone with the window's old state.
    self.chain_tries = 0;
}

/// The frame the screen is given is drawn on the CPU: the view names that
/// from the next frame on.
/// What to call the renderer when the GPU is not drawing. A window with no
/// redirection surface has no CPU path either — the canvas would draw into a
/// surface the window does not have — so calling that one "CPU" names a
/// fallback that is not happening. It says what it is instead.
fn nameCpu(self: *Surface) void {
    const name = if (self.window.composition) "DirectComposition (no chain)" else "CPU";
    if (std.mem.eql(u8, self.ctx.renderer, name)) return;
    self.ctx.renderer = name;
    self.ctx.changed = true;
    self.requestFrame();
}

/// The CPU renderer's pixels, presented through the same swap chain: the path
/// taken when there is no Direct3D 11 renderer to draw a frame.
pub fn present(self: *Surface, h: w.HWND) bool {
    if (self.no_d3d) return false;
    const pw: u32 = @intCast(self.pixels.width);
    const ph: u32 = @intCast(self.pixels.height);
    if (self.presenter == null) {
        self.presenter = d3d.Presenter.initAlpha(h, pw, ph, alphaClient(self)) catch |e| {
            std.log.warn("nanoui: no swap chain to present into yet: {t}", .{e});
            return false;
        };
    }
    const p = &self.presenter.?;
    // The CPU's pixels are BGRA8: an scRGB chain goes back first.
    if (p.extended) {
        _ = p.setExtended(false);
        self.colour_dirty = self.colour != .sdr_srgb;
    }
    const bg = clearColour(self);
    // `SetBackgroundColor` only affects a DXGI_SCALING_NONE chain; a composition
    // chain is STRETCH, so the clear below is the only background it has.
    if (!alphaClient(self)) p.setBackground(bg.r, bg.g, bg.b);
    p.upload(self.pixels.bytes, pw, ph) catch |e| {
        std.log.warn("nanoui: the canvas could not reach the swap chain: {t}", .{e});
        p.deinit();
        self.presenter = null;
        return false;
    };
    if (!p.present()) {
        // The device was lost: a new one gets the whole frame.
        std.log.warn("nanoui: presenting the canvas failed (0x{x:0>8}): the chain is made again", .{p.last_hr});
        p.deinit();
        self.presenter = null;
        @import("../ui/d3d11_device.zig").checkLost();
        _ = w.InvalidateRect(h, null, 0);
    }
    return true;
}

/// What the last frame drew, for the damage the CPU path reports to GDI.
pub fn shown(self: *Surface) canvas.Frame {
    // The same colour the GPU path clears to: `present` can carry these pixels
    // into the chain, so the two paths must agree on the background of every
    // window kind — a `transparent` one sends this alpha to the DWM through
    // `UpdateLayeredWindow`, a composition one through its swap chain.
    const clear = if (self.window.transparent) types.Color.transparent else clearColour(self);
    return .{ .instances = self.instances.items, .text = &self.text, .clear = clear, .size = self.size, .scale = self.scale, .textures = self.ctx.textures.items, .gradients = self.ctx.gradients.items };
}

/// A transparent window's frame: drawn by the canvas (only what changed)
/// and given to the system whole, alpha and all (`layered.zig`).
fn presentLayered(self: *Surface, h: w.HWND) void {
    self.pixels.draw(self.gpa, shown(self));
    const px = &self.pixels;
    if (!self.layered.present(h, px.bytes, px.width, px.height, self.window.opacity))
        std.log.warn("nanoui: UpdateLayeredWindow failed", .{});
}

/// Asks Windows to paint the client area again. Called once per frame that
/// is built: a WM_SIZE that already invalidated must not add another, or
/// every size a drag passes through is drawn twice.
pub fn invalidate(self: *Surface) void {
    const h = self.window.hwnd orelse return;
    // A layered window is shown the frame now: no WM_PAINT draws it.
    if (self.window.transparent) return presentLayered(self, h);
    // A GPU frame draws the whole client area, so there is no damage to work
    // out (and no CPU pixels to keep for it). The CPU path still finds what
    // changed.
    if (self.gpu != null) {
        _ = w.InvalidateRect(h, null, 0);
    } else if (self.pixels.damage(shown(self))) |d| {
        const rect: w.RECT = .{ .left = @intCast(d[0]), .top = @intCast(d[1]), .right = @intCast(d[2]), .bottom = @intCast(d[3]) };
        _ = w.InvalidateRect(h, &rect, 0);
    }
}

/// One WM_PAINT: the GPU when it can and the window is opaque, else the
/// canvas and a GDI copy. `WM_PAINT` arrives only when something invalidated,
/// and `BeginPaint` clears the region: painting is the frame's output.
pub fn paint(self: *Surface, h: w.HWND) void {
    var ps: w.PAINTSTRUCT = undefined;
    const dc = w.BeginPaint(h, &ps) orelse return;
    defer _ = w.EndPaint(h, &ps);
    self.paints += 1;
    // A minimized window has the icon's client area and shows nothing of it:
    // sizing the swap chain for that would leave the window blank until the
    // next resize sized it back.
    if (w.IsIconic(h) != 0) return;
    // The size the window really is, read where it is drawn into. A WM_SIZE
    // can be missed (a modal loop pumps its own messages; a hidden window has
    // no client area to speak of) and a frame built for another size draws
    // nothing where the window now is. This is the read a resize does, so a
    // window that would have stayed blank until one is repainted by its own
    // paint.
    const was = self.size;
    const resynced = self.updateSize(h);
    if (resynced) {
        // What a resize would have done, done by the paint: the frame is
        // built for the size the window is now. This firing at all means a
        // size message went missing, which is the bug this paint is here for.
        std.log.warn("nanoui: a paint found the window {d:.0}x{d:.0}, not the frame's {d:.0}x{d:.0}: rebuilt for it", .{ self.size.w, self.size.h, was.w, was.h });
        self.size_dirty = true;
    }
    self.trace("paint: {d:.0}x{d:.0} at {d:.2}, {d} draws, dirty={} in_frame={} gpu={} resynced={}", .{ self.size.w, self.size.h, self.scale, self.instances.items.len, self.size_dirty, self.in_frame, self.gpu != null, resynced });
    // Nothing to draw into (a hidden window): the frame stays as it was.
    if (self.size.w <= 0 or self.size.h <= 0) return;
    // A size arrived since the last frame: build it now, once, however many
    // WM_SIZE messages asked for it. No invalidation: this paint is the
    // drawing, and asking for another would draw every size twice. A paint
    // that arrives while a frame is building (from a message the view pumped)
    // waits for it rather than building over it.
    if (self.size_dirty and !self.in_frame) {
        self.size_dirty = false;
        self.in_frame = true;
        defer self.in_frame = false;
        self.buildFrame();
    }
    if (self.window.transparent) return presentLayered(self, h);
    // The GPU draws the whole frame, and no CPU rasterising happens at all —
    // but not while translucent: `SetLayeredWindowAttributes` has no effect on
    // a DXGI flip-model swap chain, so a GPU frame would not fade. Below 1 the
    // canvas draws the frame and GDI copies the pixels into the layered
    // window, which does show the alpha; at 1 the GPU is picked back up.
    // The canvas can come first on an ordinary window — it has a redirection
    // surface, so `SetDIBitsToDevice` reaches the screen while the driver loads
    // (~150 ms) and the window shows its content without it. A window with a
    // material has no such surface, so there is no such head start: GDI writes
    // into nothing, and the frame is lost.
    //
    // So `paintGpu` is asked whenever the window wants the GPU, whether or not
    // a renderer exists yet — it makes one. Requiring one here is what made a
    // material that had been switched off and on again stay gone: `setBackdrop`
    // drops the renderer and the chain, so the first frame after the material
    // came back fell through to the canvas, which had nowhere to put it, and
    // nothing asked for another frame.
    if (wantsGpu(self) and paintGpu(self, h)) return;
    self.pixels.draw(self.gpa, shown(self));
    const px = &self.pixels;
    if (px.bytes.len == 0) return;
    // The swap chain can show the canvas's pixels too — but never on a
    // layered window, for the same reason `paintGpu` stands down above.
    if (wantsGpu(self) and self.presenter != null and present(self, h)) return;
    // A negative height: rows from the top, as the renderer writes them.
    // GDI copies only what was invalidated.
    const info: w.BITMAPINFOHEADER = .{ .biWidth = @intCast(px.width), .biHeight = -@as(i32, @intCast(px.height)) };
    _ = w.SetDIBitsToDevice(dc, 0, 0, @intCast(px.width), @intCast(px.height), 0, 0, 0, @intCast(px.height), px.bytes.ptr, &info, 0);
    // The frame is on the window: the GPU is made behind the next one.
    if (wantsGpu(self) and self.presenter == null) _ = paintGpu(self, h);
}

/// `NANOUI_DUMP`, on F12: draws the frame whole beside what the canvas
/// holds and says whether they differ. Only when asked: it costs a frame.
pub fn verify(self: *Surface) void {
    const gpa = self.gpa;
    const px = &self.pixels;
    if (px.bytes.len == 0) return;
    const whole_bytes = gpa.alloc(u8, px.bytes.len) catch return;
    defer gpa.free(whole_bytes);
    const whole: gpu.Pixels = .{ .bytes = whole_bytes, .width = px.width, .height = px.height };
    var pictures = self.text.images.pictures();
    pictures.textures = self.ctx.textures.items;
    pictures.gradients = self.ctx.gradients.items;
    raster.draw(whole, self.instances.items, self.text.atlas.mask(), pictures, self.scale, self.ctx.theme.background);
    var differ: usize = 0;
    for (whole_bytes, px.bytes) |a, b| {
        if (a != b) differ += 1;
    }
    if (differ == 0 and self.dumps > 0) return;
    const n = self.dumps;
    self.dumps += 1;
    const io = std.Io.Threaded.global_single_threaded.io();
    const shot: gpu.Pixels = .{ .bytes = px.bytes, .width = px.width, .height = px.height };
    var name: [128]u8 = undefined;
    @import("../ui/png.zig").writePng(gpa, io, std.fmt.bufPrint(&name, "nanoui-canvas-{d}.png", .{n}) catch return, shot) catch |e| {
        std.debug.print("nanoui: canvas dump failed: {t}\n", .{e});
    };
    @import("../ui/png.zig").writePng(gpa, io, std.fmt.bufPrint(&name, "nanoui-whole-{d}.png", .{n}) catch return, whole) catch |e| {
        std.debug.print("nanoui: whole dump failed: {t}\n", .{e});
    };
    std.debug.print("nanoui: dumped {d}x{d} frame {d}: canvas vs whole redraw differ in {d} of {d} bytes\n", .{ px.width, px.height, n, differ, px.bytes.len });
}
