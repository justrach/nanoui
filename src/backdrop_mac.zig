//! AppKit window materials. Wrap the whole content view so a WebView stage
//! and its Metal overlay keep their relative positions when the material changes.
const objc = @import("objc.zig");
const Window = @import("window.zig").Window;
const Backdrop = @import("window_types.zig").Backdrop;

fn preferred() Backdrop {
    if (objc.classOpt("NSGlassEffectView") != null) return .liquid_glass; // macOS 26+
    // NSVisualEffectView dates from 10.10, but underWindowBackground
    // arrived in macOS 10.14.
    const Version = extern struct { major: objc.NSInteger, minor: objc.NSInteger, patch: objc.NSInteger = 0 };
    const info = objc.msg(objc.Object, objc.class("NSProcessInfo"), "processInfo", .{});
    return if (objc.msg(bool, info, "isOperatingSystemAtLeastVersion:", .{Version{ .major = 10, .minor = 14 }})) .vibrancy else .none;
}

fn resolve(b: Backdrop, available: Backdrop) Backdrop {
    return switch (b) {
        .auto, .liquid_glass => available,
        .blur, .vibrancy => if (available.isMaterial()) .vibrancy else .none,
        else => .none,
    };
}

pub fn effective(b: Backdrop) Backdrop {
    return if (b == .none) .none else resolve(b, preferred());
}

test "Backdrop: macOS prefers regular glass, falls back to vibrancy and keeps blur on vibrancy" {
    const expect = @import("std").testing.expectEqual;
    for ([_]Backdrop{ .auto, .liquid_glass }) |b| {
        try expect(Backdrop.liquid_glass, resolve(b, .liquid_glass));
        try expect(Backdrop.vibrancy, resolve(b, .vibrancy));
        try expect(Backdrop.none, resolve(b, .none));
    }
    for ([_]Backdrop{ .blur, .vibrancy }) |b| {
        try expect(Backdrop.vibrancy, resolve(b, .liquid_glass));
        try expect(Backdrop.vibrancy, resolve(b, .vibrancy));
        try expect(Backdrop.none, resolve(b, .none));
    }
    for ([_]Backdrop{ .none, .mica, .acrylic, .mica_alt, .tabbed, .background_effect }) |b|
        try expect(Backdrop.none, resolve(b, .liquid_glass));
}

/// The corners of a popover's content, and of the material under it.
pub const popover_radius: objc.CGFloat = 12;

const EdgeInsets = extern struct { top: objc.CGFloat, left: objc.CGFloat, bottom: objc.CGFloat, right: objc.CGFloat };

/// `NSVisualEffectView.maskImage`: a rounded rectangle that stretches by its
/// middle, drawn at the scale it is shown at. The window's shadow follows it.
fn popoverMask() objc.Object {
    const r = popover_radius;
    var draw = objc.BlockRet(u8, &.{objc.CGRect}, objc.BOOL).init(&mask_ctx, drawMask);
    const image = objc.msg(objc.Object, objc.class("NSImage"), "imageWithSize:flipped:drawingHandler:", .{
        objc.CGSize{ .width = 2 * r + 1, .height = 2 * r + 1 }, objc.NO, &draw,
    });
    objc.msg(void, image, "setCapInsets:", .{EdgeInsets{ .top = r, .left = r, .bottom = r, .right = r }});
    // To stretch, not to tile: 0 on Intel, and iOS's 1 on Apple silicon.
    objc.msg(void, image, "setResizingMode:", .{@as(objc.NSInteger, if (@import("builtin").cpu.arch == .x86_64) 0 else 1)});
    return image;
}

/// AppKit keeps the block, and this with it: the drawing needs nothing.
var mask_ctx: u8 = 0;

fn drawMask(_: *u8, rect: objc.CGRect) objc.BOOL {
    objc.msg(void, objc.msg(objc.Object, objc.class("NSColor"), "blackColor", .{}), "setFill", .{});
    objc.msg(void, objc.msg(objc.Object, objc.class("NSBezierPath"), "bezierPathWithRoundedRect:xRadius:yRadius:", .{
        rect, popover_radius, popover_radius,
    }), "fill", .{});
    return objc.YES;
}

