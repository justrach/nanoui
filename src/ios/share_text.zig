//! Text sharing belongs to the window presenting the native sheet.
const std = @import("std");
const objc = @import("../objc.zig");
const Window = @import("window.zig").Window;

pub const Result = enum { completed, dismissed, failed, owner_closed };
pub const Done = *const fn (?*anyopaque, Result) void;

pub const Request = struct {
    window: *Window,
    sheet: objc.Object,
    id: usize,
    ctx: ?*anyopaque,
    done: Done,
    next: ?*Request,
};

var pending: ?*Request = null;
var last_id: usize = 0;

/// Presents one sheet from a visible window. The sheet owns a copy of the
/// UTF-8 text. Call on the main thread outside a view frame.
pub fn show(window: *Window, text: []const u8, ctx: ?*anyopaque, done: Done) !void {
    if (!objc.isMainThread()) return error.NotMainThread;
    const pool = objc.Pool.push();
    defer pool.pop();
    if (window.closed or !window.shown) return error.ShareWindowUnavailable;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidShareText;
    if (window.text_share != null) return error.ShareAlreadyPresented;
    const controller = window.controller orelse return error.ShareWindowUnavailable;
    if (@import("app.zig").App.moving(controller)) return error.ShareWindowUnavailable;
    if (objc.msg(?objc.Object, controller, "presentedViewController", .{}) != null) return error.ShareAlreadyPresented;
    const view = objc.msg(?objc.Object, controller, "view", .{}) orelse return error.ShareWindowUnavailable;
    if (objc.msg(?objc.Object, view, "window", .{}) == null) return error.ShareWindowUnavailable;

    const id = std.math.add(usize, last_id, 1) catch return error.ShareIdsExhausted;
    const request = try window.app.gpa.create(Request);
    errdefer window.app.gpa.destroy(request);
    const items = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{objc.nsString(text)});
    const sheet = objc.msg(?objc.Object, objc.alloc("UIActivityViewController"), "initWithActivityItems:applicationActivities:", .{
        items, @as(?objc.Object, null),
    }) orelse return error.ShareUnavailable;
    request.* = .{ .window = window, .sheet = sheet, .id = id, .ctx = ctx, .done = done, .next = pending };
    window.text_share = request;
    pending = request;
    last_id = id;

    if (objc.msg(?objc.Object, sheet, "popoverPresentationController", .{})) |popover| {
        objc.msg(void, popover, "setSourceView:", .{view});
        const bounds = objc.msg(objc.CGRect, view, "bounds", .{});
        const anchor: objc.CGRect = .{ .origin = .{
            .x = bounds.origin.x + bounds.size.width / 2,
            .y = bounds.origin.y + bounds.size.height / 2,
        }, .size = .{ .width = 1, .height = 1 } };
        objc.msg(void, popover, "setSourceRect:", .{anchor});
    }
    // A native completion may already be queued when the owner closes. The
    // block carries a never-reused ID, so it cannot reach a freed request.
    const CompletionBlock = objc.Block(u8, &.{ ?objc.Object, objc.BOOL, ?objc.Object, ?objc.Object });
    var block = CompletionBlock.init(@ptrFromInt(id), completed);
    objc.msg(void, sheet, "setCompletionWithItemsHandler:", .{&block});
    objc.msg(void, controller, "presentViewController:animated:completion:", .{ sheet, objc.YES, @as(?*anyopaque, null) });
}

pub const Completion = struct {
    ctx: ?*anyopaque,
    done: Done,
    result: Result,

    pub fn call(self: Completion) void {
        self.done(self.ctx, self.result);
    }
};

pub fn ownerClosed(window: *Window) ?Completion {
    const request = window.text_share orelse return null;
    return detach(request.id, .owner_closed);
}

/// The primary scene can disappear while its windows survive. Only the
/// top window of that scene can present a share sheet.
pub fn primarySceneDetached() ?Completion {
    var next = pending;
    while (next) |request| : (next = request.next) {
        if (!request.window.own_scene) return detach(request.id, .owner_closed);
    }
    return null;
}

fn completed(token: *u8, _: ?objc.Object, success: objc.BOOL, _: ?objc.Object, err: ?objc.Object) void {
    const result: Result = if (err != null) .failed else if (success) .completed else .dismissed;
    if (detach(@intFromPtr(token), result)) |completion| completion.call();
}

fn detach(id: usize, result: Result) ?Completion {
    var link = &pending;
    while (link.*) |request| : (link = &request.next) {
        if (request.id != id) continue;
        link.* = request.next;
        request.window.text_share = null;
        const sheet = request.sheet;
        const completion: Completion = .{ .ctx = request.ctx, .done = request.done, .result = result };
        const app = request.window.app;
        app.gpa.destroy(request);
        if (result != .owner_closed) app.scheduleArrange();
        objc.msg(void, sheet, "setCompletionWithItemsHandler:", .{@as(?*anyopaque, null)});
        if (result == .owner_closed)
            objc.msg(void, sheet, "dismissViewControllerAnimated:completion:", .{ objc.NO, @as(?*anyopaque, null) });
        objc.release(sheet);
        return completion;
    }
    return null;
}
