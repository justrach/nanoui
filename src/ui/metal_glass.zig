//! Panes of glass in the Metal renderer (`glass.metal`): the frame is
//! drawn up to a pane, the pane's backdrop is averaged and blurred from
//! what was drawn (two textures, kept and grown), the pane is drawn from
//! it, and the frame goes on. A frame without glass is drawn in one pass,
//! as before.
const std = @import("std");
const objc = @import("../objc.zig");
const gpu = @import("gpu.zig");
const glass = @import("glass.zig");

const MTLSize = extern struct { w: objc.NSUInteger, h: objc.NSUInteger, d: objc.NSUInteger };
const group = MTLSize{ .w = 16, .h = 16, .d = 1 };
const supports = @import("gpu_info.zig").supports;

/// What `glass.metal`'s kernels read (its GlassBackdrop).
const BackdropArgs = extern struct {
    area: [4]i32,
    size: [2]i32,
    down: i32,
    radius: i32,
    sigma: f32,
    pad: [3]f32 = .{ 0, 0, 0 },
    progressive: [4]f32,
};
comptime {
    std.debug.assert(@offsetOf(BackdropArgs, "progressive") == 48);
    std.debug.assert(@sizeOf(BackdropArgs) == 64);
}

/// What `fs_glass` reads (its GlassPane).
pub const Pane = extern struct {
    origin: [2]f32,
    size: [2]f32,
    down: f32,
    scale: f32,
};

