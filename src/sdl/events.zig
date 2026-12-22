//! SDL's events for a surface: the window, the pointer (a mouse, or a
//! remote that points), the wheel, keys and typed text. Each one that
//! changes what the view shows runs a frame, as the other hosts do.
const std = @import("std");
const c = @import("c.zig");
const keys = @import("keys.zig");
const edit = @import("edit.zig");
const spatial = @import("spatial.zig");
const Surface = @import("surface.zig").Surface;

/// Handles one event; most run a frame.
pub fn handle(s: *Surface, e: *const c.Event) void {
    switch (e.kind) {
        c.QUIT => s.quit.store(true, .release),
        c.WINDOWEVENT => window(s, e.as(c.WindowEvent)),
        c.KEYDOWN, c.KEYUP => key(s, e.as(c.KeyboardEvent)),
        c.TEXTINPUT => typed(s, e.as(c.TextInputEvent)),
        c.MOUSEMOTION => {
            const m = e.as(c.MouseMotionEvent);
            if (m.window != s.window_id) return;
            moved(s, m.x, m.y);
        },
        c.MOUSEBUTTONDOWN, c.MOUSEBUTTONUP => button(s, e.as(c.MouseButtonEvent)),
        c.MOUSEWHEEL => wheel(s, e.as(c.MouseWheelEvent)),
        else => if (e.kind == s.waker.kind) {
            _ = s.waker.take();
            s.pending = true;
        },
    }
}

fn window(s: *Surface, w: *const c.WindowEvent) void {
    if (w.window != s.window_id) return;
    switch (w.event) {
        c.WINDOWEVENT_SIZE_CHANGED => s.updateGeometry(),
        c.WINDOWEVENT_SHOWN, c.WINDOWEVENT_RESTORED => {
            s.shown = true;
            s.pending = true;
        },
        c.WINDOWEVENT_HIDDEN, c.WINDOWEVENT_MINIMIZED => s.shown = false,
        c.WINDOWEVENT_EXPOSED => {
            s.shown = true;
            s.pending = true;
        },
        c.WINDOWEVENT_FOCUS_GAINED, c.WINDOWEVENT_FOCUS_LOST => {
            s.ctx.input.window_active = w.event == c.WINDOWEVENT_FOCUS_GAINED;
            s.pending = true;
        },
        c.WINDOWEVENT_LEAVE => left(s),
        c.WINDOWEVENT_CLOSE => s.quit.store(true, .release),
        else => {},
    }
}

/// The modifiers held now, for the pointer's events.
fn modifiers(s: *Surface) keys.Mods {
    return held(s, @truncate(@as(c_uint, @bitCast(c.api.SDL_GetModState()))));
}

/// The modifiers an event came with (SDL's KMOD bits), as the view's.
fn held(s: *Surface, mod: u16) keys.Mods {
    const mods = keys.Mods.of(mod);
    const in = &s.ctx.input;
    in.shift = mods.shift;
    in.ctrl = mods.ctrl;
    in.alt = mods.alt;
    in.cmd = mods.cmd;
    return mods;
}

/// The key's SDL keycode. A key the keymap gives none (an SDL with
/// scancodes of its own for some keys) goes by its scancode, the
/// way SDL names every key that has no character; then the app's aliases.
fn keycode(s: *Surface, k: c.Keysym) i32 {
    const sym = if (k.sym == 0 and k.scancode > 0) c.scancodeKey(k.scancode) else k.sym;
    for (s.options.key_aliases) |a| if (a.from == sym) return a.to;
    return sym;
}

