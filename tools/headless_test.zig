//! Exercise the public package as a headless client, without creating an App.
const std = @import("std");
const ui = @import("nanoui").ui;

fn view(buffer: *ui.TextBuffer, c: *ui.Context) void {
    _ = ui.textField(c, buffer, .{ .placeholder = "Document" });
}

test "a headless client can edit and inspect a Unicode text field" {
    var buffer: ui.TextBuffer = .{};
    defer buffer.deinit();

    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&buffer, view), .{});
    defer tester.deinit();

    try tester.clickText("Document");
    tester.typeText("a😀b");
    tester.key(.left);
    tester.key(.backspace);
    try std.testing.expectEqualStrings("ab", buffer.text());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var elements: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&tester.ctx, arena.allocator(), &elements);
    try std.testing.expectEqual(@as(usize, 1), elements.items.len);
    try std.testing.expectEqual(ui.access.Role.text_field, elements.items[0].role);
    try std.testing.expectEqualStrings("ab", elements.items[0].value);
}
