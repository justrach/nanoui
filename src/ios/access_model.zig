//! Platform-free iOS accessibility value, hint, and text-input responder rules.
//! Tested across hosts with `ui.Tester` while `src/ios/access.zig` binds them
//! to `UIAccessibilityElement` on iOS targets.
const std = @import("std");
const access = @import("../ui/access.zig");
const ui = @import("../ui/ui.zig");

const access_scroll = @import("../ui/access_scroll.zig");

/// VoiceOver's three-finger swipe (`UIAccessibilityScrollDirection`) as a
/// page asked of a scroll box. The swipe names where the fingers go, and
/// the content follows them: up shows what is below.
pub fn scrollWant(direction: isize) ?access_scroll.Want {
    return switch (direction) {
        1 => .left,
        2 => .right,
        3 => .down,
        4 => .up,
        5 => .next,
        6 => .previous,
        else => null,
    };
}

/// What VoiceOver says after a page scroll.
pub fn pageMessage(buf: []u8, p: access_scroll.Page) []const u8 {
    return std.fmt.bufPrint(buf, "Page {d} of {d}", .{ p.page, p.pages }) catch "";
}

test "a three-finger swipe pages the way the content follows the fingers" {
    // UIAccessibilityScrollDirectionRight, Left, Up, Down, Next, Previous.
    try std.testing.expectEqual(access_scroll.Want.left, scrollWant(1).?);
    try std.testing.expectEqual(access_scroll.Want.right, scrollWant(2).?);
    try std.testing.expectEqual(access_scroll.Want.down, scrollWant(3).?);
    try std.testing.expectEqual(access_scroll.Want.up, scrollWant(4).?);
    try std.testing.expectEqual(access_scroll.Want.next, scrollWant(5).?);
    try std.testing.expectEqual(access_scroll.Want.previous, scrollWant(6).?);
    try std.testing.expectEqual(@as(?access_scroll.Want, null), scrollWant(0));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Page 2 of 5", pageMessage(&buf, .{ .page = 2, .pages = 5 }));
}

pub fn valueOf(e: access.Element) []const u8 {
    if (e.password) return "";
    if (e.value.len > 0) return e.value;
    return switch (e.role) {
        .switch_toggle => if (e.selected) "on" else "off",
        .checkbox => if (e.selected) "checked" else "not checked",
        else => "",
    };
}

pub fn defaultHint(e: access.Element) ?[]const u8 {
    if (e.hint.len > 0) return e.hint;
    if (e.role != .text_field or !e.enabled) return null;
    return if (e.password) "Secure text field. Double tap to edit." else "Text field. Double tap to edit.";
}

pub fn isEditable(e: access.Element) bool {
    return e.role == .text_field and !e.password and e.enabled;
}

pub fn exposesTextResponder(
    editable: bool,
    enabled: bool,
    focused_password: bool,
    element_id: u64,
    ctx_focus: u64,
    focused_text_id: ?u64,
    is_first_responder: bool,
) bool {
    if (!editable or !enabled or focused_password) return false;
    const active_text = focused_text_id orelse return false;
    return ctx_focus == element_id and active_text == element_id and is_first_responder;
}

pub fn wantsTextFocusNotification(
    prev_focus: u64,
    curr_focus: u64,
    focused_text_id: ?u64,
    focused_password: bool,
) bool {
    if (curr_focus == 0 or curr_focus == prev_focus or focused_password) return false;
    const active = focused_text_id orelse return false;
    return active == curr_focus;
}

const testing = std.testing;

test "iOS accessibility projection covers text fields, text areas, disabled fields, and secure redaction" {
    const Fields = struct {
        line: ui.TextBuffer = .{},
        area: ui.TextBuffer = .{},
        secret: ui.TextBuffer = .{},

        fn deinit(self: *@This()) void {
            self.line.deinit();
            self.area.deinit();
            self.secret.deinit();
        }

        fn view(self: *@This(), c: *ui.Context) void {
            const root = ui.div(c).column().wFull().p(12).gap(8);
            defer root.end();
            _ = ui.textField(c, &self.line, .{ .placeholder = "Subject" });
            _ = ui.textArea(c, &self.area, .{ .placeholder = "Notes", .width = .{ .px = 240 }, .min_lines = 2, .max_lines = 5 });
            _ = ui.textField(c, &self.secret, .{ .placeholder = "Password", .password = true });
        }
    };

    var fields: Fields = .{};
    defer fields.deinit();
    _ = fields.line.insert(0, "Quarterly review");
    _ = fields.area.insert(0, "Line one\nLine two");
    _ = fields.secret.insert(0, "hunter2");

    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&fields, Fields.view), .{ .width = 320, .height = 360 });
    defer t.deinit();

    // Focus the single-line field first.
    fields.line.focus();
    t.frame();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(access.Element) = .empty;
    try access.tree(&t.ctx, arena.allocator(), &els);
    try testing.expectEqual(@as(usize, 3), els.items.len);

    const subject = els.items[0];
    const notes = els.items[1];
    const secret = els.items[2];

    try testing.expectEqualStrings("Subject", subject.label);
    try testing.expectEqualStrings("Quarterly review", valueOf(subject));
    try testing.expectEqualStrings("Text field. Double tap to edit.", defaultHint(subject).?);
    try testing.expect(isEditable(subject));
    try testing.expect(exposesTextResponder(isEditable(subject), subject.enabled, t.ctx.focused_password, subject.id, t.ctx.focus, t.ctx.focused_text.?.id, true));
    try testing.expect(!exposesTextResponder(isEditable(subject), subject.enabled, t.ctx.focused_password, subject.id, t.ctx.focus, t.ctx.focused_text.?.id, false));
    try testing.expect(wantsTextFocusNotification(0, t.ctx.focus, t.ctx.focused_text.?.id, t.ctx.focused_password));

    try testing.expectEqualStrings("Notes", notes.label);
    try testing.expectEqualStrings("Line one\nLine two", valueOf(notes));
    try testing.expectEqualStrings("Text field. Double tap to edit.", defaultHint(notes).?);
    try testing.expect(isEditable(notes));

    try testing.expectEqualStrings("Password", secret.label);
    try testing.expect(secret.password);
    try testing.expectEqualStrings("", valueOf(secret));
    try testing.expectEqualStrings("Secure text field. Double tap to edit.", defaultHint(secret).?);
    try testing.expect(!isEditable(secret));

    // Focus the password field and verify responder exposure remains blocked.
    t.ctx.a11yPress(secret.id);
    t.frame();
    try testing.expectEqual(secret.id, t.ctx.focus);
    try testing.expect(t.ctx.focused_password);
    try testing.expect(!exposesTextResponder(isEditable(secret), secret.enabled, t.ctx.focused_password, secret.id, t.ctx.focus, t.ctx.focused_text.?.id, true));
    try testing.expect(!wantsTextFocusNotification(subject.id, t.ctx.focus, t.ctx.focused_text.?.id, t.ctx.focused_password));

    // Disabled field drops the editable hint and responder eligibility.
    var disabled_subject = subject;
    disabled_subject.enabled = false;
    try testing.expect(defaultHint(disabled_subject) == null);
    try testing.expect(!isEditable(disabled_subject));
}
