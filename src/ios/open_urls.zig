//! Links that open an iOS app, handed to `Options.on_open_urls` as the
//! desktop hosts hand theirs: URLs in the app's own schemes (`CFBundleURLTypes`,
//! declared through `ios.Options.info`), a widget's link, another app's
//! `openURL:`.
//!
//! A link that launches the app comes with its first scene, or, without
//! scenes, to the app delegate once it has launched. Later ones come to the
//! scene they open in. Either way the callback runs on the main thread, after
//! the app's window is attached, once per batch the system sends. Each URL is
//! its `absoluteString`, as the system gave it (not percent-decoded). The
//! slice and its strings are borrowed for the call.
const std = @import("std");
const objc = @import("../objc.zig");
const App = @import("app.zig").App;

/// A scene's `UIOpenURLContext`s (`scene:openURLContexts:`, or its connection
/// options' `URLContexts`), in one call. None when null or empty.
pub fn fromContexts(app: *App, contexts: ?objc.Object) void {
    const set = contexts orelse return;
    _ = deliver(app, objc.msg(objc.Object, set, "allObjects", .{}), .context);
}

/// The app delegate's `application:openURL:options:`, for an app without
/// scenes. False when the app takes no links, so UIKit is told it was not opened.
pub fn fromUrl(app: *App, url: objc.Object) bool {
    const one = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{url});
    return deliver(app, one, .url);
}

const Item = enum { url, context };

/// Calls `on_open_urls` with the URLs of `items`, an NSArray of `NSURL`s or
/// of `UIOpenURLContext`s. False when nothing was delivered: no callback, no
/// URL, or no memory for the copies.
fn deliver(app: *App, items: objc.Object, comptime item: Item) bool {
    const f = app.options.on_open_urls orelse return false;
    const n = objc.msg(objc.NSUInteger, items, "count", .{});
    if (n == 0) return false;
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const urls = a.alloc([]const u8, n) catch return false;
    for (urls, 0..) |*s, i| {
        const each = objc.msg(objc.Object, items, "objectAtIndex:", .{@as(objc.NSUInteger, i)});
        const url = switch (item) {
            .url => each,
            .context => objc.msg(objc.Object, each, "URL", .{}),
        };
        const text = objc.fromNSString(objc.msg(?objc.Object, url, "absoluteString", .{}));
        s.* = a.dupe(u8, text) catch return false;
    }
    f(app.options.ctx, urls);
    return true;
}
