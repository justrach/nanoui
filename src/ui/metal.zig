//! The Metal renderer: one pipeline, one instanced draw per frame, into a
//! CAMetalLayer the native view hosts. Panes of glass split the frame:
//! each reads what was drawn before it (`metal_glass.zig`).
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const types = @import("types.zig");

const shader_source = @embedFile("shader.metal") ++ @embedFile("glass.metal") ++ @embedFile("texture_post.metal");

const gpu = @import("gpu.zig");
const metal_glass = @import("metal_glass.zig");
const metal_hdr = @import("metal_hdr.zig");
const metal_images = @import("metal_images.zig");
const metal_texture = @import("metal_texture.zig");
const offscreen = @import("metal_offscreen.zig");
pub const Instance = gpu.Instance;
pub const Kind = gpu.Kind;
pub const color4 = gpu.color4;
pub const clip4 = gpu.clip4;
pub const Pixels = gpu.Pixels;
pub const LinearPixels = offscreen.LinearPixels;

extern "c" fn dispatch_time(when: u64, delta: i64) u64;
const FrameLog = @import("frame_log.zig").FrameLog;
const PresentSlots = @import("present_slots.zig").PresentSlots;
const PresentSlot = @import("present_slots.zig").Slot;

pub const DrawStats = struct {
    drawable_wait_ms: f64 = 0,
    encode_ms: f64 = 0,
    sync: bool = false,
    presented: bool = false,
    queued: u8 = 0,
};

pub const DoneSlot = struct {
    renderer: *Renderer = undefined,
    log: ?*FrameLog = null,
    record_idx: usize = 0,
};

const MTLScissorRect = extern struct { x: objc.NSUInteger, y: objc.NSUInteger, width: objc.NSUInteger, height: objc.NSUInteger };

