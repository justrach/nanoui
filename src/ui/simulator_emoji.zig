//! iOS Simulator 26.3 can advertise a Core emoji font file that is absent
//! from the runtime. Use the runtime's own installed emoji face as a cascade.
const std = @import("std");
const builtin = @import("builtin");
const cf = @import("cf.zig");
const objc = @import("../objc.zig");

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn CTFontCreateWithName(name: cf.CFStringRef, size: f64, matrix: ?*const anyopaque) ?cf.CTFontRef;
extern "c" fn CTFontCopyAttribute(font: cf.CTFontRef, name: cf.CFStringRef) ?*anyopaque;
extern "c" fn CTFontManagerCreateFontDescriptorsFromURL(url: *anyopaque) ?*anyopaque;
extern "c" fn CTFontCreateCopyWithAttributes(font: cf.CTFontRef, size: f64, matrix: ?*const anyopaque, descriptor: *anyopaque) ?cf.CTFontRef;
extern "c" fn CTFontDescriptorCreateWithAttributes(attributes: cf.CFDictionaryRef) ?*anyopaque;
extern "c" const kCTFontURLAttribute: cf.CFStringRef;
extern "c" const kCTFontCascadeListAttribute: cf.CFStringRef;

pub fn descriptor() ?*anyopaque {
    if (builtin.os.tag != .ios or builtin.abi != .simulator) return null;
    const root = std.mem.span(getenv("SIMULATOR_ROOT") orelse return null);
    const pool = objc.Pool.push();
    defer pool.pop();
    const name = cf.string("AppleColorEmoji");
    defer cf.CFRelease(name);
    const font = CTFontCreateWithName(name, 24, null) orelse return null;
    defer cf.CFRelease(font);
    const configured = CTFontCopyAttribute(font, kCTFontURLAttribute) orelse return null;
    defer cf.CFRelease(configured);
    const path = objc.msg(?objc.Object, @as(objc.Object, @ptrCast(configured)), "path", .{}) orelse return null;
    const manager = objc.msg(objc.Object, objc.class("NSFileManager"), "defaultManager", .{});
    if (objc.msg(objc.BOOL, manager, "fileExistsAtPath:", .{path}) != objc.NO) return null;

    var buffer: [4096]u8 = undefined;
    const asset = std.fmt.bufPrint(&buffer, "{s}/System/Library/Fonts/CoreAddition/AppleColorEmoji-160px.ttc", .{root}) catch return null;
    const asset_path = objc.nsString(asset);
    if (objc.msg(objc.BOOL, manager, "fileExistsAtPath:", .{asset_path}) == objc.NO) return null;
    const url = objc.msg(objc.Object, objc.class("NSURL"), "fileURLWithPath:", .{asset_path});
    const faces = CTFontManagerCreateFontDescriptorsFromURL(@ptrCast(url)) orelse return null;
    defer cf.CFRelease(faces);
    const keys = [_]?*const anyopaque{kCTFontCascadeListAttribute};
    const values = [_]?*const anyopaque{faces};
    const attrs = cf.CFDictionaryCreate(null, &keys, &values, 1, &cf.kCFTypeDictionaryKeyCallBacks, &cf.kCFTypeDictionaryValueCallBacks) orelse return null;
    defer cf.CFRelease(attrs);
    return CTFontDescriptorCreateWithAttributes(attrs);
}

/// Consumes the original reference only if CoreText makes the copy.
pub fn apply(font: cf.CTFontRef, cascade: ?*anyopaque) cf.CTFontRef {
    const d = cascade orelse return font;
    const copy = CTFontCreateCopyWithAttributes(font, 0, null, d) orelse return font;
    cf.CFRelease(font);
    return copy;
}
