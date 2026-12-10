//! Local workspace navigation, command labels, and scroll state.
const std = @import("std");

pub const Pane = enum {
    chat,
    review,
    session,

    pub fn next(self: Pane) Pane {
        return switch (self) {
            .chat => .review,
            .review => .session,
            .session => .chat,
        };
    }
};

pub const Phase = enum {
    connecting,
    ready,
    running,
    cancelling,
    done,
    disconnected,

    pub fn label(self: Phase) []const u8 {
        return switch (self) {
            .connecting => "Connecting",
            .ready => "Ready",
            .running => "Responding",
            .cancelling => "Cancelling",
            .done => "Turn complete",
            .disconnected => "Disconnected",
        };
    }
};

pub const Overlay = enum { none, commands, preview };
pub const Command = enum { chat, review, session, attach, preview, remove };
pub const commands = [_]struct { id: Command, syntax: []const u8, label: []const u8 }{
    .{ .id = .chat, .syntax = "/chat", .label = "Read the conversation" },
    .{ .id = .review, .syntax = "/review", .label = "Review tool calls and output" },
    .{ .id = .session, .syntax = "/session", .label = "Inspect workspace and session state" },
    .{ .id = .attach, .syntax = "/attach PATH", .label = "Stage a local PNG, without sending" },
    .{ .id = .preview, .syntax = "/preview", .label = "View the staged PNG" },
    .{ .id = .remove, .syntax = "/remove", .label = "Remove the staged PNG; keep the draft" },
};

pub const Scroll = struct {
    /// Null follows the tail. Otherwise the top line remains fixed on append.
    anchor: ?usize = null,
    top: usize = 0,
    total: usize = 0,
    visible: usize = 0,

    pub fn place(self: *Scroll, total: usize, visible: usize) usize {
        self.total = total;
        self.visible = visible;
        const max = total -| visible;
        self.top = if (self.anchor) |n| @min(n, max) else max;
        return self.top;
    }

    pub fn move(self: *Scroll, down: bool, page: bool, follow: bool) void {
        const max = self.total -| self.visible;
        const amount = if (page) @max(1, self.visible -| 2) else 1;
        const n = if (down) @min(max, self.top +| amount) else self.top -| amount;
        self.top = n;
        self.anchor = if (n == max and follow) null else n;
    }
};

pub fn select(current: ?usize, count: usize, down: bool, stride: usize) ?usize {
    if (count == 0) return null;
    const i = current orelse return if (down) 0 else count - 1;
    return if (down) @min(count - 1, i +| stride) else i -| stride;
}

pub fn digit(s: []const u8, count: usize) ?usize {
    if (s.len != 1 or s[0] < '1' or s[0] > '9') return null;
    const index = s[0] - '1';
    return if (index < count) index else null;
}

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "reading above the tail stays anchored while new lines arrive" {
    var state: Scroll = .{};
    try std.testing.expectEqual(@as(usize, 16), state.place(24, 8));
    state.move(false, true, true);
    try std.testing.expectEqual(@as(usize, 10), state.place(30, 8));
    state.move(true, true, true);
    state.move(true, true, true);
    try std.testing.expectEqual(@as(?usize, null), state.anchor);
    try std.testing.expectEqual(@as(usize, 24), state.place(32, 8));
}
