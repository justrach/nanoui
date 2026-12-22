//! `ui.access.announce`: what is kept of a message longer than its room.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const access = @import("access.zig");

fn view(_: *u8, c: *ui.Context) void {
    ui.div(c).end();
}

test "an announcement too long to keep is cut between characters" {
    var p: u8 = 0;
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, view), .{});
    defer t.deinit();
    const room = t.ctx.access.announcement.len;
    var long: [t.ctx.access.announcement.len + 8]u8 = @splat('a');
    // "é" across the end of the room.
    long[room - 1] = 0xc3;
    long[room] = 0xa9;
    access.announce(&t.ctx, &long);
    try testing.expectEqual(room - 1, t.ctx.access.announcement_len);
    try testing.expect(std.unicode.utf8ValidateSlice(t.ctx.access.announcement[0..t.ctx.access.announcement_len]));
}