pub const Renderer = struct {
    /// The image atlas on the GPU, copied when its generation changes.
    images_texture: ?objc.Object = null,
    images_generation: u64 = std.math.maxInt(u64),
    images_side: u32 = 0,
    layer_textures: std.ArrayList(objc.Object) = .empty,
    layer_w: usize = 0,
    layer_h: usize = 0,
    device: objc.Object,
    queue: objc.Object,
    pipeline: objc.Object,
    hole: objc.Object,
    glass: metal_glass.Glass,
    layer: objc.Object,
    framebuffer_only: bool = true,
    live_resize: bool = false,
    backdrop: ?types.Color = null,
    present_at: f64 = 0,
    given_drawable: ?objc.Object = null,
    time: f32 = 0,
    /// Frames go out in the window's transaction (see `setInTransaction`).
    in_transaction: bool = false,
    /// Instances go into one of three buffers, reused once the GPU is done
    /// with the frame that last used it.
    buffers: [frames_in_flight]?objc.Object = @splat(null),
    capacities: [frames_in_flight]usize = @splat(0),
    next_buffer: usize = 0,
    in_flight: objc.dispatch_semaphore_t,
    done_slots: [frames_in_flight]DoneSlot = @splat(.{}),
    /// Frames waiting for `addPresentedHandler:`. That can fire after the
    /// command buffer completed and its `DoneSlot` was reused, and after
    /// this renderer is gone, so these are on the heap (`present_slots.zig`).
    presents: *PresentSlots,
    next_done: usize = 0,
    /// The frame's textures (`ui.texture`), set by whoever draws it.
    textures: []const gpu.Texture = &.{},
    frame_textures: metal_texture.Textures = .{ .gpa = std.heap.page_allocator },
    /// Pixel buffers each frame in flight holds, by its instance buffer.
    held: [frames_in_flight]std.ArrayList(*anyopaque) = @splat(.empty),
    /// The frame's gradients of many stops (`Context.gradients`), set by
    /// whoever draws it: after the instances in their buffer, at `grad_offset`.
    gradients: []const [4]f32 = &.{},
    grad_offset: usize = 0,
    /// The app's own passes, encoded first into each frame's command
    /// buffer (`Surface.before_encode`).
    before_encode: ?gpu.BeforeEncode = null,
    /// The library every pipeline came from: an extended surface makes its
    /// own from it the first time it draws (`metal_hdr.zig`).
    library: objc.Object,
    /// What the layer shows (`setColour`): display sRGB in BGRA8, or
    /// extended-range linear light in RGBA16Float (EDR). A frame is drawn
    /// for its drawable's pixel format, so one asked for before the switch
    /// is still drawn as it was.
    colour: gpu.SurfaceColour = .sdr_srgb,
    /// The value an extended frame draws the UI's white at.
    sdr_white_scale: f32 = 1,
    hdr: metal_hdr.Hdr = .{},
    /// The frame being encoded is extended: its `.surface_linear` textures
    /// go to the plane, a hole cut for each in the UI.
    plane_mode: bool = false,
    pub fn init() !Renderer {
        const pool = objc.Pool.push();
        defer pool.pop();
        const device = cf.MTLCreateSystemDefaultDevice() orelse return error.NoMetalDevice;
        errdefer objc.release(device);
        const queue = objc.msg(objc.Object, device, "newCommandQueue", .{});
        errdefer objc.release(queue);

        var err: ?objc.Object = null;
        const library = objc.msg(?objc.Object, device, "newLibraryWithSource:options:error:", .{
            objc.nsString(shader_source), @as(?objc.Object, null), &err,
        }) orelse {
            const desc = objc.msg(objc.Object, err.?, "localizedDescription", .{});
            std.log.err("nanoui: shader: {s}", .{objc.fromNSString(desc)});
            return error.ShaderCompile;
        };
        errdefer objc.release(library);
        const pipeline = try makePipeline(device, library, "fs", 1);
        errdefer objc.release(pipeline);
        // Holes (`ui.hole`) keep what's under them only where they're not.
        const hole = try makePipeline(device, library, "fs", 0);
        errdefer objc.release(hole);
        const glass = try metal_glass.Glass.init(device, library, try makePipeline(device, library, "fs_glass", 1));
        var frame_textures: metal_texture.Textures = .{ .gpa = std.heap.page_allocator };
        try frame_textures.initPost(device, library);

        const presents = try PresentSlots.create(std.heap.c_allocator);
        errdefer presents.close();

        const layer = objc.new("CAMetalLayer");
        objc.msg(void, layer, "setDevice:", .{device});
        objc.msg(void, layer, "setPixelFormat:", .{pixel_format});
        // Framebuffer-only until a pane of glass needs to read the backdrop.
        objc.msg(void, layer, "setFramebufferOnly:", .{objc.YES});
        // Three drawables managed by CAMetalDisplayLink.
        objc.msg(void, layer, "setMaximumDrawableCount:", .{@as(objc.NSUInteger, 3)});
        objc.msg(void, layer, "setOpaque:", .{objc.YES});
        // In a live resize the window outruns the frames: the layer's last
        // drawable is older than its bounds. The default gravity scales it to
        // fit, which smears corners and fixed-size chrome. Pinned to the top
        // left it keeps its pixels at their size; the strip it doesn't cover
        // shows the layer's background until the next frame lands.
        objc.msg(void, layer, "setContentsGravity:", .{objc.nsString("topLeft")});
        // A frame waits for a drawable rather than being dropped: a dropped
        // one in a resize leaves the last, at the old size, stretched.
        objc.msg(void, layer, "setAllowsNextDrawableTimeout:", .{objc.NO});
        // Colors are sRGB, as in CSS: tag them so the display matches them.
        // (iOS treats untagged colors as sRGB, and older iOS lacks the setter.)
        const tags = objc.msg(objc.BOOL, layer, "respondsToSelector:", .{objc.sel("setColorspace:")});
        if (tags) if (cf.CGColorSpaceCreateWithName(cf.kCGColorSpaceSRGB)) |srgb| {
            defer cf.CGColorSpaceRelease(srgb);
            objc.msg(void, layer, "setColorspace:", .{srgb});
        };
        return .{ .device = device, .queue = queue, .pipeline = pipeline, .hole = hole, .glass = glass, .layer = layer, .presents = presents, .in_flight = objc.dispatch_semaphore_create(frames_in_flight), .frame_textures = frame_textures, .library = library };
    }

    /// The picture atlas on the GPU (`metal_images.zig`).
    pub const uploadImage = metal_images.uploadImage;
    pub const reuseImages = metal_images.reuseImages;
    pub const syncImages = metal_images.syncImages;

    pub fn deinit(self: *Renderer) void {
        if (self.images_texture) |t| objc.release(t);
        self.releaseLayers();
        self.layer_textures.deinit(std.heap.page_allocator);
        // Wait for the frames in flight: their handlers signal this renderer.
        self.waitIdle();
        for (&self.held) |*h| {
            self.frame_textures.release(h);
            h.deinit(self.frame_textures.gpa);
        }
        self.frame_textures.deinit();
        objc.dispatch_release(self.in_flight);
        // Presented handlers can still be queued: they find these closed.
        self.presents.close();
        for (self.buffers) |b| if (b) |buf| objc.release(buf);
        objc.release(self.layer);
        self.glass.deinit();
        objc.release(self.pipeline);
        objc.release(self.hole);
        self.hdr.deinit();
        objc.release(self.library);
        objc.release(self.queue);
        objc.release(self.device);
    }

    pub fn waitIdle(self: *Renderer) void {
        for (0..frames_in_flight) |_| _ = objc.dispatch_semaphore_wait(self.in_flight, objc.DISPATCH_TIME_FOREVER);
        for (0..frames_in_flight) |_| _ = objc.dispatch_semaphore_signal(self.in_flight);
    }

    pub fn resize(self: *Renderer, size: types.Size, scale: f32) void {
        self.releaseLayers();
        if (size.w <= 1 and size.h <= 1) self.glass.releaseTextures();
        objc.msg(void, self.layer, "setContentsScale:", .{@as(f64, scale)});
        objc.msg(void, self.layer, "setDrawableSize:", .{objc.CGSize{
            .width = @max(1, @round(size.w * scale)),
            .height = @max(1, @round(size.h * scale)),
        }});
    }

    /// Draws `instances` over `clear` into the window, sized `size` points.
    pub fn draw(self: *Renderer, instances: []const Instance, atlas: objc.Object, size: types.Size, clear: types.Color) void {
        _ = self.drawLogged(instances, atlas, size, clear, null, 0);
    }

    pub fn drawLogged(self: *Renderer, instances: []const Instance, atlas: objc.Object, size: types.Size, clear: types.Color, log: ?*FrameLog, record_idx: usize) DrawStats {
        const pool = objc.Pool.push();
        defer pool.pop();
        if (self.framebuffer_only) {
            for (instances) |inst| if (inst.kind == Kind.glass) {
                objc.msg(void, self.layer, "setFramebufferOnly:", .{objc.NO});
                self.framebuffer_only = false;
                break;
            };
        }
        const given = self.given_drawable;
        self.given_drawable = null;
        const t0 = cf.CACurrentMediaTime();
        if (objc.dispatch_semaphore_wait(self.in_flight, dispatch_time(0, std.time.ns_per_s)) != 0) {
            return .{ .drawable_wait_ms = (cf.CACurrentMediaTime() - t0) * 1000, .sync = self.live_resize };
        }
        const drawable = given orelse {
            _ = objc.dispatch_semaphore_signal(self.in_flight);
            return .{ .drawable_wait_ms = (cf.CACurrentMediaTime() - t0) * 1000, .sync = self.live_resize };
        };
        const sync = self.live_resize;
        const t1 = cf.CACurrentMediaTime();
        const texture = objc.msg(?objc.Object, drawable, "texture", .{}) orelse {
            _ = objc.dispatch_semaphore_signal(self.in_flight);
            return .{ .drawable_wait_ms = (t1 - t0) * 1000, .sync = sync };
        };
        // The slot's last frame is done: its pixel buffers can go.
        const held = &self.held[self.next_buffer];
        self.frame_textures.release(held);
        const buffer = self.upload(instances);
        const cmd = self.encode(texture, buffer, instances, atlas, size, clear, held);
        const slot_idx = self.next_done;
        self.next_done = (slot_idx + 1) % frames_in_flight;
        self.done_slots[slot_idx] = .{ .renderer = self, .log = log, .record_idx = record_idx };
        var done = objc.Block(DoneSlot, &.{objc.Object}).init(&self.done_slots[slot_idx], frameDone);
        objc.msg(void, cmd, "addCompletedHandler:", .{@as(*anyopaque, @ptrCast(&done))});
        if (log) |l| {
            var shown = objc.Block(PresentSlot, &.{objc.Object}).init(self.presents.take(l, record_idx), framePresented);
            objc.msg(void, drawable, "addPresentedHandler:", .{@as(*anyopaque, @ptrCast(&shown))});
        }
        const t2 = cf.CACurrentMediaTime();
        if (sync or self.in_transaction) {
            // In the window's transaction: a resizing window never shows a
            // stretched or misplaced frame.
            objc.msg(void, cmd, "commit", .{});
            objc.msg(void, cmd, "waitUntilScheduled", .{});
            objc.msg(void, drawable, "present", .{});
        } else {
            objc.msg(void, cmd, "presentDrawable:", .{drawable});
            objc.msg(void, cmd, "commit", .{});
        }
        return .{
            .drawable_wait_ms = (t1 - t0) * 1000,
            .encode_ms = (t2 - t1) * 1000,
            .sync = sync,
            .presented = true,
        };
    }

    fn framePresented(slot: *PresentSlot, drawable: objc.Object) void {
        PresentSlots.presented(slot, objc.msg(f64, drawable, "presentedTime", .{}));
    }

    pub fn frameDone(slot: *DoneSlot, cmd: objc.Object) void {
        if (slot.log) |log| {
            const gpu_s = objc.msg(f64, cmd, "GPUEndTime", .{}) - objc.msg(f64, cmd, "GPUStartTime", .{});
            log.setGpuMs(slot.record_idx, @max(0, gpu_s * 1000));
        }
        const r = slot.renderer;
        _ = objc.dispatch_semaphore_signal(r.in_flight);
    }

    /// Copies `instances`, then the frame's gradients, into the next
    /// buffer of the ring, grown as needed.
    pub fn upload(self: *Renderer, instances: []const Instance) ?objc.Object {
        if (instances.len == 0) return null;
        const i = self.next_buffer;
        self.next_buffer = (i + 1) % frames_in_flight;
        const len = self.packedLen(instances);
        if (self.capacities[i] < len) {
            if (self.buffers[i]) |old| objc.release(old);
            const cap = @max(len * 3 / 2, 64 * 1024);
            self.buffers[i] = objc.msg(objc.Object, self.device, "newBufferWithLength:options:", .{ @as(objc.NSUInteger, cap), @as(objc.NSUInteger, 0) });
            self.capacities[i] = cap;
        }
        const buf = self.buffers[i].?;
        self.pack(@ptrCast(objc.msg(*anyopaque, buf, "contents", .{})), instances);
        return buf;
    }

    pub fn packedLen(self: *const Renderer, instances: []const Instance) usize {
        return std.mem.sliceAsBytes(instances).len + std.mem.sliceAsBytes(self.gradients).len;
    }

    /// Writes `instances` and the gradients after them to `dst`.
    pub fn pack(self: *Renderer, dst: [*]u8, instances: []const Instance) void {
        const bytes = std.mem.sliceAsBytes(instances);
        @memcpy(dst[0..bytes.len], bytes);
        const g = std.mem.sliceAsBytes(self.gradients);
        @memcpy(dst[bytes.len..][0..g.len], g);
        self.grad_offset = if (g.len > 0) bytes.len else 0;
    }

    pub fn setInTransaction(self: *Renderer, on: bool) void {
        if (self.in_transaction == on) return;
        self.in_transaction = on;
        objc.msg(void, self.layer, "setPresentsWithTransaction:", .{on or self.live_resize});
    }

    pub fn setLiveResize(self: *Renderer, on: bool) void {
        if (self.live_resize == on) return;
        self.live_resize = on;
        objc.msg(void, self.layer, "setPresentsWithTransaction:", .{on or self.in_transaction});
    }

    /// The layer's own fill: what shows where a live resize has outgrown the
    /// last drawable, until the next frame covers it.
    pub fn setBackdrop(self: *Renderer, c: types.Color) void {
        if (self.backdrop) |b| if (b.r == c.r and b.g == c.g and b.b == c.b and b.a == c.a) return;
        self.backdrop = c;
        const ios = @import("builtin").os.tag == .ios;
        const ns = objc.msg(objc.Object, objc.class(if (ios) "UIColor" else "NSColor"), if (ios) "colorWithRed:green:blue:alpha:" else "colorWithSRGBRed:green:blue:alpha:", .{ @as(f64, c.r), @as(f64, c.g), @as(f64, c.b), @as(f64, c.a) });
        objc.msg(void, self.layer, "setBackgroundColor:", .{objc.msg(objc.Object, ns, "CGColor", .{})});
    }

    /// Shows the layer's pixels as `c` (`metal_hdr.setColour`).
    pub const setColour = metal_hdr.setColour;

    pub fn setOpaque(self: *Renderer, on: bool) void {
        objc.msg(void, self.layer, "setOpaque:", .{if (on) objc.YES else objc.NO});
    }

    pub const newTarget = offscreen.newTarget;
    pub const Timing = offscreen.Timing;
    pub const drawTimed = offscreen.drawTimed;
    pub const drawOffscreen = offscreen.drawOffscreen;
    pub const drawOffscreenLinear = offscreen.drawOffscreenLinear;
    pub const encodeInto = offscreen.encodeInto;

    /// A pass drawing into `texture`, cleared to `clear` or keeping it.
    pub fn pass(cmd: objc.Object, texture: objc.Object, clear: ?types.Color) objc.Object {
        const desc = objc.msg(objc.Object, objc.class("MTLRenderPassDescriptor"), "renderPassDescriptor", .{});
        const ca = objc.msg(objc.Object, objc.msg(objc.Object, desc, "colorAttachments", .{}), "objectAtIndexedSubscript:", .{@as(objc.NSUInteger, 0)});
        objc.msg(void, ca, "setTexture:", .{texture});
        objc.msg(void, ca, "setLoadAction:", .{@as(objc.NSUInteger, if (clear != null) 2 else 1)}); // clear, or load
        objc.msg(void, ca, "setStoreAction:", .{@as(objc.NSUInteger, 1)}); // store
        if (clear) |c| {
            const ClearColor = extern struct { r: f64, g: f64, b: f64, a: f64 };
            objc.msg(void, ca, "setClearColor:", .{ClearColor{ .r = c.r, .g = c.g, .b = c.b, .a = c.a }});
        }
        return objc.msg(objc.Object, cmd, "renderCommandEncoderWithDescriptor:", .{desc});
    }

    fn releaseLayers(self: *Renderer) void {
        for (self.layer_textures.items) |t| objc.release(t);
        self.layer_textures.clearRetainingCapacity();
        self.layer_w = 0;
        self.layer_h = 0;
    }

    fn ensureLayerTexture(self: *Renderer, w: usize, h: usize, depth: usize) objc.Object {
        if (self.layer_w != w or self.layer_h != h) self.releaseLayers();
        while (self.layer_textures.items.len <= depth) {
            const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{
                pixel_format, w, h, objc.NO,
            });
            objc.msg(void, desc, "setUsage:", .{@as(objc.NSUInteger, 1 | 4)}); // shader read, render target
            objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 2)}); // private
            const t = objc.msg(objc.Object, self.device, "newTextureWithDescriptor:", .{desc});
            self.layer_textures.append(std.heap.page_allocator, t) catch @panic("nanoui: layer texture allocation failed");
        }
        self.layer_w = w;
        self.layer_h = h;
        return self.layer_textures.items[depth];
    }

    /// Draws instances [first, first + count) with `pipeline`.
    pub fn drawRange(self: *Renderer, enc: objc.Object, pipeline: objc.Object, buffer: objc.Object, atlas: objc.Object, layer_tex: ?objc.Object, size: types.Size, first: usize, count: usize) void {
        const viewport: [2]f32 = .{ size.w, size.h };
        objc.msg(void, enc, "setRenderPipelineState:", .{pipeline});
        objc.msg(void, enc, "setVertexBuffer:offset:atIndex:", .{ buffer, @as(objc.NSUInteger, 0), @as(objc.NSUInteger, 0) });
        objc.msg(void, enc, "setVertexBytes:length:atIndex:", .{ @as(*const anyopaque, &viewport), @as(objc.NSUInteger, 8), @as(objc.NSUInteger, 1) });
        objc.msg(void, enc, "setVertexBytes:length:atIndex:", .{ @as(*const anyopaque, &self.time), @as(objc.NSUInteger, 4), @as(objc.NSUInteger, 2) });
        objc.msg(void, enc, "setFragmentBuffer:offset:atIndex:", .{ buffer, @as(objc.NSUInteger, 0), @as(objc.NSUInteger, 0) });
        objc.msg(void, enc, "setFragmentBuffer:offset:atIndex:", .{ buffer, @as(objc.NSUInteger, self.grad_offset), @as(objc.NSUInteger, 3) });
        objc.msg(void, enc, "setFragmentTexture:atIndex:", .{ atlas, @as(objc.NSUInteger, 0) });
        // Pictures, when there are any; else the atlas stands in (unread).
        objc.msg(void, enc, "setFragmentTexture:atIndex:", .{ self.images_texture orelse atlas, @as(objc.NSUInteger, 1) });
        if (layer_tex) |lt| objc.msg(void, enc, "setFragmentTexture:atIndex:", .{ lt, @as(objc.NSUInteger, 2) });
        objc.msg(void, enc, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", .{
            @as(objc.NSUInteger, 4), @as(objc.NSUInteger, 0), @as(objc.NSUInteger, 4), @as(objc.NSUInteger, count), @as(objc.NSUInteger, first), // triangle strip
        });
    }

    fn nextSplit(instances: []const Instance, from: usize) ?usize {
        for (instances[from..], from..) |inst, k| {
            if (inst.kind == Kind.glass or inst.kind == Kind.layer_begin) return k;
        }
        return null;
    }

    /// Draws instances [first, end) with the main pipeline, a texture's
    /// quad (`ui.texture`) alone, its texture bound, and a hole alone with
    /// the pipeline that cuts it.
    fn drawRun(self: *Renderer, enc: objc.Object, buffer: objc.Object, atlas: objc.Object, size: types.Size, instances: []const Instance, first: usize, end: usize) void {
        var from = first;
        var i = first;
        while (i < end) : (i += 1) {
            const k = instances[i].kind;
            if (k != Kind.texture and k != Kind.hole) continue;
            if (i > from) self.drawRange(enc, self.pipeline, buffer, atlas, atlas, size, from, i - from);
            from = i + 1;
            if (k == Kind.hole) {
                self.drawRange(enc, self.hole, buffer, atlas, atlas, size, i, 1);
                continue;
            }
            const slot: usize = @intFromFloat(instances[i].border_width);
            const tex = self.frame_textures.get(slot) orelse continue;
            objc.msg(void, enc, "setFragmentTexture:atIndex:", .{ tex, @as(objc.NSUInteger, 3) });
            // On an extended frame a `.surface_linear` texture is drawn in
            // the plane: here its shape is cut out of the UI, by its alpha.
            self.drawRange(enc, if (self.inPlane(slot)) self.hole else self.pipeline, buffer, atlas, atlas, size, i, 1);
        }
        if (end > from) self.drawRange(enc, self.pipeline, buffer, atlas, atlas, size, from, end - from);
    }

    /// Whether slot `slot`'s texture is drawn in the plane this frame.
    pub fn inPlane(self: *const Renderer, slot: usize) bool {
        return self.plane_mode and slot < self.textures.len and self.textures[slot].effectiveEncoding() == .surface_linear;
    }

    pub fn encode(self: *Renderer, texture: objc.Object, instance_buffer: ?objc.Object, instances: []const Instance, atlas: objc.Object, size: types.Size, clear: types.Color, held: *std.ArrayList(*anyopaque)) objc.Object {
        const cmd = objc.msg(objc.Object, self.queue, "commandBuffer", .{});
        // The app's own passes first: what they fill, the frame shows.
        if (self.before_encode) |hook| hook.func(hook.ctx, @ptrCast(cmd));
        self.encodeIn(cmd, texture, instance_buffer, instances, atlas, size, clear, held);
        return cmd;
    }

    /// Encodes the frame into `cmd`, which the caller commits.
    pub fn encodeIn(self: *Renderer, cmd: objc.Object, texture: objc.Object, instance_buffer: ?objc.Object, instances: []const Instance, atlas: objc.Object, size: types.Size, clear: types.Color, held: *std.ArrayList(*anyopaque)) void {
        // A half-float target is an extended frame (the layer's drawable
        // after `setColour`, or an HDR capture); anything else draws as
        // every frame always has.
        const extended = objc.msg(objc.NSUInteger, texture, "pixelFormat", .{}) == metal_hdr.rgba16f and self.hdr.compose_pipeline != null;
        self.plane_mode = extended;
        defer self.plane_mode = false;
        self.frame_textures.extended = extended;
        self.frame_textures.prepare(self.device, cmd, self.textures, held);
        if (extended) {
            metal_hdr.encodeExtended(self, cmd, texture, instance_buffer, instances, atlas, size, clear);
            return;
        }
        const buffer = instance_buffer orelse {
            objc.msg(void, pass(cmd, texture, clear), "endEncoding", .{});
            return;
        };
        // What an opaque quad over the whole frame hides is never drawn:
        // the quad becomes the clear.
        const cover = gpu.lastCover(instances, size);
        const first: usize = if (cover) |k| k + 1 else 0;
        const frame_clear: types.Color = if (cover) |k| .{ .r = instances[k].color[0], .g = instances[k].color[1], .b = instances[k].color[2], .a = 1 } else clear;
        self.encodeRange(cmd, texture, buffer, instances, atlas, size, first, instances.len, 0, frame_clear, false);
    }

    pub fn encodeRange(self: *Renderer, cmd: objc.Object, texture: objc.Object, buffer: objc.Object, instances: []const Instance, atlas: objc.Object, size: types.Size, begin: usize, last: usize, depth: usize, frame_clear: types.Color, skip_glass: bool) void {
        const tex_w = objc.msg(objc.NSUInteger, texture, "width", .{});
        const tex_h = objc.msg(objc.NSUInteger, texture, "height", .{});
        const scale: f32 = @as(f32, @floatFromInt(tex_w)) / size.w;
        var first = begin;
        var cleared = false;
        while (true) {
            const split_at = nextSplit(instances[0..last], first);
            const end = split_at orelse last;
            if (end > first or !cleared) {
                const enc = pass(cmd, texture, if (cleared) null else frame_clear);
                cleared = true;
                if (end > first) self.drawRun(enc, buffer, atlas, size, instances, first, end);
                objc.msg(void, enc, "endEncoding", .{});
            }
            const at = split_at orelse break;
            if (instances[at].kind == Kind.glass) {
                first = at + 1;
                if (skip_glass) continue;
                const p = self.glass.backdrop(self.device, cmd, texture, instances[at], scale) orelse continue;
                const genc = pass(cmd, texture, null);
                objc.msg(void, genc, "setFragmentBytes:length:atIndex:", .{ @as(*const anyopaque, &p), @as(objc.NSUInteger, @sizeOf(metal_glass.Pane)), @as(objc.NSUInteger, 1) });
                self.drawRange(genc, self.glass.pipeline, buffer, atlas, self.glass.a.?, size, at, 1);
                objc.msg(void, genc, "endEncoding", .{});
                continue;
            }
            // Kind.layer_begin .. Kind.layer_end
            const end_at = gpu.groupEnd(instances[0..last], at) orelse break;
            first = end_at + 1;
            if (end_at <= at + 1) continue;
            const r = instances[at].rect;
            const fw: f32 = @floatFromInt(tex_w);
            const fh: f32 = @floatFromInt(tex_h);
            const sx0: usize = @intFromFloat(std.math.clamp(@floor(r[0] * scale), 0, fw));
            const sy0: usize = @intFromFloat(std.math.clamp(@floor(r[1] * scale), 0, fh));
            const sx1: usize = @intFromFloat(std.math.clamp(@ceil((r[0] + r[2]) * scale), 0, fw));
            const sy1: usize = @intFromFloat(std.math.clamp(@ceil((r[1] + r[3]) * scale), 0, fh));
            if (sx1 <= sx0 or sy1 <= sy0) continue;
            const masked = instances[end_at].border_color[2] > 0 or instances[end_at].border_color[3] > 0;
            if (!masked) {
                // Any glass inside an ordinary-opacity group draws in the parent
                // pass before the group; nested masks handle their own glass.
                var glass_at = at + 1;
                while (glass_at < end_at) : (glass_at += 1) {
                    if (instances[glass_at].kind == Kind.layer_begin) {
                        glass_at = gpu.groupEnd(instances[0..end_at], glass_at) orelse break;
                        continue;
                    }
                    if (instances[glass_at].kind != Kind.glass) continue;
                    const p = self.glass.backdrop(self.device, cmd, texture, instances[glass_at], scale) orelse continue;
                    const genc = pass(cmd, texture, null);
                    objc.msg(void, genc, "setFragmentBytes:length:atIndex:", .{ @as(*const anyopaque, &p), @as(objc.NSUInteger, @sizeOf(metal_glass.Pane)), @as(objc.NSUInteger, 1) });
                    self.drawRange(genc, self.glass.pipeline, buffer, atlas, self.glass.a.?, size, glass_at, 1);
                    objc.msg(void, genc, "endEncoding", .{});
                }
            }
            const ltex = self.ensureLayerTexture(tex_w, tex_h, depth);
            self.encodeRange(cmd, ltex, buffer, instances, atlas, size, at + 1, end_at, depth + 1, types.Color.transparent, !masked);
            var comp_inst = instances[end_at];
            comp_inst.kind = Kind.layer_composite;
            const cenc = pass(cmd, texture, null);
            const viewport: [2]f32 = .{ size.w, size.h };
            objc.msg(void, cenc, "setRenderPipelineState:", .{self.pipeline});
            objc.msg(void, cenc, "setVertexBytes:length:atIndex:", .{ @as(*const anyopaque, &comp_inst), @as(objc.NSUInteger, @sizeOf(Instance)), @as(objc.NSUInteger, 0) });
            objc.msg(void, cenc, "setVertexBytes:length:atIndex:", .{ @as(*const anyopaque, &viewport), @as(objc.NSUInteger, 8), @as(objc.NSUInteger, 1) });
            objc.msg(void, cenc, "setVertexBytes:length:atIndex:", .{ @as(*const anyopaque, &self.time), @as(objc.NSUInteger, 4), @as(objc.NSUInteger, 2) });
            objc.msg(void, cenc, "setFragmentBytes:length:atIndex:", .{ @as(*const anyopaque, &comp_inst), @as(objc.NSUInteger, @sizeOf(Instance)), @as(objc.NSUInteger, 0) });
            objc.msg(void, cenc, "setFragmentTexture:atIndex:", .{ atlas, @as(objc.NSUInteger, 0) });
            objc.msg(void, cenc, "setFragmentTexture:atIndex:", .{ self.images_texture orelse atlas, @as(objc.NSUInteger, 1) });
            objc.msg(void, cenc, "setFragmentTexture:atIndex:", .{ ltex, @as(objc.NSUInteger, 2) });
            objc.msg(void, cenc, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", .{
                @as(objc.NSUInteger, 4), @as(objc.NSUInteger, 0), @as(objc.NSUInteger, 4), @as(objc.NSUInteger, 1), @as(objc.NSUInteger, 0),
            });
            objc.msg(void, cenc, "endEncoding", .{});
        }
    }
};

