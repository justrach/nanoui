//! WKDownload / WKNavigationDelegate download interception for `page_webkit.zig`
//! (macOS and iOS): lets `PageOptions.download` authorize eligible downloads,
//! choose or cancel a destination URL asynchronously, overwrite an existing
//! destination file, and settle cancellation cleanly when the owning window closes.
const std = @import("std");
const objc = @import("objc.zig");
const window_types = @import("window_types.zig");
const Page = @import("page_webkit.zig").Page;

const wk_policy_cancel: objc.NSInteger = 0;
const wk_policy_download: objc.NSInteger = 2;
const ns_url_error_cancelled: objc.NSInteger = -999;

const DestinationBlock = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (*const anyopaque, ?objc.Object) callconv(.c) void,
};

extern "c" fn _Block_copy(aBlock: *const anyopaque) *const anyopaque;
extern "c" fn _Block_release(aBlock: *const anyopaque) void;

var next_pending_id: u64 = 0;
var pending_head: ?*Item = null;

/// Tracks active downloads owned by a single `Page` so closing the page can
/// cancel every pending prompt or in-flight `WKDownload` deterministically.
pub const Tracker = struct {
    items: std.ArrayList(*Item) = .empty,

    pub fn cancelAll(self: *Tracker, gpa: std.mem.Allocator) void {
        while (self.items.pop()) |item| {
            item.cancelAndSettle();
        }
        self.items.deinit(gpa);
    }

    fn remove(self: *Tracker, target: *Item) void {
        for (self.items.items, 0..) |it, i| {
            if (it == target) {
                _ = self.items.swapRemove(i);
                return;
            }
        }
    }
};

const Item = struct {
    page: *Page,
    download: objc.Object,
    delegate: objc.Object,
    url: []u8,
    suggested_filename: []u8,
    chosen_path: ?[]u8 = null,
    staging: ?Staging = null,
    pending_id: u64 = 0,
    pending_handler: ?*const anyopaque = null,
    next_pending: ?*Item = null,
    settled: bool = false,
    cancelled_by_app: bool = false,

    fn detachDelegate(self: *Item) void {
        objc.setZig(self.delegate, null);
        objc.msg(void, self.download, "setDelegate:", .{@as(?objc.Object, null)});
    }

    fn cancelAndSettle(self: *Item) void {
        unlinkPending(self);
        self.detachDelegate();
        if (self.pending_handler) |h| {
            self.pending_handler = null;
            callDestBlock(h, null);
            _Block_release(h);
        } else {
            objc.msg(void, self.download, "cancel:", .{@as(?objc.Object, null)});
        }
        settle(self, .cancelled, "");
    }
};

pub fn delegateClass() objc.Class {
    return objc.defineClass(.{
        .name = "NanoUIDownloadDelegate",
        .superclass = "NSObject",
        .protocols = &.{"WKDownloadDelegate"},
        .methods = &.{
            .{ .name = "download:decideDestinationUsingResponse:suggestedFilename:completionHandler:", .imp = &dlDecideDestination, .types = "v@:@@@@?" },
            .{ .name = "downloadDidFinish:", .imp = &dlDidFinish, .types = "v@:@" },
            .{ .name = "download:didFailWithError:resumeData:", .imp = &dlDidFail, .types = "v@:@@@" },
        },
    });
}

/// Evaluates `navigationAction.shouldPerformDownload` when `PageOptions.download`
/// is enabled. Returns a `WKNavigationActionPolicy` override or `null` for
/// normal navigation.
pub fn actionPolicy(p: *Page, action: objc.Object) ?objc.NSInteger {
    const dl_opts = p.queue.options.download orelse return null;
    if (!objc.msg(objc.BOOL, action, "respondsToSelector:", .{objc.sel("shouldPerformDownload")})) return null;
    if (!objc.msg(objc.BOOL, action, "shouldPerformDownload", .{})) return null;

    const pool = objc.Pool.push();
    defer pool.pop();

    const tf = objc.msg(?objc.Object, action, "targetFrame", .{});
    const is_main = if (tf) |f| objc.msg(objc.BOOL, f, "isMainFrame", .{}) else true;
    const url = requestUrlString(objc.msg(?objc.Object, action, "request", .{}));

    if (dl_opts.should_download) |pred| {
        p.enterDownload();
        defer p.leaveDownload();
        const ok = pred(dl_opts.ctx, .{
            .url = url,
            .is_main_frame = is_main,
        });
        if (p.queue.dead or !ok) return wk_policy_cancel;
    }
    return wk_policy_download;
}

