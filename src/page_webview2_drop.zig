//! WebView2 host file-drop interception via DirectComposition, a dedicated
//! OLE IDropTarget child HWND, and ICoreWebView2CompositionController3.
const std = @import("std");
const w = @import("windows/win32.zig");
const wv = @import("windows/webview2.zig");
const wd = @import("windows/webview2_drop.zig");
const dcomp_mod = @import("windows/dcomp.zig");
const dock = @import("page_webview2_dock.zig");
const page_drop = @import("page_drop.zig");
const handlers = @import("page_webview2_handlers.zig");
const wnd = @import("page_webview2_drop_wnd.zig");
const page_wv = @import("page_webview2.zig");
const Page = page_wv.Page;

const Com = wv.Com;
const HRESULT = wv.HRESULT;

/// Separate refcounted COM `IDropTarget` handed to `RegisterDragDrop`.
/// OLE retains its own reference even after teardown if external drags lag.
pub const DropTarget = struct {
    com: Com = .{ .vtable = &vtable_storage },
    refs: u32 = 1,
    host: ?*DropHost,
    gpa: std.mem.Allocator,

    const vtable_storage: [7]*const anyopaque = .{
        &queryInterface,
        &addRef,
        &release,
        &dragEnter,
        &dragOver,
        &dragLeave,
        &drop,
    };

    fn from(this: *Com) *DropTarget {
        return @fieldParentPtr("com", this);
    }

    fn queryInterface(this: *Com, iid: *const wv.Guid, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
        const dst = out orelse return wd.E_POINTER;
        if (wd.guidEql(iid, &wd.iid_unknown) or wd.guidEql(iid, &wd.iid_drop_target)) {
            _ = addRef(this);
            dst.* = @ptrCast(this);
            return wd.S_OK;
        }
        dst.* = null;
        return wd.E_NOINTERFACE;
    }

    fn addRef(this: *Com) callconv(.winapi) u32 {
        const self = from(this);
        self.refs += 1;
        return self.refs;
    }

    fn release(this: *Com) callconv(.winapi) u32 {
        const self = from(this);
        self.refs -= 1;
        const n = self.refs;
        if (n == 0) self.gpa.destroy(self);
        return n;
    }

    fn lockLive(this: *Com, effect: ?*u32) ?struct { host: *DropHost, page: *Page, eff: ?*u32 } {
        if (effect) |eff| eff.* = wd.DROPEFFECT_NONE;
        const host = from(this).host orelse return null;
        const p = host.target.page orelse return null;
        if (!p.enter()) return null;
        return .{ .host = host, .page = p, .eff = effect };
    }

    fn dragEnter(this: *Com, data_obj: ?*Com, key_state: u32, pt: w.POINT, effect: ?*u32) callconv(.winapi) HRESULT {
        const eff = effect orelse return wd.E_POINTER;
        const allowed = eff.*;
        _ = this.addRef();
        defer this.release();
        const live = lockLive(this, eff) orelse return wd.S_OK;
        defer live.page.leave();
        return live.host.handleOffer(live.page, .enter, data_obj, key_state, pt, eff, allowed);
    }

    fn dragOver(this: *Com, key_state: u32, pt: w.POINT, effect: ?*u32) callconv(.winapi) HRESULT {
        const eff = effect orelse return wd.E_POINTER;
        const allowed = eff.*;
        _ = this.addRef();
        defer this.release();
        const live = lockLive(this, eff) orelse return wd.S_OK;
        defer live.page.leave();
        return live.host.handleOffer(live.page, .update, live.host.last_data_obj, key_state, pt, eff, allowed);
    }

    fn dragLeave(this: *Com) callconv(.winapi) HRESULT {
        _ = this.addRef();
        defer this.release();
        const live = lockLive(this, null) orelse return wd.S_OK;
        defer live.page.leave();
        return live.host.onDragLeave();
    }

    fn drop(this: *Com, data_obj: ?*Com, key_state: u32, pt: w.POINT, effect: ?*u32) callconv(.winapi) HRESULT {
        const eff = effect orelse return wd.E_POINTER;
        const allowed = eff.*;
        _ = this.addRef();
        defer this.release();
        const live = lockLive(this, eff) orelse return wd.S_OK;
        defer live.page.leave();
        return live.host.onDrop(live.page, data_obj, key_state, pt, eff, allowed);
    }
};

