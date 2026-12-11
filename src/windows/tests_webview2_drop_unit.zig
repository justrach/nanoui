//! WebView2 file-drop interception unit tests (IDataObject + fake controller)
//! and shared COM test fixtures for the live Evergreen acceptance suite.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const wv = @import("webview2.zig");
const wd = @import("webview2_drop.zig");
const drop_mod = @import("../page_webview2_drop.zig");
const dock = @import("../page_webview2_dock.zig");
const page = @import("../page.zig");
const Page = @import("../page_webview2.zig").Page;
const Window = @import("window.zig").Window;
const App = @import("app.zig").App;
const types = @import("../window_types.zig");
const ui = @import("../ui/ui.zig");

pub const Com = wv.Com;
pub const HRESULT = wv.HRESULT;

const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));
const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));
const OLE_E_ADVISENOTSUPPORTED: HRESULT = @bitCast(@as(u32, 0x80040003));
const DATA_S_SAMEFORMATETC: HRESULT = 0x00040130;

extern "shell32" fn SHCreateStdEnumFmtEtc(count: u32, fmts: [*]const wd.FORMATETC, out: *?*anyopaque) callconv(.winapi) HRESULT;

/// Heap-allocated OLE `IDataObject` serving `CF_HDROP` for one or more paths.
pub const FileDataObject = struct {
    com: Com = .{ .vtable = &vtable_storage },
    refs: u32 = 1,
    gpa: std.mem.Allocator,
    paths: [][:0]u16,

    const vtable_storage: [12]*const anyopaque = .{
        &queryInterface, &addRef,       &release,      &getData,
        &getDataHere,    &queryGetData, &getCanonical, &setData,
        &enumFormatEtc,  &dAdvise,      &dUnadvise,    &enumDAdvise,
    };

    pub fn create(gpa: std.mem.Allocator, utf8_paths: []const []const u8) !*FileDataObject {
        const self = try gpa.create(FileDataObject);
        errdefer gpa.destroy(self);
        const list = try gpa.alloc([:0]u16, utf8_paths.len);
        errdefer gpa.free(list);
        var filled: usize = 0;
        errdefer for (list[0..filled]) |p| gpa.free(p);
        for (utf8_paths, 0..) |p, i| {
            list[i] = try std.unicode.utf8ToUtf16LeAllocZ(gpa, p);
            filled += 1;
        }
        self.* = .{ .gpa = gpa, .paths = list };
        return self;
    }

    fn from(this: *Com) *FileDataObject {
        return @fieldParentPtr("com", this);
    }

    fn queryInterface(this: *Com, iid: *const wv.Guid, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
        const dst = out orelse return wd.E_POINTER;
        if (wd.guidEql(iid, &wd.iid_unknown) or wd.guidEql(iid, &wd.iid_data_object)) {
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
        if (n == 0) {
            for (self.paths) |p| self.gpa.free(p);
            self.gpa.free(self.paths);
            self.gpa.destroy(self);
        }
        return n;
    }

    fn matchesHdrop(fmt: *const wd.FORMATETC) bool {
        return fmt.cf_format == wd.CF_HDROP and (fmt.tymed & wd.TYMED_HGLOBAL) != 0 and (fmt.dw_aspect & wd.DVASPECT_CONTENT) != 0;
    }

    fn getData(this: *Com, fmt_opt: ?*const wd.FORMATETC, med_opt: ?*wd.STGMEDIUM) callconv(.winapi) HRESULT {
        const fmt = fmt_opt orelse return wd.E_POINTER;
        const med = med_opt orelse return wd.E_POINTER;
        med.* = .{};
        if (!matchesHdrop(fmt)) return wd.DV_E_FORMATETC;
        const self = from(this);
        var units_needed: usize = 1;
        for (self.paths) |p| units_needed += p.len + 1;
        const total = @sizeOf(wd.DROPFILES) + units_needed * @sizeOf(u16);
        const mem = w.GlobalAlloc(w.GMEM_MOVEABLE | wd.GMEM_ZEROINIT, total) orelse return E_OUTOFMEMORY;
        const locked = w.GlobalLock(mem) orelse {
            _ = w.GlobalFree(mem);
            return wd.E_FAIL;
        };
        const bytes: [*]u8 = @ptrCast(locked);
        @memset(bytes[0..total], 0);
        const hdr: *wd.DROPFILES = @ptrCast(@alignCast(locked));
        hdr.* = .{ .p_files = @sizeOf(wd.DROPFILES), .f_wide = 1 };
        var dst: [*]u16 = @ptrCast(@alignCast(bytes + @sizeOf(wd.DROPFILES)));
        for (self.paths) |p| {
            const n = p.len + 1;
            @memcpy(dst[0..n], p.ptr[0..n]);
            dst += n;
        }
        _ = w.GlobalUnlock(mem);
        med.* = .{ .tymed = wd.TYMED_HGLOBAL, .data = mem, .p_unk_for_release = null };
        return wd.S_OK;
    }

    fn getDataHere(_: *Com, _: ?*const wd.FORMATETC, _: ?*wd.STGMEDIUM) callconv(.winapi) HRESULT {
        return E_NOTIMPL;
    }

    fn queryGetData(_: *Com, fmt_opt: ?*const wd.FORMATETC) callconv(.winapi) HRESULT {
        const fmt = fmt_opt orelse return wd.E_POINTER;
        return if (matchesHdrop(fmt)) wd.S_OK else wd.DV_E_FORMATETC;
    }

    fn getCanonical(_: *Com, _: ?*const wd.FORMATETC, out_opt: ?*wd.FORMATETC) callconv(.winapi) HRESULT {
        if (out_opt) |out| out.ptd = null;
        return DATA_S_SAMEFORMATETC;
    }

    fn setData(_: *Com, _: ?*const wd.FORMATETC, _: ?*wd.STGMEDIUM, _: wv.BOOL) callconv(.winapi) HRESULT {
        return E_NOTIMPL;
    }

    fn enumFormatEtc(_: *Com, dir: u32, out_opt: ?*?*anyopaque) callconv(.winapi) HRESULT {
        const out = out_opt orelse return wd.E_POINTER;
        out.* = null;
        if (dir != 1) return E_NOTIMPL;
        const fmt = [_]wd.FORMATETC{.{ .cf_format = wd.CF_HDROP }};
        return SHCreateStdEnumFmtEtc(1, &fmt, out);
    }

    fn adviseReject(_: *Com, _: ?*const wd.FORMATETC, _: u32, _: ?*Com, _: ?*u32) callconv(.winapi) HRESULT {
        return OLE_E_ADVISENOTSUPPORTED;
    }
    const dAdvise = adviseReject;
    fn dUnadvise(_: *Com, _: u32) callconv(.winapi) HRESULT {
        return OLE_E_ADVISENOTSUPPORTED;
    }
    fn enumDAdvise(_: *Com, _: ?*?*anyopaque) callconv(.winapi) HRESULT {
        return OLE_E_ADVISENOTSUPPORTED;
    }
};

pub const DropCapture = struct {
    gpa: std.mem.Allocator,
    mode: types.PageDropDecision = .host,
    close_on_drop: ?*Window = null,
    offers: usize = 0,
    drops: usize = 0,
    cancels: usize = 0,
    last_x: f64 = 0,
    last_y: f64 = 0,
    copied_urls: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *DropCapture) void {
        for (self.copied_urls.items) |u| self.gpa.free(u);
        self.copied_urls.deinit(self.gpa);
    }

    pub fn onOffer(ctx: ?*anyopaque, offer: types.PageDropOffer) types.PageDropDecision {
        const self: *DropCapture = @ptrCast(@alignCast(ctx));
        self.offers += 1;
        self.last_x = offer.x;
        self.last_y = offer.y;
        return self.mode;
    }

    pub fn onDrop(ctx: ?*anyopaque, ev: types.PageDropEvent) bool {
        const self: *DropCapture = @ptrCast(@alignCast(ctx));
        self.drops += 1;
        self.last_x = ev.x;
        self.last_y = ev.y;
        for (self.copied_urls.items) |u| self.gpa.free(u);
        self.copied_urls.clearRetainingCapacity();
        for (ev.urls) |u| {
            const copy = self.gpa.dupe(u8, u) catch continue;
            self.copied_urls.append(self.gpa, copy) catch self.gpa.free(copy);
        }
        if (self.close_on_drop) |win| {
            self.close_on_drop = null;
            win.destroyNow();
        }
        return self.copied_urls.items.len > 0;
    }

    pub fn onCancel(ctx: ?*anyopaque) void {
        const self: *DropCapture = @ptrCast(@alignCast(ctx));
        self.cancels += 1;
    }
};

