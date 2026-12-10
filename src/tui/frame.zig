const std = @import("std");
const text = @import("text.zig");

pub const Style = enum {
    normal,
    muted,
    accent,
    strong,
    panel,
    selected,
    code,
    good,
    bad,

    fn sgr(style: Style) []const u8 {
        // Codegraff Dark, independent of the terminal's ANSI color slots.
        const charcoal = 0x16140f;
        const cream = 0xedeae2;
        const amber = 0xe8a33d;
        return switch (style) {
            .normal => rgbSgr(cream, charcoal, false),
            .muted => rgbSgr(0x9a9384, charcoal, false),
            .accent => rgbSgr(amber, charcoal, false),
            .strong => rgbSgr(cream, charcoal, true),
            .panel => rgbSgr(cream, 0x24211a, false),
            .selected => rgbSgr(charcoal, amber, false),
            .code => rgbSgr(0xc9bfab, charcoal, false),
            .good => rgbSgr(0x7fa86b, charcoal, false),
            .bad => rgbSgr(0xd2674f, charcoal, false),
        };
    }
};

const reset_sgr = "\x1b[0m";

fn rgbSgr(comptime fg: u24, comptime bg: u24, comptime bold: bool) []const u8 {
    return comptime std.fmt.comptimePrint("\x1b[0{s};38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{
        if (bold) ";1" else "",
        channel(fg, 16),
        channel(fg, 8),
        channel(fg, 0),
        channel(bg, 16),
        channel(bg, 8),
        channel(bg, 0),
    });
}

const Paint = union(enum) {
    style: Style,
    pixel: struct { upper: u24, lower: u24 },

    fn eql(a: Paint, b: Paint) bool {
        return switch (a) {
            .style => |s| b == .style and b.style == s,
            .pixel => |p| b == .pixel and p.upper == b.pixel.upper and p.lower == b.pixel.lower,
        };
    }

    fn write(paint: Paint, out: *std.Io.Writer) !void {
        switch (paint) {
            .style => |s| try out.writeAll(s.sgr()),
            .pixel => |p| try out.print("\x1b[0;38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{
                channel(p.upper, 16), channel(p.upper, 8), channel(p.upper, 0),
                channel(p.lower, 16), channel(p.lower, 8), channel(p.lower, 0),
            }),
        }
    }
};

fn channel(rgb: u24, shift: u5) u8 {
    return @truncate(rgb >> shift);
}

const Cell = struct {
    kind: enum(u2) { single, wide, continuation } = .single,
    paint: Paint = .{ .style = .normal },
    len: u8 = 0,
    bytes: [text.max_glyph_bytes]u8 = undefined,

    fn glyph(cell: *const Cell) []const u8 {
        return if (cell.kind == .continuation) "" else if (cell.paint == .pixel) "▀" else if (cell.len == 0) " " else cell.bytes[0..cell.len];
    }

    fn eql(a: *const Cell, b: *const Cell) bool {
        return a.kind == b.kind and a.paint.eql(b.paint) and std.mem.eql(u8, a.glyph(), b.glyph());
    }
};

const max_cols = 512;
const max_rows = 256;

