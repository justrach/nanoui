//! WebView2 composition controller, DirectComposition visual hosting, and
//! OLE IDropTarget / IDataObject bindings for host file-drop interception.
const std = @import("std");
const w = @import("win32.zig");
const wv = @import("webview2.zig");
const drop_files = @import("drop_files.zig");

const Com = wv.Com;
const Guid = wv.Guid;
const HRESULT = wv.HRESULT;

pub const S_OK: HRESULT = 0;
pub const S_FALSE: HRESULT = 1;
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
pub const E_POINTER: HRESULT = @bitCast(@as(u32, 0x80004003));
pub const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
pub const DV_E_FORMATETC: HRESULT = @bitCast(@as(u32, 0x80040064));

// WebView2 interfaces (1.0.4191.47 WebView2.h).
pub const iid_environment3: Guid = .{ .a = 0x80a22ae3, .b = 0xbe7c, .c = 0x4ce2, .d = .{ 0xaf, 0xe1, 0x5a, 0x50, 0x05, 0x6c, 0xde, 0xeb } };
pub const iid_composition_controller: Guid = .{ .a = 0x3df9b733, .b = 0xb9ae, .c = 0x4a15, .d = .{ 0x86, 0xb4, 0xeb, 0x9e, 0xe9, 0x82, 0x64, 0x69 } };
pub const iid_composition_controller3: Guid = .{ .a = 0x9570570e, .b = 0x4d76, .c = 0x4361, .d = .{ 0x9e, 0xe1, 0xf0, 0x4d, 0x0d, 0xbd, 0xfb, 0x1e } };
pub const iid_controller4: Guid = .{ .a = 0x97d418d5, .b = 0xa426, .c = 0x4e49, .d = .{ 0xa1, 0x51, 0xe1, 0xa1, 0x0f, 0x32, 0x7d, 0x9e } };

// OLE interfaces (unknwn.h, objidl.h, oleidl.h).
pub const iid_unknown: Guid = .{ .a = 0x00000000, .b = 0x0000, .c = 0x0000, .d = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };
pub const iid_data_object: Guid = .{ .a = 0x0000010e, .b = 0x0000, .c = 0x0000, .d = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };
pub const iid_drop_target: Guid = .{ .a = 0x00000122, .b = 0x0000, .c = 0x0000, .d = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };

pub const CF_HDROP: u16 = 15;
pub const DVASPECT_CONTENT: u32 = 1;
pub const TYMED_HGLOBAL: u32 = 1;

pub const DROPEFFECT_NONE: u32 = 0;
pub const DROPEFFECT_COPY: u32 = 1;
pub const DROPEFFECT_MOVE: u32 = 2;
pub const DROPEFFECT_LINK: u32 = 4;

pub const GMEM_ZEROINIT: u32 = 0x0040;

pub extern "ole32" fn OleInitialize(reserved: ?*anyopaque) callconv(.winapi) HRESULT;
pub extern "ole32" fn OleUninitialize() callconv(.winapi) void;
pub extern "ole32" fn RegisterDragDrop(hwnd: w.HWND, drop_target: *Com) callconv(.winapi) HRESULT;
pub extern "ole32" fn RevokeDragDrop(hwnd: w.HWND) callconv(.winapi) HRESULT;
pub extern "ole32" fn ReleaseStgMedium(medium: *STGMEDIUM) callconv(.winapi) void;

pub const FORMATETC = extern struct {
    cf_format: u16,
    ptd: ?*anyopaque = null,
    dw_aspect: u32 = DVASPECT_CONTENT,
    lindex: i32 = -1,
    tymed: u32 = TYMED_HGLOBAL,
};

pub const STGMEDIUM = extern struct {
    tymed: u32 = 0,
    data: ?*anyopaque = null,
    p_unk_for_release: ?*Com = null,
};

pub const DROPFILES = extern struct {
    p_files: u32 = @sizeOf(DROPFILES),
    pt: w.POINT = .{},
    f_nc: w.BOOL = 0,
    f_wide: w.BOOL = 1,
};

/// `COREWEBVIEW2_MOUSE_EVENT_KIND` values passed to `SendMouseInput`.
pub const mouse_kind = struct {
    pub const non_client_right_down: u32 = 164;
    pub const non_client_right_up: u32 = 165;
    pub const move: u32 = 512;
    pub const ldown: u32 = 513;
    pub const lup: u32 = 514;
    pub const ldbl: u32 = 515;
    pub const rdown: u32 = 516;
    pub const rup: u32 = 517;
    pub const rdbl: u32 = 518;
    pub const mdown: u32 = 519;
    pub const mup: u32 = 520;
    pub const mdbl: u32 = 521;
    pub const wheel: u32 = 522;
    pub const hwheel: u32 = 526;
    pub const leave: u32 = 675;
};

/// `COREWEBVIEW2_MOUSE_EVENT_VIRTUAL_KEYS` flags passed to `SendMouseInput`.
pub const mouse_keys = struct {
    pub const none: u32 = 0;
    pub const lbutton: u32 = 0x1;
    pub const rbutton: u32 = 0x2;
    pub const shift: u32 = 0x4;
    pub const control: u32 = 0x8;
    pub const mbutton: u32 = 0x10;
    pub const xbutton1: u32 = 0x20;
    pub const xbutton2: u32 = 0x40;
};

/// `ICoreWebView2Environment3` (`query(env, &iid_environment3)`).
pub const Environment3 = struct {
    /// 9: `CreateCoreWebView2CompositionController(parentWindow, handler)`.
    pub fn createCompositionController(e: *Com, parent: w.HWND, handler: *Com) HRESULT {
        return e.slot(*const fn (*Com, w.HWND, *Com) callconv(.winapi) HRESULT, 9)(e, parent, handler);
    }
};

