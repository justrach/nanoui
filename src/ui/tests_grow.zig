//! Boxes that grow from a fixed width (`w(0).grow()`, a share of a row):
//! their content is measured at the width they get, not at their basis.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Share = struct {
    grows: bool,
    text_id: u64 = 0,
    fill_id: u64 = 0,
    fn view(s: *Share, c: *ui.Context) void {
        const row = ui.div(c).row().sizeFull();
        defer row.end();
        ui.div(c).w(80).hFull().end();
        const col = if (s.grows) ui.div(c).column().w(0).grow().hFull() else ui.div(c).column().wFull().hFull();
        defer col.end();
        const label = ui.div(c);
        s.text_id = label.id();
        ui.text(c, "one two three four five six seven eight nine ten", .{ .wrap = true });
        label.end();
        const fill = ui.div(c).wFull().hFull();
        s.fill_id = fill.id();
        fill.end();
    }
};

fn rects(grows: bool) ![2]ui.Rect {
    var s: Share = .{ .grows = grows };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Share.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(1);
    return .{ t.ctx.rects.get(s.text_id).?, t.ctx.rects.get(s.fill_id).? };
}

test "a box that grows from a fixed width wraps its text at the width it gets" {
    const share = try rects(true);
    const full = try rects(false);
    // The text is as tall as at the column's full width, and the box
    // below it fills the rest of the column.
    try testing.expectEqual(full[0].h, share[0].h);
    try testing.expectEqual(full[1].h, share[1].h);
    try testing.expect(share[1].h > 200);
}
