//! The Metal renderer without a window (`metal.zig`): a target kept across
//! frames for benchmarks, a frame drawn into it and timed, a frame drawn
//! into a new texture and read back (the Tester's, snapshots'), colour
//! stage, app passes (`before_encode`) and gradients included, and a frame
//! encoded into an app's own texture and command buffer.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const types = @import("types.zig");
const metal = @import("metal.zig");
const Renderer = metal.Renderer;
const Instance = metal.Instance;
const Pixels = metal.Pixels;

extern "c" fn dispatch_time(when: u64, delta: i64) u64;

/// A render target of `size` points at `scale`, kept by the caller
/// across frames (release it): for benchmarks drawing without a window.
pub fn newTarget(self: *Renderer, size: types.Size, scale: f32) objc.Object {
    const w: usize = @intFromFloat(@max(1, @round(size.w * scale)));
    const h: usize = @intFromFloat(@max(1, @round(size.h * scale)));
    const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{
        metal.pixel_format, w, h, objc.NO,
    });
    objc.msg(void, desc, "setUsage:", .{@as(objc.NSUInteger, 1 | 4)}); // shader read, render target
    objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 2)}); // private: GPU only, as a drawable
    return objc.msg(objc.Object, self.device, "newTextureWithDescriptor:", .{desc});
}

pub const Timing = struct {
    /// CPU time to upload the instances and encode the frame.
    encode_ms: f64,
    /// GPU time of the frame, from the command buffer's timestamps.
    gpu_ms: f64,
};

/// Draws a frame into `target` as a window's frame is drawn (the ring
/// of instance buffers, one command buffer), waits for it, and times it.
pub fn drawTimed(self: *Renderer, target: objc.Object, instances: []const Instance, atlas: objc.Object, size: types.Size, clear: types.Color) Timing {
    const pool = objc.Pool.push();
    defer pool.pop();
    _ = objc.dispatch_semaphore_wait(self.in_flight, objc.DISPATCH_TIME_FOREVER);
    defer _ = objc.dispatch_semaphore_signal(self.in_flight);
    const t0 = cf.CACurrentMediaTime();
    const held = &self.held[self.next_buffer];
    self.frame_textures.release(held);
    const buffer = self.upload(instances);
    const cmd = self.encode(target, buffer, instances, atlas, size, clear, held);
    objc.msg(void, cmd, "commit", .{});
    const t1 = cf.CACurrentMediaTime();
    objc.msg(void, cmd, "waitUntilCompleted", .{});
    self.frame_textures.release(held);
    const gpu_s = objc.msg(f64, cmd, "GPUEndTime", .{}) - objc.msg(f64, cmd, "GPUStartTime", .{});
    return .{ .encode_ms = (t1 - t0) * 1000, .gpu_ms = gpu_s * 1000 };
}

/// Draws into a new offscreen texture and returns its BGRA pixels,
/// premultiplied, `width * 4` bytes per row: frames without a window.
pub fn drawOffscreen(self: *Renderer, gpa: std.mem.Allocator, instances: []const Instance, atlas: objc.Object, size: types.Size, scale: f32, clear: types.Color) !Pixels {
    const pool = objc.Pool.push();
    defer pool.pop();
    const w: usize = @intFromFloat(@max(1, @round(size.w * scale)));
    const h: usize = @intFromFloat(@max(1, @round(size.h * scale)));
    const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{
        metal.pixel_format, w, h, objc.NO,
    });
    objc.msg(void, desc, "setUsage:", .{@as(objc.NSUInteger, 1 | 4)}); // shader read, render target
    objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 0)}); // shared
    const texture = objc.msg(objc.Object, self.device, "newTextureWithDescriptor:", .{desc});
    defer objc.release(texture);
    const buffer: ?objc.Object = if (instances.len == 0) null else objc.msg(objc.Object, self.device, "newBufferWithLength:options:", .{
        @as(objc.NSUInteger, self.packedLen(instances)), @as(objc.NSUInteger, 0),
    });
    defer if (buffer) |b| objc.release(b);
    if (buffer) |b| self.pack(@ptrCast(objc.msg(*anyopaque, b, "contents", .{})), instances);
    var held: std.ArrayList(*anyopaque) = .empty;
    defer held.deinit(self.frame_textures.gpa);
    const cmd = self.encode(texture, buffer, instances, atlas, size, clear, &held);
    objc.msg(void, cmd, "commit", .{});
    objc.msg(void, cmd, "waitUntilCompleted", .{});
    self.frame_textures.release(&held);
    const bytes = try gpa.alloc(u8, w * h * 4);
    const Region = extern struct { x: usize, y: usize, z: usize, w: usize, h: usize, d: usize };
    objc.msg(void, texture, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{
        @as(*anyopaque, bytes.ptr), w * 4, Region{ .x = 0, .y = 0, .z = 0, .w = w, .h = h, .d = 1 }, @as(objc.NSUInteger, 0),
    });
    return .{ .bytes = bytes, .width = w, .height = h };
}

