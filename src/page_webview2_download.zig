//! WebView2 download interception. Hold the engine's deferral while the
//! host chooses a destination, then write into a sibling staging directory.
const std = @import("std");
const wv = @import("windows/webview2.zig");
const api = @import("windows/webview2_download.zig");
const Page = @import("page_webview2.zig").Page;
const types = @import("window_types.zig");
const Staging = @import("page_download_staging.zig").Staging;
const Com = wv.Com;

var pending: ?*Item = null;
var next_id: u64 = 0;

pub const Tracker = struct {
    view4: ?*Com = null,
    token: i64 = 0,
    items: std.ArrayList(*Item) = .empty,

    pub fn attach(self: *Tracker, p: *Page, view: *Com) !void {
        const view4 = wv.query(view, &api.iid_webview4) orelse return error.Unsupported;
        errdefer view4.release();
        if (p.queue.dead) return error.Closed;
        const handler = try p.makeHandler(Started);
        defer handler.release();
        var token: i64 = 0;
        if (api.WebView4.addDownloadStarting(view4, handler, &token) < 0) return error.Unsupported;
        if (p.queue.dead) {
            _ = api.WebView4.removeDownloadStarting(view4, token);
            return error.Closed;
        }
        self.view4 = view4;
        self.token = token;
    }

    pub fn cancelAll(self: *Tracker) void {
        while (self.items.items.len != 0) {
            const item = self.items.items[self.items.items.len - 1];
            item.settle(.cancelled, "", true);
        }
    }

    pub fn close(self: *Tracker, gpa: std.mem.Allocator) void {
        if (self.view4) |view4| {
            self.view4 = null;
            _ = api.WebView4.removeDownloadStarting(view4, self.token);
            view4.release();
        }
        self.cancelAll();
        self.items.deinit(gpa);
        self.items = .empty;
    }
};

const Choice = struct {
    args: *Com,
    deferral: *Com,

    fn complete(self: Choice, cancel: bool) wv.HRESULT {
        defer self.deferral.release();
        defer self.args.release();
        if (cancel) _ = api.StartingArgs.setCancel(self.args);
        return api.complete(self.deferral);
    }
};

const Item = struct {
    tracker: *Tracker,
    gpa: std.mem.Allocator,
    io: std.Io,
    config: types.PageDownload,
    operation: *Com,
    choice: ?Choice,
    token: ?i64 = null,
    id: u64 = 0,
    next_pending: ?*Item = null,
    depth: usize = 0,
    settled: bool = false,
    notify: bool = true,
    url: []u8,
    filename: []u8,
    chosen_path: ?[]u8 = null,
    staging: ?Staging = null,

    fn enter(self: *Item) void {
        self.depth += 1;
    }

    fn leave(self: *Item) void {
        self.depth -= 1;
        if (self.settled and self.depth == 0) self.destroy();
    }

    fn settle(self: *Item, status: types.PageDownloadStatus, message: []const u8, stop: bool) void {
        if (self.settled) return;
        self.settled = true;
        self.enter();
        defer self.leave();
        if (self.id != 0) _ = take(self.id);
        for (self.tracker.items.items, 0..) |item, index| {
            if (item != self) continue;
            _ = self.tracker.items.swapRemove(index);
            break;
        }
        if (self.token) |token| _ = api.Operation.removeStateChanged(self.operation, token);
        if (self.choice) |choice| {
            self.choice = null;
            _ = choice.complete(true);
        } else if (stop) {
            _ = api.Operation.cancel(self.operation);
        }
        var retry_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var retry_dir: []const u8 = "";
        if (self.staging) |stage| {
            if (stop) {
                if (std.fs.path.dirname(stage.path)) |dir_path| {
                    if (dir_path.len <= retry_buf.len) {
                        @memcpy(retry_buf[0..dir_path.len], dir_path);
                        retry_dir = retry_buf[0..dir_path.len];
                    }
                }
            }
            self.staging = null;
            if (!stage.deinitCheck(self.gpa, self.io) and retry_dir.len > 0) {
                StagingRetry.schedule(self.io, retry_dir);
            }
        }
        if (self.notify) if (self.config.on_complete) |done| done(self.config.ctx, .{
            .status = status,
            .url = self.url,
            .suggested_filename = self.filename,
            .path = self.chosen_path orelse "",
            .error_message = message,
        });
    }

    fn destroy(self: *Item) void {
        self.operation.release();
        if (self.chosen_path) |path| self.gpa.free(path);
        self.gpa.free(self.filename);
        self.gpa.free(self.url);
        self.gpa.destroy(self);
    }
};

