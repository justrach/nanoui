//! Per-frame timing and presentation log (`Surface.frame_log`).
//! Off by default (a single null check); enabled by `NANOUI_FRAMES=<path>`
//! or `Surface.recordFrames(gpa)`.
const std = @import("std");

pub const Kind = enum {
    link,
    input,
    retained,
};

pub const Input = struct {
    kind: enum { key, wheel },
    received_t: f64,
};

pub const Record = struct {
    t: f64,
    wall_t: f64 = 0,
    target_t: f64 = 0,
    build_id: u64 = 0,
    passes: u32 = 0,
    held: bool = false,
    kind: Kind,
    interval_ms: f64,
    duration: f64,
    dt: f32,
    build_ms: f64,
    layout_ms: f64,
    paint_ms: f64,
    after_frame_ms: f64,
    drawable_wait_ms: f64,
    encode_ms: f64,
    sync: bool,
    gpu_ms: f64 = 0,
    /// When the frame reached the display (`MTLDrawable.presentedTime`),
    /// 0 until Metal reports it; -1 when Metal reports 0. That is not
    /// always "never shown": a newer drawable can take its vsync (the
    /// compositor runs below a 240 Hz display's rate), and on macOS 27 a
    /// drawable shown after its layer's `drawableSize` changed (any live
    /// resize) reports 0 too. Count frames on screen with a capture.
    presented_t: f64 = 0,
    nodes: usize,
    instances: usize,
    atlas_reset: bool,
    animating: bool = false,
    input: ?Input = null,
    queued: u8 = 0,

    pub fn cpuMs(r: Record) f64 {
        return r.build_ms + r.layout_ms + r.paint_ms + r.after_frame_ms + r.encode_ms;
    }
};

pub const Percentiles = struct {
    p50: f64 = 0,
    p90: f64 = 0,
    p99: f64 = 0,
    max: f64 = 0,
    /// Skipping the first frame of a span (cold layout/atlas frame).
    steady_p99: f64 = 0,
    steady_max: f64 = 0,
};

pub const Summary = struct {
    frames: usize = 0,
    retained: usize = 0,
    animating_frames: usize = 0,
    missed_vsyncs: usize = 0,
    missed_share: f64 = 0,
    interval: Percentiles = .{},
    cpu: Percentiles = .{},
    drawable_wait: Percentiles = .{},
    gpu: Percentiles = .{},
    sync_share: f64 = 0,
};