/// Encodes a frame into `target`, the app's BGRA8Unorm MTLTexture (a
/// render target made on `ui.metalDevice()`), inside the app's command
/// buffer `cmd`. Nothing is committed, waited for or read back: the app
/// commits `cmd`, and what it encodes after samples `target` (a mip chain
/// is the app's to make, after). As for `drawTimed`, the frame's textures
/// and gradients are set on the renderer first: use one of its own, not a
/// window's. False when nothing was encoded: `target` isn't BGRA8Unorm, or
/// the last three frames are still on the GPU a second later (`cmd`s never
/// committed hold the ring).
pub fn encodeInto(self: *Renderer, cmd: objc.Object, target: objc.Object, instances: []const Instance, atlas: objc.Object, size: types.Size, clear: types.Color) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    if (objc.msg(objc.NSUInteger, target, "pixelFormat", .{}) != metal.pixel_format) return false;
    if (objc.dispatch_semaphore_wait(self.in_flight, dispatch_time(0, std.time.ns_per_s)) != 0) return false;
    // The slot's last frame is done: its pixel buffers can go.
    const held = &self.held[self.next_buffer];
    self.frame_textures.release(held);
    const buffer = self.upload(instances);
    self.encodeIn(cmd, target, buffer, instances, atlas, size, clear, held);
    // The GPU done with it, the ring's slot is free again.
    const slot = self.next_done;
    self.next_done = (slot + 1) % metal.frames_in_flight;
    self.done_slots[slot] = .{ .renderer = self };
    var done = objc.Block(metal.DoneSlot, &.{objc.Object}).init(&self.done_slots[slot], Renderer.frameDone);
    objc.msg(void, cmd, "addCompletedHandler:", .{@as(*anyopaque, @ptrCast(&done))});
    return true;
}

/// Linear light read back from an extended frame (`drawOffscreenLinear`):
/// RGBA, `width * 4` floats a row, top row first.
pub const LinearPixels = struct {
    rgba: []f32,
    width: usize,
    height: usize,

    pub fn deinit(p: LinearPixels, gpa: std.mem.Allocator) void {
        gpa.free(p.rgba);
    }
};

/// Draws a frame as an extended surface draws it (`Renderer.setColour`
/// `.extended_linear`: the UI decoded and scaled by `sdr_white_scale`, the
/// `.surface_linear` textures in its plane) into a new RGBA16Float texture
/// and reads it back as floats: HDR tests without a window. Whatever the
/// renderer's own surface shows, `drawOffscreen` stays an SDR frame.
pub fn drawOffscreenLinear(self: *Renderer, gpa: std.mem.Allocator, instances: []const Instance, atlas: objc.Object, size: types.Size, scale: f32, clear: types.Color) !LinearPixels {
    const pool = objc.Pool.push();
    defer pool.pop();
    try self.hdr.ensurePipelines(self.device, self.library, metal.makePlanePipeline);
    const w: usize = @intFromFloat(@max(1, @round(size.w * scale)));
    const h: usize = @intFromFloat(@max(1, @round(size.h * scale)));
    const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{
        @import("metal_hdr.zig").rgba16f, w, h, objc.NO,
    });
    objc.msg(void, desc, "setUsage:", .{@as(objc.NSUInteger, 1 | 4)}); // shader read, render target
    objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 0)}); // shared
    const texture = objc.msg(objc.Object, self.device, "newTextureWithDescriptor:", .{desc});
    defer objc.release(texture);
    const buffer: ?objc.Object = if (instances.len == 0) null else objc.msg(objc.Object, self.device, "newBufferWithLength:options:", .{
        @as(objc.NSUInteger, self.packedLen(instances)), @as(objc.NSUInteger, 0),
    });
    defer if (buffer) |b| objc.release(b);
    if (buffer) |b| self.pack(@ptrCast(objc.msg(*anyopaque, b, "contents", .{})), instances);
    var held: std.ArrayList(*anyopaque) = .empty;
    defer held.deinit(self.frame_textures.gpa);
    const cmd = self.encode(texture, buffer, instances, atlas, size, clear, &held);
    objc.msg(void, cmd, "commit", .{});
    objc.msg(void, cmd, "waitUntilCompleted", .{});
    self.frame_textures.release(&held);
    const halves = try gpa.alloc(f16, w * h * 4);
    defer gpa.free(halves);
    const Region = extern struct { x: usize, y: usize, z: usize, w: usize, h: usize, d: usize };
    objc.msg(void, texture, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{
        @as(*anyopaque, halves.ptr), w * 8, Region{ .x = 0, .y = 0, .z = 0, .w = w, .h = h, .d = 1 }, @as(objc.NSUInteger, 0),
    });
    const out = try gpa.alloc(f32, w * h * 4);
    for (halves, out) |v, *o| o.* = v;
    return .{ .rgba = out, .width = w, .height = h };
}