pub const DropHost = struct {
    gpa: std.mem.Allocator,
    target: *Page.Target,
    host_hwnd: w.HWND,
    dcomp: ?dcomp_mod.Composition,
    drop_target: *DropTarget,
    ole_init: bool,
    registered: bool,
    comp_ctl: ?*Com = null,
    comp_ctl3: ?*Com = null,
    session: page_drop.Session,
    webview_entered: bool = false,
    last_data_obj: ?*Com = null,
    tracking_leave: bool = false,

    pub fn create(p: *Page) !*DropHost {
        const r = wnd.initialRect(p);
        const hwnd = try wnd.createWindow(p, r);
        errdefer wnd.destroyWindow(hwnd);

        const comp = try dcomp_mod.Composition.init(hwnd, null);
        errdefer {
            var c = comp;
            c.deinit();
        }
        const self = try initState(p, hwnd, comp);
        errdefer {
            self.drop_target.com.release();
            if (self.ole_init) wd.OleUninitialize();
            self.target.release();
            self.gpa.destroy(self);
        }
        wnd.attachUserData(hwnd, self);
        errdefer _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, 0);
        if (wd.RegisterDragDrop(hwnd, &self.drop_target.com) < 0) return error.RegisterDragDropFailed;
        self.registered = true;
        return self;
    }

    /// Test-only constructor reusing an existing HWND without DirectComposition.
    pub fn createForTest(p: *Page, hwnd: w.HWND) !*DropHost {
        return initState(p, hwnd, null);
    }

    fn initState(p: *Page, hwnd: w.HWND, comp: ?dcomp_mod.Composition) !*DropHost {
        const ole_init = wd.OleInitialize(null) >= 0;
        errdefer if (ole_init) wd.OleUninitialize();
        const gpa = p.queue.gpa;
        const self = try gpa.create(DropHost);
        errdefer gpa.destroy(self);
        const dt = try gpa.create(DropTarget);
        errdefer gpa.destroy(dt);
        dt.* = .{ .host = self, .gpa = gpa };
        self.* = .{
            .gpa = gpa,
            .target = p.target,
            .host_hwnd = hwnd,
            .dcomp = comp,
            .drop_target = dt,
            .ole_init = ole_init,
            .registered = false,
            .session = page_drop.Session.init(p.queue.options.file_drop),
        };
        p.target.retain();
        return self;
    }

    pub fn attachForTest(self: *DropHost, comp_ctl: *Com, comp_ctl3: *Com) void {
        self.detachController();
        _ = comp_ctl.addRef();
        _ = comp_ctl3.addRef();
        self.comp_ctl = comp_ctl;
        self.comp_ctl3 = comp_ctl3;
    }

    pub fn dropTarget(self: *DropHost) *Com {
        return &self.drop_target.com;
    }

    pub fn attachController(self: *DropHost, comp_ctl: *Com) !*Com {
        const comp3 = wv.query(comp_ctl, &wd.iid_composition_controller3) orelse return error.MissingCompositionController3;
        errdefer comp3.release();
        const base_ctl = wv.query(comp_ctl, &wv.iid_controller) orelse return error.MissingController;
        errdefer base_ctl.release();
        if (self.dcomp) |*dc| {
            if (wd.CompositionController.putRootVisualTarget(comp_ctl, dc.visual) < 0) return error.RootVisualTargetFailed;
            dc.commit();
        }
        if (wv.query(comp_ctl, &wd.iid_controller4)) |ctl4| {
            defer ctl4.release();
            _ = wd.ControllerExtra.putAllowExternalDrop(ctl4, 1);
        }
        _ = comp_ctl.addRef();
        self.comp_ctl = comp_ctl;
        self.comp_ctl3 = comp3;
        return base_ctl;
    }

    pub fn setBounds(self: *DropHost, ctl: ?*Com, rect: wv.Rect) void {
        const width = @max(0, rect.right - rect.left);
        const height = @max(0, rect.bottom - rect.top);
        _ = w.SetWindowPos(self.host_hwnd, null, rect.left, rect.top, width, height, w.SWP_NOZORDER | w.SWP_NOACTIVATE);
        if (ctl) |c| {
            const hr = wv.Controller.setBounds(c, .{ .left = 0, .top = 0, .right = width, .bottom = height });
            if (hr < 0) std.log.warn("nanoui: put_Bounds failed (0x{x})", .{@as(u32, @bitCast(hr))});
        }
        if (self.dcomp) |*dc| dc.commit();
    }

    pub fn setVisible(self: *DropHost, visible: bool) void {
        _ = w.ShowWindow(self.host_hwnd, if (visible) 8 else 0);
    }

    pub fn onNavigate(self: *DropHost) void {
        self.leaveWebview();
        self.clearDataObject();
        self.session.onNavigate();
    }

    pub fn onClose(self: *DropHost) void {
        self.leaveWebview();
        self.clearDataObject();
        self.session.onClose();
    }

    pub fn detachController(self: *DropHost) void {
        self.clearDataObject();
        self.leaveWebview();
        if (self.comp_ctl3) |c3| {
            c3.release();
            self.comp_ctl3 = null;
        }
        if (self.comp_ctl) |cc| {
            _ = wd.CompositionController.putRootVisualTarget(cc, null);
            if (self.dcomp) |*dc| dc.commit();
            cc.release();
            self.comp_ctl = null;
        }
    }

    pub fn deinit(self: *DropHost) void {
        const has_dcomp = self.dcomp != null;
        self.drop_target.host = null;
        self.detachController();
        self.revokeDropTarget();
        _ = self.drop_target.com.release();
        if (has_dcomp) wnd.destroyWindow(self.host_hwnd);
        if (self.dcomp) |*dc| {
            dc.deinit();
            self.dcomp = null;
        }
        if (self.ole_init) wd.OleUninitialize();
        self.target.release();
        self.gpa.destroy(self);
    }

    pub fn revokeDropTarget(self: *DropHost) void {
        if (!self.registered) return;
        self.registered = false;
        _ = wd.RevokeDragDrop(self.host_hwnd);
    }

    fn leaveWebview(self: *DropHost) void {
        if (!self.webview_entered) return;
        self.webview_entered = false;
        if (self.comp_ctl3) |c3| _ = wd.CompositionController3.dragLeave(c3);
    }

    fn setDataObject(self: *DropHost, obj: ?*Com) void {
        if (self.last_data_obj == obj) return;
        if (self.last_data_obj) |old| old.release();
        self.last_data_obj = obj;
        if (obj) |o| _ = o.addRef();
    }

    fn clearDataObject(self: *DropHost) void {
        if (self.last_data_obj) |old| {
            self.last_data_obj = null;
            old.release();
        }
    }

    fn toCoords(self: *DropHost, screen_pt: w.POINT) struct { client: w.POINT, x: f64, y: f64 } {
        var client = screen_pt;
        _ = w.ScreenToClient(self.host_hwnd, &client);
        const scale = dock.scaleOf(self.host_hwnd);
        const top_left = page_drop.toTopLeft(@as(f64, @floatFromInt(client.x)) / scale, @as(f64, @floatFromInt(client.y)) / scale, 0, true);
        return .{ .client = client, .x = top_left.x, .y = top_left.y };
    }

    fn forwardEnter(self: *DropHost, data_obj: ?*Com, key_state: u32, client_pt: w.POINT, eff: *u32, allowed: u32) void {
        const c3 = self.comp_ctl3 orelse {
            eff.* = wd.DROPEFFECT_NONE;
            return;
        };
        var out_eff = allowed;
        const hr = wd.CompositionController3.dragEnter(c3, data_obj, key_state, client_pt, &out_eff);
        self.webview_entered = hr >= 0;
        eff.* = if (hr >= 0) out_eff else wd.DROPEFFECT_NONE;
    }

    fn handleOffer(self: *DropHost, p: *Page, phase: page_drop.Phase, data_obj: ?*Com, key_state: u32, pt: w.POINT, eff: *u32, allowed: u32) HRESULT {
        if (phase == .enter) self.setDataObject(data_obj);
        if (self.session.closed or p.queue.dead) {
            self.leaveWebview();
            self.clearDataObject();
            eff.* = wd.DROPEFFECT_NONE;
            return wd.S_OK;
        }
        const coords = self.toCoords(pt);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const urls = if (data_obj) |d| wd.DataObject.readFileUrls(arena.allocator(), d) catch &.{} else &.{};
        const has_files = urls.len > 0 or (if (data_obj) |d| wd.DataObject.queryHasFiles(d) else false);
        const dec = self.session.onOffer(phase, coords.x, coords.y, urls, has_files);
        if (self.session.closed or p.queue.dead) {
            self.leaveWebview();
            self.clearDataObject();
            eff.* = wd.DROPEFFECT_NONE;
            return wd.S_OK;
        }
        switch (dec) {
            .host => {
                self.leaveWebview();
                eff.* = hostEffect(allowed);
            },
            .reject => {
                self.leaveWebview();
                eff.* = wd.DROPEFFECT_NONE;
            },
            .webview => if (phase == .enter or !self.webview_entered) {
                self.forwardEnter(data_obj, key_state, coords.client, eff, allowed);
            } else if (self.comp_ctl3) |c3| {
                var out_eff = allowed;
                const hr = wd.CompositionController3.dragOver(c3, key_state, coords.client, &out_eff);
                eff.* = if (hr >= 0) out_eff else wd.DROPEFFECT_NONE;
            } else {
                eff.* = wd.DROPEFFECT_NONE;
            },
        }
        return wd.S_OK;
    }

    fn onDragLeave(self: *DropHost) HRESULT {
        self.leaveWebview();
        self.clearDataObject();
        if (!self.session.active) {
            self.session.active_epoch = 0;
            return wd.S_OK;
        }
        self.session.onExit();
        return wd.S_OK;
    }

    fn onDrop(self: *DropHost, p: *Page, data_obj: ?*Com, key_state: u32, pt: w.POINT, eff: *u32, allowed: u32) HRESULT {
        if (self.session.closed or p.queue.dead or !self.session.active or self.session.active_epoch != self.session.epoch) {
            self.leaveWebview();
            self.clearDataObject();
            if (!self.session.active) self.session.active_epoch = 0;
            eff.* = wd.DROPEFFECT_NONE;
            return wd.S_OK;
        }
        const coords = self.toCoords(pt);
        const source_obj = data_obj orelse self.last_data_obj;
        switch (self.session.decision) {
            .host => {
                self.leaveWebview();
                var arena: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena.deinit();
                const urls = if (source_obj) |d| wd.DataObject.readFileUrls(arena.allocator(), d) catch &.{} else &.{};
                const accepted = self.session.deliverDrop(null, coords.x, coords.y, urls);
                self.clearDataObject();
                eff.* = if (!self.session.closed and !p.queue.dead and accepted) hostEffect(allowed) else wd.DROPEFFECT_NONE;
            },
            .webview => {
                self.session.finishWebviewDrop();
                if (self.comp_ctl3) |c3| {
                    if (!self.webview_entered) {
                        var enter_eff = allowed;
                        _ = wd.CompositionController3.dragEnter(c3, source_obj, key_state, coords.client, &enter_eff);
                    }
                    self.webview_entered = false;
                    var out_eff = allowed;
                    const hr = wd.CompositionController3.drop(c3, source_obj, key_state, coords.client, &out_eff);
                    self.clearDataObject();
                    eff.* = if (hr >= 0) out_eff else wd.DROPEFFECT_NONE;
                } else {
                    self.webview_entered = false;
                    self.clearDataObject();
                    eff.* = wd.DROPEFFECT_NONE;
                }
            },
            .reject => {
                self.leaveWebview();
                self.session.onExit();
                self.clearDataObject();
                eff.* = wd.DROPEFFECT_NONE;
            },
        }
        return wd.S_OK;
    }
};