pub const Glass = struct {
    exact_grid: bool,
    pipeline: objc.Object,
    down: objc.Object,
    blur: objc.Object,
    /// The backdrop ends in `a`; `b` holds the blur between its passes.
    a: ?objc.Object = null,
    b: ?objc.Object = null,
    w: usize = 0,
    h: usize = 0,

    pub fn init(device: objc.Object, library: objc.Object, pipeline: objc.Object) !Glass {
        const exact = supports(device, 5001);
        const down = try kernel(device, library, "glass_down", exact);
        errdefer objc.release(down);
        return .{ .pipeline = pipeline, .exact_grid = exact, .down = down, .blur = try kernel(device, library, "glass_blur", exact) };
    }

    pub fn releaseTextures(g: *Glass) void {
        for ([_]*?objc.Object{ &g.a, &g.b }) |slot| if (slot.*) |tex| {
            objc.release(tex);
            slot.* = null;
        };
        g.w = 0;
        g.h = 0;
    }

    pub fn deinit(g: *Glass) void {
        g.releaseTextures();
        objc.release(g.pipeline);
        objc.release(g.down);
        objc.release(g.blur);
    }

    fn kernel(device: objc.Object, library: objc.Object, comptime name: []const u8, exact: bool) !objc.Object {
        const f = objc.msg(objc.Object, library, "newFunctionWithName:", .{objc.nsString(name)});
        defer objc.release(f);
        var err: ?objc.Object = null;
        if (exact) {
            const desc = objc.new("MTLComputePipelineDescriptor");
            defer objc.release(desc);
            objc.msg(void, desc, "setComputeFunction:", .{f});
            objc.msg(void, desc, "setMaxTotalThreadsPerThreadgroup:", .{group.w * group.h});
            if (objc.msg(bool, desc, "respondsToSelector:", .{objc.sel("setRequiredThreadsPerThreadgroup:")}) and supports(device, 5002))
                objc.msg(void, desc, "setRequiredThreadsPerThreadgroup:", .{group});
            if (objc.msg(?objc.Object, device, "newComputePipelineStateWithDescriptor:options:reflection:error:", .{ desc, @as(objc.NSUInteger, 0), @as(?*anyopaque, null), &err })) |p| return p;
        }
        return objc.msg(?objc.Object, device, "newComputePipelineStateWithFunction:error:", .{ f, &err }) orelse error.PipelineCreate;
    }

    /// Room for a backdrop of `w` × `h` texels.
    fn reserve(g: *Glass, device: objc.Object, w: usize, h: usize) void {
        if (g.a != null and w <= g.w and h <= g.h) return;
        g.w = @max(w, g.w);
        g.h = @max(h, g.h);
        for ([_]*?objc.Object{ &g.a, &g.b }) |slot| {
            if (slot.*) |t| objc.release(t);
            const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{
                @as(objc.NSUInteger, 70), g.w, g.h, objc.NO, // RGBA8Unorm
            });
            objc.msg(void, desc, "setUsage:", .{@as(objc.NSUInteger, 1 | 2)}); // shader read, shader write
            objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 2)}); // private
            slot.* = objc.msg(objc.Object, device, "newTextureWithDescriptor:", .{desc});
        }
    }

    /// Encodes the backdrop of pane `i` from `target` (what the frame drew
    /// so far) into `a`, and returns where it lies; null when none shows.
    pub fn backdrop(g: *Glass, device: objc.Object, cmd: objc.Object, target: objc.Object, i: gpu.Instance, scale: f32) ?Pane {
        const fw = objc.msg(objc.NSUInteger, target, "width", .{});
        const fh = objc.msg(objc.NSUInteger, target, "height", .{});
        const b = glass.backdropFor(i, scale, fw, fh) orelse return null;
        const w: usize = @intCast(b.w);
        const h: usize = @intCast(b.h);
        g.reserve(device, w, h);
        const args: BackdropArgs = .{ .area = b.area, .size = .{ b.w, b.h }, .down = b.down, .radius = b.radius, .sigma = b.sigma, .progressive = b.progressive };
        const enc = objc.msg(objc.Object, cmd, "computeCommandEncoder", .{});
        g.pass(enc, g.down, target, g.a.?, &args, null, w, h);
        if (b.sigma > 0) {
            g.pass(enc, g.blur, g.a.?, g.b.?, &args, .{ 1, 0 }, w, h);
            g.pass(enc, g.blur, g.b.?, g.a.?, &args, .{ 0, 1 }, w, h);
        }
        objc.msg(void, enc, "endEncoding", .{});
        return .{
            .origin = .{ @floatFromInt(b.area[0]), @floatFromInt(b.area[1]) },
            .size = .{ @floatFromInt(b.w), @floatFromInt(b.h) },
            .down = @floatFromInt(b.down),
            .scale = scale,
        };
    }

    fn pass(g: *Glass, enc: objc.Object, pipeline: objc.Object, src: objc.Object, dst: objc.Object, args: *const BackdropArgs, dir: ?[2]i32, w: usize, h: usize) void {
        objc.msg(void, enc, "setComputePipelineState:", .{pipeline});
        objc.msg(void, enc, "setTexture:atIndex:", .{ src, @as(objc.NSUInteger, 0) });
        objc.msg(void, enc, "setTexture:atIndex:", .{ dst, @as(objc.NSUInteger, 1) });
        objc.msg(void, enc, "setBytes:length:atIndex:", .{ @as(*const anyopaque, args), @as(objc.NSUInteger, @sizeOf(BackdropArgs)), @as(objc.NSUInteger, 0) });
        if (dir) |d| objc.msg(void, enc, "setBytes:length:atIndex:", .{ @as(*const anyopaque, &d), @as(objc.NSUInteger, 8), @as(objc.NSUInteger, 1) });
        // Metal 3 devices can launch just the visible texels of edge groups.
        if (g.exact_grid) {
            objc.msg(void, enc, "dispatchThreads:threadsPerThreadgroup:", .{ MTLSize{ .w = w, .h = h, .d = 1 }, group });
        } else {
            const groups = MTLSize{ .w = (w + group.w - 1) / group.w, .h = (h + group.h - 1) / group.h, .d = 1 };
            objc.msg(void, enc, "dispatchThreadgroups:threadsPerThreadgroup:", .{ groups, group });
        }
    }
};

/// The index of the first pane of glass at or after `from`, if any.
pub fn next(instances: []const gpu.Instance, from: usize) ?usize {
    for (instances[from..], from..) |inst, k| if (inst.kind == gpu.Kind.glass) return k;
    return null;
}
