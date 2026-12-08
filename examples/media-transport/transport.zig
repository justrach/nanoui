const std = @import("std");

/// A generated mono tone. The example uses its samples to draw a waveform.
pub const Clip = struct {
    pub const duration: f32 = 12;
    const rate = 8000;
    const sample_count = @as(usize, @intFromFloat(duration)) * rate;

    fn sample(index: usize) f32 {
        const time = @as(f32, @floatFromInt(index)) / rate;
        const amplitude = 0.25 + 0.65 * @abs(@sin(std.math.pi * 0.4 * time));
        return amplitude * @sin(2 * std.math.pi * 220 * time);
    }

    pub fn peaks(comptime count: usize) [count]f32 {
        var result: [count]f32 = @splat(0);
        for (&result, 0..) |*peak, bar| {
            const start = sample_count * bar / count;
            const end = sample_count * (bar + 1) / count;
            var index = start;
            while (index < end) : (index += 1) peak.* = @max(peak.*, @abs(sample(index)));
        }
        return result;
    }
};

pub const Transport = struct {
    duration: f32,
    position: f32 = 0,
    volume: f32 = 0.8,
    started_at: ?f64 = null,

    pub fn available(t: Transport) bool {
        return t.duration > 0;
    }

    pub fn update(t: *Transport, now: f64) void {
        const started_at = t.started_at orelse return;
        t.position = @floatCast(std.math.clamp(now - started_at, 0, t.duration));
        if (t.position >= t.duration) t.started_at = null;
    }

    pub fn toggle(t: *Transport, now: f64) void {
        if (!t.available()) return;
        const playing = t.started_at != null;
        t.update(now);
        if (playing) {
            t.started_at = null;
        } else {
            if (t.position >= t.duration) t.position = 0;
            t.started_at = now - t.position;
        }
    }

    pub fn seek(t: *Transport, position: f32, now: f64) void {
        t.position = std.math.clamp(position, 0, t.duration);
        if (t.started_at != null) {
            t.started_at = if (t.position < t.duration) now - t.position else null;
        }
    }
};

test "transport follows the supplied clock through pause, seek and replay" {
    var t: Transport = .{ .duration = Clip.duration };
    t.toggle(10);
    t.update(12);
    try std.testing.expectEqual(@as(f32, 2), t.position);
    t.toggle(13);
    t.update(20);
    try std.testing.expectEqual(@as(f32, 3), t.position);
    t.toggle(21);
    t.seek(9, 22);
    t.update(23);
    try std.testing.expectEqual(@as(f32, 10), t.position);
    t.update(26);
    try std.testing.expectEqual(Clip.duration, t.position);
    try std.testing.expectEqual(@as(?f64, null), t.started_at);
    t.toggle(27);
    t.update(28);
    try std.testing.expectEqual(@as(f32, 1), t.position);
}

test "transport is idle when there is no clip" {
    var t: Transport = .{ .duration = 0 };
    t.toggle(1);
    t.seek(4, 2);
    t.update(3);
    try std.testing.expectEqual(@as(f32, 0), t.position);
    try std.testing.expectEqual(@as(?f64, null), t.started_at);
}
