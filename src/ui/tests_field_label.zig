//! A text field's name for a screen reader (`TextFieldOptions.label`),
//! apart from its placeholder.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const access = ui.access;

const Form = struct {
    email: ui.TextBuffer = .{},
    search: ui.TextBuffer = .{},
    secret: ui.TextBuffer = .{},

    fn view(s: *Form, c: *ui.Context) void {
        ui.column(c, .{ .gap = 8, .padding = .all(8) });
        defer ui.end(c);
        _ = ui.textField(c, &s.email, .{ .label = "Email", .placeholder = "you@example.com" });
        _ = ui.textField(c, &s.search, .{ .placeholder = "Search" });
        _ = ui.textField(c, &s.secret, .{ .label = "Password", .password = true });
    }

    fn deinit(s: *Form) void {
        s.email.deinit();
        s.search.deinit();
        s.secret.deinit();
    }
};

fn fields(t: *ui.Tester, a: std.mem.Allocator) ![]const access.Element {
    var all: std.ArrayList(access.Element) = .empty;
    try access.tree(&t.ctx, a, &all);
    var out: std.ArrayList(access.Element) = .empty;
    for (all.items) |e| if (e.role == .text_field) try out.append(a, e);
    return out.items;
}

test "a field is heard by its label, else its placeholder; the placeholder is still drawn" {
    var form: Form = .{};
    defer form.deinit();
    form.secret.set("hunter2");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&form, Form.view), .{});
    defer t.deinit();
    t.frame();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const els = try fields(&t, arena.allocator());
    try testing.expectEqual(@as(usize, 3), els.len);
    try testing.expectEqualStrings("Email", els[0].label);
    try testing.expect(t.findText("you@example.com") != null);
    try testing.expectEqualStrings("Search", els[1].label);
    // A password field named by its label keeps its text from the reader.
    try testing.expectEqualStrings("Password", els[2].label);
    try testing.expectEqualStrings("", els[2].value);
}
