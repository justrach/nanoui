//! The macOS surface's theme and matching AppKit window appearance.
const std = @import("std");
const objc = @import("../objc.zig");
const Theme = @import("theme.zig").Theme;
const Color = @import("types.zig").Color;
const Surface = @import("surface.zig").Surface;

pub const Appearance = enum { unset, system, light, dark };

pub fn refresh(self: *Surface) void {
    const appearance = objc.msg(objc.Object, self.nsview, "effectiveAppearance", .{});
    const name = objc.fromNSString(objc.msg(?objc.Object, appearance, "name", .{}));
    self.cached_theme = if (std.mem.indexOf(u8, name, "Dark") != null) Theme.dark_theme else Theme.light;
}

pub fn theme(self: *Surface) Theme {
    return self.theme_override orelse self.theme_chosen orelse self.cached_theme;
}

pub fn updateBackground(self: *Surface) void {
    const active = self.window.backdrop.isMaterial() and !self.ctx.access.reduce_transparency;
    const alpha = self.transparent or active;
    if (self.layer_alpha != alpha) {
        self.layer_alpha = alpha;
        self.renderer.setOpaque(!alpha);
    }
    self.ctx.transparent_root = alpha;
    self.ctx.root_alpha = if (active) self.window.backdrop_tint.opacity else 0;
}

/// What the frame is drawn over. A view may skip its root background in any
/// window (`Context.transparent_root`): the layer decides, not the view.
pub fn clearColor(self: *Surface) Color {
    return if (self.layer_alpha) .transparent else self.ctx.theme.background;
}

/// Keeps the title bar and AppKit controls in sync; auto inherits again.
pub fn apply(self: *Surface) void {
    const forced = self.theme_override orelse self.theme_chosen;
    const want: Appearance = if (forced) |t| (if (t.dark) .dark else .light) else .system;
    if (want == self.applied_appearance) return;
    self.applied_appearance = want;
    applyWindow(self.window.nswindow, forced);
    // Auto falls back to what the window inherits now.
    refresh(self);
}

/// macOS 10.14+: AppKit draws both the title bar and the material behind
/// a native view or WKWebView. Nil restores the inherited appearance.
pub fn applyWindow(window: objc.Object, choice: ?Theme) void {
    const appearance: ?objc.Object = if (choice) |t|
        objc.msg(?objc.Object, objc.class("NSAppearance"), "appearanceNamed:", .{
            objc.nsString(if (t.dark) "NSAppearanceNameDarkAqua" else "NSAppearanceNameAqua"),
        })
    else
        null;
    objc.msg(void, window, "setAppearance:", .{appearance});
}