pub const FrameLog = struct {
    gpa: std.mem.Allocator,
    records: std.ArrayList(Record) = .empty,
    path: ?[]u8 = null,
    file_offset: u64 = 0,
    rollback_pending: bool = false,
    file: ?std.Io.File = null,
    include_held: bool = false,
    flushed: usize = 0,
    last_t: f64 = 0,
    prev_last_t: f64 = 0,
    pending_input: ?Input = null,
    buffered_since_flush: usize = 0,
    lock: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, file_path: ?[]const u8) !FrameLog {
        var self: FrameLog = .{
            .gpa = gpa,
            .path = if (file_path) |p| try gpa.dupe(u8, p) else null,
        };
        errdefer if (self.path) |p| gpa.free(p);
        try self.records.ensureTotalCapacity(gpa, 4096);
        return self;
    }

    pub fn deinit(self: *FrameLog) void {
        self.flush();
        if (self.file) |file| file.close(std.Io.Threaded.global_single_threaded.io());
        if (self.path) |p| self.gpa.free(p);
        self.records.deinit(self.gpa);
    }

    fn acquire(self: *FrameLog) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn release(self: *FrameLog) void {
        self.lock.store(false, .release);
    }

    pub fn append(self: *FrameLog, rec: Record) usize {
        const idx = self.appendPending(rec);
        self.flushIfNeeded();
        return idx;
    }

    /// The caller records draw metrics with setDraw before the pending batch is flushed.
    pub fn appendPending(self: *FrameLog, rec: Record) usize {
        self.acquire();
        const idx = self.records.items.len;
        if (!rec.held) {
            self.prev_last_t = self.last_t;
            self.last_t = rec.t;
        }
        self.records.append(self.gpa, rec) catch {
            self.release();
            return idx;
        };
        self.buffered_since_flush += 1;
        self.release();
        return idx;
    }

    pub fn appendHeld(self: *FrameLog, record: Record, build_id: u64) void {
        if (!self.include_held) return;
        var held = record;
        held.held = true;
        held.build_id = build_id;
        _ = self.append(held);
    }

    pub fn dropLast(self: *FrameLog) void {
        self.acquire();
        defer self.release();
        if (self.records.items.len > self.flushed) {
            _ = self.records.pop();
            if (self.buffered_since_flush > 0) self.buffered_since_flush -= 1;
            self.last_t = self.prev_last_t;
        }
    }

    pub fn setGpuMs(self: *FrameLog, idx: usize, gpu_ms: f64) void {
        self.acquire();
        defer self.release();
        if (idx < self.records.items.len) {
            self.records.items[idx].gpu_ms = gpu_ms;
        }
    }

    pub fn setPresented(self: *FrameLog, idx: usize, t: f64) void {
        self.acquire();
        defer self.release();
        if (idx < self.records.items.len) {
            self.records.items[idx].presented_t = if (t > 0) t else -1;
        }
    }

    pub fn setDraw(self: *FrameLog, idx: usize, drawable_wait_ms: f64, encode_ms: f64, sync: bool, queued: u8) void {
        self.acquire();
        if (idx < self.records.items.len) {
            self.records.items[idx].drawable_wait_ms = drawable_wait_ms;
            self.records.items[idx].encode_ms = encode_ms;
            self.records.items[idx].sync = sync;
            self.records.items[idx].queued = queued;
        }
        self.release();
        self.flushIfNeeded();
    }

    fn flushIfNeeded(self: *FrameLog) void {
        self.acquire();
        const need_flush = self.path != null and self.buffered_since_flush >= 4096;
        self.release();
        if (need_flush) self.flush();
    }

    pub fn mark(self: *FrameLog) usize {
        self.acquire();
        defer self.release();
        return self.records.items.len;
    }

    pub fn span(self: *FrameLog, start: usize, end: usize) []const Record {
        const items = self.records.items;
        const s = @min(start, items.len);
        const e = @min(@max(s, end), items.len);
        return items[s..e];
    }

    pub fn spanFrom(self: *FrameLog, start: usize) []const Record {
        return self.span(start, self.records.items.len);
    }

    pub fn flush(self: *FrameLog) void {
        const p = self.path orelse return;
        self.acquire();
        defer self.release();
        if (self.flushed >= self.records.items.len and !self.rollback_pending) return;
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        for (self.records.items[self.flushed..]) |r| {
            aw.writer.print(
                "{{\"t\":{d:.6},\"kind\":\"{s}\",\"interval_ms\":{d:.3},\"duration\":{d:.6},\"dt\":{d:.6},\"build_ms\":{d:.3},\"layout_ms\":{d:.3},\"paint_ms\":{d:.3},\"after_frame_ms\":{d:.3},\"drawable_wait_ms\":{d:.3},\"encode_ms\":{d:.3},\"sync\":{},\"gpu_ms\":{d:.3},\"presented_t\":{d:.6},\"nodes\":{d},\"instances\":{d},\"atlas_reset\":{},\"queued\":{d},\"wall_t\":{d:.6},\"target_t\":{d:.6},\"passes\":{d},\"held\":{},\"build_id\":{d},\"animating\":{},\"input_kind\":\"{s}\",\"input_t\":{d:.6}}}\n",
                .{
                    r.t,                                               @tagName(r.kind),                             r.interval_ms, r.duration,
                    r.dt,                                              r.build_ms,                                   r.layout_ms,   r.paint_ms,
                    r.after_frame_ms,                                  r.drawable_wait_ms,                           r.encode_ms,   r.sync,
                    r.gpu_ms,                                          r.presented_t,                                r.nodes,       r.instances,
                    r.atlas_reset,                                     r.queued,                                     r.wall_t,      r.target_t,
                    r.passes,                                          r.held,                                       r.build_id,    r.animating,
                    if (r.input) |event| @tagName(event.kind) else "", if (r.input) |event| event.received_t else 0,
                },
            ) catch return;
        }

        const io = std.Io.Threaded.global_single_threaded.io();
        // Keep writing the file we opened even if the path is replaced.
        const file = self.file orelse blk: {
            const created = std.Io.Dir.cwd().createFile(io, p, .{}) catch return;
            self.file = created;
            break :blk created;
        };
        const actual_offset = file.length(io) catch return;
        if (actual_offset != self.file_offset) {
            if (!self.rollback_pending or actual_offset < self.file_offset) return;
            file.setLength(io, self.file_offset) catch return;
        }
        self.rollback_pending = false;
        const bytes = aw.written();
        file.writePositionalAll(io, bytes, self.file_offset) catch {
            // A short write can leave a partial record. Keep the rollback
            // pending if the filesystem also rejects this truncation.
            file.setLength(io, self.file_offset) catch {
                self.rollback_pending = true;
            };
            return;
        };
        self.file_offset += bytes.len;
        self.flushed = self.records.items.len;
        self.buffered_since_flush = 0;
    }

    pub fn summary(records: []const Record) Summary {
        if (records.len == 0) return .{};
        var out: Summary = .{};
        var sync_count: usize = 0;
        var interval_buf: [8192]f64 = undefined;
        var cpu_buf: [8192]f64 = undefined;
        var wait_buf: [8192]f64 = undefined;
        var gpu_buf: [8192]f64 = undefined;
        var interval_n: usize = 0;
        var sampled: usize = 0;
        var was_animating = false;

        for (records) |r| {
            if (r.held) continue;
            if (r.kind == .retained) out.retained += 1 else out.frames += 1;
            if (sampled == interval_buf.len) continue;
            if (r.sync) sync_count += 1;
            const dur_ms = if (r.duration > 0) r.duration * 1000.0 else 1000.0 / 60.0;
            // Count intervals and missed vsyncs on frames paced while animating.
            if (r.animating) {
                out.animating_frames += 1;
                if (was_animating and r.interval_ms > 0) {
                    interval_buf[interval_n] = r.interval_ms;
                    interval_n += 1;
                    if (r.interval_ms > 1.5 * dur_ms) out.missed_vsyncs += 1;
                }
            }
            was_animating = r.animating;
            cpu_buf[sampled] = r.cpuMs();
            wait_buf[sampled] = r.drawable_wait_ms;
            gpu_buf[sampled] = r.gpu_ms;
            sampled += 1;
        }
        if (sampled == 0) return .{};
        if (interval_n == 0 and sampled > 1) {
            var n: usize = 0;
            for (records) |r| {
                if (r.held) continue;
                if (n == sampled) break;
                n += 1;
                if (n > 1 and r.interval_ms > 0) {
                    interval_buf[interval_n] = r.interval_ms;
                    interval_n += 1;
                }
            }
        }
        out.missed_share = if (out.animating_frames > 1)
            @as(f64, @floatFromInt(out.missed_vsyncs)) / @as(f64, @floatFromInt(out.animating_frames - 1))
        else
            0;
        out.sync_share = @as(f64, @floatFromInt(sync_count)) / @as(f64, @floatFromInt(out.frames + out.retained));
        out.interval = percentiles(interval_buf[0..interval_n]);
        out.cpu = percentilesWithSteady(cpu_buf[0..sampled]);
        out.drawable_wait = percentilesWithSteady(wait_buf[0..sampled]);
        out.gpu = percentilesWithSteady(gpu_buf[0..sampled]);
        return out;
    }
};

