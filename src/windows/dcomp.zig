//! DirectComposition: the window's content as a *visual* the system composes,
//! which is the only way a window's frames can keep their alpha on the GPU.
//!
//! Why it is needed. A chain made with `CreateSwapChainForHwnd` was measured
//! refusing a premultiplied flip-model desc with `DXGI_ERROR_INVALID_CALL`, so
//! a window presenting straight into its HWND stays opaque — and a Mica or
//! Acrylic backdrop, which the DWM draws *behind* the client area, can then
//! never show through. The documented route for an alpha-carrying chain is
//! `CreateSwapChainForComposition` (its desc takes
//! `DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL` and `DXGI_SCALING_STRETCH`) bound to an
//! `IDCompositionVisual`.
//!
//! The windows that use this also carry `WS_EX_NOREDIRECTIONBITMAP`. That is
//! convention rather than a documented requirement — the docs describe the
//! style only as "the window does not render to a redirection surface", and
//! `CreateTargetForHwnd` says composition content goes *on top of* whatever the
//! window draws. It is kept because it is what a composition-only window is
//! for: nothing is ever painted into a redirection surface here.
//!
//! The chain of calls, as the docs give them:
//!
//!     DCompositionCreateDevice(dxgiDevice, IID_IDCompositionDevice, &dcomp)
//!     dcomp.CreateTargetForHwnd(hwnd, TRUE, &target)
//!     dcomp.CreateVisual(&visual)
//!     visual.SetContent(swapChain)
//!     target.SetRoot(visual)
//!     dcomp.Commit()
//!
//! The version 1 `IDCompositionDevice` is what Microsoft's own
//! `CreateTargetForHwnd` sample uses, and its vtable is short enough to count
//! by hand — `IDCompositionDevice2` carries 21 more before it reaches
//! `CreateTargetForHwnd`, and a wrong index there is a wrong-signature call.
//!
//! Vtable slots are the SDK's own order (dcomp.h), as `d3d.zig` does for DXGI.
const w = @import("win32.zig");
const d3d = @import("d3d.zig");
const Com = d3d.Com;
const Guid = d3d.Guid;
const check = d3d.check;
const HRESULT = d3d.HRESULT;

extern "dcomp" fn DCompositionCreateDevice(rendering_device: ?*Com, iid: *const Guid, out: *?*Com) callconv(.winapi) HRESULT;

/// IID_IDCompositionDevice: the version 1 device, which is what Microsoft's
/// own `CreateTargetForHwnd` example uses (`DCompositionCreateDevice`). Its
/// vtable is short enough to count, unlike the 21-method Device2.
const iid_device: Guid = .{ .a = 0xc37ea93a, .b = 0xe7aa, .c = 0x450d, .d = .{ 0xb1, 0x6f, 0x97, 0x46, 0xcb, 0x04, 0x07, 0xf3 } };

/// `IDCompositionDevice`'s vtable, after the three IUnknown methods:
/// `Commit` (3), `WaitForCommitCompletion` (4), `GetFrameStatistics` (5),
/// `CreateTargetForHwnd` (6), `CreateVisual` (7).
const slot_commit = 3;
const slot_create_target_for_hwnd = 6;
const slot_create_visual = 7;

/// `IDCompositionTarget`'s `SetRoot`, slot 3 after `QueryInterface`, `AddRef`
/// and `Release`.
const slot_set_root = 3;

/// `IDCompositionVisual`'s `SetContent`: slot 15. Its offsets and clips each
/// occupy two vtable entries (the float and the animation overloads), so the
/// count runs 3 SetOffsetX, 4 SetOffsetX, 5 SetOffsetY, 6 SetOffsetY,
/// 7 SetTransform, 8 SetTransform, 9 SetTransformParent, 10 SetEffect,
/// 11 SetBitmapInterpolationMode, 12 SetBorderMode, 13 SetClip, 14 SetClip,
/// then SetContent at 15.
const slot_set_content = 15;

/// A window's composition target, its one visual, and the device that owns
/// both. Made once per window that has a backdrop, and freed with it.
pub const Composition = struct {
    device: *Com,
    target: *Com,
    visual: *Com,

    /// `hwnd`'s visual tree, on `dxgi_device` (the app's shared D3D device,
    /// as `IDXGIDevice`). The window is expected to carry
    /// `WS_EX_NOREDIRECTIONBITMAP` — convention, not a documented requirement
    /// (see the top of this file).
    pub fn init(hwnd: w.HWND, dxgi_device: ?*Com) !Composition {
        var dev: ?*Com = null;
        try check(DCompositionCreateDevice(dxgi_device, &iid_device, &dev));
        const device = dev orelse return error.DirectComposition;
        errdefer device.release();

        var target: ?*Com = null;
        try check(device.slot(*const fn (*Com, w.HWND, w.BOOL, *?*Com) callconv(.winapi) HRESULT, slot_create_target_for_hwnd)(device, hwnd, 1, &target));
        const t = target orelse return error.DirectComposition;
        errdefer t.release();

        var visual: ?*Com = null;
        try check(device.slot(*const fn (*Com, *?*Com) callconv(.winapi) HRESULT, slot_create_visual)(device, &visual));
        const v = visual orelse return error.DirectComposition;
        errdefer v.release();

        try check(t.slot(*const fn (*Com, ?*Com) callconv(.winapi) HRESULT, slot_set_root)(t, v));
        try check(device.slot(*const fn (*Com) callconv(.winapi) HRESULT, slot_commit)(device));
        return .{ .device = device, .target = t, .visual = v };
    }

    /// Makes `swap` (from `CreateSwapChainForComposition`) what the visual
    /// draws, and commits it. Called once, and again after a chain is remade.
    pub fn setContent(c: *Composition, swap: *Com) !void {
        try check(c.visual.slot(*const fn (*Com, ?*Com) callconv(.winapi) HRESULT, slot_set_content)(c.visual, swap));
        // `SetContent` is a batched call like the rest: without a commit the
        // visual keeps its old content (nothing, at first).
        try check(c.device.slot(*const fn (*Com) callconv(.winapi) HRESULT, slot_commit)(c.device));
    }

    /// Hands the committed visual tree to the system: what a frame is after
    /// `Present`, and after a resize.
    pub fn commit(c: *Composition) void {
        _ = c.device.slot(*const fn (*Com) callconv(.winapi) HRESULT, slot_commit)(c.device);
    }

    pub fn deinit(c: *Composition) void {
        c.visual.release();
        c.target.release();
        c.device.release();
    }
};
