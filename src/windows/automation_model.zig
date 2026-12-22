//! Platform-free UI Automation tree, control-type, pattern, value, range,
//! and UTF-16 text-range logic shared by `automation.zig` and portable tests.
const std = @import("std");
const access = @import("../ui/access.zig");

pub const PatternId = struct {
    pub const invoke: i32 = 10000;
    pub const selection: i32 = 10001;
    pub const value: i32 = 10002;
    pub const range_value: i32 = 10003;
    pub const selection_item: i32 = 10010;
    pub const text: i32 = 10014;
    pub const toggle: i32 = 10015;
    /// ITextProvider2: the text pattern with the caret's range.
    pub const text2: i32 = 10024;
};

pub const ControlType = struct {
    pub const button: i32 = 50000;
    pub const checkbox: i32 = 50002;
    pub const edit: i32 = 50004;
    pub const hyperlink: i32 = 50005;
    pub const image: i32 = 50006;
    pub const list_item: i32 = 50007;
    pub const list: i32 = 50008;
    pub const progress_bar: i32 = 50012;
    pub const radio_button: i32 = 50013;
    pub const slider: i32 = 50015;
    pub const tab_item: i32 = 50019;
    pub const text: i32 = 50020;
    pub const group: i32 = 50026;
    pub const thumb: i32 = 50027;
};

pub const PropertyId = struct {
    pub const control_type: i32 = 30003;
    pub const name: i32 = 30005;
    pub const has_keyboard_focus: i32 = 30008;
    pub const is_keyboard_focusable: i32 = 30009;
    pub const is_enabled: i32 = 30010;
    pub const help_text: i32 = 30013;
    pub const is_control_element: i32 = 30016;
    pub const is_content_element: i32 = 30017;
    pub const is_password: i32 = 30019;
    pub const is_invoke_available: i32 = 30031;
    pub const is_range_value_available: i32 = 30033;
    pub const is_selection_item_available: i32 = 30036;
    pub const is_selection_available: i32 = 30037;
    pub const is_text_available: i32 = 30040;
    pub const is_toggle_available: i32 = 30041;
    pub const is_value_available: i32 = 30043;
    pub const value_value: i32 = 30045;
    pub const value_is_read_only: i32 = 30046;
    pub const is_text_pattern2_available: i32 = 30119;
    pub const position_in_set: i32 = 30152;
    pub const size_of_set: i32 = 30153;
};

/// Text attribute ids (`UIA_*AttributeId`) a text range answers.
pub const TextAttributeId = struct {
    pub const font_name: i32 = 40005;
    pub const font_size: i32 = 40006;
    pub const font_weight: i32 = 40007;
    pub const foreground_color: i32 = 40008;
    pub const is_italic: i32 = 40014;
    pub const is_read_only: i32 = 40015;
    pub const caret_position: i32 = 40038;
    pub const caret_bidi_mode: i32 = 40039;
    pub const annotation_types: i32 = 40031;
};

/// AnnotationType_SpellingError: what UIA_AnnotationTypesAttributeId lists
/// over misspelled text.
pub const annotation_spelling_error: i32 = 60001;

/// A caret's place on its line as UIA's CaretPosition attribute takes it.
pub fn caretPosition(p: @import("../ui/access_range.zig").CaretPosition) i32 {
    return switch (p) {
        .unknown => 0,
        .end_of_line => 1,
        .beginning_of_line => 2,
    };
}

/// A color as UIA's ForegroundColor takes it: a COLORREF, 0x00BBGGRR.
pub fn colorRef(c: @import("../ui/types.zig").Color) i32 {
    const byte = struct {
        fn f(v: f32) i32 {
            return @intFromFloat(@round(@min(1, @max(0, v)) * 255));
        }
    }.f;
    return byte(c.r) | byte(c.g) << 8 | byte(c.b) << 16;
}

/// A size in view points (on Windows 1/96 inch, a device-independent
/// pixel) as UIA's FontSize takes it: typographic points, 1/72 inch.
pub fn fontPoints(size: f32) f64 {
    return @as(f64, size) * 72 / 96;
}

pub const EventId = struct {
    pub const focus_changed: i32 = 20005;
    pub const invoke_invoked: i32 = 20009;
    pub const selection_item_selected: i32 = 20012;
    pub const text_selection_changed: i32 = 20014;
    pub const text_changed: i32 = 20015;
};

/// UiaRaiseNotificationEvent's NotificationKind and NotificationProcessing
/// (uiautomationcoreapi.h): an announcement is a finished action, and a newer
/// one replaces an older one not yet spoken.
pub const Notification = struct {
    pub const action_completed: i32 = 2;
    pub const most_recent: i32 = 3;
};