pub const Started = struct {
    pub fn cancel(_: ?*Com, args: ?*Com) void {
        if (args) |a| _ = api.StartingArgs.setCancel(a);
    }

    pub fn invoke(p: *Page, sender: ?*Com, args: ?*Com) callconv(.winapi) wv.HRESULT {
        const a = args orelse return wv.S_OK;
        const config = p.queue.options.download orelse return wv.S_OK;
        const item = start(p, config, a) catch {
            cancel(sender, a);
            if (config.on_complete) |done| done(config.ctx, .{
                .status = .failed,
                .url = "",
                .suggested_filename = "",
                .path = "",
                .error_message = "Could not intercept the WebView2 download",
            });
            return wv.S_OK;
        };
        item.enter();
        defer item.leave();

        const handler = p.makeHandler(StateChanged) catch {
            item.settle(.failed, "Could not observe the WebView2 download", true);
            return wv.S_OK;
        };
        defer handler.release();
        var token: i64 = 0;
        if (api.Operation.addStateChanged(item.operation, handler, &token) < 0) {
            item.settle(.failed, "Could not observe the WebView2 download", true);
            return wv.S_OK;
        }
        if (item.settled) {
            _ = api.Operation.removeStateChanged(item.operation, token);
            return wv.S_OK;
        }
        item.token = token;
        item.id = next_id + 1;
        next_id = item.id;
        item.next_pending = pending;
        pending = item;

        const mime = readString(item.gpa, item.operation, api.Operation.mimeType) catch null;
        const gpa = item.gpa;
        defer if (mime) |text| gpa.free(text);
        var length: i64 = -1;
        if (api.Operation.totalBytes(item.operation, &length) < 0) length = -1;
        if (item.settled) return wv.S_OK;
        const request: types.PageDownloadRequest = .{
            .url = item.url,
            .suggested_filename = item.filename,
            .mime_type = mime orelse "",
            .expected_bytes = length,
            // DownloadStarting identifies the view, with no frame identity.
            .is_main_frame = false,
        };
        if (config.should_download) |allow| {
            const allowed = allow(config.ctx, request);
            if (item.settled) return wv.S_OK;
            if (!allowed) {
                item.notify = false;
                item.settle(.cancelled, "", true);
                return wv.S_OK;
            }
        }
        var dest: types.PageDownloadDestination = .{ .id = item.id, .resolve_fn = &resolve };
        config.decide_destination(config.ctx, request, &dest);
        return wv.S_OK;
    }
};

fn start(p: *Page, config: types.PageDownload, args: *Com) !*Item {
    const gpa = p.queue.gpa;
    const io = p.queue.window.app.io;
    if (api.StartingArgs.setHandled(args) < 0 or p.queue.dead) return error.Unavailable;
    var op_out: ?*Com = null;
    if (api.StartingArgs.operation(args, &op_out) < 0) return error.Unavailable;
    const op = op_out orelse return error.Unavailable;
    errdefer op.release();

    const url = try readString(gpa, op, api.Operation.uri);
    errdefer gpa.free(url);
    const suggested_path = try readString(gpa, args, api.StartingArgs.resultPath);
    defer gpa.free(suggested_path);
    const filename = try gpa.dupe(u8, std.fs.path.basename(suggested_path));
    errdefer gpa.free(filename);
    const item = try gpa.create(Item);
    errdefer gpa.destroy(item);

    var deferral_out: ?*Com = null;
    if (p.queue.dead or api.StartingArgs.deferral(args, &deferral_out) < 0) return error.Unavailable;
    const deferral = deferral_out orelse return error.Unavailable;
    _ = args.addRef();
    const choice: Choice = .{ .args = args, .deferral = deferral };
    errdefer _ = choice.complete(true);
    if (p.queue.dead) return error.Closed;
    try p.downloads.items.append(gpa, item);
    item.* = .{
        .tracker = &p.downloads,
        .gpa = gpa,
        .io = io,
        .config = config,
        .operation = op,
        .choice = choice,
        .url = url,
        .filename = filename,
    };
    return item;
}