/// The effect view owns the content. Only the original window colour needs
/// an extra retain until the material is turned off or the window closes.
pub const Saved = struct {
    content: objc.Object,
    color: objc.Object,
    was_opaque: bool,
};

/// Also used when a WebView stage takes the place of the Metal view.
pub fn setContent(w: *Window, content: objc.Object) void {
    const saved = if (w.backdrop_saved) |*s| s else return objc.msg(void, w.nswindow, "setContentView:", .{content});
    saved.content = content;
    const effect = objc.msg(objc.Object, w.nswindow, "contentView", .{});
    objc.msg(void, content, "setFrame:", .{objc.msg(objc.CGRect, effect, "bounds", .{})});
    objc.msg(void, content, "setAutoresizingMask:", .{@as(objc.NSUInteger, 2 | 16)});
    if (w.backdrop == .liquid_glass) {
        objc.msg(void, effect, "setContentView:", .{content});
    } else {
        objc.msg(void, effect, "addSubview:", .{content});
    }
}

pub fn apply(w: *Window, previous: Backdrop) void {
    if (w.backdrop == previous) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const win = w.nswindow;
    const responder = objc.msg(?objc.Object, win, "firstResponder", .{});
    if (responder) |r| _ = objc.retain(r);
    defer if (responder) |r| objc.release(r);
    const root = objc.msg(objc.Object, win, "contentView", .{});
    const content = objc.retain(if (w.backdrop_saved) |s| s.content else root);
    defer objc.release(content);
    if (w.backdrop_saved == null) {
        w.backdrop_saved = .{
            .content = content,
            .color = objc.retain(objc.msg(objc.Object, win, "backgroundColor", .{})),
            .was_opaque = objc.msg(bool, win, "isOpaque", .{}),
        };
        objc.msg(void, win, "setOpaque:", .{objc.NO});
        objc.msg(void, win, "setBackgroundColor:", .{objc.msg(objc.Object, objc.class("NSColor"), "clearColor", .{})});
    } else if (previous == .liquid_glass) {
        objc.msg(void, root, "setContentView:", .{@as(?objc.Object, null)});
    } else {
        objc.msg(void, content, "removeFromSuperview", .{});
    }
    if (w.backdrop == .none) {
        const saved = w.backdrop_saved.?;
        w.backdrop_saved = null;
        objc.msg(void, win, "setBackgroundColor:", .{saved.color});
        objc.msg(void, win, "setOpaque:", .{saved.was_opaque});
        objc.release(saved.color);
    } else {
        const cls = if (w.backdrop == .liquid_glass) objc.class("NSGlassEffectView") else objc.class("NSVisualEffectView");
        const bounds = objc.msg(objc.CGRect, root, "bounds", .{});
        const effect = objc.msg(objc.Object, objc.msg(objc.Object, cls, "alloc", .{}), "initWithFrame:", .{bounds});
        defer objc.release(effect);
        if (w.backdrop == .liquid_glass) {
            objc.msg(void, effect, "setStyle:", .{@as(objc.NSInteger, 0)}); // regular
            // macOS 26+: below a system title bar the top edge is an internal
            // seam. Let the titled window clip the glass to its outer corners.
            if (w.title_bar == .popover)
                objc.msg(void, effect, "setCornerRadius:", .{popover_radius})
            else if (w.title_bar == .default and objc.msg(objc.NSUInteger, win, "styleMask", .{}) & 1 != 0)
                objc.msg(void, effect, "setCornerRadius:", .{@as(objc.CGFloat, 0)});
        } else {
            objc.msg(void, effect, "setBlendingMode:", .{@as(objc.NSInteger, 0)}); // behindWindow
            objc.msg(void, effect, "setMaterial:", .{@as(objc.NSInteger, 21)}); // underWindowBackground
            // A popover's window has no frame of its own to clip the material.
            if (w.title_bar == .popover) objc.msg(void, effect, "setMaskImage:", .{popoverMask()});
        }
        objc.msg(void, win, "setContentView:", .{effect});
    }
    setContent(w, content);
    if (responder) |r| _ = objc.msg(bool, win, "makeFirstResponder:", .{r});
}
