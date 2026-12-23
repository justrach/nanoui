//! A material the system draws behind a window's client area: Windows 11's
//! Mica, Acrylic and Tabbed backdrops (`DWMWA_SYSTEMBACKDROP_TYPE`).
//!
//! The system draws a backdrop *under* the client area, so the area must let
//! it through: the surface presents with alpha through a composition swap
//! chain (`dcomp.zig`) and clears to transparent, which `surface_gpu` asks
//! by `b.isMaterial()` on the window's own backdrop. Because the material is
//! window-wide, the client is the whole window: the window is made without
//! `WS_CAPTION` (`chrome.baseStyle`) and its `WM_NCCALCSIZE` returns no frame
//! at all, or the material would show as a rim around the content.
//!
//! The material is window-wide from `DWMWA_SYSTEMBACKDROP_TYPE` alone — there
//! is no `DwmExtendFrameIntoClientArea` call. That API re-establishes the
//! DWM's frame over the client area, caption buttons and all, and per the
//! `WM_NCCALCSIZE` docs returning 0 "does not affect frames that are extended
//! into the client area using the DwmExtendFrameIntoClientArea function".
//!
//! **The tint is the app's, not the system's.** `DWMWA_SYSTEMBACKDROP_TYPE`
//! has no colour or strength of its own — the material takes both from the
//! theme and the wallpaper, and no Win32 API overrides that (WinUI's
//! `MicaController` can, through the Windows App SDK). So nothing here calls
//! `SetWindowCompositionAttribute`: its accent policy is a different, older
//! backdrop mechanism, and setting one on a window that already has a
//! `DWMWA_SYSTEMBACKDROP_TYPE` is not a combination the docs describe. The
//! adjustable part is `BackdropTint.opacity`, the view's own background over
//! the material, which the view draws.
//!
//! Which builds have which:
//!
//! - `DWMWA_SYSTEMBACKDROP_TYPE` arrived in Windows 11 22H2 (build 22621).
//!   Before it, Windows 11 21H2 had only the undocumented `DWMWA_MICA_EFFECT`
//!   (attribute 1029), which draws Mica and nothing else.
//! - Acrylic and Tabbed need 22621; on 22000 they fall back to Mica.
//! - Windows 10 and earlier have no Mica at all: a backdrop there is ignored,
//!   and the window falls back to an opaque one.
const w = @import("win32.zig");
const types = @import("../window_types.zig");

/// `DWMWA_SYSTEMBACKDROP_TYPE`: the material behind the client area. 38 is
/// the documented value; 1029 is the older, undocumented Mica-only attribute
/// Windows 11 21H2 had before it.
const DWMWA_SYSTEMBACKDROP_TYPE: u32 = 38;
const DWMWA_MICA_EFFECT: u32 = 1029;

/// The build numbers the backdrop attributes arrived in.
const build_windows_11: u32 = 22000; // 21H2: DWMWA_MICA_EFFECT
const build_system_backdrop: u32 = 22621; // 22H2: DWMWA_SYSTEMBACKDROP_TYPE

extern "ntdll" fn RtlGetVersion(info: *OsVersionInfoW) callconv(.winapi) i32;

const OsVersionInfoW = extern struct {
    size: u32 = @sizeOf(OsVersionInfoW),
    major: u32 = 0,
    minor: u32 = 0,
    build: u32 = 0,
    platform: u32 = 0,
    csd: [128]u16 = @splat(0),
};

/// The running Windows' build number (0 when it cannot be read, which a
/// non-Windows host never sees).
pub fn build() u32 {
    var info: OsVersionInfoW = .{};
    if (RtlGetVersion(&info) < 0) return 0;
    if (info.major < 10) return 0;
    return info.build;
}

/// Resolve names before applying Windows version fallback. A foreign
/// material must never turn into Mica on a machine that supports Mica.
fn material(b: types.Backdrop) types.Backdrop {
    return switch (b) {
        .auto => .mica,
        .blur => .acrylic,
        .vibrancy, .liquid_glass, .background_effect => .none,
        else => b,
    };
}