pub const Frame = struct {
    cols: usize,
    rows: usize,
    allocator: std.mem.Allocator,
    cells: []Cell,

    /// Dimensions are clamped; `cols` and `rows` describe the actual grid.
    pub fn init(a: std.mem.Allocator, cols: usize, rows: usize) !Frame {
        const w: usize = @min(cols, max_cols);
        const h: usize = @min(rows, max_rows);
        var frame: Frame = .{ .cols = w, .rows = h, .allocator = a, .cells = try a.alloc(Cell, w * h) };
        frame.clear();
        return frame;
    }

    pub fn deinit(self: *Frame) void {
        self.allocator.free(self.cells);
        self.* = undefined;
    }

    pub fn clear(self: *Frame) void {
        @memset(self.cells, .{});
    }

    fn eraseAt(row: []Cell, x: usize) void {
        switch (row[x].kind) {
            .wide => row[x + 1] = .{},
            .continuation => row[x - 1] = .{},
            .single => {},
        }
        row[x] = .{};
    }

    /// Draw one run of literal text, replacing controls and invalid UTF-8.
    /// A glyph that does not fit is not drawn, even if one of its cells fits.
    pub fn put(self: *Frame, x: usize, y: usize, txt: []const u8, style: Style) void {
        if (y >= self.rows or x >= self.cols) return;
        const row = self.cells[y * self.cols ..][0..self.cols];
        var column = x;
        var rest = txt;
        while (rest.len > 0 and column < self.cols) {
            const glyph = text.next(rest);
            if (glyph.cols > self.cols - column) break;
            eraseAt(row, column);
            if (glyph.cols == 2) eraseAt(row, column + 1);
            const cell = &row[column];
            cell.kind = if (glyph.cols == 2) .wide else .single;
            cell.paint = .{ .style = style };
            cell.len = @intCast(glyph.bytes.len);
            @memcpy(cell.bytes[0..cell.len], glyph.bytes);
            if (glyph.cols == 2) row[column + 1] = .{ .kind = .continuation };
            column += glyph.cols;
            rest = rest[glyph.consumed..];
        }
    }

    /// Draw two vertically stacked RGB samples in one terminal cell.
    pub fn pixel(self: *Frame, x: usize, y: usize, upper: u24, lower: u24) void {
        if (y >= self.rows or x >= self.cols) return;
        const row = self.cells[y * self.cols ..][0..self.cols];
        eraseAt(row, x);
        row[x].paint = .{ .pixel = .{ .upper = upper, .lower = lower } };
    }

    /// Write a full frame after entering or resizing. Otherwise write only
    /// changed spans, expanding them to cover whole old and new wide glyphs.
    /// The writer is left in default SGR; callers own buffering and flushing.
    pub fn renderAnsi(self: *const Frame, prev: ?*const Frame, out: *std.Io.Writer) !void {
        // After a prior paint reset, no cell style is active, even normal.
        var pen: ?Paint = null;
        if (prev) |old| {
            if (old.cols == self.cols and old.rows == self.rows) {
                for (0..self.rows) |y| {
                    const current_row = self.rowAt(y);
                    const old_row = old.rowAt(y);
                    var x: usize = 0;
                    while (x < self.cols) {
                        if (current_row[x].eql(&old_row[x])) {
                            x += 1;
                            continue;
                        }
                        // Matching leading cells imply matching tails. So a
                        // changed trail cannot start a span on its own.
                        const start = x;
                        x += 1;
                        while (x < self.cols and (current_row[x].kind == .continuation or
                            old_row[x].kind == .continuation or !current_row[x].eql(&old_row[x]))) : (x += 1)
                        {}
                        try out.print("\x1b[{d};{d}H", .{ y + 1, start + 1 });
                        try writeSpan(current_row[start..x], &pen, out);
                    }
                }
                if (pen != null) try out.writeAll(reset_sgr);
                return;
            }
        }
        // Set the background before clearing, and still paint all blank cells.
        try out.writeAll(Style.normal.sgr());
        try out.writeAll("\x1b[2J\x1b[H");
        pen = .{ .style = .normal };
        for (0..self.rows) |y| {
            // CR cancels pending wrap at the last column; never LF after the
            // bottom row. Newlines also keep redirected full frames readable.
            if (y > 0) try out.writeAll("\r\n");
            try writeSpan(self.rowAt(y), &pen, out);
        }
        try out.writeAll(reset_sgr);
    }

    /// A fixed-size text snapshot, with a newline per row and no ANSI.
    pub fn writePlain(self: *const Frame, out: *std.Io.Writer) !void {
        for (0..self.rows) |y| {
            for (self.rowAt(y)) |*cell| try out.writeAll(cell.glyph());
            try out.writeByte('\n');
        }
    }

    fn rowAt(self: *const Frame, y: usize) []const Cell {
        return self.cells[y * self.cols ..][0..self.cols];
    }
};

fn writeSpan(cells: []const Cell, pen: *?Paint, out: *std.Io.Writer) !void {
    for (cells) |*cell| {
        if (cell.kind == .continuation) continue;
        if (pen.* == null or !pen.*.?.eql(cell.paint)) {
            pen.* = cell.paint;
            try cell.paint.write(out);
        }
        try out.writeAll(cell.glyph());
    }
}

const expected_normal_sgr = "\x1b[0;38;2;237;234;226;48;2;22;20;15m";