pub fn dtEnter(dt: *Com, obj: *Com, pt: w.POINT, eff: *u32) HRESULT {
    return dt.slot(*const fn (*Com, ?*Com, u32, w.POINT, *u32) callconv(.winapi) HRESULT, 3)(dt, obj, 0, pt, eff);
}

pub fn dtOver(dt: *Com, pt: w.POINT, eff: *u32) HRESULT {
    return dt.slot(*const fn (*Com, u32, w.POINT, *u32) callconv(.winapi) HRESULT, 4)(dt, 0, pt, eff);
}

pub fn dtLeave(dt: *Com) HRESULT {
    return dt.slot(*const fn (*Com) callconv(.winapi) HRESULT, 5)(dt);
}

pub fn dtDrop(dt: *Com, obj: *Com, pt: w.POINT, eff: *u32) HRESULT {
    return dt.slot(*const fn (*Com, ?*Com, u32, w.POINT, *u32) callconv(.winapi) HRESULT, 6)(dt, obj, 0, pt, eff);
}

pub fn screenPointOf(hwnd: w.HWND, cx: i32, cy: i32) w.POINT {
    var pt: w.POINT = .{ .x = cx, .y = cy };
    _ = w.ClientToScreen(hwnd, &pt);
    return pt;
}

pub fn emptyView(_: *u8, _: *ui.Context) void {}