pub const NavigateDirection = enum(i32) {
    parent = 0,
    next_sibling = 1,
    previous_sibling = 2,
    first_child = 3,
    last_child = 4,

    pub fn fromInt(raw: i32) ?NavigateDirection {
        return switch (raw) {
            0 => .parent,
            1 => .next_sibling,
            2 => .previous_sibling,
            3 => .first_child,
            4 => .last_child,
            else => null,
        };
    }
};

pub const ToggleState = enum(i32) {
    off = 0,
    on = 1,
    indeterminate = 2,
};

pub const TextUnit = enum(i32) {
    character = 0,
    format = 1,
    word = 2,
    line = 3,
    paragraph = 4,
    page = 5,
    document = 6,

    pub fn fromInt(raw: i32) TextUnit {
        return switch (raw) {
            0 => .character,
            1 => .format,
            2 => .word,
            3 => .line,
            4 => .paragraph,
            5 => .page,
            6 => .document,
            else => .character,
        };
    }
};

pub const Endpoint = enum(i32) {
    start = 0,
    end = 1,
};

pub const RangeValue = struct {
    value: f64 = 0,
    min: f64 = 0,
    max: f64 = 100,
    small_change: f64 = 1,
    large_change: f64 = 10,
};

pub fn includeRole(role: access.Role, label: []const u8) bool {
    return switch (role) {
        .group, .popover => label.len > 0,
        else => true,
    };
}

pub fn controlType(role: access.Role) i32 {
    return switch (role) {
        .button, .menu_button => ControlType.button,
        .checkbox, .switch_toggle => ControlType.checkbox,
        .text_field => ControlType.edit,
        .link => ControlType.hyperlink,
        .image => ControlType.image,
        .row, .option => ControlType.list_item,
        .list, .listbox => ControlType.list,
        .progress_indicator => ControlType.progress_bar,
        .radio_button => ControlType.radio_button,
        .slider => ControlType.slider,
        .tab => ControlType.tab_item,
        .static_text => ControlType.text,
        .splitter => ControlType.thumb,
        .group, .popover => ControlType.group,
    };
}

pub fn isContentElement(role: access.Role) bool {
    return switch (role) {
        .group, .popover, .splitter => false,
        else => true,
    };
}

pub fn supportsInvoke(role: access.Role) bool {
    return switch (role) {
        .button, .menu_button, .link, .row => true,
        else => false,
    };
}

pub fn supportsToggle(role: access.Role) bool {
    return role == .checkbox or role == .switch_toggle;
}

pub fn supportsValue(e: access.Element) bool {
    return switch (e.role) {
        .text_field => true,
        .progress_indicator, .slider => true,
        else => false,
    };
}

pub fn supportsRangeValue(e: access.Element) bool {
    if (e.role == .progress_indicator) return e.progress_percent != null;
    return e.role == .slider or e.adjustable;
}

pub fn supportsSelection(role: access.Role) bool {
    return role == .listbox or role == .list;
}

pub fn supportsSelectionItem(role: access.Role) bool {
    return switch (role) {
        .option, .tab, .radio_button => true,
        else => false,
    };
}

pub fn supportsText(role: access.Role) bool {
    return role == .text_field;
}

pub fn supportsPattern(e: access.Element, pattern_id: i32) bool {
    return switch (pattern_id) {
        PatternId.invoke => supportsInvoke(e.role),
        PatternId.toggle => supportsToggle(e.role),
        PatternId.value => supportsValue(e),
        PatternId.range_value => supportsRangeValue(e),
        PatternId.selection => supportsSelection(e.role),
        PatternId.selection_item => supportsSelectionItem(e.role),
        PatternId.text, PatternId.text2 => supportsText(e.role),
        else => false,
    };
}

pub fn valueText(e: access.Element) []const u8 {
    if (e.password) return "";
    return e.value;
}

pub fn isValueReadOnly(e: access.Element) bool {
    return e.role != .text_field or !e.enabled;
}

pub fn parseRangeValue(e: access.Element) RangeValue {
    if (e.role == .progress_indicator) {
        const pct: f64 = if (e.progress_percent) |p| @floatFromInt(p) else 0;
        return .{ .value = pct, .min = 0, .max = 100, .small_change = 1, .large_change = 10 };
    }
    const raw = std.mem.trim(u8, e.value, " \t\n\r");
    if (std.mem.endsWith(u8, raw, "%")) {
        const num = std.fmt.parseFloat(f64, raw[0 .. raw.len - 1]) catch 0;
        return .{ .value = std.math.clamp(num, 0, 100), .min = 0, .max = 100, .small_change = 10, .large_change = 25 };
    }
    const num = std.fmt.parseFloat(f64, raw) catch 0;
    return .{ .value = num, .min = 0, .max = @max(100, num), .small_change = 1, .large_change = 10 };
}

