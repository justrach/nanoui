//! Built-in TrueType engine. Reads fonts, chooses fallback faces, and
//! shapes and wraps text without a system typesetter.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const fontdb = @import("tt/fontdb.zig");
const tt = @import("tt/font.zig");
const atlas_mod = @import("atlas_tt.zig");
const utf8 = @import("utf8.zig");
const cjk_break = @import("cjk_break.zig");
const stacks = @import("text_stack_tt.zig");
pub const rich = @import("rich_tt.zig");
/// Windows draws glyphs with DirectWrite (`dwrite.zig`).
const native_windows = @import("dwrite.zig").enabled;

const desktop = switch (builtin.os.tag) {
    .macos => @import("../desktop.zig"),
    .ios => @import("../ios/desktop.zig"),
    .windows => @import("../windows/desktop.zig"),
    .linux => if (builtin.abi.isAndroid()) @import("../android/desktop.zig") else @import("../linux/desktop.zig"),
    else => unreachable,
};

const text = @import("text_system.zig");
const System = text.TextSystem;
const Font = text.Font;
const Glyph = text.Glyph;
const Sprite = text.Sprite;
const Layout = text.Layout;
const Line = text.Line;
const fontKey = text.fontKey;

pub const Engine = struct {
    gpa: std.mem.Allocator,
    db: fontdb.Db,
    /// Faces at sizes, as glyphs refer to them.
    run_fonts: std.ArrayList(atlas_mod.RunFont) = .empty,
    run_faces: std.ArrayList(u32) = .empty,
    /// The fonts of each style that names families (`TextStyle.family`).
    stacks: std.AutoHashMapUnmanaged(text.FontKey, ?*stacks.Stack) = .empty,

    pub fn init(gpa: std.mem.Allocator) Engine {
        return .{ .gpa = gpa, .db = .init(gpa, std.Io.Threaded.global_single_threaded.io()) };
    }

    /// Called only by live window surfaces. Testers and headless snapshots use
    /// plain `init`, so they never create or write a persistent font index.
    pub fn enablePersistence(self: *Engine, app_name: []const u8) void {
        if (builtin.is_test) return;
        const dir = desktop.path(self.gpa, .cache, app_name) catch return;
        defer self.gpa.free(dir);
        self.db.enableCache(dir);
    }

    pub fn deinit(self: *Engine) void {
        self.run_fonts.deinit(self.gpa);
        self.run_faces.deinit(self.gpa);
        self.dropStacks();
        self.stacks.deinit(self.gpa);
        self.db.deinit();
    }

    pub fn reset(self: *Engine) void {
        self.run_fonts.clearRetainingCapacity();
        self.run_faces.clearRetainingCapacity();
        self.dropStacks();
    }

    pub fn syncFonts(self: *Engine) void {
        self.db.dropBrought();
    }

    fn dropStacks(self: *Engine) void {
        var it = self.stacks.valueIterator();
        while (it.next()) |st| if (st.*) |x| x.destroy(self.gpa);
        self.stacks.clearRetainingCapacity();
    }

    pub fn listFamilies(self: *Engine, arena: std.mem.Allocator, names: *std.ArrayList([]const u8)) !void {
        self.db.scan();
        for (self.db.faces.items) |*face| {
            if (face.private or face.memory != null) continue;
            try names.append(arena, try arena.dupe(u8, face.style.name()));
        }
    }

    pub const hasLocalFont = hasFamily;

    pub fn hasFamily(self: *Engine, name: []const u8) bool {
        return self.db.family(name, 400, false) != null;
    }

    pub fn hasChar(self: *Engine, ts: *System, name: []const u8, cp: u21) bool {
        const st = self.stackOf(ts, .{ .size = 16, .family = name, .system_font = true }) orelse return false;
        return st.pick(self.run_fonts.items, cp) != null;
    }

    pub fn familyName(self: *Engine, ts: *System, style: types.TextStyle, buf: []u8) []const u8 {
        const f = ts.font(style);
        if (f.id >= self.run_fonts.items.len) return "";
        const name = self.run_fonts.items[f.id].font.style.name();
        const n = utf8.floorBoundary(name, buf.len);
        @memcpy(buf[0..n], name[0..n]);
        return buf[0..n];
    }

    /// An explicit family list wins over the frame's default. A system-font
    /// style skips the proportional default but keeps the monospace default.
    pub fn stackOf(self: *Engine, ts: *System, style: types.TextStyle) ?*stacks.Stack {
        const default = if (style.mono) ts.mono_family else if (style.system_font) null else ts.family;
        const list = style.family orelse default orelse return null;
        const fk = fontKey(style);
        if (self.stacks.get(fk)) |st| return st;
        var st = stacks.build(self, ts.zoom, list, style);
        if (st == null and style.family != null) if (default) |fallback| {
            st = stacks.build(self, ts.zoom, fallback, style);
        };
        self.stacks.put(self.gpa, fk, st) catch {};
        return st;
    }

    /// The run font of `face` at `size`, slanted when italics were asked
    /// of an upright face.
    pub fn runFont(self: *Engine, face: u32, size: f32, slant: bool, weight: u16) u16 {
        const f = self.db.load(face) orelse return 0xffff;
        const skew: f32 = if (slant and !f.style.italic) 0.2 else 0;
        // Semibold and bold of a face that is neither: thickened.
        const embolden: f32 = if (weight >= 600 and f.style.weight < 550) (if (weight >= 700) 0.045 else 0.03) else 0;
        for (self.run_fonts.items, self.run_faces.items, 0..) |rf, rface, i| {
            if (rface == face and rf.size == size and rf.skew == skew and rf.embolden == embolden) return @intCast(i);
        }
        self.run_fonts.append(self.gpa, .{ .font = f, .size = size, .skew = skew, .embolden = embolden }) catch return 0xffff;
        self.run_faces.append(self.gpa, face) catch {
            self.run_fonts.items.len -= 1;
            return 0xffff;
        };
        return @intCast(self.run_fonts.items.len - 1);
    }

    pub fn font(self: *Engine, ts: *System, style: types.TextStyle) Font {
        const weight = style.weightValue();
        const size = style.size * ts.zoom;
        var f: Font = .{ .ascent = size * 0.8, .descent = size * 0.2, .leading = 0, .id = 0xffff, .weight = weight };
        var tf: ?*const tt.Font = null;
        if (self.stackOf(ts, style)) |st| {
            f.id = st.entries[st.primary].id;
            tf = self.run_fonts.items[f.id].font;
        } else {
            const face = self.db.match(null, weight, style.italic, style.mono);
            if (face) |fc| if (self.db.load(fc)) |loaded| {
                f.id = self.runFont(fc, size, style.italic, weight);
                tf = loaded;
            };
        }
        if (tf) |t| {
            const k = size / t.units_per_em;
            f.ascent = t.ascent * k;
            f.descent = t.descent * k;
            f.leading = t.line_gap * k;
            f.x_height = t.xHeight() * k;
            f.cap_height = t.capHeight() * k;
            f.zero_width = t.advance(t.glyphIndex('0')) * k;
        }
        return f;
    }

    pub fn single(self: *Engine, ts: *System, k: u64, s: []const u8, style: types.TextStyle, spans: []const types.Span, offset: usize) Layout {
        if (spans.len != 0) return rich.layout(self, ts, k, s, style, spans, offset);
        var glyphs: std.ArrayList(Glyph) = .empty;
        var w = self.shapeInto(ts, &glyphs, s, style, 0, 0) catch {
            glyphs.deinit(self.gpa);
            return .{ .width = 0, .glyphs = &.{} };
        };
        if (style.tracking != 0) w += utf8.track(glyphs.items, s, style.tracking);
        return ts.keep(k, .{ .width = w, .glyphs = glyphs.toOwnedSlice(self.gpa) catch return .{ .width = w, .glyphs = &.{} } });
    }

    /// Shapes `s` in `style` from pen position `x0`, appending its glyphs
    /// (byte offsets plus `offset`); returns the pen position after it.
    pub fn shapeInto(self: *Engine, ts: *System, out: *std.ArrayList(Glyph), s: []const u8, style: types.TextStyle, x0: f32, offset: usize) !f32 {
        const f = ts.font(style);
        const size = style.size * ts.zoom;
        var x = x0;
        if (f.id == 0xffff) return x + @as(f32, @floatFromInt(s.len)) * size * 0.5;
        const primary = self.run_fonts.items[f.id];
        const stack = self.stackOf(ts, style);
        var prev: ?struct { id: u16, g: u16, digit: bool } = null;
        var cluster: struct { start: usize = 0, end: usize = 0, glyphs: usize = 0, pen: f32 = 0, tried: bool = false } = .{};
        var i: usize = 0;
        while (i < s.len) {
            if (ts.fallback_glyphs != null and i >= cluster.end) {
                // ASCII runs do not need Unicode property lookups.
                const two_ascii = i + 1 < s.len and s[i] < 0x80 and s[i + 1] < 0x80;
                const end = if (two_ascii and !(s[i] == '\r' and s[i + 1] == '\n'))
                    i + 1
                else
                    @import("text_selection.zig").graphemeEnd(s, i);
                cluster = .{ .start = i, .end = end, .glyphs = out.items.len, .pen = x };
            }
            // A character cut off at the end (a span ending inside it) is
            // the replacement character, not a decode of too few bytes.
            const want = utf8.seqLen(s[i]);
            const n = @min(want, s.len - i);
            const cp: u21 = if (n == want) std.unicode.utf8Decode(s[i .. i + n]) catch 0xfffd else 0xfffd;
            var id = f.id;
            var rf = primary;
            var g = rf.font.glyphIndex(if (cp == '\t') ' ' else cp);
            if (stack) |st| if (st.pick(self.run_fonts.items, if (cp == '\t') ' ' else cp)) |p| {
                id = p.id;
                rf = self.run_fonts.items[id];
                g = p.glyph;
            };
            if (g == 0 and cp >= 0x20) {
                if (self.db.fallback(cp, f.weight)) |face| {
                    const fid = self.runFont(face, size, style.italic, f.weight);
                    if (fid != 0xffff) {
                        id = fid;
                        rf = self.run_fonts.items[fid];
                        g = rf.font.glyphIndex(cp);
                    }
                }
            }
            if (g == 0 and cp > 0x20) if (ts.fallback_glyphs) |h| {
                // A missing mark can follow a base we've already emitted.
                // Replace all glyphs of that cluster when the host shapes it.
                if (!cluster.tried) {
                    cluster.tried = true;
                    const chars = s[cluster.start..cluster.end];
                    const w = if (chars.len <= std.math.maxInt(u16)) h.measure(h.ctx, chars, size) else 0;
                    if (w > 0) {
                        out.shrinkRetainingCapacity(cluster.glyphs);
                        try out.append(self.gpa, .{ .font = id, .glyph = 0, .x = cluster.pen, .y = 0, .index = @intCast(offset + cluster.start), .cluster_end = @intCast(offset + cluster.end), .advance = w, .host = @intCast(chars.len) });
                        x = cluster.pen + w;
                        prev = null;
                        i = cluster.end;
                        continue;
                    }
                }
            };
            const k = size / rf.font.units_per_em;
            const grid = self.gridded(ts, id, rf);
            // Tabular digits: each in a cell as wide as the widest, unkerned.
            const digit = style.tabular and cp >= '0' and cp <= '9';
            if (prev) |p| if (p.id == id and !digit and !p.digit) {
                const kern = rf.font.kerning(p.g, g) * k;
                // Grid-fitted glyphs keep to whole pixels, kerned too.
                const delta = if (grid) @round(kern * ts.scale) / ts.scale else kern;
                x += delta;
                if (out.items.len > 0) out.items[out.items.len - 1].advance += delta;
            };
            const adv = self.advanceOf(ts, rf, g, k, grid);
            var cell = adv;
            if (digit) for ("0123456789") |d| {
                cell = @max(cell, self.advanceOf(ts, rf, rf.font.glyphIndex(d), k, grid));
            };
            const advance = (cell + rf.embolden * size) * @as(f32, if (cp == '\t') 4 else 1);
            if (cp >= 0x20 or cp == '\t') try out.append(self.gpa, .{
                .font = id,
                .glyph = g,
                .x = x + (cell - adv) / 2,
                .y = 0,
                .index = @intCast(offset + i),
                .cluster_end = @intCast(offset + i + n),
                .advance = advance,
            });
            x += advance;
            prev = .{ .id = id, .g = g, .digit = digit };
            i += n;
        }
        return x;
    }

    /// Whether `rf` is drawn in a GDI mode on Windows: grid-fitted at one
    /// position per pixel (`positions`), so its pen moves by GDI's widths.
    /// Emboldened faces keep design advances plus their own widening.
    fn gridded(_: *Engine, ts: *System, id: u16, rf: atlas_mod.RunFont) bool {
        if (!native_windows or rf.embolden > 0) return false;
        return ts.atlas.positions(id, rf) == 1;
    }

    /// A glyph's advance in points: GDI's whole-pixel width when `grid`,
    /// else its design advance.
    fn advanceOf(_: *Engine, ts: *System, rf: atlas_mod.RunFont, g: u16, k: f32, grid: bool) f32 {
        if (grid) if (ts.atlas.native.gridAdvance(ts.gpa, rf, g, ts.scale) catch null) |px| return px / ts.scale;
        return rf.font.advance(g) * k;
    }

    pub fn glyph(self: *Engine, ts: *System, g: Glyph, bin: u8) ?Sprite {
        if (g.font >= self.run_fonts.items.len) return null;
        return ts.atlas.glyph(g.font, self.run_fonts.items[g.font], g.glyph, bin);
    }

    pub fn positions(self: *Engine, ts: *System, g: Glyph) u8 {
        if (g.font >= self.run_fonts.items.len) return 4;
        return ts.atlas.positions(g.font, self.run_fonts.items[g.font]);
    }

    pub fn wrap(_: *Engine, ts: *System, s: []const u8, style: types.TextStyle, spans: []const types.Span, max_width: f32) []const Line {
        const styled = rich.styled(spans);
        const k = System.key(s, style, (@as(u64, @intFromFloat(@max(0, @min(max_width, 1e6)))) + 2) ^ (if (styled) rich.spansHash(spans, 0, s.len) else 0));
        if (ts.wraps.get(ts.gpa, k)) |lines| return lines;
        const runs = if (styled) spans else &.{};
        const lay = ts.layoutAttributed(s, style, runs, 0, false);
        var lines: std.ArrayList(Line) = .empty;
        defer lines.deinit(ts.gpa);
        breakLines(ts.gpa, &lines, s, lay, @max(1, max_width)) catch {};
        if (lines.items.len == 0) lines.append(ts.gpa, .{ .start = 0, .end = 0, .width = 0 }) catch {};
        const rows = lines.toOwnedSlice(ts.gpa) catch return &.{};
        // A valid row within a failed paragraph could otherwise be reshaped
        // by DirectWrite at paint time. The wrap outlives the single-line cache.
        if (native_windows and ts.direct != null and !ts.atlas.native.unavailable) {
            for (rows) |*row| {
                const part = ts.layoutAttributed(s[row.start..row.end], style, runs, row.start, false);
                const saved = ts.gpa.create(Layout) catch continue;
                saved.* = .{ .width = part.width, .glyphs = ts.gpa.dupe(Glyph, part.glyphs) catch {
                    ts.gpa.destroy(saved);
                    continue;
                } };
                row.shaped = saved;
            }
        }
        return ts.wraps.put(ts.gpa, k, rows);
    }
};