/// Fake `ICoreWebView2CompositionController` + `ICoreWebView2CompositionController3`
/// verifying COM drag forwarding, Leave pairing, and zero reference leaks.
const FakeComp = struct {
    comp_com: Com = .{ .vtable = &comp_vtable },
    comp3_com: Com = .{ .vtable = &comp3_vtable },
    refs: u32 = 1,
    enter_calls: usize = 0,
    over_calls: usize = 0,
    leave_calls: usize = 0,
    drop_calls: usize = 0,
    root_visual_clears: usize = 0,
    last_pt: w.POINT = .{},
    webview_effect: u32 = wd.DROPEFFECT_COPY,

    const comp_vtable: [11]*const anyopaque = blk: {
        var t: [11]*const anyopaque = @splat(&unimpl);
        t[0] = &Iface("comp_com").qi;
        t[1] = &Iface("comp_com").add;
        t[2] = &Iface("comp_com").rel;
        t[4] = &putRootVisual;
        break :blk t;
    };

    const comp3_vtable: [16]*const anyopaque = blk: {
        var t: [16]*const anyopaque = @splat(&unimpl);
        t[0] = &Iface("comp3_com").qi;
        t[1] = &Iface("comp3_com").add;
        t[2] = &Iface("comp3_com").rel;
        t[12] = &c3DragEnter;
        t[13] = &c3DragLeave;
        t[14] = &c3DragOver;
        t[15] = &c3Drop;
        break :blk t;
    };

    fn Iface(comptime field: []const u8) type {
        return struct {
            fn self(c: *Com) *FakeComp {
                return @fieldParentPtr(field, c);
            }
            fn qi(c: *Com, iid: *const wv.Guid, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
                const s = self(c);
                const dst = out orelse return wd.E_POINTER;
                if (wd.guidEql(iid, &wd.iid_unknown) or wd.guidEql(iid, &wd.iid_composition_controller)) {
                    s.refs += 1;
                    dst.* = @ptrCast(&s.comp_com);
                    return wd.S_OK;
                }
                if (wd.guidEql(iid, &wd.iid_composition_controller3)) {
                    s.refs += 1;
                    dst.* = @ptrCast(&s.comp3_com);
                    return wd.S_OK;
                }
                dst.* = null;
                return wd.E_NOINTERFACE;
            }
            fn add(c: *Com) callconv(.winapi) u32 {
                const s = self(c);
                s.refs += 1;
                return s.refs;
            }
            fn rel(c: *Com) callconv(.winapi) u32 {
                const s = self(c);
                s.refs -= 1;
                return s.refs;
            }
        };
    }

    fn unimpl() callconv(.winapi) HRESULT {
        return E_NOTIMPL;
    }

    fn putRootVisual(c: *Com, v: ?*anyopaque) callconv(.winapi) HRESULT {
        if (v == null) Iface("comp_com").self(c).root_visual_clears += 1;
        return wd.S_OK;
    }

    fn c3DragEnter(c: *Com, _: ?*Com, _: u32, pt: w.POINT, eff: *u32) callconv(.winapi) HRESULT {
        const s = Iface("comp3_com").self(c);
        s.enter_calls += 1;
        s.last_pt = pt;
        eff.* = s.webview_effect;
        return wd.S_OK;
    }

    fn c3DragLeave(c: *Com) callconv(.winapi) HRESULT {
        Iface("comp3_com").self(c).leave_calls += 1;
        return wd.S_OK;
    }

    fn c3DragOver(c: *Com, _: u32, pt: w.POINT, eff: *u32) callconv(.winapi) HRESULT {
        const s = Iface("comp3_com").self(c);
        s.over_calls += 1;
        s.last_pt = pt;
        eff.* = s.webview_effect;
        return wd.S_OK;
    }

    fn c3Drop(c: *Com, _: ?*Com, _: u32, pt: w.POINT, eff: *u32) callconv(.winapi) HRESULT {
        const s = Iface("comp3_com").self(c);
        s.drop_calls += 1;
        s.last_pt = pt;
        eff.* = s.webview_effect;
        return wd.S_OK;
    }
};