pub fn parentId(elements: []const access.Element, id: u64) ?u64 {
    for (elements) |e| if (e.id == id) {
        if (e.container != 0) for (elements) |c| if (c.id == e.container) return c.id;
        return 0;
    };
    return null;
}

pub fn firstChild(elements: []const access.Element, parent: u64) ?u64 {
    for (elements) |e| if (containerOf(elements, e) == parent) return e.id;
    return null;
}

pub fn lastChild(elements: []const access.Element, parent: u64) ?u64 {
    var i = elements.len;
    while (i > 0) {
        i -= 1;
        if (containerOf(elements, elements[i]) == parent) return elements[i].id;
    }
    return null;
}

pub fn nextSibling(elements: []const access.Element, id: u64) ?u64 {
    const p = parentId(elements, id) orelse return null;
    var found = false;
    for (elements) |e| {
        if (e.id == id) {
            found = true;
            continue;
        }
        if (found and containerOf(elements, e) == p) return e.id;
    }
    return null;
}

pub fn prevSibling(elements: []const access.Element, id: u64) ?u64 {
    const p = parentId(elements, id) orelse return null;
    var prev: ?u64 = null;
    for (elements) |e| {
        if (e.id == id) return prev;
        if (containerOf(elements, e) == p) prev = e.id;
    }
    return null;
}

fn containerOf(elements: []const access.Element, e: access.Element) u64 {
    if (e.container != 0) for (elements) |c| if (c.id == e.container) return c.id;
    return 0;
}

pub fn utf16Len(utf8: []const u8) usize {
    return utf8ToUtf16(utf8, utf8.len);
}

pub fn utf8ToUtf16(utf8: []const u8, byte_offset: usize) usize {
    const limit = @min(byte_offset, utf8.len);
    var i: usize = 0;
    var units: usize = 0;
    while (i < limit) {
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            i += 1;
            units += 1;
            continue;
        };
        if (i + len > limit) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + len]) catch {
            i += 1;
            units += 1;
            continue;
        };
        units += if (cp >= 0x10000) 2 else 1;
        i += len;
    }
    return units;
}

pub fn utf16ToUtf8(utf8: []const u8, utf16_offset: usize) usize {
    var i: usize = 0;
    var units: usize = 0;
    while (i < utf8.len and units < utf16_offset) {
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            i += 1;
            units += 1;
            continue;
        };
        if (i + len > utf8.len) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + len]) catch {
            i += 1;
            units += 1;
            continue;
        };
        const w: usize = if (cp >= 0x10000) 2 else 1;
        if (units + w > utf16_offset) break;
        units += w;
        i += len;
    }
    return i;
}

pub fn sliceUtf16(utf8: []const u8, start_u16: usize, end_u16: usize, max_units: ?usize) []const u8 {
    const len_u16 = utf16Len(utf8);
    const s = @min(start_u16, len_u16);
    var e = @min(@max(s, end_u16), len_u16);
    if (max_units) |cap| e = @min(e, s + cap);
    const b0 = utf16ToUtf8(utf8, s);
    const b1 = utf16ToUtf8(utf8, e);
    return utf8[b0..b1];
}

pub fn stepByUnit(len_u16: usize, pos: usize, unit: TextUnit, delta: i32) struct { pos: usize, moved: i32 } {
    return switch (unit) {
        .document => blk: {
            if (delta > 0 and pos < len_u16) break :blk .{ .pos = len_u16, .moved = 1 };
            if (delta < 0 and pos > 0) break :blk .{ .pos = 0, .moved = -1 };
            break :blk .{ .pos = pos, .moved = 0 };
        },
        else => blk: {
            if (delta >= 0) {
                const avail: usize = len_u16 - @min(pos, len_u16);
                const step: usize = @min(avail, @as(usize, @intCast(delta)));
                break :blk .{ .pos = @min(pos, len_u16) + step, .moved = @intCast(step) };
            }
            const back: usize = @min(@min(pos, len_u16), @as(usize, @intCast(-delta)));
            break :blk .{ .pos = @min(pos, len_u16) - back, .moved = -@as(i32, @intCast(back)) };
        },
    };
}

const testing = std.testing;