/// Evaluates a navigation response for `Content-Disposition: attachment` or an
/// unrenderable MIME type when `PageOptions.download` is enabled.
pub fn responsePolicy(p: *Page, nav_response: objc.Object) ?objc.NSInteger {
    const dl_opts = p.queue.options.download orelse return null;
    const pool = objc.Pool.push();
    defer pool.pop();

    const resp = objc.msg(?objc.Object, nav_response, "response", .{}) orelse return null;
    const can_show = objc.msg(objc.BOOL, nav_response, "canShowMIMEType", .{});
    if (can_show and !responseIsAttachment(resp)) return null;

    const is_main = objc.msg(objc.BOOL, nav_response, "isForMainFrame", .{});
    const url = responseUrlString(resp);
    const fname = objc.fromNSString(objc.msg(?objc.Object, resp, "suggestedFilename", .{}));
    const mime = objc.fromNSString(objc.msg(?objc.Object, resp, "MIMEType", .{}));
    const expected: i64 = @intCast(objc.msg(c_longlong, resp, "expectedContentLength", .{}));

    if (dl_opts.should_download) |pred| {
        p.enterDownload();
        defer p.leaveDownload();
        const ok = pred(dl_opts.ctx, .{
            .url = url,
            .suggested_filename = fname,
            .mime_type = mime,
            .expected_bytes = expected,
            .is_main_frame = is_main,
        });
        if (p.queue.dead or !ok) return wk_policy_cancel;
    }
    return wk_policy_download;
}

/// Attaches a delegate to a newly created `WKDownload` promoted from a
/// navigation action or response.
pub fn attach(p: *Page, download: objc.Object) void {
    attachInner(p, download) catch {
        objc.msg(void, download, "cancel:", .{@as(?objc.Object, null)});
    };
}

fn attachInner(p: *Page, download: objc.Object) !void {
    if (p.queue.dead or p.queue.options.download == null) return error.Cancelled;
    const gpa = p.queue.gpa;
    const pool = objc.Pool.push();
    defer pool.pop();

    const orig_url = requestUrlString(objc.msg(?objc.Object, download, "originalRequest", .{}));
    const url_copy = try gpa.dupe(u8, orig_url);
    errdefer gpa.free(url_copy);

    const fname_copy = try gpa.dupe(u8, "");
    errdefer gpa.free(fname_copy);

    const dl_delegate = objc.msg(objc.Object, delegateClass(), "new", .{});
    errdefer objc.release(dl_delegate);

    const item = try gpa.create(Item);
    errdefer gpa.destroy(item);

    try p.downloads.items.append(gpa, item);

    item.* = .{
        .page = p,
        .download = objc.retain(download),
        .delegate = dl_delegate,
        .url = url_copy,
        .suggested_filename = fname_copy,
    };
    objc.setZig(dl_delegate, item);
    objc.msg(void, download, "setDelegate:", .{dl_delegate});
}

fn dlDecideDestination(
    self_obj: objc.Object,
    _: objc.SEL,
    _: objc.Object,
    response: objc.Object,
    suggested_name: ?objc.Object,
    handler: objc.Object,
) callconv(.c) void {
    const item = itemFromDelegate(self_obj) orelse return callDestBlock(@ptrCast(handler), null);
    const p = item.page;
    if (item.settled or p.queue.dead) return callDestBlock(@ptrCast(handler), null);
    const dl_opts = p.queue.options.download orelse return callDestBlock(@ptrCast(handler), null);

    const pool = objc.Pool.push();
    defer pool.pop();

    const gpa = p.queue.gpa;
    const resp_url = responseUrlString(response);
    if (resp_url.len > 0) {
        if (gpa.dupe(u8, resp_url)) |fresh| {
            gpa.free(item.url);
            item.url = fresh;
        } else |_| {}
    }

    const s_name = blk: {
        const direct = objc.fromNSString(suggested_name);
        if (direct.len > 0) break :blk direct;
        break :blk objc.fromNSString(objc.msg(?objc.Object, response, "suggestedFilename", .{}));
    };
    if (gpa.dupe(u8, s_name)) |fresh| {
        gpa.free(item.suggested_filename);
        item.suggested_filename = fresh;
    } else |_| {}

    const mime = objc.fromNSString(objc.msg(?objc.Object, response, "MIMEType", .{}));
    const expected: i64 = @intCast(objc.msg(c_longlong, response, "expectedContentLength", .{}));

    item.pending_handler = _Block_copy(@ptrCast(handler));
    linkPending(item);

    var dest: window_types.PageDownloadDestination = .{
        .id = item.pending_id,
        .resolve_fn = &resolveById,
    };
    const req: window_types.PageDownloadRequest = .{
        .url = item.url,
        .suggested_filename = item.suggested_filename,
        .mime_type = mime,
        .expected_bytes = expected,
    };

    p.enterDownload();
    defer p.leaveDownload();
    // Do not touch `item` after `decide_destination`: it may synchronously
    // cancel and settle, or close the owning window.
    dl_opts.decide_destination(dl_opts.ctx, req, &dest);
}