/// The `DWMWA_SYSTEMBACKDROP_TYPE` value before version fallback, or
/// null if the requested material has no Windows equivalent.
pub fn dwmSystemBackdropType(b: types.Backdrop) ?u32 {
    return switch (material(b)) {
        .mica => 2, // DWMSBT_MAINWINDOW
        .acrylic => 3, // DWMSBT_TRANSIENTWINDOW
        .mica_alt, .tabbed => 4, // DWMSBT_TABBEDWINDOW
        else => null,
    };
}

/// Whether `b` can be drawn on build `n` without fallback.
pub fn supportedAt(n: u32, b: types.Backdrop) bool {
    return switch (material(b)) {
        // 21H2's Mica-only attribute still draws Mica.
        .mica => n >= build_windows_11,
        .acrylic, .mica_alt, .tabbed => n >= build_system_backdrop,
        else => false,
    };
}

/// Whether this build can draw `b` at all.
pub fn supported(b: types.Backdrop) bool {
    return supportedAt(build(), b);
}

/// The backdrop `b` becomes on build `n`: itself where it can be drawn, Mica
/// where only Mica can, `.none` where no material can.
pub fn effectiveAt(n: u32, b: types.Backdrop) types.Backdrop {
    const want = material(b);
    if (want == .none) return .none;
    if (supportedAt(n, want)) return want;
    if (supportedAt(n, .mica)) return .mica;
    return .none;
}

/// The backdrop `b` becomes on this build.
pub fn effective(b: types.Backdrop) types.Backdrop {
    return effectiveAt(build(), b);
}

/// Sets the material on `hwnd`. Called once the window exists, again when the
/// theme changes (the DWM re-tints a backdrop from it), and by
/// `chrome.setBackdrop` when an app switches material at runtime. There is no
/// tint argument: the app's own layer draws over the material, and this call
/// only tells the DWM what to put behind the window.
pub fn apply(hwnd: w.HWND, b: types.Backdrop) void {
    const want = effective(b);
    if (!want.isMaterial()) {
        // `.none` has to clear what an earlier call set: `DWMSBT_NONE` is 1,
        // and a window that once had a material keeps it otherwise.
        var off: u32 = 1; // DWMSBT_NONE
        _ = w.DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &off, @sizeOf(u32));
        // The 21H2 switch is undocumented but takes a BOOL: zero turns it off.
        var off_mica: w.BOOL = 0;
        _ = w.DwmSetWindowAttribute(hwnd, DWMWA_MICA_EFFECT, &off_mica, @sizeOf(w.BOOL));
        return;
    }
    // No `DwmExtendFrameIntoClientArea`: it re-establishes the DWM's frame
    // over the client area — caption buttons included — and `WM_NCCALCSIZE`
    // cannot take that back (the WM_NCCALCSIZE docs say so outright). The
    // material is drawn window-wide from the attribute alone.
    // The material itself. 22H2's attribute names all of them; 21H2 has only
    // the Mica switch.
    //
    // The tint is *not* set here. `SetWindowCompositionAttribute`'s accent
    // policy is the other, older backdrop mechanism: setting it on a window
    // that has `DWMWA_SYSTEMBACKDROP_TYPE` replaces the DWM material with the
    // accent blur, which on a window with no redirection surface reads as
    // plain black. The app's own tint is drawn by the view, over the material
    // (`BackdropTint.opacity`), and needs nothing from the system.
    if (build() >= build_system_backdrop) {
        if (dwmSystemBackdropType(want)) |kind| {
            var v: u32 = kind;
            if (w.DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &v, @sizeOf(u32)) >= 0) return;
        }
    }
    var on: w.BOOL = 1;
    _ = w.DwmSetWindowAttribute(hwnd, DWMWA_MICA_EFFECT, &on, @sizeOf(w.BOOL));
}

test {
    _ = @import("tests_backdrop.zig");
}
