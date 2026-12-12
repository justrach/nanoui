//! Capabilities of the device returned by metalDevice. Like the device,
//! the name is borrowed and the first query runs on the UI thread.
const std = @import("std");
const objc = @import("../objc.zig");
const ui_gpu = @import("ui_gpu.zig");

pub const GpuInfo = struct {
    name: []const u8 = "",
    apple_family: u8 = 0,
    metal3: bool = false,
    metal4: bool = false,
    hardware_ray_tracing: bool = false,
    mesh_shaders: bool = false,
    /// Spatial upscaling.
    metal_fx: bool = false,
    float32_filtering: bool = false,
    bc_compression: bool = false,
};

var cached: ?GpuInfo = null;
var name_buf: [256]u8 = undefined;

/// No Metal device gives an empty name and no Metal capabilities.
pub fn gpuInfo() GpuInfo {
    if (comptime @import("builtin").os.tag != .macos and @import("builtin").os.tag != .ios) return .{};
    if (cached) |info| return info;
    const device: objc.Object = @ptrCast(ui_gpu.metalDevice() orelse return .{});
    const pool = objc.Pool.push();
    defer pool.pop();
    const name = objc.fromNSString(objc.msg(objc.Object, device, "name", .{}));
    var n = @min(name.len, name_buf.len);
    while (n < name.len and n > 0 and name[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(name_buf[0..n], name[0..n]);
    var family: u8 = 11;
    while (family > 0 and !supports(device, 1000 + @as(objc.NSUInteger, family))) family -= 1;
    const m3 = supports(device, 5001);
    cached = .{
        .name = name_buf[0..n],
        .apple_family = family,
        .metal3 = m3,
        .metal4 = supports(device, 5002),
        .hardware_ray_tracing = family >= 9 and flag(device, "supportsRaytracing"),
        .mesh_shaders = m3 and (family >= 7 or supports(device, 2002)),
        .metal_fx = spatial(device),
        .float32_filtering = flag(device, "supports32BitFloatFiltering"),
        .bc_compression = flag(device, "supportsBCTextureCompression"),
    };
    return cached.?;
}

pub fn supports(device: objc.Object, family: objc.NSUInteger) bool {
    return objc.msg(bool, device, "respondsToSelector:", .{objc.sel("supportsFamily:")}) and
        objc.msg(bool, device, "supportsFamily:", .{family});
}

fn flag(device: objc.Object, comptime getter: [:0]const u8) bool {
    return objc.msg(bool, device, "respondsToSelector:", .{objc.sel(getter)}) and objc.msg(bool, device, getter, .{});
}

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;

fn spatial(device: objc.Object) bool {
    _ = dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", 1) orelse return false;
    const cls = objc.classOpt("MTLFXSpatialScalerDescriptor") orelse return false;
    return objc.msg(bool, cls, "supportsDevice:", .{device});
}

test "gpuInfo follows the UI device and keeps its name across pools" {
    const ui = @import("ui.zig");
    const info = ui.gpuInfo();
    const device = ui.metalDevice() orelse return std.testing.expectEqualDeep(GpuInfo{}, info);
    if (comptime @import("builtin").os.tag != .macos and @import("builtin").os.tag != .ios) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const d: objc.Object = @ptrCast(device);
    try std.testing.expectEqualStrings(objc.fromNSString(objc.msg(objc.Object, d, "name", .{})), info.name);
    try std.testing.expectEqualDeep(info, ui.gpuInfo());
    try std.testing.expectEqual(supports(d, 5001), info.metal3);
    try std.testing.expectEqual(supports(d, 5002), info.metal4);
    if (info.hardware_ray_tracing) try std.testing.expect(info.apple_family >= 9);
    if (info.apple_family > 0) try std.testing.expect(supports(d, 1000 + @as(objc.NSUInteger, info.apple_family)));
}