pub fn createController(p: *Page, env: *Com) void {
    if (p.drop_host == null) {
        p.drop_host = DropHost.create(p) catch {
            failDropController(p);
            return;
        };
    }
    if (p.queue.dead) return;
    const host = p.drop_host.?;
    const handler = p.makeHandler(handlers.CompCtlCreated) catch {
        failDropController(p);
        return;
    };
    defer _ = wv.Com.release(handler);
    const hr = if (p.queue.options.private)
        privateCompositionController(env, host.host_hwnd, handler)
    else blk: {
        const env3 = wv.query(env, &wd.iid_environment3) orelse {
            failDropController(p);
            return;
        };
        defer env3.release();
        break :blk wd.Environment3.createCompositionController(env3, host.host_hwnd, handler);
    };
    if (hr < 0) {
        std.log.warn("nanoui: CreateCoreWebView2CompositionController failed (0x{x})", .{@as(u32, @bitCast(hr))});
        failDropController(p);
    }
}

fn failDropController(p: *Page) void {
    p.endHiddenShow();
    if (!p.queue.dead) handlers.blockFilteredPage(p, "WebView2 file drop interception is unavailable");
}

fn privateCompositionController(env: *Com, parent: w.HWND, handler: *Com) HRESULT {
    const env10 = wv.query(env, &wv.iid_environment10) orelse {
        std.log.warn("nanoui: this WebView2 runtime cannot make a private page; it stays blank", .{});
        return -1;
    };
    defer env10.release();
    var opts: ?*Com = null;
    const oh = wv.Environment10.createControllerOptions(env10, &opts);
    if (oh < 0) return oh;
    const o = opts orelse return -1;
    defer o.release();
    const ph = wv.ControllerOptions.setInPrivate(o, 1);
    if (ph < 0) return ph;
    return wd.Environment10.createCompositionControllerWithOptions(env10, parent, o, handler);
}

