//! The macOS surface's size and scale: its view's bounds in points, and how
//! many pixels the drawable has for each of them. That is the window's
//! backing scale, times `render_scale` when an app asks for fewer pixels
//! than the display has: the drawable is then smaller than the view and
//! the system scales it as it composites, on the display's own scaler when
//! the window is full screen and opaque (direct to display). Text and
//! images are rasterized for the drawable's pixels, so nothing is drawn
//! that the drawable can't hold.
const std = @import("std");
const objc = @import("../objc.zig");
const link_pace = @import("surface_pacing.zig");
const Surface = @import("surface.zig").Surface;

/// The least and most of the backing pixels a drawable may have.
pub const min_render_scale: f32 = 0.25;
pub const max_render_scale: f32 = 1;

/// `scale` as a surface keeps it: within the limits, 1 for what isn't a number.
pub fn clamp(scale: f32) f32 {
    if (!std.math.isFinite(scale)) return 1;
    return std.math.clamp(scale, min_render_scale, max_render_scale);
}

/// Reads the view's bounds and the window's backing scale, and sizes the
/// drawable for them.
pub fn update(self: *Surface) void {
    const b = objc.msg(objc.CGRect, self.nsview, "bounds", .{});
    self.size = .{ .w = @floatCast(b.size.width), .h = @floatCast(b.size.height) };
    const backing: f32 = @floatCast(objc.msg(f64, self.window.nswindow, "backingScaleFactor", .{}));
    self.scale = backing * self.render_scale;
    self.text.setScale(self.scale);
    self.renderer.resize(self.size, self.scale);
    self.geometry_changed = true;
    link_pace.updateMaxFps(self);
}

pub fn screenChanged(self: *Surface) void {
    link_pace.updateMaxFps(self);
}

/// The drawable's share of the backing pixels, each way: 1 is every pixel
/// of the display, 0.5 a quarter of them. The next frame is drawn at it.
pub fn setRenderScale(self: *Surface, scale: f32) void {
    const s = clamp(scale);
    if (s == self.render_scale) return;
    self.render_scale = s;
    // A released surface (hidden, occluded) keeps its 1 pixel drawable:
    // `visible` sizes it again at the new scale.
    if (self.released) {
        const backing: f32 = @floatCast(objc.msg(f64, self.window.nswindow, "backingScaleFactor", .{}));
        self.scale = backing * s;
        self.text.setScale(self.scale);
        return;
    }
    update(self);
    self.requestFrame();
}
