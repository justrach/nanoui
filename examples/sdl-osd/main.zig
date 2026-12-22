//! A media player's on-screen display in an SDL window (`nanoui.sdl`):
//! transparent over whatever is under it, driven by a remote's D-pad
//! (arrows move the focus, OK activates, Back closes the list), with the
//! position advanced by another thread that wakes the UI once a second.
//!
//!     sdl-osd              a 1280x720 window
//!     NANOUI_SDL_FULLSCREEN=1 NANOUI_SDL_CPU=1 sdl-osd
//!     SDL_VIDEODRIVER=offscreen NANOUI_SDL_SNAPSHOT=/tmp/osd.png sdl-osd
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const channels = 5000;
const duration_s = 2 * 3600 + 10 * 60;

const Osd = struct {
    /// Seconds played, written by the player's thread.
    position: std.atomic.Value(u32) = .init(0),
    paused: std.atomic.Value(bool) = .init(false),
    show_list: bool = false,
    channel: usize = 0,
    selected: usize = 0,
    audio: usize = 0,
    subtitles: usize = 0,

    const audio_tracks = [_][]const u8{ "English 5.1", "Français 2.0", "Deutsch 2.0" };
    const subtitle_tracks = [_][]const u8{ "Off", "English", "Français" };

    fn view(s: *Osd, c: *ui.Context) void {
        ui.column(c, .{ .width = .fill, .height = .fill, .padding = .{ .top = 48, .left = 64, .right = 64, .bottom = 48 }, .gap = 16 });
        defer ui.end(c);
        if (s.show_list) s.channelList(c) else ui.spacer(c);
        s.bar(c);
    }

    fn bar(s: *Osd, c: *ui.Context) void {
        const panel: ui.Color = .{ .r = 0.05, .g = 0.05, .b = 0.08, .a = 0.78 };
        ui.column(c, .{ .width = .fill, .padding = .{ .top = 20, .left = 24, .right = 24, .bottom = 20 }, .gap = 14, .background = panel, .radius = 14 });
        defer ui.end(c);
        var name: [64]u8 = undefined;
        ui.text(c, std.fmt.bufPrint(&name, "Channel {d}", .{s.channel + 1}) catch "", .{ .size = 28, .weight = .bold });
        const pos = s.position.load(.acquire);
        {
            ui.row(c, .{ .width = .fill, .gap = 16, .align_items = .center });
            defer ui.end(c);
            ui.textf(c, .{ .size = 20 }, "{d}:{d:0>2}:{d:0>2}", .{ pos / 3600, pos / 60 % 60, pos % 60 });
            ui.progress(c, @as(f32, @floatFromInt(pos)) / duration_s, .fill);
            ui.textf(c, .{ .size = 20 }, "{d}:{d:0>2}:{d:0>2}", .{ duration_s / 3600, duration_s / 60 % 60, duration_s % 60 });
        }
        ui.row(c, .{ .gap = 12 });
        defer ui.end(c);
        if (ui.button(c, if (s.paused.load(.acquire)) "Play" else "Pause", .{ .size = 20, .focusable = true, .variant = .primary }).clicked)
            s.paused.store(!s.paused.load(.acquire), .release);
        var label: [64]u8 = undefined;
        if (ui.button(c, std.fmt.bufPrint(&label, "Audio: {s}", .{audio_tracks[s.audio]}) catch "", .{ .size = 20, .focusable = true }).clicked)
            s.audio = (s.audio + 1) % audio_tracks.len;
        if (ui.button(c, std.fmt.bufPrint(&label, "Subtitles: {s}", .{subtitle_tracks[s.subtitles]}) catch "", .{ .size = 20, .focusable = true }).clicked)
            s.subtitles = (s.subtitles + 1) % subtitle_tracks.len;
        if (ui.button(c, "Channels", .{ .size = 20, .focusable = true }).clicked) {
            s.show_list = true;
            s.selected = s.channel;
        }
    }

    /// The channel list keeps its own selection: a virtualized list builds
    /// only the rows in view, so the focus can't walk it.
    fn channelList(s: *Osd, c: *ui.Context) void {
        const row_h = 44;
        const shown = 10;
        if (c.shortcut(.{ .key = ui.Shortcut.down })) s.selected = @min(s.selected + 1, channels - 1);
        if (c.shortcut(.{ .key = ui.Shortcut.up })) s.selected -|= 1;
        if (c.shortcut(.{ .key = ui.Shortcut.page_down })) s.selected = @min(s.selected + shown, channels - 1);
        if (c.shortcut(.{ .key = ui.Shortcut.page_up })) s.selected -|= shown;
        if (c.shortcut(.{ .key = ui.Shortcut.escape })) s.show_list = false;
        if (c.input.key == .enter) {
            c.input.key = null;
            s.channel = s.selected;
            s.show_list = false;
            c.changed = true;
        }
        const top: f32 = @floatFromInt(row_h * (s.selected -| shown / 2));
        ui.column(c, .{ .width = .{ .px = 520 }, .grow = 1, .background = .{ .r = 0.05, .g = 0.05, .b = 0.08, .a = 0.85 }, .radius = 14, .padding = .{ .top = 8, .bottom = 8 } });
        defer ui.end(c);
        var rows = ui.list(c, .{ .count = channels, .row_height = row_h, .scroll_to = top });
        while (rows.next()) |i| {
            const sel = i == s.selected;
            ui.row(c, .{ .width = .fill, .height = .{ .px = row_h }, .align_items = .center, .padding = .{ .left = 20 }, .background = if (sel) c.theme.accent else null });
            defer ui.end(c);
            ui.textf(c, .{ .size = 22, .weight = if (sel) .bold else .regular }, "{d:>4}  Channel {d}", .{ i + 1, i + 1 });
        }
        rows.end();
    }
};

/// The player: one second on, a frame asked for.
fn play(osd: *Osd, surface: *nanoui.sdl.Surface) void {
    while (!surface.quitting()) {
        const second: std.c.timespec = .{ .sec = 1, .nsec = 0 };
        _ = std.c.nanosleep(&second, null);
        if (osd.paused.load(.acquire)) continue;
        _ = osd.position.fetchAdd(1, .acq_rel);
        surface.wake();
    }
}

fn env(name: [*:0]const u8) bool {
    const v = std.c.getenv(name) orelse return false;
    return v[0] == '1';
}

pub fn main(init: std.process.Init) !void {
    _ = nanoui.sdl.registerBundledFonts();
    var osd: Osd = .{};
    const surface = try nanoui.sdl.Surface.create(init.gpa, .init(&osd, Osd.view), .{
        .title = "nanoui OSD",
        .fullscreen = env("NANOUI_SDL_FULLSCREEN"),
        .gles = !env("NANOUI_SDL_CPU"),
        .transparent = true,
        .dpad = true,
    });
    defer surface.destroy();
    const player = try std.Thread.spawn(.{}, play, .{ &osd, surface });
    defer player.join();
    defer surface.quitLoop();
    // A check without a screen (SDL_VIDEODRIVER=offscreen): the list open,
    // a second or two of frames and wakes, then the last frame as a PNG.
    if (std.c.getenv("NANOUI_SDL_SNAPSHOT")) |path| {
        osd.show_list = true;
        osd.selected = 41;
        var frames: u32 = 0;
        while (frames < 180 and surface.pump()) : (frames += 1) {
            const tick: std.c.timespec = .{ .sec = 0, .nsec = 16_000_000 };
            _ = std.c.nanosleep(&tick, null);
        }
        try surface.writeSnapshot(std.mem.span(path));
        return;
    }
    surface.run();
}