test "IDataObject CF_HDROP builds UTF-16LE DROPFILES and converts Unicode/spaced paths to file URLs" {
    const gpa = testing.allocator;
    const obj = try FileDataObject.create(gpa, &.{ "C:\\tmp\\drop café.txt", "D:\\dir\\two.bin" });
    defer _ = obj.com.release();

    try testing.expect(wd.DataObject.queryHasFiles(&obj.com));
    var other_fmt: wd.FORMATETC = .{ .cf_format = 1 }; // CF_TEXT
    try testing.expect(obj.com.slot(*const fn (*Com, *const wd.FORMATETC) callconv(.winapi) HRESULT, 5)(&obj.com, &other_fmt) != wd.S_OK);

    var enum_raw: ?*anyopaque = null;
    try testing.expectEqual(wd.S_OK, obj.com.slot(*const fn (*Com, u32, *?*anyopaque) callconv(.winapi) HRESULT, 8)(&obj.com, 1, &enum_raw));
    const enum_com: *Com = @ptrCast(@alignCast(enum_raw.?));
    enum_com.release();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const urls = try wd.DataObject.readFileUrls(arena.allocator(), &obj.com);
    try testing.expectEqual(@as(usize, 2), urls.len);
    try testing.expectEqualStrings("file:///C:/tmp/drop%20caf%C3%A9.txt", urls[0]);
    try testing.expectEqualStrings("file:///D:/dir/two.bin", urls[1]);
}