/// The pen position at byte `at` of a layout.
fn xAt(lay: Layout, at: usize) f32 {
    for (lay.glyphs) |g| if (g.index >= at) return g.x;
    return lay.width;
}

/// Greedy line breaking over a shaped paragraph.
fn breakLines(gpa: std.mem.Allocator, lines: *std.ArrayList(Line), s: []const u8, lay: Layout, max: f32) !void {
    var start: usize = 0;
    while (start < s.len) {
        const x0 = xAt(lay, start);
        var end = start;
        var last_break: ?usize = null;
        var previous: u21 = 0;
        var i = start;
        while (i < s.len) {
            if (s[i] == '\n') {
                end = i;
                break;
            }
            const n = utf8.seqLen(s[i]);
            const next = @min(s.len, i + n);
            const current = cjk_break.codepoint(s[i..next]);
            if (i > start and cjk_break.between(previous, current)) last_break = i;
            previous = current;
            // A character that ends past the line, unless it is a space.
            if (s[i] != ' ' and xAt(lay, next) - x0 > max and i > start) {
                end = last_break orelse i;
                break;
            }
            if (s[i] == ' ' or s[i] == '-' or s[i] == '/') last_break = next;
            i = next;
            end = i;
        }
        const trimmed = std.mem.trimEnd(u8, s[start..end], " \t\r");
        try lines.append(gpa, .{ .start = start, .end = start + trimmed.len, .width = xAt(lay, start + trimmed.len) - x0 });
        var next_start = end;
        if (next_start < s.len and s[next_start] == '\n') next_start += 1;
        while (next_start < s.len and s[next_start] == ' ') next_start += 1;
        if (next_start == start) next_start += 1;
        start = next_start;
        if (start == s.len and end < s.len and s[end] == '\n') try lines.append(gpa, .{ .start = s.len, .end = s.len, .width = 0 });
    }
}

