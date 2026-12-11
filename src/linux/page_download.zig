//! WebKitGTK download interception for `page_webkitgtk.zig` (4.x and 6.0),
//! as `page_webkit_download.zig` is WKWebView's: `PageOptions.download`
//! authorizes an eligible download, chooses or cancels its destination
//! asynchronously, replaces an existing file only once the transfer has
//! finished, and reports exactly one finished, failed or cancelled outcome,
//! a page closed while one is pending included.
//!
//! `download-started` is the view's web context's (4.x) or network session's
//! (6.0), which other views may share, so each page that takes downloads
//! connects its own handler and keeps only the downloads its view started.
//! Without `PageOptions.download` nothing is connected: WebKit's own
//! behaviour stays.
const std = @import("std");
const gtk = @import("gtk.zig");
const wk = @import("webkit.zig");
const window_types = @import("../window_types.zig");
const Staging = @import("../page_download_staging.zig").Staging;
const Page = @import("../page_webkitgtk.zig").Page;

const GError = extern struct { domain: u32, code: c_int, message: ?[*:0]const u8 };
/// `WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER`, and `WEBKIT_NETWORK_ERROR_CANCELLED`,
/// each only in its own domain.
const cancelled_errors = [_]struct { domain: [*:0]const u8, code: c_int }{
    .{ .domain = "WebKitDownloadError", .code = 400 },
    .{ .domain = "WebKitNetworkError", .code = 302 },
};
/// Subframe attachments remembered until their downloads are asked about.
const max_subframe_urls = 16;

var next_pending_id: u64 = 0;
var pending_head: ?*Item = null;

const Orphan = struct {
    gpa: std.mem.Allocator,
    view: *anyopaque,
    source: ?*anyopaque,
    signal: c_ulong = 0,
    next: ?*Orphan = null,
    prev: ?*Orphan = null,
};

var orphan_head: ?*Orphan = null;
var orphan_count: usize = 0;

/// The downloads a page's view started, and its `download-started` handler.
pub const Tracker = struct {
    items: std.ArrayList(*Item) = .empty,
    source: ?*anyopaque = null,
    signal: c_ulong = 0,
    /// Attachments a subframe's response policy let WebKit download: the
    /// download itself doesn't say which frame it came from.
    subframe_urls: std.ArrayList([]u8) = .empty,

    fn rememberSubframe(self: *Tracker, gpa: std.mem.Allocator, url: []const u8) void {
        if (self.subframe_urls.items.len == max_subframe_urls) gpa.free(self.subframe_urls.orderedRemove(0));
        const copy = gpa.dupe(u8, url) catch return;
        self.subframe_urls.append(gpa, copy) catch gpa.free(copy);
    }

    /// Whether `url` was a subframe's attachment, forgotten once asked.
    fn takeSubframe(self: *Tracker, gpa: std.mem.Allocator, url: []const u8) bool {
        for (self.subframe_urls.items, 0..) |u, i| if (std.mem.eql(u8, u, url)) {
            gpa.free(self.subframe_urls.orderedRemove(i));
            return true;
        };
        return false;
    }

    fn remove(self: *Tracker, target: *Item) void {
        for (self.items.items, 0..) |it, i| if (it == target) {
            _ = self.items.swapRemove(i);
            return;
        };
    }
};

const Item = struct {
    page: *Page,
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Our own reference.
    download: *anyopaque,
    signals: [3]c_ulong = .{ 0, 0, 0 },
    url: []u8,
    suggested_filename: []u8 = &.{},
    chosen_path: ?[]u8 = null,
    staging: ?Staging = null,
    pending_id: u64 = 0,
    next_pending: ?*Item = null,
    /// Past `should_download`: only these are reported to `on_complete`.
    accepted: bool = false,
    settled: bool = false,
    /// In the app's callbacks from `decide-destination`, which free it on return.
    in_callback: bool = false,

    /// Nothing more from WebKit reaches the item.
    fn detach(self: *Item) void {
        for (self.signals) |id| if (id != 0) gtk.api.g_signal_handler_disconnect(self.download, id);
        self.signals = .{ 0, 0, 0 };
    }

    /// Detached, then cancelled: WebKit stops the transfer, and answers a
    /// `decide-destination` still waiting with no destination.
    fn stop(self: *Item) void {
        unlinkPending(self);
        self.detach();
        wk.dl_api.webkit_download_cancel(self.download);
    }
};

/// Listens for the downloads of a page whose options take them.
pub fn connect(p: *Page) void {
    if (p.queue.options.download == null) return;
    const source = (if (wk.six)
        wk.dl6.webkit_web_view_get_network_session(p.view)
    else
        wk.dl_api.webkit_web_view_get_context(p.view)) orelse return;
    p.downloads.source = source;
    p.downloads.signal = gtk.api.g_signal_connect_data(source, "download-started", @ptrCast(&onStarted), p, null, 0);
}

