//! `clipboard.write` on macOS, on any pasteboard: the general one for
//! apps, a private one for tests (`tests_mac_clipboard.zig`), so no test
//! touches the user's clipboard.
const objc = @import("objc.zig");
const clipboard_content = @import("clipboard_content.zig");
const Content = clipboard_content.Content;

/// Puts `content` on `pb`, replacing what was there: its text, image and
/// first file on one item, each further file on an item of its own, as
/// Finder copies them.
pub fn write(pb: objc.Object, content: Content) clipboard_content.WriteError!void {
    if (!content.valid()) return error.InvalidContent;
    const pool = objc.Pool.push();
    defer pool.pop();
    const urls = objc.msg(objc.Object, objc.class("NSMutableArray"), "arrayWithCapacity:", .{@as(objc.NSUInteger, content.files.len)});
    for (content.files) |file| {
        const url = objc.msg(objc.Object, objc.class("NSURL"), "fileURLWithPath:", .{objc.nsString(file)});
        objc.msg(void, urls, "addObject:", .{url});
    }
    _ = objc.msg(objc.NSInteger, pb, "clearContents", .{});
    if (content.files.len > 0 and !objc.msg(objc.BOOL, pb, "writeObjects:", .{urls})) return error.Refused;
    // Without files these make the first item; with them, they join it.
    if (content.png) |png| {
        const data = objc.msg(objc.Object, objc.class("NSData"), "dataWithBytes:length:", .{ png.ptr, @as(objc.NSUInteger, png.len) });
        if (!objc.msg(objc.BOOL, pb, "setData:forType:", .{ data, objc.nsString("public.png") })) return error.Refused;
    }
    if (content.text) |text| {
        if (!objc.msg(objc.BOOL, pb, "setString:forType:", .{ objc.nsString(text), objc.nsString("public.utf8-plain-text") })) return error.Refused;
    }
}