pub fn readyDocked(p: *Page, ctl: *Com) void {
    if (p.queue.options.transparent) {
        const hr = dock.setDefaultBackground(ctl, .{ .a = 0, .r = 0, .g = 0, .b = 0 });
        if (hr < 0) std.log.warn("nanoui: put_DefaultBackgroundColor failed (0x{x}): the page is opaque", .{@as(u32, @bitCast(hr))});
    }
    if (p.queue.dead) return;
    const host = p.drop_host orelse return;
    if (p.frame_px) |r| host.setBounds(ctl, r);
    if (p.queue.dead) return;
    host.setVisible(p.shown);
    if (p.queue.dead) return;
    _ = wv.Controller.setIsVisible(ctl, if (p.shown) 1 else 0);
}

pub fn applyBounds(p: *Page) void {
    const host = p.drop_host orelse return;
    if (p.docked) {
        if (p.frame_px) |r| host.setBounds(p.controller, r);
        return;
    }
    var rect: w.RECT = undefined;
    if (w.GetClientRect(p.hwnd, &rect) == 0) return;
    host.setBounds(p.controller, .{
        .left = 0,
        .top = 0,
        .right = rect.right - rect.left,
        .bottom = rect.bottom - rect.top,
    });
}

fn hostEffect(allowed: u32) u32 {
    if (allowed & wd.DROPEFFECT_COPY != 0) return wd.DROPEFFECT_COPY;
    if (allowed & wd.DROPEFFECT_MOVE != 0) return wd.DROPEFFECT_MOVE;
    if (allowed & wd.DROPEFFECT_LINK != 0) return wd.DROPEFFECT_LINK;
    return wd.DROPEFFECT_NONE;
}
