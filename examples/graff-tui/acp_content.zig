//! Displayable subsets of ACP content blocks. Tool updates are patches by ID.
const std = @import("std");
const wire = @import("acp_wire.zig");
const Value = wire.Value;
const field = wire.field;

pub const Tool = struct {
    id: []const u8,
    title: ?[]const u8,
    status: ?[]const u8,
    /// Null leaves the previous details alone; otherwise replace them (including with "").
    details: ?[]const u8,
};

pub fn textBlock(v: Value) ?[]const u8 {
    const kind = wire.text(field(v, "type")) orelse return null;
    return if (wire.eq(kind, "text")) wire.text(field(v, "text")) else null;
}

pub fn tool(a: std.mem.Allocator, update: Value) !?Tool {
    const id = wire.nonEmpty(field(update, "toolCallId")) orelse return null;
    return .{
        .id = id,
        .title = wire.text(field(update, "title")),
        .status = wire.text(field(update, "status")),
        .details = try details(a, field(update, "content")),
    };
}

fn details(a: std.mem.Allocator, content: Value) !?[]const u8 {
    if (content != .array) return null;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    for (content.array.items) |item| {
        const kind = wire.text(field(item, "type")) orelse continue;
        if (wire.eq(kind, "content")) {
            const text = textBlock(field(item, "content")) orelse continue;
            if (out.written().len != 0) try out.writer.writeByte('\n');
            try out.writer.writeAll(text);
        } else if (wire.eq(kind, "diff")) {
            const path = wire.text(field(item, "path")) orelse continue;
            const new = wire.text(field(item, "newText")) orelse continue;
            if (out.written().len != 0) try out.writer.writeByte('\n');
            if (wire.text(field(item, "oldText"))) |old| {
                try out.writer.print("Before {s}:\n{s}\n", .{ path, old });
            }
            try out.writer.print("After {s}:\n{s}", .{ path, new });
        }
    }
    return try out.toOwnedSlice();
}
