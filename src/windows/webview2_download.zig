//! Download ABI from WebView2.h (1.0.4191.47). These interfaces are
//! acquired only when the page opts into host-controlled downloads.
const wv = @import("webview2.zig");
const Com = wv.Com;
const Result = wv.HRESULT;

pub const iid_webview4: wv.Guid = .{ .a = 0x20d02d59, .b = 0x6df2, .c = 0x42dc, .d = .{ 0xbd, 0x06, 0xf9, 0x8a, 0x69, 0x4b, 0x13, 0x02 } };

pub const WebView4 = struct {
    pub fn addDownloadStarting(view: *Com, handler: *Com, token: *i64) Result {
        return view.slot(*const fn (*Com, *Com, *i64) callconv(.winapi) Result, 75)(view, handler, token);
    }

    pub fn removeDownloadStarting(view: *Com, token: i64) Result {
        return view.slot(*const fn (*Com, i64) callconv(.winapi) Result, 76)(view, token);
    }
};

pub const StartingArgs = struct {
    pub fn operation(args: *Com, out: *?*Com) Result {
        return args.slot(*const fn (*Com, *?*Com) callconv(.winapi) Result, 3)(args, out);
    }

    pub fn setCancel(args: *Com) Result {
        return args.slot(*const fn (*Com, wv.BOOL) callconv(.winapi) Result, 5)(args, 1);
    }

    pub fn resultPath(args: *Com, out: *wv.PWSTR) Result {
        return args.slot(*const fn (*Com, *wv.PWSTR) callconv(.winapi) Result, 6)(args, out);
    }

    pub fn setResultPath(args: *Com, path: [*:0]const u16) Result {
        return args.slot(*const fn (*Com, [*:0]const u16) callconv(.winapi) Result, 7)(args, path);
    }

    pub fn setHandled(args: *Com) Result {
        return args.slot(*const fn (*Com, wv.BOOL) callconv(.winapi) Result, 9)(args, 1);
    }

    pub fn deferral(args: *Com, out: *?*Com) Result {
        return args.slot(*const fn (*Com, *?*Com) callconv(.winapi) Result, 10)(args, out);
    }
};

pub const Operation = struct {
    pub const State = enum(i32) { in_progress = 0, interrupted = 1, completed = 2, _ };
    pub const user_canceled: i32 = 26;

    pub fn addStateChanged(op: *Com, handler: *Com, token: *i64) Result {
        return op.slot(*const fn (*Com, *Com, *i64) callconv(.winapi) Result, 7)(op, handler, token);
    }

    pub fn removeStateChanged(op: *Com, token: i64) Result {
        return op.slot(*const fn (*Com, i64) callconv(.winapi) Result, 8)(op, token);
    }

    pub fn uri(op: *Com, out: *wv.PWSTR) Result {
        return op.slot(*const fn (*Com, *wv.PWSTR) callconv(.winapi) Result, 9)(op, out);
    }

    pub fn mimeType(op: *Com, out: *wv.PWSTR) Result {
        return op.slot(*const fn (*Com, *wv.PWSTR) callconv(.winapi) Result, 11)(op, out);
    }

    pub fn totalBytes(op: *Com, out: *i64) Result {
        return op.slot(*const fn (*Com, *i64) callconv(.winapi) Result, 12)(op, out);
    }

    pub fn bytesReceived(op: *Com, out: *i64) Result {
        return op.slot(*const fn (*Com, *i64) callconv(.winapi) Result, 13)(op, out);
    }

    pub fn state(op: *Com, out: *State) Result {
        return op.slot(*const fn (*Com, *State) callconv(.winapi) Result, 16)(op, out);
    }

    pub fn interruptReason(op: *Com, out: *i32) Result {
        return op.slot(*const fn (*Com, *i32) callconv(.winapi) Result, 17)(op, out);
    }

    pub fn cancel(op: *Com) Result {
        return op.slot(*const fn (*Com) callconv(.winapi) Result, 18)(op);
    }

    pub fn pause(op: *Com) Result {
        return op.slot(*const fn (*Com) callconv(.winapi) Result, 19)(op);
    }
};

pub fn complete(deferral: *Com) Result {
    return deferral.slot(*const fn (*Com) callconv(.winapi) Result, 3)(deferral);
}
