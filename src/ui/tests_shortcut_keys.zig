//! Every host offers a named key in a combination through one map,
//! `Shortcut.forKey`: the moving keys, Home and End included.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;
const Shortcut = ui.Shortcut;

test "Shortcut.forKey gives the moving keys, Home and End included" {
    try testing.expectEqual(@as(?u21, Shortcut.home), Shortcut.forKey(.home));
    try testing.expectEqual(@as(?u21, Shortcut.end), Shortcut.forKey(.end));
    try testing.expectEqual(@as(?u21, Shortcut.page_down), Shortcut.forKey(.page_down));
    try testing.expectEqual(@as(?u21, null), Shortcut.forKey(.backspace));
    try testing.expectEqual(@as(?u21, null), Shortcut.forKey(.f5));
}
