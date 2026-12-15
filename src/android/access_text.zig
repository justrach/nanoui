//! Platform-free accessibility text utilities for Android's custom-document
//! bridge: UTF-8 <-> UTF-16 offset mapping, selection snapshots, action support
//! checks, and service enable/disable window tracking.
const std = @import("std");
const ui_access = @import("../ui/access.zig");
const document_mod = @import("../ui/access_document.zig");
const Context = @import("../ui/context.zig").Context;

pub const Selection = struct {
    element: u64,
    start_utf16: u32,
    end_utf16: u32,
    text_len_utf16: u32,
};

pub const TextRange = struct {
    start: u32,
    end: u32,
    /// 0: offsets are in the focused field's buffer. Nonzero: a published
    /// paragraph id (`ui.access.document`).
    paragraph: u64 = 0,
};

pub const Action = union(enum) {
    activate,
    increment,
    decrement,
    set_selection: TextRange,
    copy,
    cut,
    paste,
    select_all,
};

pub fn utf8ToUtf16(text: []const u8, byte_offset: usize) u32 {
    const limit = @min(byte_offset, text.len);
    var i: usize = 0;
    var units: u32 = 0;
    while (i < limit) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            units += 1;
            continue;
        };
        if (i + len > limit) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += 1;
            units += 1;
            continue;
        };
        units += if (cp >= 0x10000) 2 else 1;
        i += len;
    }
    return units;
}

/// Converts a UTF-16 offset into a valid UTF-8 scalar boundary, clamping
/// mid-surrogate and out-of-range offsets safely.
pub fn utf16ToUtf8(text: []const u8, utf16_offset: u32) usize {
    var i: usize = 0;
    var units: u32 = 0;
    while (i < text.len and units < utf16_offset) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            units += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += 1;
            units += 1;
            continue;
        };
        const width: u32 = if (cp >= 0x10000) 2 else 1;
        if (units + width > utf16_offset) break;
        units += width;
        i += len;
    }
    return i;
}

pub fn selectionFor(element_id: u64, text: []const u8, anchor: usize, caret: usize, password: bool) ?Selection {
    if (password) return null;
    const a = utf8ToUtf16(text, anchor);
    const b = utf8ToUtf16(text, caret);
    return .{
        .element = element_id,
        .start_utf16 = @min(a, b),
        .end_utf16 = @max(a, b),
        .text_len_utf16 = utf8ToUtf16(text, text.len),
    };
}

/// Maps a UTF-16 set-selection action onto a published document or the
/// focused field's buffer (`paragraph` 0).
pub fn applyDocumentSelect(c: *Context, element_id: u64, range: TextRange) bool {
    if (range.paragraph == 0) {
        const focused = c.focused_text orelse return false;
        if (focused.id != element_id) return false;
        return document_mod.applySelect(
            c,
            element_id,
            0,
            utf16ToUtf8(focused.text, range.start),
            utf16ToUtf8(focused.text, range.end),
        );
    }
    const doc = document_mod.of(c, element_id) orelse return false;
    const p = document_mod.paragraph(doc, range.paragraph) orelse return false;
    return document_mod.applySelect(
        c,
        element_id,
        p.id,
        utf16ToUtf8(p.text, range.start),
        utf16ToUtf8(p.text, range.end),
    );
}

pub fn supports(element: ui_access.Element, action: Action) bool {
    if (!element.enabled) return false;
    return switch (action) {
        .increment, .decrement => element.adjustable,
        .set_selection, .copy, .cut => element.role == .text_field and !element.password,
        .paste, .select_all => element.role == .text_field,
        .activate => !element.adjustable and switch (element.role) {
            .button, .tab, .checkbox, .switch_toggle, .radio_button, .row, .option, .menu_button, .link, .text_field => true,
            else => false,
        },
    };
}

pub const ServiceTracker = struct {
    enabled: bool = false,
    window: u64 = 0,
    next_window: u64 = 0,

    pub fn ensureWindow(self: *ServiceTracker) u64 {
        if (self.window == 0) {
            self.next_window += 1;
            self.window = self.next_window;
        }
        return self.window;
    }

    pub fn setEnabled(self: *ServiceTracker, on: bool) ?u64 {
        if (self.enabled == on) return null;
        self.enabled = on;
        if (!on) {
            if (self.window == 0) return null;
            self.window = 0;
            return 0;
        }
        return self.ensureWindow();
    }

    pub fn clear(self: *ServiceTracker) bool {
        if (self.window == 0) return false;
        self.window = 0;
        return true;
    }

    pub fn accepts(self: *const ServiceTracker, req_window: u64) bool {
        return self.enabled and self.window != 0 and req_window == self.window;
    }
};

test "Android access UTF-8 and UTF-16 conversions handle emoji, CJK, and clamping" {
    const testing = std.testing;
    const text = "a日本😀b";
    try testing.expectEqual(@as(u32, 0), utf8ToUtf16(text, 0));
    try testing.expectEqual(@as(u32, 1), utf8ToUtf16(text, 1));
    try testing.expectEqual(@as(u32, 3), utf8ToUtf16(text, 7));
    try testing.expectEqual(@as(u32, 5), utf8ToUtf16(text, 11));
    try testing.expectEqual(@as(u32, 6), utf8ToUtf16(text, 99));

    try testing.expectEqual(@as(usize, 0), utf16ToUtf8(text, 0));
    try testing.expectEqual(@as(usize, 7), utf16ToUtf8(text, 3));
    // Mid-surrogate offset clamps cleanly to the emoji start byte.
    try testing.expectEqual(@as(usize, 7), utf16ToUtf8(text, 4));
    try testing.expectEqual(@as(usize, 11), utf16ToUtf8(text, 5));
    try testing.expectEqual(@as(usize, 12), utf16ToUtf8(text, 99));
}

