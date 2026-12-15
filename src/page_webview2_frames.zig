//! Subframe IPC on WebView2: `FrameCreated` then each frame's
//! `WebMessageReceived` (`is_main_frame = false`) and `Destroyed`.
const std = @import("std");
const wv = @import("windows/webview2.zig");
const api = @import("windows/webview2_frame.zig");
const handlers = @import("page_webview2_handlers.zig");
const Page = @import("page_webview2.zig").Page;
const Com = wv.Com;

const Live = struct {
    frame: *Com,
    frame2: *Com,
    msg_token: i64,
    dest_token: i64,
};

pub const Tracker = struct {
    view4: ?*Com = null,
    token: i64 = 0,
    frames: std.ArrayList(Live) = .empty,

    /// Only under an `ipc_policy`: without one a subframe's messages stay
    /// unheard, as WebView2 leaves them, rather than reach every service.
    pub fn attach(self: *Tracker, p: *Page, view: *Com) void {
        if (p.queue.options.ipc_policy == null) return;
        const view4 = wv.query(view, &api.iid_webview4) orelse return;
        if (p.queue.dead) {
            view4.release();
            return;
        }
        const handler = p.makeHandler(FrameCreated) catch {
            view4.release();
            return;
        };
        defer handler.release();
        var token: i64 = 0;
        if (api.WebView4.addFrameCreated(view4, handler, &token) < 0) {
            view4.release();
            return;
        }
        if (p.queue.dead) {
            _ = api.WebView4.removeFrameCreated(view4, token);
            view4.release();
            return;
        }
        self.view4 = view4;
        self.token = token;
    }

    pub fn close(self: *Tracker, p: *Page) void {
        const gpa = p.queue.gpa;
        if (self.view4) |view4| {
            self.view4 = null;
            _ = api.WebView4.removeFrameCreated(view4, self.token);
            view4.release();
        }
        while (self.frames.items.len != 0) {
            const live = self.frames.pop() orelse break;
            dropLive(live);
        }
        self.frames.deinit(gpa);
        self.frames = .empty;
    }

    fn dropLive(live: Live) void {
        _ = api.Frame2.removeWebMessageReceived(live.frame2, live.msg_token);
        _ = api.Frame.removeDestroyed(live.frame, live.dest_token);
        live.frame2.release();
        live.frame.release();
    }

    fn forget(self: *Tracker, frame: *Com) void {
        var i: usize = 0;
        while (i < self.frames.items.len) {
            const live = self.frames.items[i];
            if (live.frame == frame or live.frame2 == frame) {
                _ = self.frames.swapRemove(i);
                dropLive(live);
                return;
            }
            i += 1;
        }
    }
};

pub const FrameCreated = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) wv.HRESULT {
        _ = sender;
        const a = args orelse return wv.S_OK;
        var frame: ?*Com = null;
        if (api.CreatedArgs.frame(a, &frame) < 0) return wv.S_OK;
        const raw = frame orelse return wv.S_OK;
        if (p.queue.dead) {
            raw.release();
            return wv.S_OK;
        }
        const frame2 = wv.query(raw, &api.iid_frame2) orelse {
            raw.release();
            return wv.S_OK;
        };
        const msg_h = p.makeHandler(handlers.FrameMessageReceived) catch {
            frame2.release();
            raw.release();
            return wv.S_OK;
        };
        defer msg_h.release();
        var msg_token: i64 = 0;
        if (api.Frame2.addWebMessageReceived(frame2, msg_h, &msg_token) < 0) {
            frame2.release();
            raw.release();
            return wv.S_OK;
        }
        const dest_h = p.makeHandler(FrameDestroyed) catch {
            _ = api.Frame2.removeWebMessageReceived(frame2, msg_token);
            frame2.release();
            raw.release();
            return wv.S_OK;
        };
        defer dest_h.release();
        var dest_token: i64 = 0;
        if (api.Frame.addDestroyed(raw, dest_h, &dest_token) < 0) {
            _ = api.Frame2.removeWebMessageReceived(frame2, msg_token);
            frame2.release();
            raw.release();
            return wv.S_OK;
        }
        if (p.queue.dead) {
            _ = api.Frame2.removeWebMessageReceived(frame2, msg_token);
            _ = api.Frame.removeDestroyed(raw, dest_token);
            frame2.release();
            raw.release();
            return wv.S_OK;
        }
        p.frames.frames.append(p.queue.gpa, .{
            .frame = raw,
            .frame2 = frame2,
            .msg_token = msg_token,
            .dest_token = dest_token,
        }) catch {
            _ = api.Frame2.removeWebMessageReceived(frame2, msg_token);
            _ = api.Frame.removeDestroyed(raw, dest_token);
            frame2.release();
            raw.release();
        };
        return wv.S_OK;
    }
};

pub const FrameDestroyed = struct {
    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) wv.HRESULT {
        _ = args;
        if (sender) |frame| p.frames.forget(frame);
        return wv.S_OK;
    }
};
