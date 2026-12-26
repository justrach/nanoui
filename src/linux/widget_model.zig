//! Widget-style windows on Linux, decided without GTK or a display: an
//! overlay kept above other windows (`always_on_top`), on every workspace
//! (`all_spaces`), out of the taskbar (`skip_taskbar`), with no frame
//! (`decorations = false`) and letting clicks through (`ignores_mouse`).
//! What each asks of GTK, the X server or the compositor is here, so every
//! host tests it; `window_widget.zig` carries it out.
//!
//! - GTK 3 has calls for all of it (keep above, stick, the skip hints, an
//!   input shape), and keeps them across a hide and show.
//! - GTK 4 dropped keep-above, stick and the skip hints, and writes the
//!   window's `_NET_WM_STATE` afresh each time it maps it. On X11 nanoui
//!   adds its states itself once GTK has mapped the window: to the property
//!   and, for a window manager that already holds the window, by the client
//!   message the EWMH asks for. The input region is GDK's on both.
//! - Wayland's xdg-shell has no request for above or every workspace. A
//!   layer surface (gtk4-layer-shell, on a compositor with the layer-shell
//!   protocol) is both, so an undecorated window that asks for both becomes
//!   one. Where there are no layer surfaces and the overlay is made before
//!   GTK starts, GTK starts on XWayland (`prefersX11`); elsewhere the
//!   window stays ordinary and a warning says so.
//! - GTK 4 neither places a window nor says where it is; on X11 nanoui does
//!   both for an unframed one (`place_model.zig`, `widget_place.zig`).
//! - A tiling window manager places and frames every ordinary window. An
//!   overlay says it is a utility window (`utility`), which i3, Sway (for
//!   an XWayland window) and Awesome float without a rule in the user's
//!   configuration; `x11.setUtility` says what bspwm needs besides. Not
//!   under a manager that only stacks windows (`stacks`).
const std = @import("std");
const window_types = @import("../window_types.zig");

/// The options that make a window widget-like, read once at creation and
/// kept current by `Window.setAlwaysOnTop` and `Window.setIgnoresMouse`.
pub const Want = struct {
    always_on_top: bool = false,
    all_spaces: bool = false,
    decorations: bool = true,
    ignores_mouse: bool = false,
    skip_taskbar: bool = false,
    /// The app asked for a layer surface itself (`Options.layer_shell`).
    layer_shell: bool = false,

    pub fn of(options: anytype) Want {
        return .{
            .always_on_top = options.always_on_top,
            .all_spaces = options.all_spaces,
            .decorations = options.decorations,
            .ignores_mouse = options.ignores_mouse,
            .skip_taskbar = options.skip_taskbar,
            .layer_shell = options.layer_shell != null,
        };
    }

    /// Nothing here is asked: the window is ordinary, and nanoui leaves it
    /// to GTK exactly as before.
    pub fn ordinary(w: Want) bool {
        return !w.always_on_top and !w.all_spaces and !w.ignores_mouse and !w.skip_taskbar;
    }
};

pub const Toolkit = enum { gtk3, gtk4 };

/// What the window is shown by: an X server (X11, or XWayland when GTK picks
/// it), or a Wayland compositor directly.
pub const Session = enum { x11, wayland };

/// Wayland: whether the window becomes a layer surface without asking for
/// one: above ordinary windows and on every workspace is what it wants, and
/// it has no frame, so nothing a layer surface lacks (a title bar, being
/// moved by hand) is lost. An app that wants one otherwise says so with
/// `Options.layer_shell`.
pub fn wantsLayer(w: Want) bool {
    return !w.layer_shell and w.always_on_top and w.all_spaces and !w.decorations;
}

/// X11: the window says it is a utility window (`_NET_WM_WINDOW_TYPE_UTILITY`)
/// rather than an ordinary one, so a tiling window manager floats it, with
/// no rule of the user's. Only an unframed window kept above that also asked
/// to stay out of the task list: managers leave utility windows out of it
/// (and out of Alt-Tab), which an app that didn't ask would not expect.
pub fn utility(w: Want) bool {
    return w.always_on_top and w.skip_taskbar and !w.decorations;
}