/// `src` is the source's blend factor: 1 (one) to lay a color over the
/// frame, 0 (zero) to cut its shape out of it.
fn makePipeline(device: objc.Object, library: objc.Object, comptime fragment: []const u8, src: objc.NSUInteger) !objc.Object {
    return makePipelineFor(device, library, fragment, src, pixel_format);
}

/// The plane's pipeline (`metal_hdr.zig`): `fs_plane` into RGBA16Float.
pub fn makePlanePipeline(device: objc.Object, library: objc.Object) anyerror!objc.Object {
    return makePipelineFor(device, library, "fs_plane", 1, metal_hdr.rgba16f);
}

fn makePipelineFor(device: objc.Object, library: objc.Object, comptime fragment: []const u8, src: objc.NSUInteger, format: objc.NSUInteger) !objc.Object {
    const vs = objc.msg(objc.Object, library, "newFunctionWithName:", .{objc.nsString("vs")});
    defer objc.release(vs);
    const fs = objc.msg(objc.Object, library, "newFunctionWithName:", .{objc.nsString(fragment)});
    defer objc.release(fs);
    const desc = objc.new("MTLRenderPipelineDescriptor");
    defer objc.release(desc);
    objc.msg(void, desc, "setVertexFunction:", .{vs});
    objc.msg(void, desc, "setFragmentFunction:", .{fs});
    const attachments = objc.msg(objc.Object, desc, "colorAttachments", .{});
    const ca = objc.msg(objc.Object, attachments, "objectAtIndexedSubscript:", .{@as(objc.NSUInteger, 0)});
    objc.msg(void, ca, "setPixelFormat:", .{format});
    objc.msg(void, ca, "setBlendingEnabled:", .{objc.YES});
    // Premultiplied alpha: one, one minus source alpha.
    objc.msg(void, ca, "setSourceRGBBlendFactor:", .{src});
    objc.msg(void, ca, "setSourceAlphaBlendFactor:", .{src});
    objc.msg(void, ca, "setDestinationRGBBlendFactor:", .{@as(objc.NSUInteger, 5)});
    objc.msg(void, ca, "setDestinationAlphaBlendFactor:", .{@as(objc.NSUInteger, 5)});
    var err: ?objc.Object = null;
    return objc.msg(?objc.Object, device, "newRenderPipelineStateWithDescriptor:error:", .{ desc, &err }) orelse error.PipelineCreate;
}

pub const pixel_format: objc.NSUInteger = 80; // BGRA8Unorm
const Images = @import("images.zig").Images;
pub const frames_in_flight = 3;
