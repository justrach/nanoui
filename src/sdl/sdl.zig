//! nanoui.sdl: native UI in an SDL 2 window, for Linux devices that have
//! SDL and OpenGL ES 3 but no GTK (set-top boxes, TVs, kiosks). It is not
//! an `App` host: no menus, dialogs, trays or pages; one window shows one
//! view, and the app runs the loop (`Surface.run`, or `Surface.pump` from
//! its own). SDL is loaded with dlopen when the surface is made.
//!
//! ```zig
//! const s = try nanoui.sdl.Surface.create(gpa, .init(&state, State.view), .{ .fullscreen = true, .dpad = true });
//! defer s.destroy();
//! s.run();
//! ```
pub const Surface = @import("surface.zig").Surface;
pub const Options = @import("surface.zig").Options;
pub const KeyHook = @import("surface.zig").KeyHook;
pub const KeyAlias = @import("surface.zig").KeyAlias;
pub const Error = @import("surface.zig").Error;

/// SDL's keycodes, as `Options.on_key` gets them and `key_aliases` names
/// them: a character is itself, and the keys with none are these.
pub const keycode = struct {
    const c = @import("c.zig");
    pub const enter = c.K_RETURN;
    pub const escape = c.K_ESCAPE;
    /// A remote's or a keyboard's Back (SDL's AC_BACK).
    pub const back = c.K_AC_BACK;
    pub const left = c.K_LEFT;
    pub const right = c.K_RIGHT;
    pub const up = c.K_UP;
    pub const down = c.K_DOWN;
    /// The keycode of a key that has only a scancode.
    pub const ofScancode = c.scancodeKey;
};

/// Registers the DejaVu Sans fonts nanoui carries (regular and bold), as
/// the web host does: a device may have no fonts installed, or none with
/// the scripts the view shows. About 1.4 MB in the binary.
pub fn registerBundledFonts() bool {
    const ui = @import("../ui/ui.zig");
    return ui.registerFont(@embedFile("../ui/web_fonts/DejaVuSans.ttf")) and
        ui.registerFont(@embedFile("../ui/web_fonts/DejaVuSans-Bold.ttf"));
}

test {
    _ = @import("c.zig");
    _ = @import("keys.zig");
    _ = @import("loop.zig");
    _ = @import("spatial.zig");
    _ = @import("surface.zig");
    _ = @import("tests_sdl.zig");
    _ = @import("tests_loop.zig");
    _ = @import("tests_pointer.zig");
    _ = @import("tests_dpad.zig");
}
