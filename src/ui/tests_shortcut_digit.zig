//! A key on the digit row whose layout types something else there (AZERTY's
//! `&` on the 1 key) is offered with both: a binding for the character or
//! for the digit printed on the key takes it.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

const Bindings = struct {
    first: u32 = 0,
    smaller: u32 = 0,

    fn view(b: *Bindings, c: *ui.Context) void {
        if (c.shortcut(.{ .key = '1', .alt = true })) b.first += 1;
        if (c.shortcut(.{ .key = '-', .cmd = true })) b.smaller += 1;
        ui.text(c, "bindings", .{});
    }
};

test "a binding takes the digit printed on a key or the character its layout types" {
    var b: Bindings = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&b, Bindings.view), .{ .width = 200, .height = 100 });
    defer t.deinit();
    // AZERTY's 1 key types `&`: Option+1 is the digit's binding.
    try testing.expect(t.shortcut(.{ .key = '&', .digit = '1', .alt = true }));
    try testing.expectEqual(@as(u32, 1), b.first);
    // Its 6 key types `-`: Command+- stays the character's binding.
    try testing.expect(t.shortcut(.{ .key = '-', .digit = '6', .cmd = true }));
    try testing.expectEqual(@as(u32, 1), b.smaller);
    // The modifiers still have to match.
    try testing.expect(!t.shortcut(.{ .key = '&', .digit = '1' }));
    try testing.expect(!t.shortcut(.{ .key = '&', .digit = '1', .cmd = true }));
    try testing.expectEqual(@as(u32, 1), b.first);
    // A layout with digits there offers no second key.
    try testing.expect(t.shortcut(.{ .key = '1', .alt = true }));
    try testing.expectEqual(@as(u32, 2), b.first);
}