fn percentilesWithSteady(values: []f64) Percentiles {
    if (values.len == 0) return .{};
    var steady_p99: f64 = 0;
    var steady_max: f64 = 0;
    if (values.len > 1) {
        var tmp: [8192]f64 = undefined;
        const n = values.len - 1;
        @memcpy(tmp[0..n], values[1..]);
        std.mem.sort(f64, tmp[0..n], {}, comptime std.sort.asc(f64));
        steady_p99 = pick(tmp[0..n], 0.99);
        steady_max = tmp[n - 1];
    }
    std.mem.sort(f64, values, {}, comptime std.sort.asc(f64));
    return .{
        .p50 = pick(values, 0.50),
        .p90 = pick(values, 0.90),
        .p99 = pick(values, 0.99),
        .max = values[values.len - 1],
        .steady_p99 = if (values.len > 1) steady_p99 else values[0],
        .steady_max = if (values.len > 1) steady_max else values[0],
    };
}

fn percentiles(values: []f64) Percentiles {
    if (values.len == 0) return .{};
    std.mem.sort(f64, values, {}, comptime std.sort.asc(f64));
    const p99 = pick(values, 0.99);
    const mx = values[values.len - 1];
    return .{
        .p50 = pick(values, 0.50),
        .p90 = pick(values, 0.90),
        .p99 = p99,
        .max = mx,
        .steady_p99 = p99,
        .steady_max = mx,
    };
}