/// The page is closing, its view still alive: no more downloads reach it,
/// and each one still waiting or running is cancelled and settled.
pub fn close(p: *Page) void {
    if (p.downloads.source) |s| {
        gtk.api.g_signal_handler_disconnect(s, p.downloads.signal);
        watchOrphan(p.queue.gpa, p.view, s);
    }
    p.downloads.source = null;
    p.downloads.signal = 0;
    while (p.downloads.items.pop()) |item| {
        item.stop();
        settle(item, .cancelled, "");
    }
    p.downloads.items.deinit(p.queue.gpa);
    for (p.downloads.subframe_urls.items) |u| p.queue.gpa.free(u);
    p.downloads.subframe_urls.deinit(p.queue.gpa);
}

/// A response the main frame can't show: WebKit's default ignores it, but a
/// page that takes downloads saves it, as WKWebView's does. A subframe's is
/// still ignored, so a third-party frame can't start one. Attachments are
/// downloads by default, in any frame; a subframe's is remembered so its
/// download is reported as not the main frame's.
pub fn responsePolicy(p: *Page, decision: *anyopaque) c_int {
    if (p.queue.dead or p.queue.options.download == null) return 0;
    const response = wk.dl_api.webkit_response_policy_decision_get_response(decision) orelse return 0;
    const attachment = if (wk.dl_api.webkit_uri_response_get_http_headers(response)) |headers|
        isAttachment(span(wk.dl_api.soup_message_headers_get_one(headers, "Content-Disposition")))
    else
        false;
    if (wk.dl_api.webkit_response_policy_decision_is_main_frame_main_resource(decision) == 0) {
        if (attachment) p.downloads.rememberSubframe(p.queue.gpa, span(wk.dl_api.webkit_uri_response_get_uri(response)));
        return 0;
    }
    if (attachment or wk.dl_api.webkit_response_policy_decision_is_mime_type_supported(decision) != 0) return 0;
    wk.dl_api.webkit_policy_decision_download(decision);
    return 1;
}

/// `Content-Disposition: attachment`, as WebKit's `ResourceResponse::isAttachment` reads it.
pub fn isAttachment(disposition: []const u8) bool {
    const trimmed = std.mem.trim(u8, disposition, " \t");
    const n = "attachment".len;
    if (trimmed.len < n or !std.ascii.eqlIgnoreCase(trimmed[0..n], "attachment")) return false;
    return trimmed.len == n or trimmed[n] == ';' or trimmed[n] == ' ' or trimmed[n] == '\t';
}

fn onStarted(_: *anyopaque, download: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const p: *Page = @ptrCast(@alignCast(data));
    if (p.queue.dead or p.queue.options.download == null) return;
    const view = wk.dl_api.webkit_download_get_web_view(download) orelse return;
    if (view != @as(*anyopaque, p.view)) return;
    // Untracked, it would go wherever WebKit likes: refuse it instead.
    track(p, download) catch wk.dl_api.webkit_download_cancel(download);
}

fn track(p: *Page, download: *anyopaque) !void {
    const gpa = p.queue.gpa;
    const request = wk.dl_api.webkit_download_get_request(download);
    const url = try gpa.dupe(u8, if (request) |r| span(wk.dl_api.webkit_uri_request_get_uri(r)) else "");
    errdefer gpa.free(url);
    const item = try gpa.create(Item);
    errdefer gpa.destroy(item);
    try p.downloads.items.append(gpa, item);
    item.* = .{
        .page = p,
        .gpa = gpa,
        .io = p.queue.window.app.io,
        // Not floating: this takes a reference.
        .download = gtk.api.g_object_ref_sink(download),
        .url = url,
    };
    const g = &gtk.api;
    item.signals = .{
        g.g_signal_connect_data(download, "decide-destination", @ptrCast(&onDecideDestination), item, null, 0),
        g.g_signal_connect_data(download, "finished", @ptrCast(&onFinished), item, null, 0),
        g.g_signal_connect_data(download, "failed", @ptrCast(&onFailed), item, null, 0),
    };
}