fn dlDidFinish(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    const item = itemFromDelegate(self_obj) orelse return;
    const p = item.page;
    if (item.settled or p.queue.dead) return;
    p.enterDownload();
    defer p.leaveDownload();
    const stage = item.staging orelse return settle(item, .failed, "No download destination");
    stage.install(p.queue.window.app.io, item.chosen_path.?) catch {
        return settle(item, .failed, "Could not replace the download destination");
    };
    settle(item, .finished, "");
}

fn dlDidFail(self_obj: objc.Object, _: objc.SEL, _: objc.Object, err_obj: objc.Object, _: ?objc.Object) callconv(.c) void {
    const item = itemFromDelegate(self_obj) orelse return;
    const p = item.page;
    if (item.settled or p.queue.dead) return;
    p.enterDownload();
    defer p.leaveDownload();

    const pool = objc.Pool.push();
    defer pool.pop();
    const code = objc.msg(objc.NSInteger, err_obj, "code", .{});
    if (item.cancelled_by_app or code == ns_url_error_cancelled) {
        settle(item, .cancelled, "");
        return;
    }
    const desc = objc.fromNSString(objc.msg(?objc.Object, err_obj, "localizedDescription", .{}));
    settle(item, .failed, if (desc.len > 0) desc else "Download failed");
}

const Staging = struct {
    const prefix = ".nanoui-download-";
    const payload = "payload";
    parent: std.Io.Dir,
    dir: std.Io.Dir,
    name: [prefix.len + 32]u8,
    path: []u8,

    fn create(gpa: std.mem.Allocator, io: std.Io, final: []const u8) !Staging {
        if (!std.unicode.utf8ValidateSlice(final) or std.mem.indexOfScalar(u8, final, 0) != null or final[final.len - 1] == '/')
            return error.InvalidPath;
        const parent = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(final) orelse ".", .{});
        errdefer parent.close(io);
        var parent_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const absolute = parent_path[0..try parent.realPath(io, &parent_path)];
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        var name: [prefix.len + 32]u8 = undefined;
        _ = std.fmt.bufPrint(&name, prefix ++ "{s}", .{std.fmt.bytesToHex(random, .lower)}) catch unreachable;
        const path = try std.fs.path.join(gpa, &.{ absolute, &name, payload });
        errdefer gpa.free(path);
        // WebKit needs an unused pathname. Retain the directories so commit
        // and cleanup stay anchored even if a destination symlink changes.
        try parent.createDir(io, &name, .fromMode(0o700));
        errdefer parent.deleteDir(io, &name) catch {};
        const dir = try parent.openDir(io, &name, .{ .follow_symlinks = false });
        return .{ .parent = parent, .dir = dir, .name = name, .path = path };
    }

    fn deinit(stage: Staging, gpa: std.mem.Allocator, io: std.Io) void {
        stage.dir.deleteFile(io, payload) catch |err| if (err != error.FileNotFound) {
            std.log.warn("could not remove staged download: {s}", .{@errorName(err)});
        };
        stage.dir.close(io);
        stage.parent.deleteDir(io, &stage.name) catch |err| if (err != error.FileNotFound) {
            std.log.warn("could not remove download staging directory: {s}", .{@errorName(err)});
        };
        stage.parent.close(io);
        gpa.free(stage.path);
    }

    fn install(stage: Staging, io: std.Io, final: []const u8) !void {
        try stage.dir.rename(payload, stage.parent, std.fs.path.basename(final), io);
    }
};

test "download staging stays with the original destination when its parent link changes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "first", .default_dir);
    try tmp.dir.createDir(io, "second", .default_dir);
    try tmp.dir.symLink(io, "first", "selected", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const final = try std.fs.path.join(gpa, &.{ base, "selected", "export" });
    defer gpa.free(final);
    const stage = try Staging.create(gpa, io, final);
    defer stage.deinit(gpa, io);
    try stage.dir.writeFile(io, .{ .sub_path = Staging.payload, .data = "downloaded bytes" });
    try tmp.dir.deleteFile(io, "selected");
    try tmp.dir.symLink(io, "second", "selected", .{ .is_directory = true });
    try stage.install(io, final);
    const installed = try tmp.dir.readFileAlloc(io, "first/export", gpa, .limited(128));
    defer gpa.free(installed);
    try std.testing.expectEqualStrings("downloaded bytes", installed);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "second/export", .{}));
}

fn rejectDestination(item: *Item, handler: *const anyopaque, status: window_types.PageDownloadStatus, message: []const u8) void {
    item.detachDelegate();
    callDestBlock(handler, null);
    settle(item, status, message);
}

