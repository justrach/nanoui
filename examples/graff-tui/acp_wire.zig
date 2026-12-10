//! ACP's JSON-RPC envelope and bounded, atomic-at-encoding NDJSON writes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const Value = std.json.Value;

pub const max_frame_bytes = 8 * 1024 * 1024;
pub const max_id_bytes = 4096;

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn field(v: Value, key: []const u8) Value {
    return get(v, key) orelse .null;
}

pub fn get(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}

pub fn text(v: Value) ?[]const u8 {
    return if (v == .string) v.string else null;
}

pub fn nonEmpty(v: Value) ?[]const u8 {
    const str = text(v) orelse return null;
    return if (str.len != 0) str else null;
}

pub fn flag(v: Value) bool {
    return v == .bool and v.bool;
}

pub fn integer(v: Value, n: i64) bool {
    return v == .integer and v.integer == n;
}

pub fn validateText(s: []const u8) !void {
    if (s.len >= max_frame_bytes) return error.FrameTooLarge;
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
}

pub fn requestId(v: Value) ?Value {
    switch (v) {
        .integer => return v,
        .string => |s| return if (s.len <= max_id_bytes) v else null,
        // std.json preserves out-of-range integers as number strings.
        .number_string => |s| {
            if (s.len == 0 or s.len > max_id_bytes) return null;
            const digits = if (s[0] == '-') s[1..] else s;
            if (digits.len == 0) return null;
            for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
            return v;
        },
        else => return null,
    }
}

pub fn sameId(a: Value, b: Value) bool {
    return switch (a) {
        .integer => |id| integer(b, id),
        .string => |id| b == .string and eq(id, b.string),
        .number_string => |id| b == .number_string and eq(id, b.number_string),
        else => unreachable,
    };
}

pub fn copyId(a: Allocator, id: Value) !Value {
    return switch (id) {
        .integer => id,
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .number_string => |s| .{ .number_string = try a.dupe(u8, s) },
        else => unreachable,
    };
}

pub fn request(a: Allocator, out: *Writer, id: i64, method: []const u8, params: anytype) !void {
    try send(a, out, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
}

pub fn notify(a: Allocator, out: *Writer, method: []const u8, params: anytype) !void {
    try send(a, out, .{ .jsonrpc = "2.0", .method = method, .params = params });
}

pub fn rpcError(a: Allocator, out: *Writer, id: Value, code: i32, message: []const u8) !void {
    try send(a, out, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
}

pub fn permissionResult(a: Allocator, out: *Writer, id: Value, selection: ?[]const u8) !void {
    const Outcome = struct { outcome: []const u8, optionId: ?[]const u8 = null };
    const outcome: Outcome = if (selection) |selected|
        .{ .outcome = "selected", .optionId = selected }
    else
        .{ .outcome = "cancelled" };
    try send(a, out, .{ .jsonrpc = "2.0", .id = id, .result = .{ .outcome = outcome } });
}

fn send(a: Allocator, out: *Writer, message: anytype) !void {
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    var count: Writer.Discarding = .init(&.{});
    try std.json.Stringify.value(message, options, &count.writer);
    const size = count.fullCount();
    if (size >= max_frame_bytes) return error.FrameTooLarge;

    var small: [512]u8 = undefined;
    const len: usize = @intCast(size + 1);
    const buf = if (len <= small.len) small[0..len] else try a.alloc(u8, len);
    defer if (len > small.len) a.free(buf);
    var frame: Writer = .fixed(buf);
    try std.json.Stringify.value(message, options, &frame);
    try frame.writeByte('\n');
    try out.writeAll(frame.buffered());
}