test "UIA model maps full control set, patterns, password redaction, and hierarchy" {
    const tree = [_]access.Element{
        .{ .id = 10, .role = .text_field, .label = "Query", .value = "hi😀", .rect = .{} },
        .{ .id = 11, .role = .text_field, .label = "Secret", .value = "topsecret", .password = true, .rect = .{} },
        .{ .id = 12, .role = .checkbox, .label = "Agree", .selected = true, .rect = .{} },
        .{ .id = 13, .role = .slider, .label = "Volume", .value = "70%", .adjustable = true, .rect = .{} },
        .{ .id = 14, .role = .listbox, .label = "Choices", .rect = .{} },
        .{ .id = 15, .role = .option, .label = "First", .container = 14, .position = 1, .set_size = 2, .rect = .{} },
        .{ .id = 16, .role = .option, .label = "Second", .container = 14, .selected = true, .position = 2, .set_size = 2, .rect = .{} },
    };

    try testing.expectEqual(ControlType.edit, controlType(tree[0].role));
    try testing.expect(supportsPattern(tree[0], PatternId.text));
    try testing.expect(supportsPattern(tree[0], PatternId.value));
    try testing.expectEqualStrings("hi😀", valueText(tree[0]));

    try testing.expectEqualStrings("", valueText(tree[1]));
    try testing.expect(!isValueReadOnly(tree[1]));

    try testing.expectEqual(ControlType.checkbox, controlType(tree[2].role));
    try testing.expect(supportsPattern(tree[2], PatternId.toggle));

    try testing.expectEqual(ControlType.slider, controlType(tree[3].role));
    try testing.expect(supportsPattern(tree[3], PatternId.range_value));
    try testing.expectApproxEqAbs(@as(f64, 70), parseRangeValue(tree[3]).value, 0.01);

    // Root children stop at 14; 15 and 16 are nested under 14.
    try testing.expectEqual(@as(?u64, 10), firstChild(&tree, 0));
    try testing.expectEqual(@as(?u64, 14), lastChild(&tree, 0));
    try testing.expectEqual(@as(?u64, 15), firstChild(&tree, 14));
    try testing.expectEqual(@as(?u64, 16), lastChild(&tree, 14));
    try testing.expectEqual(@as(?u64, null), nextSibling(&tree, 14));
    try testing.expectEqual(@as(?u64, 14), parentId(&tree, 15));
    try testing.expectEqual(@as(?u64, 16), nextSibling(&tree, 15));
    try testing.expectEqual(@as(?u64, 15), prevSibling(&tree, 16));
    try testing.expectEqual(@as(?u64, 0), parentId(&tree, 14));

    // UTF-16 slicing respects surrogate pairs.
    try testing.expectEqual(@as(usize, 4), utf16Len(tree[0].value));
    try testing.expectEqualStrings("hi", sliceUtf16(tree[0].value, 0, 2, null));
    try testing.expectEqualStrings("😀", sliceUtf16(tree[0].value, 2, 4, null));
}

test "UIA text attributes give a color as a COLORREF and a size in typographic points" {
    const types = @import("../ui/types.zig");
    try testing.expectEqual(@as(i32, 0x0011_22cc), colorRef(types.Color.hex(0xcc2211)));
    try testing.expectEqual(@as(i32, 0x00ff_ffff), colorRef(.{ .r = 2, .g = 1, .b = 1.5, .a = 0.5 }));
    try testing.expectEqual(@as(i32, 0), colorRef(.{ .r = -1 }));
    try testing.expectEqual(@as(i32, 40006), TextAttributeId.font_size);
    // nanoui's default 14 points are Windows' 10.5 (Segoe UI's 9 are 12).
    try testing.expectEqual(@as(f64, 10.5), fontPoints(14));
    try testing.expectEqual(@as(f64, 9), fontPoints(12));
}

test "UIA text pattern 2 goes with the text pattern and caret positions take UIA's values" {
    const field: access.Element = .{ .id = 1, .role = .text_field, .label = "Query", .rect = .{} };
    const button: access.Element = .{ .id = 2, .role = .button, .label = "Go", .rect = .{} };
    try testing.expect(supportsPattern(field, PatternId.text2));
    try testing.expect(!supportsPattern(button, PatternId.text2));
    // CaretPosition_Unknown, _EndOfLine, _BeginningOfLine.
    try testing.expectEqual(@as(i32, 0), caretPosition(.unknown));
    try testing.expectEqual(@as(i32, 1), caretPosition(.end_of_line));
    try testing.expectEqual(@as(i32, 2), caretPosition(.beginning_of_line));
}