/// Answered later (TRUE without a destination, which 2.40 allows): the
/// download waits until `resolveById` sets one or cancels it.
fn onDecideDestination(download: *anyopaque, suggested: ?[*:0]const u8, data: ?*anyopaque) callconv(.c) c_int {
    const item: *Item = @ptrCast(@alignCast(data));
    const p = item.page;
    const dl_opts = p.queue.options.download orelse {
        item.stop();
        settle(item, .cancelled, "");
        return 1;
    };
    var mime: []const u8 = "";
    var expected: i64 = -1;
    var name = span(suggested);
    var main_frame = !p.downloads.takeSubframe(item.gpa, item.url);
    if (wk.dl_api.webkit_download_get_response(download)) |r| {
        replace(item, &item.url, span(wk.dl_api.webkit_uri_response_get_uri(r)));
        if (main_frame) main_frame = !p.downloads.takeSubframe(item.gpa, item.url);
        if (name.len == 0) name = span(wk.dl_api.webkit_uri_response_get_suggested_filename(r));
        mime = span(wk.dl_api.webkit_uri_response_get_mime_type(r));
        // 0 when the server didn't say.
        const length = wk.dl_api.webkit_uri_response_get_content_length(r);
        if (length > 0 and length <= std.math.maxInt(i64)) expected = @intCast(length);
    }
    replace(item, &item.suggested_filename, name);
    const req: window_types.PageDownloadRequest = .{
        .url = item.url,
        .suggested_filename = item.suggested_filename,
        .mime_type = mime,
        .expected_bytes = expected,
        .is_main_frame = main_frame,
    };

    // The app's callbacks may answer, settle, or close the window: the item
    // and the page stay until they return.
    item.in_callback = true;
    p.enterDownload();
    const ok = if (dl_opts.should_download) |pred| pred(dl_opts.ctx, req) else true;
    if (!item.settled) {
        if (!ok) {
            item.stop();
            settle(item, .cancelled, "");
        } else {
            item.accepted = true;
            linkPending(item);
            var dest: window_types.PageDownloadDestination = .{ .id = item.pending_id, .resolve_fn = &resolveById };
            dl_opts.decide_destination(dl_opts.ctx, req, &dest);
        }
    }
    item.in_callback = false;
    if (item.settled) free(item);
    p.leaveDownload();
    return 1;
}

fn resolveById(id: u64, path_opt: ?[]const u8) void {
    const item = takePendingById(id) orelse return;
    const raw = path_opt orelse "";
    if (raw.len == 0) return reject(item, .cancelled, "");
    item.chosen_path = item.gpa.dupe(u8, raw) catch return reject(item, .failed, "Out of memory");
    item.staging = Staging.create(item.gpa, item.io, raw) catch
        return reject(item, .failed, "Could not prepare the download destination");
    // The staged path is new: WebKit must never write over anything else.
    wk.dl_api.webkit_download_set_allow_overwrite(item.download, 0);
    wk.dl_api.webkit_download_set_destination(item.download, item.staging.?.path.ptr);
}

fn reject(item: *Item, status: window_types.PageDownloadStatus, message: []const u8) void {
    item.stop();
    settle(item, status, message);
}

/// Also emitted after `failed`, which disconnects this first.
fn onFinished(download: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const item: *Item = @ptrCast(@alignCast(data));
    const stage = item.staging orelse return settle(item, .failed, "No download destination");
    if (endedEarly(download, stage, item.io))
        return settle(item, .failed, "The download ended before all its bytes arrived");
    stage.install(item.io, item.chosen_path.?) catch
        return settle(item, .failed, "Could not replace the download destination");
    settle(item, .finished, "");
}

/// WebKitGTK (libsoup) reports a body cut short of its `Content-Length` as
/// finished: it must not replace the destination.
fn endedEarly(download: *anyopaque, stage: Staging, io: std.Io) bool {
    const r = wk.dl_api.webkit_download_get_response(download) orelse return false;
    var encoding: []const u8 = "";
    if (wk.dl_api.webkit_uri_response_get_http_headers(r)) |headers|
        encoding = span(wk.dl_api.soup_message_headers_get_one(headers, "Content-Encoding"));
    const size = if (stage.dir.statFile(io, Staging.payload, .{ .follow_symlinks = false })) |st| st.size else |_| null;
    return endsShort(wk.dl_api.webkit_uri_response_get_content_length(r), encoding, size);
}

/// The decision itself. No length (0, or -1 as a guint64) and an encoded
/// body (whose length is not the file's) are not checked; a payload that
/// isn't there is short.
pub fn endsShort(length: u64, encoding: []const u8, size: ?u64) bool {
    if (length == 0 or length > std.math.maxInt(i64)) return false;
    if (encoding.len > 0 and !std.ascii.eqlIgnoreCase(encoding, "identity")) return false;
    return (size orelse return true) < length;
}

fn onFailed(_: *anyopaque, err: ?*const GError, data: ?*anyopaque) callconv(.c) void {
    const item: *Item = @ptrCast(@alignCast(data));
    if (err) |e| if (isCancellation(e)) return settle(item, .cancelled, "");
    const message = if (err) |e| span(e.message) else "";
    settle(item, .failed, if (message.len > 0) message else "Download failed");
}

