//! Bounded conversation history. A tool call is one entry, keyed by its ID.
const std = @import("std");
const text = @import("editor.zig");
const Allocator = std.mem.Allocator;

pub const max_entries = 96;
pub const max_text = text.draft_limit;
const max_bytes = 256 * 1024;
const max_id = 256;
const max_label = 320;
const max_status = 96;

pub const Kind = enum { user, assistant, thought, tool };

pub const Entry = struct {
    serial: usize = 0,
    kind: Kind,
    text: std.ArrayList(u8) = .empty,
    clipped: bool = false,
    attachment: []const u8 = &.{},
    id: []const u8 = &.{},
    title: []const u8 = &.{},
    status: []const u8 = &.{},

    fn deinit(self: *Entry, a: Allocator) void {
        self.text.deinit(a);
        a.free(self.attachment);
        a.free(self.id);
        a.free(self.title);
        a.free(self.status);
    }

    fn size(self: Entry) usize {
        return self.text.items.len + self.attachment.len + self.id.len + self.title.len + self.status.len;
    }
};

pub const Transcript = struct {
    entries: std.ArrayList(Entry) = .empty,
    open: ?Kind = null,
    evicted: usize = 0,
    live_bytes: usize = 0,
    next_serial: usize = 1,

    pub fn deinit(self: *Transcript, a: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(a);
        self.entries.deinit(a);
    }

    pub fn endStream(self: *Transcript) void {
        self.open = null;
    }

    pub fn stream(self: *Transcript, a: Allocator, kind: Kind, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        if (self.open == kind and self.entries.items.len != 0) {
            const last = &self.entries.items[self.entries.items.len - 1];
            if (last.kind == kind) {
                if (last.clipped) return;
                const before = last.text.items.len;
                errdefer last.text.items.len = before;
                last.clipped = try text.appendSafe(&last.text, a, chunk, max_text, true);
                self.live_bytes += last.text.items.len - before;
                self.limit(a);
                return;
            }
        }
        var entry: Entry = .{ .kind = kind };
        errdefer entry.deinit(a);
        entry.clipped = try text.appendSafe(&entry.text, a, chunk, max_text, true);
        if (entry.text.items.len == 0) {
            entry.deinit(a);
            return;
        }
        try self.push(a, entry);
        self.open = kind;
    }

    pub fn user(self: *Transcript, a: Allocator, message: []const u8, attachment: ?[]const u8) !void {
        var entry: Entry = .{ .kind = .user };
        errdefer entry.deinit(a);
        entry.clipped = try text.appendSafe(&entry.text, a, message, max_text, true);
        if (attachment) |name| entry.attachment = try text.safeCopy(a, name, max_label, false);
        try self.push(a, entry);
        self.endStream();
    }

    pub fn tool(self: *Transcript, a: Allocator, id: []const u8, title: ?[]const u8, status: ?[]const u8, details: ?[]const u8) !void {
        if (id.len == 0 or id.len > max_id) return;
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = &self.entries.items[i];
            if (entry.kind != .tool or !std.mem.eql(u8, entry.id, id)) continue;
            const before = entry.size();
            try setTool(a, entry, title, status, details);
            self.live_bytes = self.live_bytes - before + entry.size();
            self.limit(a);
            return;
        }
        var entry: Entry = .{ .kind = .tool, .id = try a.dupe(u8, id) };
        errdefer entry.deinit(a);
        try setTool(a, &entry, title, status, details);
        try self.push(a, entry);
        self.endStream();
    }

    fn setTool(a: Allocator, entry: *Entry, title: ?[]const u8, status: ?[]const u8, details: ?[]const u8) !void {
        const new_title = if (title) |s| try text.safeCopy(a, s, max_label, false) else null;
        errdefer if (new_title) |s| a.free(s);
        const new_status = if (status) |s| try text.safeCopy(a, s, max_status, false) else null;
        errdefer if (new_status) |s| a.free(s);
        var new_text: std.ArrayList(u8) = .empty;
        errdefer new_text.deinit(a);
        const clipped = if (details) |s| try text.appendSafe(&new_text, a, s, max_text, true) else false;
        if (new_title) |s| {
            a.free(entry.title);
            entry.title = s;
        }
        if (new_status) |s| {
            a.free(entry.status);
            entry.status = s;
        }
        if (details != null) {
            entry.text.deinit(a);
            entry.text = new_text;
            entry.clipped = clipped;
        }
    }

    fn push(self: *Transcript, a: Allocator, entry: Entry) !void {
        var item = entry;
        item.serial = self.next_serial;
        try self.entries.append(a, item);
        self.next_serial += 1;
        self.live_bytes += item.size();
        self.limit(a);
    }

    fn limit(self: *Transcript, a: Allocator) void {
        while (self.entries.items.len > max_entries or self.live_bytes > max_bytes) {
            var oldest = self.entries.orderedRemove(0);
            self.live_bytes -= oldest.size();
            self.evicted += 1;
            oldest.deinit(a);
        }
    }
};

test "tool updates replace the snapshot without moving or duplicating a row" {
    const a = std.testing.allocator;
    var log: Transcript = .{};
    defer log.deinit(a);
    try log.tool(a, "t1", "Read samples", "pending", "old detail");
    const serial = log.entries.items[0].serial;
    try log.stream(a, .assistant, "A");
    try log.tool(a, "t1", null, "completed", "new detail");
    try log.stream(a, .assistant, " B");
    try std.testing.expectEqual(@as(usize, 2), log.entries.items.len);
    try std.testing.expectEqual(serial, log.entries.items[0].serial);
    try std.testing.expectEqualStrings("Read samples", log.entries.items[0].title);
    try std.testing.expectEqualStrings("completed", log.entries.items[0].status);
    try std.testing.expectEqualStrings("new detail", log.entries.items[0].text.items);
    try std.testing.expectEqualStrings("A B", log.entries.items[1].text.items);
}

test "history and individually streamed messages stay bounded" {
    const a = std.testing.allocator;
    var log: Transcript = .{};
    defer log.deinit(a);
    for (0..max_entries + 4) |_| try log.user(a, "sample", null);
    try std.testing.expectEqual(max_entries, log.entries.items.len);
    try std.testing.expectEqual(@as(usize, 4), log.evicted);
    const payload: [max_text]u8 = @splat('s');
    for (0..20) |_| try log.user(a, &payload, null);
    try std.testing.expect(log.live_bytes <= max_bytes);
    try log.stream(a, .assistant, &payload);
    try log.stream(a, .assistant, "x");
    const newest = log.entries.items[log.entries.items.len - 1];
    try std.testing.expectEqual(max_text, newest.text.items.len);
    try std.testing.expect(newest.clipped);
}
