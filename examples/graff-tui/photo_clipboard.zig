//! Platform clipboard providers. This module is used only for an explicit paste.
const std = @import("std");
const builtin = @import("builtin");
const images = @import("nanoui_tui_images");

pub const max_text_bytes = 256 * 1024;
pub const Content = images.ClipboardData;

pub fn read(a: std.mem.Allocator, io: std.Io) !Content {
    return switch (builtin.os.tag) {
        .macos => images.readMacClipboard(a, max_text_bytes),
        .linux => readLinux(a, io, capture),
        else => error.ClipboardUnavailable,
    };
}

const Format = enum {
    png,
    text,

    fn limit(format: Format) usize {
        return switch (format) {
            .png => images.max_png_bytes,
            .text => max_text_bytes,
        };
    }

    fn limitError(format: Format) error{ ImageTooLarge, ClipboardTextTooLarge } {
        return switch (format) {
            .png => error.ImageTooLarge,
            .text => error.ClipboardTextTooLarge,
        };
    }
};

const Request = struct { argv: []const []const u8, format: Format };
const requests: []const Request = &.{
    .{ .argv = &.{ "wl-paste", "--no-newline", "--type", "image/png" }, .format = .png },
    .{ .argv = &.{ "wl-paste", "--no-newline", "--type", "text" }, .format = .text },
    .{ .argv = &.{ "xclip", "-selection", "clipboard", "-out", "-t", "image/png" }, .format = .png },
    .{ .argv = &.{ "xclip", "-selection", "clipboard", "-out", "-t", "UTF8_STRING" }, .format = .text },
};

fn readLinux(a: std.mem.Allocator, io: std.Io, run: anytype) !Content {
    for (requests) |request| {
        const captured: anyerror!?[]u8 = run(a, io, request.argv, request.format.limit());
        const bytes = (captured catch |err| switch (err) {
            error.StreamTooLong => return request.format.limitError(),
            else => |e| return e,
        }) orelse continue;
        if (bytes.len > request.format.limit()) {
            a.free(bytes);
            return request.format.limitError();
        }
        return switch (request.format) {
            .png => .{ .png = bytes },
            .text => .{ .text = bytes },
        };
    }
    return error.ClipboardEmpty;
}

fn capture(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, limit: usize) !?[]u8 {
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    const result = std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(4096),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer a.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    a.free(result.stdout);
    return null;
}

test "clipboard helper fallback uses literal argv and does not trim text" {
    const Fake = struct {
        fn run(a: std.mem.Allocator, _: std.Io, argv: []const []const u8, limit: usize) !?[]u8 {
            if (std.mem.eql(u8, argv[0], "wl-paste")) {
                try std.testing.expectEqualStrings("--no-newline", argv[1]);
                return null;
            }
            try std.testing.expectEqualStrings("xclip", argv[0]);
            try std.testing.expectEqualStrings("clipboard", argv[2]);
            try std.testing.expectEqualStrings("-out", argv[3]);
            if (std.mem.eql(u8, argv[5], "image/png")) {
                try std.testing.expectEqual(images.max_png_bytes, limit);
                return null;
            }
            try std.testing.expectEqualStrings("UTF8_STRING", argv[5]);
            try std.testing.expectEqual(max_text_bytes, limit);
            return try a.dupe(u8, "  café\n\n");
        }
    };
    const a = std.testing.allocator;
    const result = try readLinux(a, std.testing.io, Fake.run);
    try std.testing.expect(result == .text);
    defer a.free(result.text);
    try std.testing.expectEqualStrings("  café\n\n", result.text);
}

test "oversized clipboard data is not retried as another format" {
    const Fake = struct {
        fn run(_: std.mem.Allocator, _: std.Io, argv: []const []const u8, limit: usize) !?[]u8 {
            try std.testing.expectEqualStrings("image/png", argv[3]);
            try std.testing.expectEqual(images.max_png_bytes, limit);
            return error.StreamTooLong;
        }
    };
    try std.testing.expectError(error.ImageTooLarge, readLinux(std.testing.allocator, std.testing.io, Fake.run));
}