fn key(s: *Surface, k: *const c.KeyboardEvent) void {
    if (k.window != 0 and k.window != s.window_id) return;
    const down = k.kind == c.KEYDOWN;
    const sym = keycode(s, k.keysym);
    // Text with no key of its own (an on-screen keyboard) is typed again.
    if (!down) s.drop_text = false;
    if (s.options.on_key) |hook| if (hook.call(hook.ptr, sym, down)) return;
    // The key's own modifiers: SDL reads many events at once, and what
    // is held by the time this one is handled may be something else.
    var mods = held(s, k.keysym.mod);
    if (!down) return;
    const in = &s.ctx.input;
    const editing: keys.Editing = if (s.ctx.focused_text == null) .none else if (s.ctx.focused_multiline) .lines else .line;
    // The right Alt alone types a third level (AltGr) into a field.
    if (editing != .none and k.keysym.mod & c.KMOD_ALT == c.KMOD_RALT) {
        mods.alt = false;
        in.alt = false;
    }
    s.drop_text = mods.alt or mods.cmd;
    const p = keys.press(sym, mods, editing, s.options.dpad);
    if (p.shortcut) |sc| {
        const plain_ctrl = sc.ctrl and !sc.alt and !sc.cmd;
        if (plain_ctrl and editing != .none and edit.shortcut(s, sc.key)) return;
        // The view may take it first (a menu's accelerator, a player's
        // seek on the arrows); a named key goes on if it doesn't.
        s.ctx.shortcut_taken = false;
        in.shortcut = sc;
        const ran = s.frame();
        in.shortcut = null;
        if (!ran) return;
        if (s.ctx.shortcut_taken) {
            s.drop_text = true;
            return;
        }
        if (plain_ctrl and sc.key == 'v' and edit.paste(s)) return;
    }
    if (p.char) |cp| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        s.typed.appendSlice(s.gpa, buf[0..n]) catch return;
        if (!s.frame()) s.typed.clearRetainingCapacity();
        return;
    }
    if (p.move) |dir| if (spatial.move(&s.ctx, dir)) {
        _ = s.frame();
        return;
    };
    if (p.key) |named| {
        in.shift = p.shift;
        in.key = named;
        // A frame that had to wait takes no key with it later.
        if (!s.frame()) in.key = null;
        in.shift = mods.shift;
        // The Tab order took the focus out of sight: into view.
        if (p.move != null and spatial.reveal(&s.ctx, s.ctx.focus)) _ = s.frame();
    }
}

fn typed(s: *Surface, t: *const c.TextInputEvent) void {
    if (t.window != 0 and t.window != s.window_id) return;
    if (s.ctx.focused_text == null or s.drop_text) return;
    s.typed.appendSlice(s.gpa, keys.typed(t)) catch return;
    if (!s.frame()) s.typed.clearRetainingCapacity();
}

fn moved(s: *Surface, x: i32, y: i32) void {
    _ = modifiers(s);
    s.ctx.input.mouse = s.pointOf(x, y);
    const before = s.ctx.hot;
    s.ctx.updateHot();
    if (s.ctx.input.down or s.ctx.hot != before or s.ctx.wants_moves) {
        _ = s.frame();
    } else if (s.ctx.pointerOverText() != s.ctx.cursor_text) {
        // Onto or off text that selects: the cursor only.
        s.ctx.cursor_text = !s.ctx.cursor_text;
        s.cursor.sync(&s.ctx);
    }
}

fn left(s: *Surface) void {
    s.ctx.input.mouse = .{ .x = -1e6, .y = -1e6 };
    if (s.ctx.hot != 0) {
        s.ctx.updateHot();
        _ = s.frame();
    }
}

fn button(s: *Surface, b: *const c.MouseButtonEvent) void {
    if (b.window != s.window_id) return;
    _ = modifiers(s);
    s.ctx.input.mouse = s.pointOf(b.x, b.y);
    const down = b.kind == c.MOUSEBUTTONDOWN;
    switch (b.button) {
        c.BUTTON_LEFT => {
            s.ctx.updateHot();
            if (down) {
                s.ctx.input.click_count = @max(1, b.clicks);
                s.ctx.pointerDown();
            } else s.ctx.pointerUp();
            _ = s.frame();
        },
        c.BUTTON_RIGHT => if (down) {
            s.ctx.updateHot();
            s.ctx.secondaryDown();
            _ = s.frame();
        },
        else => {},
    }
}

fn wheel(s: *Surface, w: *const c.MouseWheelEvent) void {
    if (w.window != s.window_id) return;
    _ = modifiers(s);
    // SDL counts the wheel's notches, up and right positive; a notch is
    // 48 points.
    const flipped: i32 = if (w.direction == 1) -1 else 1;
    const dx: f32 = @floatFromInt(w.x * flipped * -48);
    const dy: f32 = @floatFromInt(w.y * flipped * 48);
    if (dx == 0 and dy == 0) return;
    if (dy != 0 and s.ctx.applyScroll(dy)) {
        _ = s.frame();
        s.ctx.updateHot();
    } else if (s.ctx.wants_wheel) {
        s.ctx.input.scroll = .{ .x = dx, .y = dy };
        _ = s.frame();
    }
}