fn pick(sorted: []const f64, q: f64) f64 {
    if (sorted.len == 0) return 0;
    if (sorted.len == 1) return sorted[0];
    const idx_f = q * @as(f64, @floatFromInt(sorted.len - 1));
    const lo: usize = @intFromFloat(@floor(idx_f));
    const hi: usize = @min(sorted.len - 1, lo + 1);
    const frac = idx_f - @as(f64, @floatFromInt(lo));
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

test "FrameLog summary computes percentiles and missed vsyncs" {
    var log = try FrameLog.init(std.testing.allocator, null);
    defer log.deinit();
    _ = log.append(.{
        .t = 1.0,
        .kind = .input,
        .interval_ms = 0,
        .duration = 1.0 / 120.0,
        .dt = 1.0 / 120.0,
        .build_ms = 1.0,
        .layout_ms = 0.5,
        .paint_ms = 0.5,
        .after_frame_ms = 0.1,
        .drawable_wait_ms = 0.2,
        .encode_ms = 0.3,
        .sync = true,
        .gpu_ms = 0.4,
        .nodes = 10,
        .instances = 8,
        .atlas_reset = false,
        .animating = true,
    });
    const idx = log.append(.{
        .t = 1.020,
        .kind = .link,
        .interval_ms = 20.0,
        .duration = 1.0 / 120.0,
        .dt = 0.020,
        .build_ms = 0.5,
        .layout_ms = 0.2,
        .paint_ms = 0.2,
        .after_frame_ms = 0.05,
        .drawable_wait_ms = 0.1,
        .encode_ms = 0.15,
        .sync = false,
        .gpu_ms = 0,
        .nodes = 10,
        .instances = 8,
        .atlas_reset = false,
        .animating = true,
    });
    log.setGpuMs(idx, 0.35);
    const s = FrameLog.summary(log.spanFrom(0));
    try std.testing.expectEqual(@as(usize, 2), s.frames);
    try std.testing.expectEqual(@as(usize, 1), s.missed_vsyncs);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), s.sync_share, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.1), s.cpu.steady_max, 1e-6);
}

