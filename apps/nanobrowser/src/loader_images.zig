//! Image, `<picture>`, and CSS background fetching for `loader.zig`.
const std = @import("std");
const nanoui = @import("nanoui");
const dom = @import("dom.zig");
const page_mod = @import("page.zig");
const Page = page_mod.Page;
const http = nanoui.http;
const web = @import("web/web.zig");
const source_pick = @import("web/source_pick.zig");
const loader = @import("loader.zig");
const Picture = loader.Picture;

/// The address a picture element wants, and what it says of density.
pub fn sourceOf(p: *Page, n: *const dom.Node) ?source_pick.Choice {
    return source_pick.choose(n, envOf(p), p.arena());
}

fn envOf(p: *Page) source_pick.Env {
    var w = p.viewport_w;
    var h = p.viewport_h;
    if (w <= 0) {
        const v = p.host.viewport(p.host.ctx);
        w = v[0];
        h = v[1];
    }
    const scale: f32 = if (p.host.uiContext(p.host.ctx)) |c| c.scale else 1;
    return .{ .scale = scale, .viewport = .{ .width = w, .height = h, .dark = p.dark } };
}

/// Whether the screen or the window have changed what `srcset` and `media` say.
pub fn pickChanged(p: *Page) bool {
    const e = envOf(p);
    const sig = std.hash.Wyhash.hash(0, std.mem.asBytes(&[3]f32{ e.scale, e.viewport.width, e.viewport.height }));
    if (sig == p.pick_signature) return false;
    p.pick_signature = sig;
    return true;
}

/// A picture already asked for, that the new screen or window would choose
/// differently: the old one goes, and the new one is asked for.
pub fn repickImage(p: *Page, n: *dom.Node) void {
    if (n.image_key.len == 0 or !source_pick.mayChange(n)) return;
    const choice = sourceOf(p, n) orelse return;
    const u = loader.resolve(p, choice.url) orelse return;
    if (std.mem.eql(u8, u, n.image_key)) return;
    n.image_key = "";
    n.image = "";
    n.image_density = 1;
}

pub fn isLazy(n: *const dom.Node) bool {
    const v = n.attr("loading") orelse return false;
    return std.ascii.eqlIgnoreCase(v, "lazy");
}

pub fn imageElement(p: *Page, n: *dom.Node) void {
    if (n.image_key.len > 0) return;
    const choice = sourceOf(p, n) orelse return;
    const u = loader.resolve(p, choice.url) orelse return;
    n.image_key = u;
    n.image_density = choice.density;
    const pic = want(p, u) orelse return;
    if (pic.state == .here) {
        n.image = pic.bytes;
        web.imageDone(p, n, true);
        return;
    }
    if (pic.state == .failed) return web.imageDone(p, n, false);
    pic.nodes.append(p.gpa, n) catch {};
}

/// Asks for an element's picture, wherever it is: `new Image()` isn't in the
/// document for `scan` to find.
pub fn askImage(p: *Page, n: *dom.Node) void {
    imageElement(p, n);
    pump(p);
}

/// `img.complete`: nothing to wait for, or it has come or failed.
pub fn imageComplete(p: *Page, n: *const dom.Node) bool {
    if (n.image.len > 0) return true;
    if (sourceOf(p, n) == null) return true;
    if (n.image_key.len == 0) return false;
    const pic = p.pictures.map.get(n.image_key) orelse return false;
    return pic.state == .here or pic.state == .failed;
}

fn want(p: *Page, u: []const u8) ?*Picture {
    const gop = p.pictures.map.getOrPut(p.gpa, u) catch return null;
    if (gop.found_existing) return gop.value_ptr.*;
    const pic = p.gpa.create(Picture) catch {
        _ = p.pictures.map.remove(u);
        return null;
    };
    pic.* = .{};
    gop.value_ptr.* = pic;
    p.pictures.queue.append(p.gpa, u) catch {};
    return pic;
}

/// A background's bytes, asking for them the first time.
pub fn background(p: *Page, url_in: []const u8) ?[]const u8 {
    const u = if (p.pictures.map.contains(url_in)) url_in else p.arena().dupe(u8, url_in) catch return null;
    const pic = want(p, u) orelse return null;
    if (pic.state == .here) return pic.bytes;
    if (pic.state == .queued) pump(p);
    return null;
}

pub fn pump(p: *Page) void {
    var q = &p.pictures;
    while (q.asked < loader.max_pictures and q.queue.items.len > 0) {
        const u = q.queue.orderedRemove(0);
        const pic = q.map.get(u) orelse continue;
        // In the address itself: no request, and no client to read it wrong.
        if (std.ascii.startsWithIgnoreCase(u, "data:")) {
            if (http.decodeData(p.arena(), u)) |bytes| {
                pic.bytes = bytes;
                pic.state = .here;
                for (pic.nodes.items) |n| {
                    n.image = bytes;
                    p.doc.touchNodeLayout(n);
                    web.imageDone(p, n, true);
                }
                pic.nodes.clearRetainingCapacity();
            } else |_| {
                pic.state = .failed;
                for (pic.nodes.items) |n| web.imageDone(p, n, false);
                pic.nodes.clearRetainingCapacity();
            }
            continue;
        }
        pic.state = .asked;
        q.asked += 1;
        loader.send(p, u, "GET", "", .{ .picture = u });
    }
}

pub fn pictureArrived(p: *Page, u: []const u8, res: http.Response) void {
    p.pictures.asked -|= 1;
    defer pump(p);
    const pic = p.pictures.map.get(u) orelse return;
    if (res.status < 200 or res.status >= 300 or res.body.len == 0) {
        pic.state = .failed;
        for (pic.nodes.items) |n| web.imageDone(p, n, false);
        pic.nodes.clearRetainingCapacity();
        return;
    }
    pic.bytes = p.arena().dupe(u8, res.body) catch "";
    pic.state = .here;
    for (pic.nodes.items) |n| {
        n.image = pic.bytes;
        p.doc.touchNodeLayout(n);
        web.imageDone(p, n, true);
    }
    pic.nodes.clearRetainingCapacity();
}
