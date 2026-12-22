//! The pointer's cursor over a surface, from SDL's own set.
const c = @import("c.zig");
const ctx_mod = @import("../ui/context.zig");

pub const State = struct {
    shown: ctx_mod.Cursor = .arrow,
    /// SDL's cursors, made the first time each is wanted; SDL frees them
    /// with its video.
    made: [12]?*c.Cursor = @splat(null),

    /// Shows the cursor the last frame asked for, if it changed.
    pub fn sync(s: *State, ctx: *const ctx_mod.Context) void {
        const want: ctx_mod.Cursor = ctx.cursor orelse if (ctx.cursor_text) .text else if (ctx.cursor_hand) .hand else .arrow;
        if (want == s.shown) return;
        s.shown = want;
        const id = systemId(want);
        if (s.made[id] == null) s.made[id] = c.api.SDL_CreateSystemCursor(@intCast(id));
        if (s.made[id]) |cursor| c.api.SDL_SetCursor(cursor);
    }
};

/// SDL_SystemCursor for a cursor; an app's own shape shows the arrow.
fn systemId(cursor: ctx_mod.Cursor) usize {
    return switch (cursor) {
        .arrow, .custom => 0,
        .text => 1,
        .crosshair => 3,
        .resize_left_right => 7,
        .resize_up_down => 8,
        .open_hand, .closed_hand => 9,
        .not_allowed => 10,
        .hand => 11,
    };
}