fn isCancellation(e: *const GError) bool {
    return matchesCancellation(e.domain, e.code, wk.dl_api.g_quark_try_string);
}

pub fn matchesCancellation(domain: u32, code: c_int, lookup: *const fn ([*:0]const u8) callconv(.c) u32) bool {
    for (cancelled_errors) |c| {
        if (code == c.code and domain != 0 and domain == lookup(c.domain)) return true;
    }
    return false;
}

/// Once per download: its staging is removed, the app told (if it accepted
/// it), and the item freed unless a callback from `decide-destination` is
/// still on the stack.
fn settle(item: *Item, status: window_types.PageDownloadStatus, message: []const u8) void {
    if (item.settled) return;
    item.settled = true;
    unlinkPending(item);
    item.detach();
    const p = item.page;
    p.downloads.remove(item);
    if (item.staging) |stage| stage.deinit(item.gpa, item.io);
    item.staging = null;
    p.enterDownload();
    if (item.accepted) if (p.queue.options.download) |dl_opts| if (dl_opts.on_complete) |cb| {
        cb(dl_opts.ctx, .{
            .status = status,
            .url = item.url,
            .suggested_filename = item.suggested_filename,
            .path = item.chosen_path orelse "",
            .error_message = message,
        });
    };
    if (!item.in_callback) free(item);
    p.leaveDownload();
}

fn free(item: *Item) void {
    const gpa = item.gpa;
    gtk.api.g_object_unref(item.download);
    gpa.free(item.url);
    gpa.free(item.suggested_filename);
    if (item.chosen_path) |path| gpa.free(path);
    gpa.destroy(item);
}

fn replace(item: *Item, field: *[]u8, value: []const u8) void {
    if (value.len == 0 and field.len > 0) return;
    const fresh = item.gpa.dupe(u8, value) catch return;
    item.gpa.free(field.*);
    field.* = fresh;
}

fn span(s: ?[*:0]const u8) []const u8 {
    return if (s) |z| std.mem.span(z) else "";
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

/// Number of post-close `WebKitWebView` orphan download guards still active.
pub fn orphanCount() usize {
    return orphan_count;
}

/// Releases any remaining orphan guards before the app drops its web context or network session.
pub fn sweepOrphans() void {
    while (orphan_head) |o| detachAndFreeOrphan(o, true, true);
}

fn linkOrphan(o: *Orphan) void {
    o.prev = null;
    o.next = orphan_head;
    if (orphan_head) |h| h.prev = o;
    orphan_head = o;
    orphan_count += 1;
}

fn unlinkOrphan(o: *Orphan) void {
    if (o.prev) |p| p.next = o.next else orphan_head = o.next;
    if (o.next) |n| n.prev = o.prev;
    o.prev = null;
    o.next = null;
    orphan_count -= 1;
}

fn watchOrphan(gpa: std.mem.Allocator, view: *anyopaque, source: *anyopaque) void {
    const o = gpa.create(Orphan) catch return;
    o.* = .{
        .gpa = gpa,
        .view = view,
        .source = source,
    };
    linkOrphan(o);
    o.signal = gtk.api.g_signal_connect_data(source, "download-started", @ptrCast(&onOrphanStarted), o, null, 0);
    gtk.api.g_object_weak_ref(view, @ptrCast(&onOrphanViewFinalized), o);
    gtk.api.g_object_weak_ref(source, @ptrCast(&onOrphanSourceFinalized), o);
}

fn detachAndFreeOrphan(o: *Orphan, view_alive: bool, source_alive: bool) void {
    unlinkOrphan(o);
    if (source_alive) {
        if (o.source) |s| {
            if (o.signal != 0) gtk.api.g_signal_handler_disconnect(s, o.signal);
            gtk.api.g_object_weak_unref(s, @ptrCast(&onOrphanSourceFinalized), o);
        }
    }
    o.source = null;
    o.signal = 0;
    if (view_alive) gtk.api.g_object_weak_unref(o.view, @ptrCast(&onOrphanViewFinalized), o);
    o.gpa.destroy(o);
}

fn onOrphanStarted(_: *anyopaque, download: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const o: *Orphan = @ptrCast(@alignCast(data));
    const view = wk.dl_api.webkit_download_get_web_view(download) orelse return;
    if (view == o.view) wk.dl_api.webkit_download_cancel(download);
}

fn onOrphanViewFinalized(data: ?*anyopaque, _: *anyopaque) callconv(.c) void {
    const o: *Orphan = @ptrCast(@alignCast(data));
    detachAndFreeOrphan(o, false, true);
}

fn onOrphanSourceFinalized(data: ?*anyopaque, _: *anyopaque) callconv(.c) void {
    const o: *Orphan = @ptrCast(@alignCast(data));
    detachAndFreeOrphan(o, true, false);
}