test "a character cut off at a string's end is shaped, not decoded short" {
    var ts = System.init(std.testing.allocator, .truetype);
    defer ts.deinit();
    // "a→" with the arrow's last byte gone, as a span can end.
    const w = ts.width("a\xe2\x86", .{ .size = 13 });
    try std.testing.expect(w > 0);
}

test "a closing mark takes the character before it to the next line" {
    var ts = System.init(std.testing.allocator, .truetype);
    defer ts.deinit();
    const s = "中文中文中文。";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(s, style) - ts.width("。", style) / 2);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("文。", s[lines[1].start..lines[1].end]);
}

test "ideographs after a Latin word fill the line instead of breaking at its space" {
    var ts = System.init(std.testing.allocator, .truetype);
    defer ts.deinit();
    const s = "连接 Agent 或 API，然后继续发送中文消息并等待回复完成";
    const first = "连接 Agent 或 API，然后继续";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(first, style) + 1);
    try std.testing.expect(lines.len >= 2);
    try std.testing.expectEqualStrings(first, s[lines[0].start..lines[0].end]);
}

test "Latin text still wraps only at spaces" {
    var ts = System.init(std.testing.allocator, .truetype);
    defer ts.deinit();
    const s = "alpha beta gamma";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width("alpha beta", style) + 1);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("gamma", s[lines[1].start..lines[1].end]);
}