/// Managers that stack windows, by the name they give themselves
/// (`_NET_WM_NAME`); Cinnamon's, Budgie's and elementary's start with
/// Mutter's. They leave an overlay as it is (an extension of theirs may
/// tile: Pop Shell, Krohnkite), so it needn't say it is a utility window,
/// and would lose by it: Mutter and Openbox refuse one the full screen, and
/// KWin and Xfwm4 tie it to its app's other windows.
const stackers = [_][]const u8{
    "Mutter",   "GNOME Shell", "Muffin",  "KWin",  "Xfwm4",         "Openbox", "Marco",
    "Metacity", "Compiz",      "Fluxbox", "IceWM", "Enlightenment", "JWM",     "Weston",
};

pub fn stacks(manager: []const u8) bool {
    for (stackers) |name| if (std.ascii.startsWithIgnoreCase(manager, name)) return true;
    return false;
}

/// What the environment says before GTK starts.
pub const Env = struct {
    /// `WAYLAND_DISPLAY` and `DISPLAY` name one.
    wayland: bool,
    x11: bool,
    /// `GDK_BACKEND` is set: the user, or the app, has chosen.
    backend_chosen: bool,
    /// `WAYLAND_SOCKET` is set: the compositor started the app itself, over
    /// a connection that is GTK's to take and can be taken only once.
    handed_over: bool = false,
};

/// Whether GTK should start on XWayland for an overlay (`wantsLayer`): in a
/// Wayland session with an X server beside it and no layer surfaces
/// (`layers`), where xdg-shell would leave it an ordinary window.
pub fn prefersX11(env: Env, layers: bool) bool {
    return env.wayland and env.x11 and !env.backend_chosen and !env.handed_over and !layers;
}

/// The layer surface that stands in for such a window: in the overlay layer
/// (above full-screen windows too, as the Mac keeps an all-Spaces floating
/// window beside them), placed at `x`, `y` from the output's top left when
/// both are given and centered otherwise, and never taking the keyboard
/// when it lets clicks through.
pub fn layerFor(w: Want, x: ?f64, y: ?f64) window_types.LayerShell {
    var ls: window_types.LayerShell = .{
        .layer = .overlay,
        .keyboard = if (w.ignores_mouse) .none else .on_demand,
    };
    if (x != null and y != null) {
        ls.anchor_left = true;
        ls.anchor_top = true;
        ls.margin_left = clampPoint(x.?);
        ls.margin_top = clampPoint(y.?);
    }
    return ls;
}

fn clampPoint(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), 0, std.math.maxInt(i32)));
}

/// The `_NET_WM_STATE` atoms nanoui adds itself after GTK maps the window.
pub const States = struct {
    above: bool = false,
    sticky: bool = false,
    skip_taskbar: bool = false,
    skip_pager: bool = false,

    pub fn any(s: States) bool {
        return s.above or s.sticky or s.skip_taskbar or s.skip_pager;
    }

    /// The atoms' names, in a fixed order.
    pub fn names(s: States, buf: *[4][*:0]const u8) []const [*:0]const u8 {
        var n: usize = 0;
        if (s.above) add(buf, &n, "_NET_WM_STATE_ABOVE");
        if (s.sticky) add(buf, &n, "_NET_WM_STATE_STICKY");
        if (s.skip_taskbar) add(buf, &n, "_NET_WM_STATE_SKIP_TASKBAR");
        if (s.skip_pager) add(buf, &n, "_NET_WM_STATE_SKIP_PAGER");
        return buf[0..n];
    }

    fn add(buf: *[4][*:0]const u8, n: *usize, name: [*:0]const u8) void {
        buf[n.*] = name;
        n.* += 1;
    }
};

/// What nanoui writes to the X server itself. Only GTK 4 on X11, and not
/// for a layer surface: GTK 3 has calls of its own, Wayland has no such
/// state.
pub fn ewmhStates(w: Want, toolkit: Toolkit, session: Session, layer: bool) States {
    if (toolkit != .gtk4 or session != .x11 or layer) return .{};
    return .{
        .above = w.always_on_top,
        .sticky = w.all_spaces,
        .skip_taskbar = w.skip_taskbar,
        .skip_pager = w.skip_taskbar,
    };
}

/// `_NET_WM_DESKTOP` is set to every desktop (`all_desktops`) by nanoui itself.
pub fn ewmhAllDesktops(w: Want, toolkit: Toolkit, session: Session, layer: bool) bool {
    return ewmhStates(w, toolkit, session, layer).sticky;
}

/// `_NET_WM_DESKTOP`'s value for every desktop.
pub const all_desktops: u32 = 0xFFFFFFFF;

