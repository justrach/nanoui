//! Small drawing primitives shared by the panes and keyboard overlays.
const tui = @import("nanoui_tui");
const text = @import("editor.zig");
const markdown = @import("markdown.zig");

pub const Text = markdown.Layout(tui.Style);
pub const Rect = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
};

pub fn clipped(frame: *tui.Frame, x: usize, y: usize, w: usize, label: []const u8, style: tui.Style) void {
    if (w == 0) return;
    const fit = text.fit(label, w);
    if (fit == label.len) return frame.put(x, y, label, style);
    const prefix = label[0..text.fit(label, w - 1)];
    frame.put(x, y, prefix, style);
    frame.put(x + text.columns(prefix), y, "…", style);
}

pub fn right(frame: *tui.Frame, x: usize, y: usize, w: usize, label: []const u8, style: tui.Style) void {
    const used = @min(w, text.columns(label));
    clipped(frame, x + w - used, y, used, label, style);
}

pub fn fill(frame: *tui.Frame, r: Rect, style: tui.Style) void {
    const spaces: [128]u8 = @splat(' ');
    for (r.y..r.y + r.h) |y| {
        var x = r.x;
        while (x < r.x + r.w) {
            const n = @min(spaces.len, r.x + r.w - x);
            frame.put(x, y, spaces[0..n], style);
            x += n;
        }
    }
}

pub fn rule(frame: *tui.Frame, x: usize, y: usize, w: usize, style: tui.Style) void {
    const row = "────────────────────────────────────────────────────────────────────────────────────────────────";
    var off: usize = 0;
    while (off < w) {
        const n = @min(row.len / "─".len, w - off);
        frame.put(x + off, y, row[0 .. n * "─".len], style);
        off += n;
    }
}

pub fn box(frame: *tui.Frame, r: Rect, style: tui.Style) void {
    if (r.w < 2 or r.h < 2) return;
    const bottom = r.y + r.h - 1;
    const end = r.x + r.w - 1;
    frame.put(r.x, r.y, "╭", style);
    frame.put(end, r.y, "╮", style);
    frame.put(r.x, bottom, "╰", style);
    frame.put(end, bottom, "╯", style);
    rule(frame, r.x + 1, r.y, r.w - 2, style);
    rule(frame, r.x + 1, bottom, r.w - 2, style);
    for (r.y + 1..bottom) |y| {
        frame.put(r.x, y, "│", style);
        frame.put(end, y, "│", style);
    }
}

pub fn rows(frame: *tui.Frame, r: Rect, content: *const Text, top: usize) void {
    const count = @min(r.h, content.count() -| top);
    for (0..count) |y| {
        for (content.row(top + y)) |run| {
            if (run.x < r.w) frame.put(r.x + run.x, r.y + y, run.source[0..text.fit(run.source, r.w - run.x)], run.style);
        }
    }
}