test "FrameLog retries failed writes and appends subsequent records" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const path = try std.fs.path.join(gpa, &.{ root, "logs", "frames.jsonl" });
    defer gpa.free(path);
    var log = try FrameLog.init(gpa, path);
    defer log.deinit();

    var record: Record = .{
        .t = 1,
        .kind = .input,
        .interval_ms = 0,
        .duration = 0,
        .dt = 0,
        .build_ms = 0,
        .layout_ms = 0,
        .paint_ms = 0,
        .after_frame_ms = 0,
        .drawable_wait_ms = 0,
        .encode_ms = 0,
        .sync = false,
        .nodes = 0,
        .instances = 0,
        .atlas_reset = false,
    };
    _ = log.append(record);
    log.flush();
    try tmp.dir.createDir(testing.io, "logs", .default_dir);
    log.flush();

    {
        const first = try tmp.dir.readFileAlloc(testing.io, "logs/frames.jsonl", gpa, .limited(4096));
        defer gpa.free(first);
        try testing.expect(std.mem.startsWith(u8, first, "{\"t\":1.000000,"));
        // Mark already written bytes. A later flush must start at the
        // saved offset, rather than rewriting the first record.
        const file = try tmp.dir.openFile(testing.io, "logs/frames.jsonl", .{ .mode = .read_write });
        defer file.close(testing.io);
        try file.writePositionalAll(testing.io, "4", "{\"t\":".len);
    }

    record.t = 2;
    _ = log.append(record);
    {
        const saved = try tmp.dir.readFileAlloc(testing.io, "logs/frames.jsonl", gpa, .limited(4096));
        defer gpa.free(saved);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "logs/frames.jsonl", .data = "replacement\n" });
        log.flush();
        const unchanged = try tmp.dir.readFileAlloc(testing.io, "logs/frames.jsonl", gpa, .limited(4096));
        defer gpa.free(unchanged);
        try testing.expectEqualStrings("replacement\n", unchanged);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "logs/frames.jsonl", .data = saved });
        try tmp.dir.rename("logs/frames.jsonl", tmp.dir, "logs/old.jsonl", testing.io);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "logs/frames.jsonl", .data = saved });
        log.flush();
        const replacement = try tmp.dir.readFileAlloc(testing.io, "logs/frames.jsonl", gpa, .limited(4096));
        defer gpa.free(replacement);
        try testing.expectEqualStrings(saved, replacement);
        try tmp.dir.rename("logs/old.jsonl", tmp.dir, "logs/frames.jsonl", testing.io);
    }
    // Reproduce the on-disk state left when both the append and its
    // immediate rollback failed. The next flush must recover the batch.
    try log.file.?.writePositionalAll(testing.io, "partial", log.file_offset);
    log.rollback_pending = true;
    record.t = 3;
    _ = log.append(record);
    log.flush();
    try testing.expect(!log.rollback_pending);
    log.flush();
    const all = try tmp.dir.readFileAlloc(testing.io, "logs/frames.jsonl", gpa, .limited(4096));
    defer gpa.free(all);
    var lines = std.mem.splitScalar(u8, all, '\n');
    try testing.expect(std.mem.startsWith(u8, lines.next().?, "{\"t\":4.000000,"));
    try testing.expect(std.mem.startsWith(u8, lines.next().?, "{\"t\":2.000000,"));
    try testing.expect(std.mem.startsWith(u8, lines.next().?, "{\"t\":3.000000,"));
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);

    // Cleanup must also run when the caller discarded the final pending
    // record before its partially written bytes could be rolled back.
    try log.file.?.writePositionalAll(testing.io, "partial", log.file_offset);
    log.rollback_pending = true;
    log.flush();
    try testing.expect(!log.rollback_pending);
    try testing.expectEqual(log.file_offset, try log.file.?.length(testing.io));

    for (0..4095) |_| _ = log.appendPending(record);
    const pending = log.appendPending(record);
    const before = try tmp.dir.statFile(testing.io, "logs/frames.jsonl", .{});
    try testing.expectEqual(all.len, before.size);
    log.setDraw(pending, 0, 4, false, 0);
    const batch = try tmp.dir.readFileAlloc(testing.io, "logs/frames.jsonl", gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(batch);
    const last = std.mem.lastIndexOfScalar(u8, batch[0 .. batch.len - 1], '\n').?;
    try testing.expect(std.mem.indexOf(u8, batch[last + 1 ..], "\"encode_ms\":4.000") != null);

    // Backends that append complete records still flush without setDraw.
    const committed = log.file_offset;
    for (0..4096) |_| _ = log.append(record);
    try testing.expect(log.file_offset > committed);
    try testing.expectEqual(log.records.items.len, log.flushed);
}

test "FrameLog holds are opt-in and do not change presentation summaries" {
    var log = try FrameLog.init(std.testing.allocator, null);
    defer log.deinit();
    const record: Record = .{
        .t = 1,
        .kind = .input,
        .interval_ms = 0,
        .duration = 0,
        .dt = 0,
        .build_ms = 10,
        .layout_ms = 0,
        .paint_ms = 0,
        .after_frame_ms = 0,
        .drawable_wait_ms = 0,
        .encode_ms = 0,
        .sync = false,
        .nodes = 0,
        .instances = 0,
        .atlas_reset = false,
    };
    log.appendHeld(record, 7);
    try std.testing.expectEqual(@as(usize, 0), log.mark());

    log.include_held = true;
    log.appendHeld(record, 7);
    const held = log.spanFrom(0)[0];
    try std.testing.expect(held.held);
    try std.testing.expectEqual(@as(u64, 7), held.build_id);
    try std.testing.expectEqual(@as(f64, 0), log.last_t);

    var displayed = record;
    displayed.t = 2;
    displayed.build_ms = 2;
    _ = log.append(displayed);
    const summary = FrameLog.summary(log.spanFrom(0));
    try std.testing.expectEqual(@as(usize, 1), summary.frames);
    try std.testing.expectEqual(@as(f64, 2), summary.cpu.p50);
}