/// `ICoreWebView2Environment10` (`query(env, &wv.iid_environment10)`).
pub const Environment10 = struct {
    /// 22: `CreateCoreWebView2CompositionControllerWithOptions(parentWindow, options, handler)`.
    pub fn createCompositionControllerWithOptions(e: *Com, parent: w.HWND, options: *Com, handler: *Com) HRESULT {
        return e.slot(*const fn (*Com, w.HWND, *Com, *Com) callconv(.winapi) HRESULT, 22)(e, parent, options, handler);
    }
};

/// `ICoreWebView2Controller` / `ICoreWebView2Controller4` extras for composition hosts.
pub const ControllerExtra = struct {
    /// 12: `MoveFocus(reason)` on `ICoreWebView2Controller`.
    pub fn moveFocus(c: *Com, reason: u32) HRESULT {
        return c.slot(*const fn (*Com, u32) callconv(.winapi) HRESULT, 12)(c, reason);
    }

    /// 37: `put_AllowExternalDrop(value)` on `ICoreWebView2Controller4`.
    pub fn putAllowExternalDrop(c: *Com, allow: wv.BOOL) HRESULT {
        return c.slot(*const fn (*Com, wv.BOOL) callconv(.winapi) HRESULT, 37)(c, allow);
    }
};

/// `ICoreWebView2CompositionController` (`query(ctl, &iid_composition_controller)`).
pub const CompositionController = struct {
    /// 4: `put_RootVisualTarget(target)` (takes `IUnknown*`, e.g. `IDCompositionVisual*` or null).
    pub fn putRootVisualTarget(c: *Com, visual: ?*anyopaque) HRESULT {
        return c.slot(*const fn (*Com, ?*anyopaque) callconv(.winapi) HRESULT, 4)(c, visual);
    }

    /// 5: `SendMouseInput(eventKind, virtualKeys, mouseData, point)`.
    pub fn sendMouseInput(c: *Com, kind: u32, keys: u32, data: u32, pt: w.POINT) HRESULT {
        return c.slot(*const fn (*Com, u32, u32, u32, w.POINT) callconv(.winapi) HRESULT, 5)(c, kind, keys, data, pt);
    }

    /// 7: `get_Cursor(cursor)`.
    pub fn getCursor(c: *Com, out: *?w.HCURSOR) HRESULT {
        return c.slot(*const fn (*Com, *?w.HCURSOR) callconv(.winapi) HRESULT, 7)(c, out);
    }
};

/// `ICoreWebView2CompositionController3` (`query(ctl, &iid_composition_controller3)`).
pub const CompositionController3 = struct {
    /// 12: `DragEnter(dataObject, keyState, point, effect)`.
    pub fn dragEnter(c: *Com, data_obj: ?*Com, key_state: u32, pt: w.POINT, effect: *u32) HRESULT {
        return c.slot(*const fn (*Com, ?*Com, u32, w.POINT, *u32) callconv(.winapi) HRESULT, 12)(c, data_obj, key_state, pt, effect);
    }

    /// 13: `DragLeave()`.
    pub fn dragLeave(c: *Com) HRESULT {
        return c.slot(*const fn (*Com) callconv(.winapi) HRESULT, 13)(c);
    }

    /// 14: `DragOver(keyState, point, effect)`.
    pub fn dragOver(c: *Com, key_state: u32, pt: w.POINT, effect: *u32) HRESULT {
        return c.slot(*const fn (*Com, u32, w.POINT, *u32) callconv(.winapi) HRESULT, 14)(c, key_state, pt, effect);
    }

    /// 15: `Drop(dataObject, keyState, point, effect)`.
    pub fn drop(c: *Com, data_obj: ?*Com, key_state: u32, pt: w.POINT, effect: *u32) HRESULT {
        return c.slot(*const fn (*Com, ?*Com, u32, w.POINT, *u32) callconv(.winapi) HRESULT, 15)(c, data_obj, key_state, pt, effect);
    }
};

/// Queries or extracts `CF_HDROP` file URLs from an OLE `IDataObject`.
pub const DataObject = struct {
    fn hdropFormat() FORMATETC {
        return .{ .cf_format = CF_HDROP };
    }

    /// 5: `IDataObject::QueryGetData`. Returns true iff `CF_HDROP` is offered.
    pub fn queryHasFiles(data_obj: *Com) bool {
        var fmt = hdropFormat();
        const hr = data_obj.slot(*const fn (*Com, *FORMATETC) callconv(.winapi) HRESULT, 5)(data_obj, &fmt);
        return hr == S_OK;
    }

    /// 3: `IDataObject::GetData`. Reads dropped file URLs into `arena`.
    pub fn readFileUrls(arena: std.mem.Allocator, data_obj: *Com) ![]const []const u8 {
        var fmt = hdropFormat();
        var med: STGMEDIUM = .{};
        const hr = data_obj.slot(*const fn (*Com, *FORMATETC, *STGMEDIUM) callconv(.winapi) HRESULT, 3)(data_obj, &fmt, &med);
        if (hr < 0) return &.{};
        defer ReleaseStgMedium(&med);
        if (med.tymed != TYMED_HGLOBAL) return &.{};
        const hdrop: w.HDROP = @ptrCast(med.data orelse return &.{});
        return drop_files.readUrls(arena, hdrop);
    }
};

pub fn guidEql(a: *const Guid, b: *const Guid) bool {
    return a.a == b.a and a.b == b.b and a.c == b.c and std.mem.eql(u8, &a.d, &b.d);
}

test "OLE and DROPFILES ABI sizes match Win32 layout" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(FORMATETC));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(STGMEDIUM));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(DROPFILES));
}
