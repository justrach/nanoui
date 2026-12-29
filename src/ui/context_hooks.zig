//! What a view asks of the window beyond drawing, on `Context`: the
//! focus given by the app, tooltips, drops from other apps, boxes
//! that move the window, and what VoiceOver sees of them.
const std = @import("std");
const types = @import("types.zig");
const input = @import("input.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;

pub const DragRequest = struct {
    text: []const u8,
    rect: types.Rect = .{},
};

/// Focuses the next box (a `textField` or `textArea` called right after),
/// selecting all of its text when `select_all` is true.
pub fn focusNext(c: *Context, select_all: bool) void {
    c.focus = c.peekId(null);
    c.focus_select_all = select_all;
}

pub fn focusCycle(c: *Context, reverse: bool) void {
    const ids = if (c.last_focusable_ids.items.len > 0) c.last_focusable_ids.items else c.focusable_ids.items;
    if (ids.len == 0) return;
    if (std.mem.indexOfScalar(u64, ids, c.focus)) |idx| {
        const next_idx = if (reverse) (if (idx == 0) ids.len - 1 else idx - 1) else (idx + 1) % ids.len;
        c.focus = ids[next_idx];
    } else {
        c.focus = if (reverse) ids[ids.len - 1] else ids[0];
    }
    c.focus_indicated = true;
    c.input.key = null;
    c.input.ops = &.{};
    c.focus_select_all = true;
    c.caret_moved_at = c.time;
    c.changed = true;
}

/// The id of the box with the keyboard, or 0.
pub fn focusedId(c: *const Context) u64 {
    return c.focus;
}

/// Gives the keyboard to the box with `id`, or to none with 0, as a click
/// would: the focus ring shows as it did (`focus_indicated` is left as it
/// is). A box not built this frame doesn't keep it. The key or text that
/// led to it is spent, as in `focusCycle`: the box doesn't take it too.
pub fn focusId(c: *Context, id: u64) void {
    if (c.focus == id) return;
    c.focus = id;
    c.input.key = null;
    c.input.chars = "";
    c.input.ops = &.{};
    c.focus_select_all = false;
    c.caret_moved_at = c.time;
    c.changed = true;
}

/// Whether the box with `id` was a Tab stop in the last frame: to give
/// the keyboard back to it, if it is still there.
pub fn wasFocusable(c: *const Context, id: u64) bool {
    return id != 0 and std.mem.indexOfScalar(u64, c.last_focusable_ids.items, id) != null;
}

pub fn startDrag(c: *Context, index: u32, text: []const u8) void {
    const id = c.node(index).id;
    const rect = c.rects.get(id) orelse types.Rect{ .x = c.input.mouse.x - 80, .y = c.input.mouse.y - 14, .w = 160, .h = 28 };
    c.drag_request = .{ .text = c.alloc().dupe(u8, text) catch text, .rect = rect };
}

/// The tooltip of box `index`, shown while the pointer rests on it or on a
/// box inside it. A box that takes no clicks (a marker icon) shows its own
/// over that of the clickable box it is drawn in, as AppKit's tooltip
/// rects do.
pub fn help(c: *Context, index: u32, s: []const u8) void {
    c.helps.put(c.gpa, c.node(index).id, c.alloc().dupe(u8, s) catch return) catch {};
}

/// The help of the smallest quiet box under the pointer inside the hot
/// box, else of the hot box, or of the nearest box it is in that has one.
pub fn hotHelp(c: *const Context) ?[]const u8 {
    if (c.rects.get(c.hot)) |hot| {
        var best: ?[]const u8 = null;
        var area = hot.w * hot.h;
        var it = c.helps.iterator();
        while (it.next()) |e| {
            const r = c.rects.get(e.key_ptr.*) orelse continue;
            if (e.key_ptr.* == c.hot or !r.contains(c.input.mouse) or r.w * r.h >= area) continue;
            if (r.x < hot.x or r.y < hot.y or r.x + r.w > hot.x + hot.w or r.y + r.h > hot.y + hot.h) continue;
            best = e.value_ptr.*;
            area = r.w * r.h;
        }
        if (best) |s| return s;
    }
    for (c.hot_path.items) |id| if (c.helps.get(id)) |s| return s;
    return null;
}

/// Box `index` takes drops (links, files, text): a drag over it is offered
/// a copy, and `dropAt` gives it what lands.
pub fn acceptDrop(c: *Context, index: u32) void {
    c.drop_targets.append(c.gpa, c.node(index).id) catch {};
}

/// Whether a box that takes drops was under `p` in the last frame.
pub fn acceptsDropAt(c: *const Context, p: types.Point) bool {
    for (c.drop_targets.items) |id| if (c.rects.get(id)) |r| if (r.contains(p)) return true;
    return false;
}

/// What was dropped on box `index` in this event, if anything was.
pub fn dropAt(c: *Context, index: u32) ?input.Drop {
    const d = c.input.drop orelse return null;
    const r = c.rects.get(c.node(index).id) orelse return null;
    if (!r.contains(d.point)) return null;
    c.changed = true;
    return d;
}

/// Whether this press moves the window: a single click on a box with
/// `window_drag` (a second one comes to it as a double click, except in a
/// title bar the app draws on Windows and GTK, where it zooms the window).
pub fn startsWindowDrag(c: *const Context) bool {
    if (c.input.click_count != 1 or c.hot_index >= c.nodes.items.len) return false;
    const n = c.nodes.items[c.hot_index];
    return n.id == c.hot and n.style.window_drag;
}

/// What a point of the view is to the window's frame (Windows'
/// WM_NCHITTEST asks): the caption where a press moves the window — a
/// `window_drag` box on top, or, under a hidden title bar
/// (`title_band`), the top `title_bar_height` where no box takes the
/// pointer, as macOS's surface treats it — the maximize button where the
/// view drew one (`Style.window_maximize`), else the view's own.
pub const FramePart = enum { client, caption, maximize };

pub fn framePartAt(c: *const Context, p: types.Point, title_band: bool) FramePart {
    var i = c.hits.items.len;
    while (i > 0) {
        i -= 1;
        const h = c.hits.items[i];
        if (h.scroll or !h.rect.contains(p)) continue;
        if (h.index < c.nodes.items.len and c.nodes.items[h.index].id == h.id) {
            const st = c.nodes.items[h.index].style;
            if (st.window_maximize) return .maximize;
            if (st.window_drag) return .caption;
        }
        return .client;
    }
    return if (title_band and p.y >= 0 and p.y < c.title_bar_height) .caption else .client;
}

/// Box `index` as VoiceOver sees it (a button, a field…).
pub fn addA11y(c: *Context, index: u32, role: ctx_mod.A11yRole, label: []const u8, value: []const u8, selected: bool, enabled: bool) void {
    c.a11y_items.append(c.gpa, .{
        .id = c.nodes.items[index].id,
        .node_index = index,
        .role = role,
        .label = if (label.len > 0) (c.alloc().dupe(u8, label) catch label) else "",
        .value = if (value.len > 0) (c.alloc().dupe(u8, value) catch value) else "",
        .selected = selected,
        .enabled = enabled,
    }) catch {};
}

/// Box `index` as an element VoiceOver increments and decrements (a
/// splitter, a slider): its `interact` then reports `a11y_step`.
pub fn adjustable(c: *Context, index: u32, opts: struct { role: ctx_mod.A11yRole = .slider, label: []const u8, value: []const u8 = "", enabled: bool = true }) void {
    const n = c.a11y_items.items.len;
    c.addA11y(index, opts.role, opts.label, opts.value, false, opts.enabled);
    if (c.a11y_items.items.len > n) c.a11y_items.items[n].adjustable = true;
}

/// VoiceOver incremented (`dir` +1) or decremented (−1) box `id`: the
/// next frame's `interact` of it reports the step.
pub fn a11yStep(c: *Context, id: u64, dir: i8) void {
    c.input.a11y_step = .{ .id = id, .dir = dir };
}

/// VoiceOver activated box `id`: the next frame's `interact` of it clicks.
pub fn a11yPress(c: *Context, id: u64) void {
    c.input.a11y_press = id;
}

/// An assistive client asked to scroll bytes `range` of box `id`'s text
/// into view at `edge`: the next frame's text area or multiline field with
/// that id scrolls its lines so.
pub fn a11yRevealText(c: *Context, id: u64, range: @import("text_services.zig").ByteRange, edge: @FieldType(input.TextReveal, "edge")) void {
    c.input.a11y_reveal = .{ .id = id, .range = range, .edge = edge };
}

pub fn addStageHole(c: *Context, r: types.Rect) void {
    if (c.stage_count < c.stage_rects.len) {
        c.stage_rects[c.stage_count] = r;
        c.stage_nodes[c.stage_count] = ctx_mod.none;
        c.stage_count += 1;
    }
}

pub fn addStageHoleNode(c: *Context, node_index: u32) void {
    if (c.stage_count < c.stage_rects.len) {
        c.stage_nodes[c.stage_count] = node_index;
        c.stage_rects[c.stage_count] = .{};
        c.stage_count += 1;
    }
}

pub fn hitAt(c: *const Context, p: types.Point) bool {
    var i = c.hits.items.len;
    while (i > 0) {
        i -= 1;
        const h = c.hits.items[i];
        if (!h.scroll and !h.scroll_x and h.rect.contains(p)) return true;
    }
    return false;
}

pub fn inStageHoleAt(c: *const Context, p: types.Point) bool {
    if (c.active != 0 or c.hitAt(p)) return false;
    for (c.stage_rects[0..c.stage_count]) |r| {
        if (r.contains(p)) return true;
    }
    return false;
}

pub fn addHit(c: *Context, id: u64, index: u32, rect: types.Rect, scroll: bool) void {
    c.next_hits.append(c.gpa, .{ .id = id, .index = index, .rect = rect, .scroll = scroll }) catch {};
}

pub fn warmMaps(c: *Context) void {
    c.nodes.ensureTotalCapacity(c.gpa, 4096) catch {};
    c.stack.ensureTotalCapacity(c.gpa, 128) catch {};
    c.rects.ensureTotalCapacity(c.gpa, 4096) catch {};
    c.prev_rects.ensureTotalCapacity(c.gpa, 4096) catch {};
    c.hits.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.next_hits.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.a11y_items.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.helps.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.motion.entries.ensureTotalCapacity(c.gpa, 4096) catch {};
    c.anims.ensureTotalCapacity(c.gpa, 512) catch {};
    c.scroll.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scroll_x.ensureTotalCapacity(c.gpa, 32) catch {};
    c.scroll_x_max.ensureTotalCapacity(c.gpa, 32) catch {};
    c.overscroll.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scrollbars.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scroll_max.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scroll_follow.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scroll_seen.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scroll_cap.ensureTotalCapacity(c.gpa, 64) catch {};
    c.scroll_moved.ensureTotalCapacity(c.gpa, 64) catch {};
    c.hot_path.ensureTotalCapacity(c.gpa, 64) catch {};
    c.focusable_ids.ensureTotalCapacity(c.gpa, 64) catch {};
    c.last_focusable_ids.ensureTotalCapacity(c.gpa, 64) catch {};
    c.drop_targets.ensureTotalCapacity(c.gpa, 64) catch {};
    c.selection.order.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.selection.next_order.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.selection.lines.ensureTotalCapacity(c.gpa, 1024) catch {};
    c.truncates.ensureTotalCapacity(c.gpa, 4096) catch {};
    _ = c.arena.allocator().alloc(u8, 64 * 1024) catch {};
}

pub fn forgetStale(c: *Context) void {
    var stale: [64]u64 = undefined;
    var n: usize = 0;
    var it = c.anims.iterator();
    while (it.next()) |e| {
        if (n == stale.len) break;
        if (c.frame - e.value_ptr.frame > 120) {
            stale[n] = e.key_ptr.*;
            n += 1;
        }
    }
    for (stale[0..n]) |k| _ = c.anims.remove(k);
    c.motion_store.forget(c.gpa, c.frame, 120);
    n = 0;
    var mit = c.memory.iterator();
    while (mit.next()) |e| {
        if (n == stale.len) break;
        if (c.frame - e.value_ptr.frame > 120) {
            stale[n] = e.key_ptr.*;
            n += 1;
        }
    }
    for (stale[0..n]) |k| _ = c.memory.remove(k);
}

/// `focusable`: Tab reaches the box, and while it has the focus Return or
/// Space clicks it. `Context.focus_ring` indicates visible focus.
/// `text` fields handle activation and focus decoration themselves.
pub const InteractOptions = struct { focusable: bool = false, text: bool = false };

pub fn interact(c: *Context, index: u32, opts: InteractOptions) ctx_mod.Interaction {
    if (@import("../rt.zig").enabled) {
        const Ext = struct {
            extern fn nanoui_rt_ctx_interact(c: *Context, index: u32, opts_ptr: *const InteractOptions, out: *ctx_mod.Interaction) callconv(.c) void;
        };
        var out: ctx_mod.Interaction = undefined;
        Ext.nanoui_rt_ctx_interact(c, index, &opts, &out);
        return out;
    }
    return interactImpl(c, index, opts);
}

pub fn interactImpl(c: *Context, index: u32, opts: InteractOptions) ctx_mod.Interaction {
    const n = c.node(index);
    n.interactive = true;
    if (opts.text) n.text_input = true;
    const id = n.id;
    if (opts.focusable) c.focusable_ids.append(c.gpa, id) catch {};
    const key_press = opts.focusable and !opts.text and c.focus == id and keyActivate(c);
    const rect = c.rects.get(id);
    const top = c.hot == id;
    const hovered = top or std.mem.indexOfScalar(u64, c.hot_path.items, id) != null;
    // Control-click asks for a context menu, as the Mac has it. Elsewhere
    // Ctrl+left is a plain click with Ctrl held (how lists are
    // multi-selected on Windows and Linux), so it stays a left click there.
    const ctrl_secondary = @import("keys.zig").mac;
    const right_press = top and c.input.pressed and (c.input.button == .right or (ctrl_secondary and c.input.button == .left and c.input.ctrl));
    const left_press = top and c.input.pressed and c.input.button == .left and !(ctrl_secondary and c.input.ctrl);
    if (top and c.input.pressed) {
        c.active = id;
        if (opts.focusable and c.input.button != .right and !c.input.secondary) c.focus = id else if (left_press) c.focus = 0;
    }
    const released = c.input.released and c.active == id and top and !c.selection.moved;
    // VoiceOver's activation: a click on this box, not on what is under the pointer.
    const a11y_press = id != 0 and c.input.a11y_press == id;
    const focus_visible = opts.focusable and c.focus == id and c.focus_indicated;
    if (focus_visible and !opts.text) if (c.focus_ring) |ring| {
        n.style.border = ring.color;
        n.style.border_width = ring.width;
    };
    const pointer_click = released and c.input.button == .left and !(ctrl_secondary and c.input.ctrl);
    const clicked = pointer_click or a11y_press or key_press;
    if (top and c.hand_cursor) c.cursor_hand = true;
    return .{
        .id = id,
        .rect = rect,
        .hovered = hovered,
        .pressed = c.active == id and c.input.down and c.input.button == .left and !(ctrl_secondary and c.input.ctrl),
        .clicked = clicked,
        .double_clicked = pointer_click and c.input.click_count >= 2,
        .right_pressed = right_press,
        .right_clicked = right_press,
        .middle_clicked = released and c.input.button == .middle,
        .secondary_clicked = hovered and c.input.secondary,
        .focused = c.focus == id,
        .focus_visible = focus_visible,
        .a11y_step = if (c.input.a11y_step) |s| (if (s.id == id) s.dir else 0) else 0,
    };
}

/// Return or Space, without ⌘ ⌃ ⌥, as a key, typed text or the shortcut
/// offered first: taken, it goes no further.
fn keyActivate(c: *Context) bool {
    if (c.input.shortcut) |s| if (!s.cmd and !s.ctrl and !s.alt and (s.key == ctx_mod.Shortcut.enter or s.key == ' ')) {
        takeShortcut(c);
        return true;
    };
    if (c.input.cmd or c.input.ctrl or c.input.alt) return false;
    if (c.input.key == .enter or std.mem.eql(u8, c.input.chars, " ")) {
        c.input.key = null;
        c.input.chars = "";
        c.changed = true;
        return true;
    }
    return false;
}

pub fn shortcut(c: *Context, want_in: ctx_mod.Shortcut) bool {
    const want = want_in.native();
    const s = (c.input.shortcut orelse return false).native();
    if ((s.key != want.key and (s.digit == 0 or s.digit != want.key)) or s.cmd != want.cmd or s.ctrl != want.ctrl or s.alt != want.alt or s.shift != want.shift) return false;
    takeShortcut(c);
    return true;
}

/// The combination offered is taken, and goes no further. Nor does its key,
/// which the web sends in the same frame: a field that the shortcut gives
/// the focus must not read it.
fn takeShortcut(c: *Context) void {
    c.input.shortcut = null;
    c.input.key = null;
    c.input.chars = "";
    c.shortcut_taken = true;
    c.changed = true;
}

pub fn state(c: *Context, comptime T: type, key: []const u8) *T {
    comptime std.debug.assert(@sizeOf(T) <= 48 and @alignOf(T) <= 16);
    var h = std.hash.Wyhash.init(c.peekId(null));
    h.update("state:");
    h.update(key);
    const gop = c.memory.getOrPut(c.gpa, h.final()) catch {
        const S = struct {
            var spare: T = .{};
        };
        S.spare = .{};
        return &S.spare;
    };
    if (!gop.found_existing) {
        gop.value_ptr.* = .{ .bytes = undefined, .frame = c.frame };
        @as(*T, @ptrCast(&gop.value_ptr.bytes)).* = .{};
    }
    gop.value_ptr.frame = c.frame;
    return @ptrCast(&gop.value_ptr.bytes);
}

pub fn animate(c: *Context, id: u64, salt: u32, target: f32, speed: f32) f32 {
    if (@import("../rt.zig").enabled) {
        const Ext = struct {
            extern fn nanoui_rt_ctx_animate(c: *Context, id: u64, salt: u32, target: f32, speed: f32) callconv(.c) f32;
        };
        return Ext.nanoui_rt_ctx_animate(c, id, salt, target, speed);
    }
    return animateImpl(c, id, salt, target, speed);
}

pub fn animateImpl(c: *Context, id: u64, salt: u32, target: f32, speed: f32) f32 {
    var h = std.hash.Wyhash.init(id);
    h.update(std.mem.asBytes(&salt));
    const key = h.final();
    const gop = c.anims.getOrPut(c.gpa, key) catch return target;
    // Under Reduce Motion the value is its target at once, kept so a
    // later frame starts there.
    if (!gop.found_existing or c.reduced_motion or c.reduce_motion) {
        gop.value_ptr.* = .{ .value = target, .frame = c.frame };
        return target;
    }
    const a = gop.value_ptr;
    a.frame = c.frame;
    const k = 1 - @exp(-speed * @min(c.dt, 0.1));
    a.value += (target - a.value) * k;
    if (@abs(target - a.value) < 0.002) a.value = target else c.animating = true;
    return a.value;
}

/// The id the next child of the open box will get.
pub fn peekId(c: *Context, key: ?[]const u8) u64 {
    const saved = c.next_key;
    const saved_int = c.next_key_int;
    defer {
        c.next_key = saved;
        c.next_key_int = saved_int;
    }
    return c.childId(key);
}

/// Asks the window to close once this frame is done, which is the only safe
/// time to: closing during it frees the Context the view is building in.
pub fn requestClose(c: *Context) void {
    c.close_request = true;
    c.changed = true;
}

/// Starts building a frame: the root fills the window.
pub fn begin(c: *Context) void {
    c.noteModality();
    c.tooltip = .{};
    c.input.beginKeys();
    if (c.frame == 0 and c.nodes.capacity == 0) warmMaps(c);
    // Tab moves the focus on, unless a text field has it (it takes Tab).
    if (c.input.key == .tab and (c.focus == 0 or !c.focus_is_text) and c.last_focusable_ids.items.len > 0) {
        focusCycle(c, c.input.shift);
        c.input.key = null;
    }
    // Assistive activation targets a control from the previous tree.
    // Set focus before any control reads it or draws its indicator.
    if (c.input.a11y_press != 0 and
        std.mem.indexOfScalar(u64, c.last_focusable_ids.items, c.input.a11y_press) != null)
        c.focus = c.input.a11y_press;
    @import("scroll.zig").updateScrollbarDrag(c);
    _ = c.arena.reset(.retain_capacity);
    c.textures.clearRetainingCapacity();
    c.gradients.clearRetainingCapacity();
    c.nodes.clearRetainingCapacity();
    c.stack.clearRetainingCapacity();
    c.next_hits.clearRetainingCapacity();
    c.a11y_items.clearRetainingCapacity();
    c.access.documents = &.{};
    c.focusable_ids.clearRetainingCapacity();
    c.stage_count = 0;
    c.cursor_hand = false;
    c.cursor_text = false;
    c.cursor = null;
    c.traffic_lights = null;
    c.title_bar_insets = .{};
    c.focused_text = null;
    @import("undo_offer.zig").beginFrame(c);
    c.focused_multiline = false;
    c.focused_password = false;
    c.wants_wheel = false;
    c.wants_moves = false;
    c.retain.virtual_list = false;
    c.scroll_cap.clearRetainingCapacity();
    c.helps.clearRetainingCapacity();
    c.drop_targets.clearRetainingCapacity();
    c.building = true;
    c.nodes.append(c.gpa, .{
        .id = 0x9e3779b97f4a7c15,
        .style = .{ .width = .{ .px = c.size.w }, .height = .{ .px = c.size.h } },
    }) catch @panic("OOM");
    c.stack.append(c.gpa, 0) catch @panic("OOM");
}

/// A frame whose interactions changed state is built again, the input's
/// edges spent. `close_request` is not an edge: a one-shot ask survives.
pub fn rebuild(c: *Context) void {
    c.input.clearEdges();
    c.undo_op = .none;
    c.paste_op = false;
    c.changed = false;
    begin(c);
}

pub fn finish(c: *Context) void {
    c.building = false;
    @import("undo_offer.zig").finishFrame(c);
    if (c.focused_text) |f| c.focused_password = @import("text_services.zig").isPassword(f, c.focused_password);
    @import("access_document.zig").seal(c);
    if (c.focus != 0 and std.mem.indexOfScalar(u64, c.focusable_ids.items, c.focus) == null) c.focus = 0;
    c.focus_is_text = c.focus != 0 and c.focused_text != null;
    std.mem.swap(std.ArrayList(u64), &c.last_focusable_ids, &c.focusable_ids);
    if (c.right_press) {
        c.input.down = false;
        c.right_press = false;
    }
    c.input.clearEdges();
    c.undo_op = .none;
    c.paste_op = false;
    c.changed = false;
    if (!c.input.down) c.active = 0;
    c.focus_select_all = false;
    c.frame += 1;
    // Forget animations of widgets gone for a while.
    if (c.frame % 120 == 0) forgetStale(c);
    c.motion.prune(c.frame);
    if (@hasField(@TypeOf(c.text.images), "wants_frame") and c.text.images.wants_frame) animationFrame(c);
}

/// Asks for another frame as soon as the display can show it: for views that
/// animate from `time` every frame.
pub noinline fn animationFrame(c: *Context) void {
    if (c.wake_trace) |trace| trace.note(@returnAddress(), .animation, 0);
    c.animating = true;
}

/// Was meant to let the next frame slide a clip (a sidebar seam) over the
/// last scene, but nothing ever read what it recorded: the next frame is
/// built again, as after `animationFrame`. Kept for apps that call it.
pub fn clipShift(c: *Context, slot: f32, dx: f32) void {
    _ = slot;
    _ = dx;
    animationFrame(c);
}

/// From any thread (a decoder's, a worker's): a frame is wanted, drawn at the
/// display's next refresh. Lock-free; many asks before it runs are one frame.
/// Not after the window has closed.
pub fn requestFrameFromAnyThread(c: *const Context) void {
    if (c.waker) |w| w.wake(w.ctx);
}

/// Asks for another frame within `seconds`: for what changes now and then (a
/// spinner's step, a clock's second), without drawing every refresh between.
pub noinline fn frameIn(c: *Context, seconds: f32) void {
    if (c.wake_trace) |trace| trace.note(@returnAddress(), .timer, seconds);
    c.frame_in = if (c.frame_in) |f| @min(f, seconds) else seconds;
}
