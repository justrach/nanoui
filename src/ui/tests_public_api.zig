//! Public API apps used to reach around: each name stays exported. What
//! each does is tested beside it (`tests_image_decode`, `tests_icon_set`,
//! `tests_measure_text`, `tests_focus_id`, `kit/picker_view_tests`). One not
//! there yet goes through `expect_issue.missingDecl` with its issue's number.
const std = @import("std");
const ui = @import("ui.zig");
const picker = @import("../kit/picker.zig");

fn expectPublic(comptime T: type, comptime names: []const []const u8) !void {
    inline for (names) |name| {
        if (!@hasDecl(T, name)) {
            std.debug.print("{s}.{s} is no longer public\n", .{ @typeName(T), name });
            return error.PublicApiMissing;
        }
    }
}

test "ui exports decoding, icons and measuring" {
    try expectPublic(ui, &.{ "decodeImage", "registerIcons", "measureText", "measureIcon" });
}

test "Context.focusedId, focusId and wasFocusable are public" {
    try expectPublic(ui.Context, &.{ "focusedId", "focusId", "wasFocusable" });
}

test "kit.picker ships a drawn Session and draw" {
    try expectPublic(picker, &.{ "Session", "draw" });
}
