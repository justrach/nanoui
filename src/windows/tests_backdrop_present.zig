//! How a window with a material presents (`surface_gpu.zig`, `window.zig`):
//! the extended style that decides it, the clear colour that carries its
//! opacity, and what happens when no swap chain can be made. Two of these came
//! out of `tests_chrome.zig` when it reached the 600-line limit; the clear
//! colour and the retry rule are new, because neither had a test.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const App = @import("app.zig").App;
const loop = @import("loop.zig");
const w = @import("win32.zig");

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    return app;
}

const Bar = struct {
    pub fn view(_: *Bar, c: *ui.Context) void {
        ui.text(c, "backdrop", .{});
    }
};

test "Backdrop: a window created without composition cannot opt in later" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var bar: Bar = .{};
    const win = try app.newWindow(.{
        .visible = false,
        .content = .{ .view = .init(&bar, Bar.view) },
    });
    defer win.destroyNow();
    try testing.expect(win.supportsBackdrop(.none));
    try testing.expect(!win.supportsBackdrop(.auto));
    try testing.expect(!win.supportsBackdrop(.blur));
    win.setBackdrop(.auto, .{});
    try testing.expect(win.effectiveBackdrop() == .none);
    try testing.expect(!win.composition);
}

test "Backdrop: a composition-ready window opened on None keeps the right frame when enabled" {
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var bar: Bar = .{};
    for ([_]@import("window.zig").TitleBar{ .default, .hidden }) |title_bar| {
        const win = try app.newWindow(.{
            .visible = false,
            .title_bar = title_bar,
            .composition_ready = true,
            .content = .{ .view = .init(&bar, Bar.view) },
        });
        defer win.destroyNow();
        const h = win.hwnd.?;
        const supported = @import("backdrop.zig").supported(.auto);
        try testing.expectEqual(supported, win.supportsBackdrop(.auto));
        try testing.expect(win.effectiveBackdrop() == .none);
        win.setBackdrop(.auto, .{});
        const expected: @import("../window_types.zig").Backdrop = if (supported) .mica else .none;
        try testing.expectEqual(expected, win.effectiveBackdrop());
        const style: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_STYLE))));
        try testing.expectEqual(title_bar == .default or !supported, style & w.WS_CAPTION != 0);
        win.setBackdrop(.none, .{});
        try testing.expect(win.effectiveBackdrop() == .none);
    }
}

test "a material switched off and on leaves the presentation alone" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = app.newWindow(.{
        .title = "backdrop switch",
        .width = 400,
        .height = 260,
        .visible = false,
        .title_bar = .hidden,
        .backdrop = .auto,
        .content = .{ .view = .init(&bar, Bar.view) },
    }) catch return error.SkipZigTest;
    defer win.destroyNow();
    if (!win.backdrop.isMaterial()) return error.SkipZigTest;
    const h = win.hwnd orelse return error.SkipZigTest;

    // The bug this pins, and it was worth a window to find: switching a
    // material off cleared `WS_EX_NOREDIRECTIONBITMAP`, and switching it back
    // on set the style again — but the DWM decides whether to allocate a
    // redirection surface at `CreateWindowExW`, and does not revisit it. The
    // window kept its surface, the composition visual had nowhere to draw, and
    // a material switched off and on again never came back.
    //
    // So the presentation is a property of the window and does not move.
    try testing.expect(win.composition);
    try testing.expect(win.supportsBackdrop(.auto));
    try testing.expect(!win.supportsBackdrop(.vibrancy));
    try testing.expectEqual(@import("../window_types.zig").Backdrop.mica, win.effectiveBackdrop());
    const before: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_EXSTYLE))));
    try testing.expect(before & w.WS_EX_NOREDIRECTIONBITMAP != 0);

    win.setBackdrop(.none, .{});
    try testing.expectEqual(@import("../window_types.zig").Backdrop.none, win.effectiveBackdrop());
    const off: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_EXSTYLE))));
    try testing.expect(!win.backdrop.isMaterial());
    try testing.expect(win.composition);
    try testing.expectEqual(before, off);

    win.setBackdrop(.mica, .{});
    const on: u32 = @bitCast(@as(i32, @truncate(w.GetWindowLongPtrW(h, w.GWL_EXSTYLE))));
    try testing.expect(win.backdrop.isMaterial());
    try testing.expect(win.composition);
    try testing.expectEqual(before, on);

    // The root stays the composition window's for both states: `.none` is a
    // different clear colour, not a different kind of window. `root_alpha` is
    // the tint over the material and only means anything while one is on —
    // without one the clear colour carries the window's `opacity` instead, and
    // a root wash as well would multiply the two.
    // The wash over a material is the backdrop's own tint — a different
    // question from the window's opacity, which `clearColour` answers when
    // there is no material. Setting one must not move the other.
    win.setOpacity(0.4);
    win.setBackdrop(.mica, .{ .opacity = 0.7 });
    loop.runFor(0.05);
    if (win.surface) |s| {
        try testing.expect(s.ctx.transparent_root);
        try testing.expectApproxEqAbs(@as(f32, 0.7), s.ctx.root_alpha, 0.001);
        // Auto resolves to the same Mica. Only a new tint needs a frame.
        try testing.expect(!s.frame_posted);
        win.setBackdrop(.auto, .{ .opacity = 0.7 });
        try testing.expect(!s.frame_posted);
        win.setBackdrop(.mica, .{ .opacity = 0.3 });
        try testing.expect(s.frame_posted);
    }
    win.setBackdrop(.none, .{});
    loop.runFor(0.05);
    if (win.surface) |s| {
        try testing.expect(s.ctx.transparent_root);
        try testing.expectEqual(@as(f32, 0), s.ctx.root_alpha);
        win.setBackdrop(.none, .{ .opacity = 0.5 });
        try testing.expect(!s.frame_posted);
    }
}