fn resolveById(id: u64, path_opt: ?[]const u8) void {
    const item = takePendingById(id) orelse return;
    const p = item.page;
    const h = item.pending_handler orelse return;
    item.pending_handler = null;
    defer _Block_release(h);

    if (item.settled or p.queue.dead) {
        callDestBlock(h, null);
        return;
    }

    p.enterDownload();
    defer p.leaveDownload();

    const raw_path = path_opt orelse "";
    if (raw_path.len == 0) {
        item.cancelled_by_app = true;
        return rejectDestination(item, h, .cancelled, "");
    }

    const pool = objc.Pool.push();
    defer pool.pop();
    item.chosen_path = p.queue.gpa.dupe(u8, raw_path) catch
        return rejectDestination(item, h, .failed, "Out of memory");
    const io = p.queue.window.app.io;
    item.staging = Staging.create(p.queue.gpa, io, raw_path) catch
        return rejectDestination(item, h, .failed, "Could not prepare the download destination");
    const nsurl = objc.msg(?objc.Object, objc.class("NSURL"), "fileURLWithPath:isDirectory:", .{
        objc.nsString(item.staging.?.path), objc.NO,
    }) orelse return rejectDestination(item, h, .failed, "Invalid destination path");

    callDestBlock(h, nsurl);
}

fn settle(item: *Item, status: window_types.PageDownloadStatus, err_msg: []const u8) void {
    if (item.settled) return;
    item.settled = true;
    unlinkPending(item);
    const p = item.page;
    const gpa = p.queue.gpa;
    p.downloads.remove(item);
    item.detachDelegate();
    if (item.staging) |stage| stage.deinit(gpa, p.queue.window.app.io);

    if (p.queue.options.download) |dl_opts| {
        if (dl_opts.on_complete) |cb| {
            cb(dl_opts.ctx, .{
                .status = status,
                .url = item.url,
                .suggested_filename = item.suggested_filename,
                .path = item.chosen_path orelse "",
                .error_message = err_msg,
            });
        }
    }

    objc.release(item.delegate);
    objc.release(item.download);
    gpa.free(item.url);
    gpa.free(item.suggested_filename);
    if (item.chosen_path) |cp| gpa.free(cp);
    gpa.destroy(item);
}

fn itemFromDelegate(self_obj: objc.Object) ?*Item {
    return objc.getZig(Item, self_obj);
}

fn callDestBlock(block_ptr: *const anyopaque, url: ?objc.Object) void {
    const b: *const DestinationBlock = @ptrCast(@alignCast(block_ptr));
    b.invoke(b, url);
}

fn linkPending(item: *Item) void {
    next_pending_id += 1;
    item.pending_id = next_pending_id;
    item.next_pending = pending_head;
    pending_head = item;
}

fn takePendingById(id: u64) ?*Item {
    if (id == 0) return null;
    var prev: ?*Item = null;
    var cur = pending_head;
    while (cur) |it| {
        if (it.pending_id == id) {
            if (prev) |pr| pr.next_pending = it.next_pending else pending_head = it.next_pending;
            it.next_pending = null;
            it.pending_id = 0;
            return it;
        }
        prev = it;
        cur = it.next_pending;
    }
    return null;
}

fn unlinkPending(item: *Item) void {
    if (item.pending_id == 0) return;
    _ = takePendingById(item.pending_id);
}

fn requestUrlString(nsreq: ?objc.Object) []const u8 {
    const req = nsreq orelse return "";
    const nsurl = objc.msg(?objc.Object, req, "URL", .{}) orelse return "";
    return objc.fromNSString(objc.msg(?objc.Object, nsurl, "absoluteString", .{}));
}

fn responseUrlString(resp: objc.Object) []const u8 {
    const nsurl = objc.msg(?objc.Object, resp, "URL", .{}) orelse return "";
    return objc.fromNSString(objc.msg(?objc.Object, nsurl, "absoluteString", .{}));
}

fn responseIsAttachment(resp: objc.Object) bool {
    if (!objc.msg(objc.BOOL, resp, "respondsToSelector:", .{objc.sel("valueForHTTPHeaderField:")})) return false;
    const hdr = objc.msg(?objc.Object, resp, "valueForHTTPHeaderField:", .{objc.nsString("Content-Disposition")}) orelse return false;
    const trimmed = std.mem.trim(u8, objc.fromNSString(hdr), " \t");
    if (!std.ascii.startsWithIgnoreCase(trimmed, "attachment")) return false;
    const n = "attachment".len;
    return trimmed.len == n or trimmed[n] == ';' or trimmed[n] == ' ' or trimmed[n] == '\t';
}
