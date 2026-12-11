//! Long-press word selection, selection-handle dragging, and carried-selection
//! drags on Android (`touch.zig`).
const types = @import("../ui/types.zig");
const handles = @import("../ui/handles.zig");
const scroll_x = @import("../ui/scroll_x.zig");
const haptics = @import("../basics/haptics.zig");
const edit_menu = @import("edit_menu.zig");
const Surface = @import("surface.zig").Surface;

/// On a frame at or after the one-shot hold deadline, carry or select under the finger.
pub fn hold(s: *Surface, now: f64) void {
    const st = &s.touch;
    const until = st.hold_until orelse return;
    if (until > now) {
        s.app.wantFrameIn(@floatCast(until - now));
        return;
    }
    st.hold_until = null;
    if (s.edit_menu.tap.on_selection and carry(s)) return;
    const c = &s.ctx;
    c.input.mouse = if (st.deferred) st.start else st.last;
    c.updateHot();
    if (st.deferred) {
        st.deferred = false;
        if (!scroll_x.wheelOnTop(c, st.start) or !scroll_x.sameWheeler(c, st.start, st.wheel_owner)) return;
        c.pointerDown();
    } else if ((!c.input.down and !s.edit_menu.tap.on_selection) or !handles.overText(c)) return;
    @import("keys.zig").cancelComposition(s);
    st.held = true;
    st.taps = 0;
    handles.holdPress(c);
    c.selection.moved = true;
}

/// A finger held still on the focused text's selection: one press there,
/// followed until the finger lets go, so the text can move what it selects.
fn carry(s: *Surface) bool {
    const st = &s.touch;
    const c = &s.ctx;
    const f = c.focused_text orelse return false;
    if (!f.carry_selection or f.ends == null) return false;
    c.input.mouse = st.last;
    c.updateHot();
    if (!handles.overText(c)) return false;
    edit_menu.cancelled(s);
    @import("keys.zig").cancelComposition(s);
    st.carry = true;
    c.input.click_count = 1;
    c.pointerDown();
    haptics.selection();
    return true;
}

/// A finger landed (`edit_menu.landed` has put the pointer there): takes it
/// if it's on a handle, and not on a button within the handle's reach.
pub fn takeHandle(s: *Surface, p: types.Point) bool {
    const c = &s.ctx;
    if (!handles.takeable(c)) return false;
    const e = handles.ends(c) orelse return false;
    const drag = handles.Drag.begin(e, p) orelse return false;
    const grip = drag.position(p);
    @import("keys.zig").cancelComposition(s);
    s.touch.handle_drag = drag;
    c.selection.moved = true;
    if (c.focused_text) |f| if (f.ends != null) {
        const ops = [_]@import("../ui/input.zig").TextOp{drag.range(f)};
        c.input.ops = &ops;
        s.frame();
        if (s.dead) return true;
        c.input.ops = &.{};
        if (c.focused_text == null or c.focused_text.?.id != f.id) {
            s.touch.handle_drag = null;
            s.touch.stopper = true;
            return true;
        }
        c.input.mouse = grip;
        c.updateHot();
        const shift = c.input.shift;
        c.input.shift = true;
        c.input.click_count = 1;
        c.pointerDown();
        s.frame();
        if (!s.dead) c.input.shift = shift;
        return true;
    };
    const sel = &c.selection;
    const ordered = sel.ordered() orelse return true;
    sel.anchor = if (drag.which == .start) ordered[1] else ordered[0];
    sel.focus = if (drag.which == .start) ordered[0] else ordered[1];
    sel.dragging = true;
    c.input.down = true;
    c.input.mouse = grip;
    s.frame();
    return true;
}