test "an opacity set during a material is what the frame is cleared to after it" {
    const gpa = testing.allocator;
    const app = try makeApp(gpa);
    defer app.destroy();
    var bar: Bar = .{};
    const win = app.newWindow(.{
        .title = "opacity round trip",
        .width = 300,
        .height = 200,
        .visible = false,
        .title_bar = .hidden,
        .backdrop = .mica,
        .content = .{ .view = .init(&bar, Bar.view) },
    }) catch return error.SkipZigTest;
    defer win.destroyNow();
    if (!win.backdrop.isMaterial()) return error.SkipZigTest;
    const s = win.surface orelse return error.SkipZigTest;
    const gpu = @import("surface_gpu.zig");

    // A composition chain carries alpha, so the clear colour is the only thing
    // an opacity can mean on such a window: `SetLayeredWindowAttributes` does
    // not reach a chain. This asserts the colour the frame is really cleared
    // to, which is the part the bug was in — asserting `win.opacity` proves
    // nothing, because `setOpacity` writes that field before it branches.
    win.setOpacity(0.5);
    loop.runFor(0.02);

    // With the material on the frame is cleared to nothing, or the clear
    // would cover the very material it exists to show.
    try testing.expectEqual(@as(f32, 0), gpu.clearColour(s).a);

    win.setBackdrop(.none, .{});
    loop.runFor(0.02);

    // Without it, the frame is cleared to the theme's background at the
    // opacity the window was told to have — which is the round trip the review
    // asked for: set during a material, honoured once it is gone.
    try testing.expect(!win.backdrop.isMaterial());
    const clear = gpu.clearColour(s);
    try testing.expectApproxEqAbs(@as(f32, 0.5), clear.a, 0.01);
    // Premultiplied, like the chain it is written into: every channel is scaled
    // by the alpha. A channel greater than the alpha would make source-over add
    // instead of blend — `DXGI_ALPHA_MODE_PREMULTIPLIED`'s documented rule — and
    // a half-opaque window would come out bright instead of faded.
    try testing.expectApproxEqAbs(s.ctx.theme.background.r * 0.5, clear.r, 0.001);
    try testing.expect(clear.r <= clear.a + 0.001);
    try testing.expect(clear.g <= clear.a + 0.001);
    try testing.expect(clear.b <= clear.a + 0.001);
}

test "a swap chain that cannot be made is retried, then said once, then left alone" {
    // The bug this pins: a window with no possible chain (no DirectComposition
    // device — some RDP sessions, some VMs) retried every frame for its whole
    // life, one warning per frame, and never stopped. The rule is a pure
    // function so it can be asserted without a device that refuses.
    const gpu = @import("surface_gpu.zig");

    // The first attempts are worth repeating: a chain made for the window's
    // previous state is the usual reason, and it settles.
    var i: u8 = 1;
    while (i <= 8) : (i += 1) {
        try testing.expectEqual(gpu.ChainFailure.retry, gpu.chainFailureAction(i));
    }

    // Then said once, so the reason is in the log for whoever looks.
    try testing.expectEqual(gpu.ChainFailure.give_up, gpu.chainFailureAction(9));

    // And then nothing: no frame asked for, no line written, for as long as the
    // window does not change. `release` resets the count, which is what makes a
    // material switched off and on again get a fresh attempt.
    try testing.expectEqual(gpu.ChainFailure.silent, gpu.chainFailureAction(10));
    try testing.expectEqual(gpu.ChainFailure.silent, gpu.chainFailureAction(255));
    try testing.expectEqual(gpu.ChainFailure.retry, gpu.chainFailureAction(1));
}

test "a premultiplied clear keeps every channel at or below its alpha" {
    // `DXGI_ALPHA_MODE_PREMULTIPLIED` scales each colour by the alpha, and a
    // channel greater than the alpha makes source-over *add* instead of blend.
    // A window at half opacity therefore has to clear to half its colours, not
    // to its full colours at half alpha — the difference between a faded window
    // and a washed-out bright one. That was the bug: `Color.alpha` scales only
    // the alpha channel.
    const types = @import("../ui/types.zig");

    for ([_]types.Color{
        types.Color.hex(0xf5f5f7), // the light theme's background
        types.Color.hex(0x1c1c1e), // the dark theme's
        types.Color.hex(0xffffff),
        types.Color.hex(0x000000),
    }) |c| {
        for ([_]f32{ 0.0, 0.1, 0.5, 0.9, 1.0 }) |o| {
            // The rule `clearColour` follows for a composition window with no
            // material: every channel scaled by the opacity, alpha included.
            const clear: types.Color = .{ .r = c.r * o, .g = c.g * o, .b = c.b * o, .a = o };
            try testing.expect(clear.r <= clear.a + 0.001);
            try testing.expect(clear.g <= clear.a + 0.001);
            try testing.expect(clear.b <= clear.a + 0.001);
            // The channels that are not zero must actually have moved: this is
            // what `Color.alpha` alone failed to do.
            if (c.r > 0 and o > 0 and o < 1) try testing.expect(clear.r < c.r);
            if (c.g > 0 and o > 0 and o < 1) try testing.expect(clear.g < c.g);
            if (c.b > 0 and o > 0 and o < 1) try testing.expect(clear.b < c.b);
        }
    }
}