test "Android access selection redacts passwords and supports editable text actions" {
    const testing = std.testing;
    try testing.expect(selectionFor(5, "secret", 0, 6, true) == null);
    const sel = selectionFor(5, "hi😀!", 6, 2, false).?;
    try testing.expectEqual(@as(u64, 5), sel.element);
    try testing.expectEqual(@as(u32, 2), sel.start_utf16);
    try testing.expectEqual(@as(u32, 4), sel.end_utf16);
    try testing.expectEqual(@as(u32, 5), sel.text_len_utf16);

    var field: ui_access.Element = .{ .id = 5, .role = .text_field, .label = "Notes", .rect = .{} };
    try testing.expect(supports(field, .activate));
    try testing.expect(supports(field, .{ .set_selection = .{ .start = 1, .end = 3 } }));
    try testing.expectEqual(@as(u64, 0), (Action{ .set_selection = .{ .start = 1, .end = 3 } }).set_selection.paragraph);
    try testing.expect(supports(field, .copy));
    try testing.expect(supports(field, .cut));
    try testing.expect(supports(field, .paste));
    try testing.expect(supports(field, .select_all));
    try testing.expect(!supports(field, .increment));

    field.password = true;
    try testing.expect(supports(field, .activate));
    try testing.expect(supports(field, .paste));
    try testing.expect(supports(field, .select_all));
    try testing.expect(!supports(field, .copy));
    try testing.expect(!supports(field, .cut));
    try testing.expect(!supports(field, .{ .set_selection = .{ .start = 0, .end = 1 } }));

    field.enabled = false;
    try testing.expect(!supports(field, .activate));
    try testing.expect(!supports(field, .paste));

    const slider: ui_access.Element = .{ .id = 9, .role = .slider, .label = "Zoom", .rect = .{}, .adjustable = true };
    try testing.expect(supports(slider, .increment));
    try testing.expect(supports(slider, .decrement));
    try testing.expect(!supports(slider, .activate));
    try testing.expect(!supports(slider, .copy));
}

test "Android access service tracker invalidates old window IDs across disable and re-enable" {
    const testing = std.testing;
    var tracker: ServiceTracker = .{};
    const w1 = tracker.setEnabled(true).?;
    try testing.expect(w1 != 0);
    try testing.expect(tracker.accepts(w1));
    try testing.expectEqual(@as(?u64, 0), tracker.setEnabled(false));
    try testing.expect(!tracker.accepts(w1));
    const w2 = tracker.setEnabled(true).?;
    try testing.expect(w2 > w1);
    try testing.expect(!tracker.accepts(w1));
    try testing.expect(tracker.accepts(w2));
}

test "Android access supports inline controls inside editable documents while keeping secure trees sealed" {
    const testing = std.testing;
    const ui = @import("../ui/ui.zig");
    const Document = struct {
        buf: ui.TextBuffer = .{},
        done: bool = false,
        secure: bool = false,

        fn deinit(self: *@This()) void {
            self.buf.deinit();
        }

        fn view(self: *@This(), c: *ui.Context) void {
            const editor = ui.div(c).column().p(10).gap(8).control();
            defer editor.end();
            ui.access.describe(c, editor.index, .{
                .role = .text_field,
                .label = "Draft",
                .value = if (self.secure) "" else self.buf.text(),
                .password = self.secure,
                .expose_controls = true,
            });
            ui.text(c, self.buf.text(), .{});
            _ = ui.checkbox(c, "Approve draft", &self.done);
        }
    };

    var doc: Document = .{};
    defer doc.deinit();
    _ = doc.buf.insert(0, "Ship v1");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&doc, Document.view), .{ .width = 320, .height = 240 });
    defer t.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var elements: std.ArrayList(ui_access.Element) = .empty;
    try ui_access.tree(&t.ctx, arena.allocator(), &elements);
    try testing.expectEqual(@as(usize, 2), elements.items.len);
    try testing.expectEqual(ui_access.Role.text_field, elements.items[0].role);
    try testing.expectEqual(ui_access.Role.checkbox, elements.items[1].role);
    try testing.expectEqualStrings("Approve draft", elements.items[1].label);
    try testing.expect(supports(elements.items[1], .activate));

    const sel = selectionFor(elements.items[0].id, doc.buf.text(), 0, 4, false).?;
    try testing.expectEqual(@as(u32, 4), sel.end_utf16);
    t.ctx.a11yPress(elements.items[1].id);
    t.frame();
    try testing.expect(doc.done);
    t.frame();
    try testing.expect(doc.done);

    doc.secure = true;
    t.frame();
    elements.clearRetainingCapacity();
    try ui_access.tree(&t.ctx, arena.allocator(), &elements);
    try testing.expectEqual(@as(usize, 1), elements.items.len);
    try testing.expect(selectionFor(elements.items[0].id, doc.buf.text(), 0, 4, elements.items[0].password) == null);
}