test "terminal grid copies text, clips wide clusters, and clears both halves on overwrite" {
    var frame = try Frame.init(std.testing.allocator, 9, 2);
    defer frame.deinit();
    var letter = [_]u8{'x'};
    frame.put(0, 0, &letter, .muted);
    letter[0] = 'y';
    frame.put(1, 0, "e\u{301}界👩🏽‍💻🇸🇬z", .normal);
    frame.put(8, 0, "界?", .accent); // No half glyph fits.
    frame.put(0, 1, "a界界z", .normal);
    frame.put(2, 1, "界", .strong); // Hits the first tail and the second head.
    frame.pixel(3, 1, 0xff_80_00, 0x00_08_ff);

    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try frame.writePlain(&out);
    try std.testing.expectEqualStrings("xe\u{301}界👩🏽‍💻🇸🇬z\na  ▀ z   \n", out.buffered());
}

test "terminal grid never outputs literal terminal controls or broken UTF-8" {
    var frame = try Frame.init(std.testing.allocator, 15, 1);
    defer frame.deinit();
    frame.put(0, 0, "\x1b[2J\x07\r\n\x7f\x9b\u{009d}\u{202e}\xf0\u{0301}x", .normal);
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try frame.writePlain(&out);
    try std.testing.expectEqualStrings("�[2J���������x \n", out.buffered());
    out.end = 0;
    try frame.renderAnsi(null, &out);
    try std.testing.expectEqualStrings(expected_normal_sgr ++ "\x1b[2J\x1b[H�[2J���������x \x1b[0m", out.buffered());
}

test "terminal diff redraws only changed spans and is silent for identical frames" {
    var old = try Frame.init(std.testing.allocator, 9, 3);
    defer old.deinit();
    var current = try Frame.init(std.testing.allocator, 9, 3);
    defer current.deinit();
    for ([_]*Frame{ &old, &current }) |f| {
        f.put(0, 0, "unchanged", .muted);
        f.put(0, 1, "a界abcabc", .normal);
        f.put(0, 2, "unchanged", .normal);
    }
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try current.renderAnsi(&old, &out);
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
    current.put(1, 1, "字", .normal); // Same tail, changed leading glyph.
    current.pixel(6, 1, 0xff_80_00, 0x00_08_ff);
    try current.renderAnsi(&old, &out);
    try std.testing.expectEqualStrings("\x1b[2;2H" ++ expected_normal_sgr ++ "字\x1b[2;7H\x1b[0;38;2;255;128;0;48;2;0;8;255m▀\x1b[0m", out.buffered());
    current.put(2, 1, "b", .normal); // Clear the old wide glyph's leading cell.
    current.put(6, 1, "a", .normal);
    out.end = 0;
    try current.renderAnsi(&old, &out);
    try std.testing.expectEqualStrings("\x1b[2;2H" ++ expected_normal_sgr ++ " b\x1b[0m", out.buffered());
}

test "80-by-24 terminal frame reaches the bottom-right cell" {
    var frame = try Frame.init(std.testing.allocator, 80, 24);
    defer frame.deinit();
    frame.put(79, 23, "x", .normal);

    var buf: [24 * 81]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try frame.writePlain(&out);
    try std.testing.expectEqual(buf.len, out.buffered().len);
    try std.testing.expectEqualStrings("x\n", out.buffered()[buf.len - 2 ..]);
}

test "frame paints Codegraff Dark for blank cells and resets SGR after paint" {
    var old = try Frame.init(std.testing.allocator, 2, 1);
    defer old.deinit();
    var current = try Frame.init(std.testing.allocator, 2, 1);
    defer current.deinit();
    current.put(1, 0, " ", .selected);
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try current.renderAnsi(&old, &out);
    try std.testing.expectEqualStrings("\x1b[1;2H\x1b[0;38;2;22;20;15;48;2;232;163;61m \x1b[0m", out.buffered());
    out.end = 0;
    try old.renderAnsi(&current, &out);
    try std.testing.expectEqualStrings("\x1b[1;2H" ++ expected_normal_sgr ++ " \x1b[0m", out.buffered());
    var narrow = try Frame.init(std.testing.allocator, 1, 2);
    defer narrow.deinit();
    narrow.put(999, 0, "ignored", .accent);
    narrow.put(0, 999, "ignored", .accent);
    narrow.put(0, 0, "a", .normal);
    narrow.put(0, 1, "b", .normal);
    out.end = 0;
    try narrow.renderAnsi(&current, &out);
    try std.testing.expectEqualStrings(expected_normal_sgr ++ "\x1b[2J\x1b[Ha\r\nb\x1b[0m", out.buffered());
    var empty = try Frame.init(std.testing.allocator, std.math.maxInt(usize), 0);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, max_cols), empty.cols);
    try std.testing.expectEqual(@as(usize, 0), empty.cells.len);
}