fn readString(gpa: std.mem.Allocator, com: *Com, comptime get: fn (*Com, *wv.PWSTR) wv.HRESULT) ![]u8 {
    var raw: wv.PWSTR = null;
    defer wv.coTaskMemFree(raw);
    if (get(com, &raw) < 0) return error.Unavailable;
    return std.unicode.utf16LeToUtf8Alloc(gpa, if (raw) |wide| std.mem.span(wide) else &.{});
}

pub const StateChanged = struct {
    pub fn invoke(p: *Page, sender: ?*Com, _: ?*Com) callconv(.winapi) wv.HRESULT {
        const op = sender orelse return wv.S_OK;
        for (p.downloads.items.items) |item| {
            if (item.operation != op) continue;
            item.enter();
            defer item.leave();
            var state: api.Operation.State = .in_progress;
            if (api.Operation.state(op, &state) < 0 or item.settled) return wv.S_OK;
            switch (state) {
                .completed => finish(item),
                .interrupted => {
                    var reason: i32 = 0;
                    _ = api.Operation.interruptReason(op, &reason);
                    if (reason == api.Operation.user_canceled)
                        item.settle(.cancelled, "", false)
                    else
                        item.settle(.failed, "WebView2 interrupted the download", true);
                },
                else => {},
            }
            break;
        }
        return wv.S_OK;
    }
};

fn finish(item: *Item) void {
    const stage = item.staging orelse return item.settle(.failed, "No download destination", false);
    var received: i64 = -1;
    if (api.Operation.bytesReceived(item.operation, &received) >= 0 and received >= 0) {
        if (item.settled) return;
        const size = stage.size(item.io) catch return item.settle(.failed, "Could not read the staged download size", false);
        if (size != @as(u64, @intCast(received)))
            return item.settle(.failed, "Staged file size does not match the WebView2 download", false);
    }
    if (item.settled) return;
    stage.install(item.io, item.chosen_path.?) catch return item.settle(.failed, "Could not replace the download destination", false);
    item.settle(.finished, "", false);
}

pub fn resolve(id: u64, path: ?[]const u8) void {
    const item = take(id) orelse return;
    item.enter();
    defer item.leave();
    const final = path orelse return item.settle(.cancelled, "", true);
    if (final.len == 0) return item.settle(.cancelled, "", true);
    item.chosen_path = item.gpa.dupe(u8, final) catch return item.settle(.failed, "Could not copy the destination", true);
    item.staging = Staging.create(item.gpa, item.io, final) catch return item.settle(.failed, "Could not stage the download", true);
    const wide = std.unicode.utf8ToUtf16LeAllocZ(item.gpa, item.staging.?.path) catch
        return item.settle(.failed, "Could not encode the download destination", true);
    defer item.gpa.free(wide);
    const choice = item.choice.?;
    item.choice = null;
    const result = api.StartingArgs.setResultPath(choice.args, wide.ptr);
    if (item.settled) {
        _ = choice.complete(true);
        return;
    }
    if (result < 0) {
        item.choice = choice;
        return item.settle(.failed, "WebView2 rejected the staging path", true);
    }
    if (choice.complete(false) < 0) item.settle(.failed, "Could not start the WebView2 transfer", true);
}

fn take(id: u64) ?*Item {
    var link = &pending;
    while (link.*) |item| : (link = &item.next_pending) {
        if (item.id != id) continue;
        link.* = item.next_pending;
        item.next_pending = null;
        item.id = 0;
        return item;
    }
    return null;
}

const StagingRetry = struct {
    io: std.Io,
    path: []u8,
    attempts: u8 = 4,

    fn schedule(io: std.Io, dir_path: []const u8) void {
        const copy = std.heap.c_allocator.dupe(u8, dir_path) catch return;
        const retry = std.heap.c_allocator.create(StagingRetry) catch {
            std.heap.c_allocator.free(copy);
            return;
        };
        retry.* = .{ .io = io, .path = copy };
        @import("windows/app.zig").App.after(40, retry, onTimer);
    }

    fn onTimer(ctx: ?*anyopaque) callconv(.c) void {
        const retry: *StagingRetry = @ptrCast(@alignCast(ctx.?));
        std.Io.Dir.cwd().deleteTree(retry.io, retry.path) catch |err| {
            if (err != error.FileNotFound and retry.attempts > 0) {
                retry.attempts -= 1;
                @import("windows/app.zig").App.after(50, retry, onTimer);
                return;
            }
        };
        std.heap.c_allocator.free(retry.path);
        std.heap.c_allocator.destroy(retry);
    }
};
