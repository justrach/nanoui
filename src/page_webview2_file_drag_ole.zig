//! Copy-only OLE `IDataObject` + `IDropSource` for a page's `CF_HDROP` offer.
//! `DoDragDrop` runs on the UI thread from a message-only window so `start`
//! can return while the native session continues.
const std = @import("std");
const w = @import("windows/win32.zig");
const wv = @import("windows/webview2.zig");
const wd = @import("windows/webview2_drop.zig");

const Com = wv.Com;
const HRESULT = wv.HRESULT;

pub const DRAGDROP_S_DROP: HRESULT = 0x00040100;
pub const DRAGDROP_S_CANCEL: HRESULT = 0x00040101;
pub const DRAGDROP_S_USEDEFAULTCURSORS: HRESULT = 0x00040102;
const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));
const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));
const OLE_E_ADVISENOTSUPPORTED: HRESULT = @bitCast(@as(u32, 0x80040003));
const DATA_S_SAMEFORMATETC: HRESULT = 0x00040130;
const MK_LBUTTON: u32 = 0x0001;

pub const iid_drop_source: wv.Guid = .{ .a = 0x00000121, .b = 0x0000, .c = 0x0000, .d = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };

pub extern "ole32" fn DoDragDrop(data: *Com, source: *Com, ok_effect: u32, effect: *u32) callconv(.winapi) HRESULT;
extern "shell32" fn SHCreateStdEnumFmtEtc(count: u32, fmts: [*]const wd.FORMATETC, out: *?*anyopaque) callconv(.winapi) HRESULT;

pub const DropObject = struct {
    com: Com = .{ .vtable = &vtable_storage },
    refs: u32 = 1,
    gpa: std.mem.Allocator,
    paths: [][:0]u16,

    const vtable_storage: [12]*const anyopaque = .{
        &queryInterface, &addRef,       &release,      &getData,
        &getDataHere,    &queryGetData, &getCanonical, &setData,
        &enumFormatEtc,  &dAdvise,      &dUnadvise,    &enumDAdvise,
    };

    pub fn create(gpa: std.mem.Allocator, utf8_paths: []const []const u8) !*DropObject {
        const self = try gpa.create(DropObject);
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

    fn from(this: *Com) *DropObject {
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

pub const DropSource = struct {
    com: Com = .{ .vtable = &vtable_storage },
    refs: u32 = 1,
    gpa: std.mem.Allocator,
    /// Let go: the receiver has the files now, and answers in its own time.
    dropped: bool = false,
    /// Given up (another press came): the next question ends the drag.
    abandoned: bool = false,

    const vtable_storage: [5]*const anyopaque = .{
        &queryInterface, &addRef, &release, &queryContinue, &giveFeedback,
    };

    pub fn create(gpa: std.mem.Allocator) !*DropSource {
        const self = try gpa.create(DropSource);
        self.* = .{ .gpa = gpa };
        return self;
    }

    fn from(this: *Com) *DropSource {
        return @fieldParentPtr("com", this);
    }

    fn queryInterface(this: *Com, iid: *const wv.Guid, out: ?*?*anyopaque) callconv(.winapi) HRESULT {
        const dst = out orelse return wd.E_POINTER;
        if (wd.guidEql(iid, &wd.iid_unknown) or wd.guidEql(iid, &iid_drop_source)) {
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

    pub fn queryContinue(this: *Com, escape: wv.BOOL, keys: u32) callconv(.winapi) HRESULT {
        const self = from(this);
        if (escape != 0 or self.abandoned) return DRAGDROP_S_CANCEL;
        if (keys & MK_LBUTTON == 0) {
            self.dropped = true;
            return DRAGDROP_S_DROP;
        }
        return wd.S_OK;
    }

    fn giveFeedback(_: *Com, _: u32) callconv(.winapi) HRESULT {
        return DRAGDROP_S_USEDEFAULTCURSORS;
    }
};

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("NanoUIPageFileDrag");
const HWND_MESSAGE: w.HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));
pub const WM_RUN: u32 = w.WM_APP + 0x41;
var registered = false;
var helper: ?w.HWND = null;

pub fn helperWindow() !w.HWND {
    if (helper) |h| return h;
    const inst = w.GetModuleHandleW(null);
    if (!registered) {
        var wc = w.WNDCLASSEXW{
            .lpfnWndProc = helperProc,
            .hInstance = inst,
            .lpszClassName = class_name,
        };
        if (w.RegisterClassExW(&wc) == 0) return error.FileDragNotStarted;
        registered = true;
    }
    helper = w.CreateWindowExW(0, class_name, class_name, 0, 0, 0, 0, 0, HWND_MESSAGE, null, inst, null) orelse return error.FileDragNotStarted;
    return helper.?;
}

/// Turns the drag's own message loop once, so it asks its source again.
pub fn wake() void {
    if (helper) |h| _ = w.PostMessageW(h, 0, 0, 0);
}

fn helperProc(hwnd: w.HWND, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
    if (msg == WM_RUN) {
        const run: *const fn (*anyopaque) void = @ptrFromInt(wp);
        run(@ptrFromInt(@as(usize, @bitCast(lp))));
        return 0;
    }
    return w.DefWindowProcW(hwnd, msg, wp, lp);
}

test "IDropSource reports drop, cancel, and continue from the key state" {
    const gpa = std.testing.allocator;
    const src = try DropSource.create(gpa);
    defer _ = src.com.release();
    try std.testing.expectEqual(DRAGDROP_S_CANCEL, DropSource.queryContinue(&src.com, 1, MK_LBUTTON));
    try std.testing.expectEqual(DRAGDROP_S_DROP, DropSource.queryContinue(&src.com, 0, 0));
    try std.testing.expectEqual(wd.S_OK, DropSource.queryContinue(&src.com, 0, MK_LBUTTON));
    src.abandoned = true;
    try std.testing.expectEqual(DRAGDROP_S_CANCEL, DropSource.queryContinue(&src.com, 0, MK_LBUTTON));
}

test "CF_HDROP data object offers both Unicode paths in one DROPFILES" {
    const gpa = std.testing.allocator;
    const obj = try DropObject.create(gpa, &.{ "C:\\tmp\\first export.txt", "D:\\dir\\第二 export.txt" });
    defer _ = obj.com.release();
    try std.testing.expect(wd.DataObject.queryHasFiles(&obj.com));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const urls = try wd.DataObject.readFileUrls(arena.allocator(), &obj.com);
    try std.testing.expectEqual(@as(usize, 2), urls.len);
    try std.testing.expectEqualStrings("file:///C:/tmp/first%20export.txt", urls[0]);
    try std.testing.expectEqualStrings("file:///D:/dir/%E7%AC%AC%E4%BA%8C%20export.txt", urls[1]);
}
