//! Synchronous browser boundary. JS copies published data before returning.
const std = @import("std");
const web = @import("web.zig");
const ui = @import("../ui/ui.zig");

extern "nanoui_web" fn semantics_enabled() bool;
extern "nanoui_web" fn publish_semantics(bytes: [*]const u8, len: usize) void;

const Item = struct {
    id: u64,
    role: ui.access.Role,
    label: []const u8,
    rect: ui.Rect,
    selected: bool,
    progress_percent: ?u8,
    enabled: bool,
    header: bool,
    password: bool,
    /// An adjustable control's spoken value ("1:01 of 3:20") and whether it
    /// steps: the browser publishes it as a slider.
    value: []const u8,
    adjustable: bool,
    file_picker: ?@import("file_bridge.zig").Descriptor,
    /// A heading's level (0: assume 2) and the list or listbox it is in (0: none).
    level: u8,
    container: u64,
    /// A query field's listbox and its highlighted option (0: none).
    controls: u64,
    active_descendant: u64,
    /// An option's 1-based place among its listbox's options, and their count.
    position: u32,
    set_size: u32,
};
const Focus = struct {
    id: u64,
    rect: ui.Rect,
    selection: []const u8,
    password: bool,
};
var text_bytes: [64 * 1024]u8 = undefined;

pub fn publish(s: *web.Surface) void {
    if (!semantics_enabled()) return;
    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    ui.access.tree(&s.ctx, a, &tree) catch return;
    const items = a.alloc(Item, tree.items.len) catch return;
    var buttons = s.files.buttons.valueIterator();
    while (buttons.next()) |button| button.published = false;
    for (items, tree.items) |*item, el| item.* = .{
        .id = el.id,
        .role = el.role,
        .label = el.label,
        .rect = el.rect,
        .selected = el.selected,
        .progress_percent = el.progress_percent,
        .enabled = el.enabled,
        .header = el.header,
        .password = el.password,
        .value = el.value,
        .adjustable = el.adjustable,
        // A disabled bound button keeps its request; its node ignores clicks.
        .file_picker = if (el.role == .button) s.files.descriptor(el.id) else null,
        .level = el.level,
        .container = el.container,
        .controls = el.controls,
        .active_descendant = el.active_descendant,
        .position = el.position,
        .set_size = el.set_size,
    };
    s.files.discardStale(s.gpa);
    const focused: ?Focus = if (s.ctx.focused_text) |f| blk: {
        const lo = @min(f.text.len, @min(f.anchor, f.caret));
        const hi = @min(f.text.len, @max(f.anchor, f.caret));
        break :blk .{
            .id = f.id,
            .rect = f.caret_rect,
            .selection = if (s.ctx.focused_password) "" else f.text[lo..hi],
            .password = s.ctx.focused_password,
        };
    } else null;
    var out: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(.{
        .items = items,
        .focus = focused,
        .focused_id = s.ctx.focus,
        .announcement = s.ctx.access.announcement[0..s.ctx.access.announcement_len],
    }, .{ .emit_nonportable_numbers_as_strings = true }, &out.writer) catch return;
    s.ctx.access.announcement_len = 0;
    publish_semantics(out.written().ptr, out.written().len);
}

export fn nanoui_web_text_buffer() [*]u8 {
    return &text_bytes;
}

export fn nanoui_web_text(id: u64, len: usize, cut: bool) void {
    const s = web.active orelse return;
    const f = s.ctx.focused_text orelse return;
    if (s.ctx.focus != id or f.id != id or len > text_bytes.len) return;
    if (cut) {
        const lo = @min(f.anchor, f.caret);
        const hi = @max(f.anchor, f.caret);
        if (s.ctx.focused_password or hi > f.text.len or lo == hi or
            !std.mem.eql(u8, f.text[lo..hi], text_bytes[0..len])) return;
        s.text_op[0] = .{ .command = .cut };
    } else {
        const bytes = text_bytes[0..len];
        if (!std.unicode.utf8ValidateSlice(bytes) or len == 0) return;
        s.text_op[0] = .{ .insert = bytes };
    }
    s.ctx.input.ops = &s.text_op;
    s.ctx.input.ops_field = id;
    s.requestFrame();
}

/// What the browser's semantic DOM asks of an element: as `semantics.js`
/// numbers them.
const Action = enum(u32) { focus, activate, increment, decrement };

/// A screen reader, a click or the keyboard acted on element `id` in the
/// browser's semantic DOM: focus it, press it, or step an adjustable control
/// as iOS swipes and Android's increment and decrement do.
export fn nanoui_web_access(id: u64, action_number: u32) void {
    const s = web.active orelse return;
    const action = std.enums.fromInt(Action, action_number) orelse return;
    // Check the current frame because the action waits in the host input queue.
    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    ui.access.tree(&s.ctx, arena.allocator(), &tree) catch return;
    for (tree.items) |item| {
        if (item.id != id or !item.enabled) continue;
        if (!supports(item, action)) return;
        switch (action) {
            .focus => {
                s.ctx.focus = id;
                // Pointer gestures may focus the browser's hidden text editor.
                if (item.role != .text_field) s.ctx.focus_indicated = true;
            },
            .activate => s.ctx.a11yPress(id),
            .increment => s.ctx.a11yStep(id, 1),
            .decrement => s.ctx.a11yStep(id, -1),
        }
        s.requestFrame();
        return;
    }
}

/// Buttons and their kin take focus and presses, text fields focus only,
/// and adjustable controls step.
fn supports(item: ui.access.Element, action: Action) bool {
    return switch (action) {
        .increment, .decrement => item.adjustable,
        .focus, .activate => switch (item.role) {
            .text_field => action == .focus,
            .button, .tab, .checkbox, .switch_toggle, .radio_button, .row, .option, .menu_button, .link => true,
            else => false,
        },
    };
}