test "WebView2 DropHost enforces .host, .webview, dynamic switching, .reject, cancel, navigate, and safe teardown" {
    const gpa = testing.allocator;
    const app = try gpa.create(App);
    app.* = .{ .gpa = gpa, .io = testing.io, .options = .{ .quit_on_last_window_closed = false }, .flags = .{ .hidden = true }, .gui = true };
    defer app.destroy();

    var dummy: u8 = 0;
    const win = try app.newWindowImpl(.{ .title = "drop-unit", .width = 400, .height = 300, .visible = false, .content = .{ .view = .init(&dummy, emptyView) } });
    const hwnd = win.hwnd orelse return error.SkipZigTest;

    var cap: DropCapture = .{ .gpa = gpa };
    defer cap.deinit();

    const p = try gpa.create(Page);
    p.* = .{
        .queue = page.Queue(Window).init(win, .{ .file_drop = .{ .ctx = &cap, .on_offer = DropCapture.onOffer, .on_drop = DropCapture.onDrop, .on_cancel = DropCapture.onCancel } }),
        .hwnd = hwnd,
        .owner_hwnd = hwnd,
        .target = try Page.Target.create(gpa, p),
        .data_dir = try gpa.dupeSentinel(u16, &.{}, 0),
    };
    win.page = p;

    const host = try drop_mod.DropHost.createForTest(p, hwnd);
    p.drop_host = host;
    var fake: FakeComp = .{};
    host.attachForTest(&fake.comp_com, &fake.comp3_com);
    const dt = host.dropTarget();
    _ = dt.addRef();
    defer _ = dt.release();

    const obj = try FileDataObject.create(gpa, &.{"C:\\tmp\\drop café.txt"});
    defer _ = obj.com.release();

    const s = dock.scaleOf(hwnd);
    const spt = screenPointOf(hwnd, 96, 48);

    // 1. Host consumes: 0 WebView2 calls, single delivery, top-left logical coords.
    cap.mode = .host;
    var eff: u32 = wd.DROPEFFECT_COPY | wd.DROPEFFECT_MOVE;
    try testing.expectEqual(wd.S_OK, dtEnter(dt, &obj.com, spt, &eff));
    try testing.expectEqual(wd.DROPEFFECT_COPY, eff);
    try testing.expectEqual(wd.S_OK, dtOver(dt, spt, &eff));
    eff = wd.DROPEFFECT_COPY | wd.DROPEFFECT_MOVE;
    try testing.expectEqual(wd.S_OK, dtDrop(dt, &obj.com, spt, &eff));
    try testing.expectEqual(wd.DROPEFFECT_COPY, eff);
    try testing.expectEqual(@as(usize, 1), cap.drops);
    try testing.expectEqual(@as(usize, 0), fake.enter_calls + fake.over_calls + fake.drop_calls);
    try testing.expectApproxEqAbs(@as(f64, 96.0) / s, cap.last_x, 0.5);
    try testing.expectApproxEqAbs(@as(f64, 48.0) / s, cap.last_y, 0.5);
    try testing.expectEqualStrings("file:///C:/tmp/drop%20caf%C3%A9.txt", cap.copied_urls.items[0]);

    // 2. WebView route forwards client coords and never calls host on_drop.
    cap.mode = .webview;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtEnter(dt, &obj.com, spt, &eff));
    try testing.expectEqual(wd.S_OK, dtOver(dt, spt, &eff));
    try testing.expectEqual(wd.S_OK, dtDrop(dt, &obj.com, spt, &eff));
    try testing.expectEqual(@as(usize, 1), cap.drops);
    try testing.expectEqual(@as(usize, 1), fake.enter_calls);
    try testing.expectEqual(@as(usize, 1), fake.over_calls);
    try testing.expectEqual(@as(usize, 1), fake.drop_calls);
    try testing.expectEqual(@as(i32, 96), fake.last_pt.x);
    try testing.expectEqual(@as(i32, 48), fake.last_pt.y);

    // 3. Dynamic .host -> .webview -> .host -> .reject transitions pair DragEnter/DragLeave cleanly.
    cap.mode = .host;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtEnter(dt, &obj.com, spt, &eff));
    try testing.expectEqual(@as(usize, 1), fake.enter_calls);
    cap.mode = .webview;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtOver(dt, spt, &eff));
    try testing.expectEqual(@as(usize, 2), fake.enter_calls);
    cap.mode = .host;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtOver(dt, spt, &eff));
    try testing.expectEqual(@as(usize, 1), fake.leave_calls);
    cap.mode = .reject;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtOver(dt, spt, &eff));
    try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
    try testing.expectEqual(wd.S_OK, dtDrop(dt, &obj.com, spt, &eff));
    try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
    try testing.expectEqual(@as(usize, 1), cap.cancels);
    try testing.expectEqual(@as(usize, 1), cap.drops);

    // 4. DragLeave and onNavigate cancel cleanly without double cancelling.
    cap.mode = .webview;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtEnter(dt, &obj.com, spt, &eff));
    try testing.expectEqual(@as(usize, 3), fake.enter_calls);
    host.onNavigate();
    try testing.expectEqual(@as(usize, 2), fake.leave_calls);
    try testing.expectEqual(@as(usize, 2), cap.cancels);
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtDrop(dt, &obj.com, spt, &eff));
    try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
    try testing.expectEqual(wd.S_OK, dtLeave(dt));
    try testing.expectEqual(@as(usize, 2), cap.cancels);

    // 5. Reentrant close inside on_drop and late retained IDropTarget call never crash or double-cancel.
    cap.mode = .host;
    cap.close_on_drop = win;
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtEnter(dt, &obj.com, spt, &eff));
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtDrop(dt, &obj.com, spt, &eff));
    try testing.expectEqual(@as(usize, 2), cap.drops);
    try testing.expectEqual(@as(usize, 2), cap.cancels);
    eff = wd.DROPEFFECT_COPY;
    try testing.expectEqual(wd.S_OK, dtEnter(dt, &obj.com, spt, &eff));
    try testing.expectEqual(wd.DROPEFFECT_NONE, eff);
    try testing.expectEqual(@as(u32, 1), fake.refs);
}
