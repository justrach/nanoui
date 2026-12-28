//! `ui.Key` names the type of `Context.input.key`, so an app can keep or
//! pass on a named key without reaching into the context's field types.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

const Reader = struct {
    last: ?ui.Key = null,
    fn view(s: *Reader, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(20) });
        defer ui.end(c);
        ui.text(c, "Pages", .{});
        if (c.input.key) |k| s.last = k;
    }
};

test "ui.Key is the type of a named key the view reads" {
    try testing.expect(@TypeOf(@as(ui.Context, undefined).input.key) == ?ui.Key);
    var s: Reader = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Reader.view), .{});
    defer t.deinit();
    t.key(.home);
    try testing.expectEqual(@as(?ui.Key, .home), s.last);
}