/// What the window asked for and can't have where it is shown.
pub const Gaps = struct {
    above: bool = false,
    all_spaces: bool = false,
    skip_taskbar: bool = false,

    pub fn any(g: Gaps) bool {
        return g.above or g.all_spaces or g.skip_taskbar;
    }
};

/// Wayland, unless the window is a layer surface: the compositor decides
/// stacking, workspaces and the task list, and xdg-shell lets no window ask.
pub fn gaps(w: Want, session: Session, layer: bool) Gaps {
    if (session == .x11 or layer) return .{};
    return .{ .above = w.always_on_top, .all_spaces = w.all_spaces, .skip_taskbar = w.skip_taskbar };
}

/// A `_NET_WM_STATE` client message's five longs (EWMH): the action, up to
/// two atoms, and a source indication of 1, an application.
pub const Action = enum(u2) { remove = 0, add = 1, toggle = 2 };

pub fn stateMessage(action: Action, first: u64, second: u64) [5]u64 {
    return .{ @backingInt(action), first, second, 1, 0 };
}

/// A `_NET_WM_DESKTOP` client message's five longs.
pub fn desktopMessage(desktop: u32) [5]u64 {
    return .{ desktop, 1, 0, 0, 0 };
}

/// The atoms of `wanted` that `have` lacks, into `out`: what to append to a
/// state GTK has just written, without listing one twice.
pub fn missing(have: []const u64, wanted: []const u64, out: []u64) []u64 {
    var n: usize = 0;
    for (wanted) |a| {
        if (std.mem.indexOfScalar(u64, have, a) != null) continue;
        if (std.mem.indexOfScalar(u64, out[0..n], a) != null) continue;
        if (n == out.len) break;
        out[n] = a;
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

test "an ordinary window asks nothing of anyone" {
    const w: Want = .{};
    try testing.expect(w.ordinary());
    try testing.expect(!wantsLayer(w));
    for ([_]Toolkit{ .gtk3, .gtk4 }) |t| for ([_]Session{ .x11, .wayland }) |s| {
        try testing.expect(!ewmhStates(w, t, s, false).any());
        try testing.expect(!gaps(w, s, false).any());
    };
    // Decorations alone are GTK's (the Motif hints), not a widget's.
    try testing.expect((Want{ .decorations = false }).ordinary());
}

test "GTK 4 on X11 writes the states GTK 4 dropped; GTK 3 and Wayland don't" {
    const w: Want = .{ .always_on_top = true, .all_spaces = true, .skip_taskbar = true };
    const s = ewmhStates(w, .gtk4, .x11, false);
    try testing.expect(s.above and s.sticky and s.skip_taskbar and s.skip_pager);
    try testing.expect(ewmhAllDesktops(w, .gtk4, .x11, false));
    var buf: [4][*:0]const u8 = undefined;
    const names = s.names(&buf);
    try testing.expectEqual(@as(usize, 4), names.len);
    try testing.expectEqualStrings("_NET_WM_STATE_ABOVE", std.mem.span(names[0]));
    try testing.expectEqualStrings("_NET_WM_STATE_STICKY", std.mem.span(names[1]));

    try testing.expect(!ewmhStates(w, .gtk3, .x11, false).any());
    try testing.expect(!ewmhStates(w, .gtk4, .wayland, false).any());
    try testing.expect(!ewmhStates(w, .gtk4, .x11, true).any());
    try testing.expect(!ewmhAllDesktops(.{ .always_on_top = true }, .gtk4, .x11, false));
    try testing.expectEqual(@as(usize, 1), (States{ .above = true }).names(&buf).len);
}

test "an undecorated window above everything on every workspace is a layer surface on Wayland" {
    const overlay: Want = .{ .always_on_top = true, .all_spaces = true, .decorations = false, .ignores_mouse = true };
    try testing.expect(wantsLayer(overlay));
    // A frame, or only one of the two, keeps it a window.
    try testing.expect(!wantsLayer(.{ .always_on_top = true, .all_spaces = true }));
    try testing.expect(!wantsLayer(.{ .always_on_top = true, .decorations = false }));
    try testing.expect(!wantsLayer(.{ .all_spaces = true, .decorations = false }));
    // The app's own layer surface wins.
    var own = overlay;
    own.layer_shell = true;
    try testing.expect(!wantsLayer(own));

    const centered = layerFor(overlay, null, null);
    try testing.expectEqual(window_types.LayerShellLayer.overlay, centered.layer);
    try testing.expectEqual(window_types.KeyboardMode.none, centered.keyboard);
    try testing.expect(!centered.anchor_left and !centered.anchor_top and !centered.anchor_right and !centered.anchor_bottom);
    try testing.expect(!centered.exclusive and centered.exclusive_zone == null);

    const placed = layerFor(.{ .always_on_top = true, .all_spaces = true, .decorations = false }, 40.4, 12);
    try testing.expect(placed.anchor_left and placed.anchor_top and !placed.anchor_right and !placed.anchor_bottom);
    try testing.expectEqual(@as(i32, 40), placed.margin_left);
    try testing.expectEqual(@as(i32, 12), placed.margin_top);
    try testing.expectEqual(window_types.KeyboardMode.on_demand, placed.keyboard);
    // Only one of the two: centered, as an ordinary window would be.
    try testing.expect(!layerFor(overlay, 10, null).anchor_left);
    try testing.expectEqual(@as(i32, 0), layerFor(overlay, -5, 3).margin_left);
}

test "an unframed window above others and out of the task list is a utility window" {
    const overlay: Want = .{ .always_on_top = true, .skip_taskbar = true, .decorations = false };
    try testing.expect(utility(overlay));
    try testing.expect(!utility(.{}));
    // Each part is asked for: a manager takes a utility window off the task list.
    try testing.expect(!utility(.{ .always_on_top = true, .decorations = false }));
    try testing.expect(!utility(.{ .always_on_top = true, .all_spaces = true, .decorations = false }));
    try testing.expect(!utility(.{ .always_on_top = true, .skip_taskbar = true }));
    try testing.expect(!utility(.{ .skip_taskbar = true, .decorations = false }));
}

test "only a manager that may tile has to be told that an overlay floats" {
    for ([_][]const u8{ "i3", "bspwm", "awesome", "wlroots wm", "xmonad", "qtile", "dwm", "" }) |name| try testing.expect(!stacks(name));
    for ([_][]const u8{ "Mutter", "Mutter (Muffin)", "GNOME Shell", "KWin", "Xfwm4", "Openbox", "Metacity (Marco)", "IceWM 3.4.5" }) |name| try testing.expect(stacks(name));
}

test "an overlay starts on XWayland only where Wayland has no layer surface for it" {
    const both: Env = .{ .wayland = true, .x11 = true, .backend_chosen = false };
    try testing.expect(prefersX11(both, false));
    try testing.expect(!prefersX11(both, true));
    // The user's choice stands, and there has to be an X server to go to.
    try testing.expect(!prefersX11(.{ .wayland = true, .x11 = true, .backend_chosen = true }, false));
    try testing.expect(!prefersX11(.{ .wayland = true, .x11 = false, .backend_chosen = false }, false));
    // A connection the compositor handed over is left for GTK.
    try testing.expect(!prefersX11(.{ .wayland = true, .x11 = true, .backend_chosen = false, .handed_over = true }, false));
    // An X11 session is one already.
    try testing.expect(!prefersX11(.{ .wayland = false, .x11 = true, .backend_chosen = false }, false));
}

test "Wayland says what it can't do, unless a layer surface does it" {
    const w: Want = .{ .always_on_top = true, .all_spaces = true, .skip_taskbar = true, .ignores_mouse = true };
    const g = gaps(w, .wayland, false);
    try testing.expect(g.above and g.all_spaces and g.skip_taskbar);
    try testing.expect(!gaps(w, .wayland, true).any());
    try testing.expect(!gaps(w, .x11, false).any());
    // Letting clicks through is an input region, which Wayland has.
    try testing.expect(!gaps(.{ .ignores_mouse = true }, .wayland, false).any());
}

test "client messages and the merged state" {
    try testing.expectEqual([5]u64{ 1, 7, 0, 1, 0 }, stateMessage(.add, 7, 0));
    try testing.expectEqual([5]u64{ 0, 7, 9, 1, 0 }, stateMessage(.remove, 7, 9));
    try testing.expectEqual([5]u64{ 0xFFFFFFFF, 1, 0, 0, 0 }, desktopMessage(all_desktops));

    var out: [4]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 3, 4 }, missing(&.{ 1, 2 }, &.{ 3, 2, 4, 3 }, &out));
    try testing.expectEqual(@as(usize, 0), missing(&.{ 1, 2 }, &.{ 2, 1 }, &out).len);
    try testing.expectEqualSlices(u64, &.{5}, missing(&.{}, &.{5}, &out));
}
