//! Frame-created and subframe web-message ABI from WebView2.h (1.0.4191.47).
//! ICoreWebView2_4 `add_FrameCreated` (slot 73); ICoreWebView2Frame2
//! `add_WebMessageReceived` (slot 22). No C headers.
const wv = @import("webview2.zig");
const Com = wv.Com;
const Result = wv.HRESULT;

pub const iid_webview4: wv.Guid = @import("webview2_download.zig").iid_webview4;
pub const iid_frame: wv.Guid = .{ .a = 0xf1131a5e, .b = 0x9ba9, .c = 0x11eb, .d = .{ 0xa8, 0xb3, 0x02, 0x42, 0xac, 0x13, 0x00, 0x03 } };
pub const iid_frame2: wv.Guid = .{ .a = 0x7a6a5834, .b = 0xd185, .c = 0x4dbf, .d = .{ 0xb6, 0x3f, 0x4a, 0x9b, 0xc4, 0x31, 0x07, 0xd4 } };

pub const WebView4 = struct {
    pub fn addFrameCreated(view: *Com, handler: *Com, token: *i64) Result {
        return view.slot(*const fn (*Com, *Com, *i64) callconv(.winapi) Result, 73)(view, handler, token);
    }

    pub fn removeFrameCreated(view: *Com, token: i64) Result {
        return view.slot(*const fn (*Com, i64) callconv(.winapi) Result, 74)(view, token);
    }
};

/// `ICoreWebView2FrameCreatedEventArgs`: 3 = `get_Frame`.
pub const CreatedArgs = struct {
    pub fn frame(a: *Com, out: *?*Com) Result {
        return a.slot(*const fn (*Com, *?*Com) callconv(.winapi) Result, 3)(a, out);
    }
};

/// `ICoreWebView2Frame`: 8 = `add_Destroyed`, 9 = `remove_Destroyed`.
pub const Frame = struct {
    pub fn addDestroyed(f: *Com, handler: *Com, token: *i64) Result {
        return f.slot(*const fn (*Com, *Com, *i64) callconv(.winapi) Result, 8)(f, handler, token);
    }

    pub fn removeDestroyed(f: *Com, token: i64) Result {
        return f.slot(*const fn (*Com, i64) callconv(.winapi) Result, 9)(f, token);
    }
};

/// `ICoreWebView2Frame2`: 22 = `add_WebMessageReceived`.
pub const Frame2 = struct {
    pub fn addWebMessageReceived(f: *Com, handler: *Com, token: *i64) Result {
        return f.slot(*const fn (*Com, *Com, *i64) callconv(.winapi) Result, 22)(f, handler, token);
    }

    pub fn removeWebMessageReceived(f: *Com, token: i64) Result {
        return f.slot(*const fn (*Com, i64) callconv(.winapi) Result, 23)(f, token);
    }
};
