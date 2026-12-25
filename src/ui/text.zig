//! Text, whichever system shapes it: CoreText on macOS and iOS (`text_mac.zig`),
//! Pango on GTK, nanoui's TrueType reader elsewhere (`text_tt.zig`), or there too
//! when built with `-Dportable=true` (to test that path on a Mac). All
//! give the same interface: fonts, shaped and wrapped layouts, carets, and
//! the glyph atlas.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const types = @import("types.zig");
const visual = @import("text_visual.zig");
const selection = @import("text_selection.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const Text = @import("content.zig").Content.Text;

/// Hosts using the CPU-accessible atlas and renderer.
pub const portable = options.portable or !(builtin.os.tag == .macos or builtin.os.tag == .ios);
const impl = if (portable) @import("text_system.zig") else @import("text_mac.zig");

pub const TextSystem = impl.TextSystem;
pub const Font = impl.Font;
pub const Glyph = impl.Glyph;
pub const Layout = impl.Layout;
pub const Line = impl.Line;
pub const Atlas = impl.Atlas;
pub const Sprite = impl.Sprite;
pub const subpixel_bins = impl.subpixel_bins;
pub const rich = impl.rich;

const has_geometry = portable and impl.has_geometry;

/// A snapshot for a font chooser. The list and its strings live in `arena`.
/// Enumerate on demand, since this can scan the host's font directories.
pub fn fontFamilies(c: *Context, arena: std.mem.Allocator) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try c.text.listFamilies(arena, &names);
    std.mem.sortUnstable([]const u8, names.items, {}, familyLessThan);
    // A file-backed database can have many weights and styles per family.
    var n: usize = 0;
    for (names.items) |name| {
        if (name.len == 0 or (n > 0 and std.ascii.eqlIgnoreCase(names.items[n - 1], name))) continue;
        names.items[n] = name;
        n += 1;
    }
    return names.items[0..n];
}

fn familyLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.orderIgnoreCase(a, b) == .lt;
}

/// Nodes borrow wrapped lines during build. A later change of zoom or
/// fonts invalidates that borrow before measurement, paint or accessibility.
pub const LayoutRef = struct {
    ptr: ?*const Layout = null,
    generation: u64 = 0,

    pub fn get(ref: LayoutRef, ts: *const TextSystem) ?Layout {
        if (ref.generation != ts.wraps.generation) return null;
        return (ref.ptr orelse return null).*;
    }
};

/// No storage in field lines on hosts that reshape each row for drawing.
pub const Wrapped = struct {
    saved: if (has_geometry) LayoutRef else void = if (has_geometry) .{} else {},

    pub fn init(ts: *const TextSystem, line: Line) Wrapped {
        if (!has_geometry) return .{};
        return .{ .saved = .{ .ptr = line.shaped, .generation = ts.wraps.generation } };
    }

    pub fn ref(w: Wrapped) LayoutRef {
        return if (has_geometry) w.saved else .{};
    }
};

/// The nearest byte offset in a shaped line.
pub fn indexAt(lay: Layout, x: f32, len: usize) usize {
    if (has_geometry) if (lay.geometry) |n| return n.hit(x);
    if (lay.glyphs.len == 0) return len;
    return @min(len, visual.nearest(lay.glyphs, x));
}

/// Native hit tests can return a scalar inside an extended grapheme.
pub fn hit(lay: Layout, x: f32, s: []const u8) usize {
    const at = indexAt(lay, x, s.len);
    const pair = selection.graphemeRange(s, at);
    if (at == pair[0]) return at;
    return if (@abs(xAt(lay, pair[0]) - x) <= @abs(xAt(lay, pair[1]) - x)) pair[0] else pair[1];
}

/// A logical byte range can cover several separate rectangles in visual order.
pub const Ranges = struct {
    native: ?(if (has_geometry) impl.GeometryRanges else void) = null,
    index: usize = 0,
    single: ?[2]f32 = null,
    segments: ?visual.Segments = null,

    pub fn next(r: *Ranges) ?[2]f32 {
        if (has_geometry) if (r.native) |n| {
            if (r.index < n.count) {
                defer r.index += 1;
                return n.get(r.index);
            }
        };
        if (r.segments) |*it| if (it.next()) |span| return span;
        defer r.single = null;
        return r.single;
    }

    pub fn deinit(r: Ranges) void {
        if (has_geometry) if (r.native) |v| v.deinit();
    }

    fn between(a: f32, b: f32, past: f32) Ranges {
        return .{ .single = .{ @min(a, b), @max(a, b) + past } };
    }
};

pub fn ranges(lay: Layout, lo: usize, hi: usize, past: f32) Ranges {
    if (has_geometry) if (lay.geometry) |n| {
        if (hi > lo) {
            var r: Ranges = .{ .native = n.ranges(lo, hi) };
            if (past > 0) {
                const x = n.caret(hi);
                r.single = if (x == 0 and lay.width > 0) .{ -past, 0 } else .{ x, x + past };
            }
            return r;
        }
    };
    if (hi > lo and visual.hasRtl(lay.glyphs)) {
        const x = xAt(lay, hi);
        return .{
            .segments = .init(lay.glyphs, lo, hi),
            .single = if (past == 0) null else if (x == 0) .{ -past, 0 } else .{ x, x + past },
        };
    }
    return .between(xAt(lay, lo), xAt(lay, hi), past);
}

/// CoreText has insertion points inside ligatures that cannot be recovered
/// from the glyph array. Preserve the same positions as the field caret.
pub fn fieldRanges(ts: *TextSystem, saved: LayoutRef, s: []const u8, style: types.TextStyle, lo: usize, hi: usize, past: f32) Ranges {
    const lay = saved.get(ts) orelse ts.layout(s, style);
    if (!portable) {
        const a = ts.caretX(s, style, lo);
        const b = ts.caretX(s, style, hi);
        if (hi <= lo or !visual.hasRtl(lay.glyphs)) return .between(a, b, past);
        var r = ranges(lay, lo, hi, past);
        r.segments.?.from = a;
        r.segments.?.to = b;
        return r;
    }
    return ranges(lay, lo, hi, past);
}

pub const ellipsis = "…";
const fits_head = std.math.maxInt(u32);
const max_truncates = 4096;
const max_layouts = 4096;
const max_wraps = 2048;

pub const Cut = struct {
    head: u32,
    tail: u32,
};

pub fn warmCaches(ts: *TextSystem) void {
    if (ts.layouts.capacity() < 8192) ts.layouts.ensureTotalCapacity(ts.gpa, 8192) catch {};
    if (ts.previous.capacity() < 8192) ts.previous.ensureTotalCapacity(ts.gpa, 8192) catch {};
    if (ts.wraps.current.capacity() < 4096) ts.wraps.current.ensureTotalCapacity(ts.gpa, 4096) catch {};
    if (ts.atlas.sprites.capacity() < 4096) ts.atlas.sprites.ensureTotalCapacity(ts.gpa, 4096) catch {};
    if (ts.atlas.symbols.capacity() < 512) ts.atlas.symbols.ensureTotalCapacity(ts.gpa, 512) catch {};
    if (!portable and ts.atlas.pixels.capacity < 16384) ts.atlas.pixels.ensureTotalCapacity(ts.gpa, 16384) catch {};
}

/// The settings a view may change put back as `init` left them (zoom,
/// line rules), what was found and shaped kept unless they changed: a
/// text system lent to another Tester (`Tester.Shared`).
pub fn restoreDefaults(ts: *TextSystem) void {
    ts.setZoom(1);
    if (ts.wrap_rule == .typesetter and ts.baseline_rule == .font_line and ts.glyph_snap == .nearest) return;
    ts.wrap_rule = .typesetter;
    ts.baseline_rule = .font_line;
    ts.glyph_snap = .nearest;
    ts.dropCaches();
}

/// Retains recently shaped layouts across frames up to `max_layouts` so
/// scrolling and search filtering do not re-allocate glyph slices on steady frames.
pub fn retainLayouts(_: *TextSystem) void {}

fn cutKey(ts: *const TextSystem, t: *const Text, s: []const u8, start: usize, room: f32, mode: u2) u64 {
    // A change of fonts, zoom, span styles or even a fraction of a point
    // can make a previously fitting cut too wide.
    const width: u32 = @bitCast(@max(0, room));
    // Keep generation and mode separate so changing both cannot cancel out.
    const params = [_]u64{ ts.wraps.generation, width, mode };
    var extra = std.hash.Wyhash.hash(0, std.mem.asBytes(&params));
    if (rich.styled(t.spans)) extra = types.mixId(extra, rich.spansHash(t.spans, start, start + s.len));
    return TextSystem.key(s, t.style, extra);
}

// ponytail: 4096-entry flat truncation cache cleared on overflow; upgrade to segmented LRU if >4k distinct cuts/frame.
fn putCut(c: *Context, k: u64, cut: Cut) void {
    if (c.truncates.capacity() < max_truncates) c.truncates.ensureTotalCapacity(c.gpa, max_truncates) catch {};
    if (c.truncates.count() >= max_truncates) c.truncates.clearRetainingCapacity();
    c.truncates.put(c.gpa, k, cut) catch {};
}

pub fn xAt(lay: Layout, at: usize) f32 {
    if (has_geometry) if (lay.geometry) |n| return n.caret(at);
    return glyphX(lay, at);
}

fn glyphX(lay: anytype, at: usize) f32 {
    return visual.edges(lay.glyphs, at).x(false) orelse lay.width;
}

fn prefixFromLayout(lay: Layout, s: []const u8, avail: f32) u32 {
    if (avail <= 0 or lay.glyphs.len == 0) return 0;
    var best: u32 = 0;
    var pen: f64 = 0;
    for (lay.glyphs, 0..) |g, i| {
        pen += g.advance;
        if (pen > avail) break;
        if (i + 1 == lay.glyphs.len or lay.glyphs[i + 1].index != g.index)
            best = @min(g.cluster_end, @as(u32, @intCast(s.len)));
    }
    while (best > 0 and best < s.len and s[best] & 0xC0 == 0x80) best -= 1;
    return best;
}

pub fn lineLayout(ts: *TextSystem, s: []const u8, style: types.TextStyle, spans: []const types.Span, start: usize) Layout {
    if (rich.styled(spans)) return rich.layout(ts, s, style, spans, start);
    return ts.layout(s, style);
}

fn displayed(c: *Context, t: *const Text, s: []const u8, start: usize, cut: Cut) Layout {
    const spans = if (rich.styled(t.spans)) cutSpans(c, t.spans, start, s.len, cut) else &.{};
    return lineLayout(c.text, splice(c, s, cut), t.style, spans, start);
}

fn computeCut(c: *Context, t: *const Text, s: []const u8, start: usize, original: Layout, el_w: f32, middle: bool, room: f32) Cut {
    const len: u32 = @intCast(s.len);
    var cut: Cut = .{ .head = len, .tail = len };
    const pango = portable and impl.supports_pango and original.geometry != null;
    const reshape = !pango and ((has_geometry and original.geometry != null) or visual.hasRtl(original.glyphs));
    if (portable and impl.supports_pango and pango) {
        if (original.geometry.?.quickCut(s, room, el_w, middle)) |quick| {
            cut = quick;
            cut.head = ceilGrapheme(s, cut.head);
        } else {
            // A clamped last row may fit by itself. Include the required dots
            // before asking which bytes to omit, even after invisible runs.
            const lay = if (original.width <= room) displayed(c, t, s, start, cut) else original;
            if (lay.width <= room) return cut;
            if (lay.geometry) |n| if (n.ellipsize(room, middle)) |omitted| {
                cut.head = ceilGrapheme(s, @min(omitted.head, len));
                cut.tail = ceilGrapheme(s, @min(omitted.tail, len));
            };
        }
    } else if (reshape) {
        // A logical prefix can span disjoint visual ranges. Measure the
        // reshaped result, keeping both ends for middle truncation.
        if (middle) {
            const mid = ceilGrapheme(s, len / 2);
            cut = .{ .head = mid, .tail = mid };
        }
    } else {
        cut = logicalCut(original, el_w, s, middle, room);
        cut.head = @intCast(selection.graphemeRange(s, cut.head)[0]);
        cut.tail = ceilGrapheme(s, cut.tail);
        if (!rich.styled(t.spans)) return cut;
    }
    if (displayed(c, t, s, start, cut).width <= room) return cut;

    // A broken Arabic join or a different font for the dots can widen the
    // result. Try one fewer cluster, then bisect instead of shaping every
    // prefix. Give the suffix of a middle cut priority.
    const suffix = len - cut.tail;
    var high = cut.head + suffix;
    var low: u32 = 0;
    var best: Cut = .{ .head = 0, .tail = len };
    var keep = high -| 1;
    while (keep > low) : (keep = low + (high - low) / 2) {
        const next: Cut = if (middle and reshape)
            .{ .head = @intCast(selection.graphemeRange(s, keep / 2)[0]), .tail = ceilGrapheme(s, len - (keep - keep / 2)) }
        else if (keep >= suffix)
            .{ .head = @intCast(selection.graphemeRange(s, keep - suffix)[0]), .tail = cut.tail }
        else
            .{ .head = 0, .tail = ceilGrapheme(s, len - keep) };
        if (displayed(c, t, s, start, next).width <= room) {
            best = next;
            low = keep;
        } else high = keep;
    }
    return best;
}

fn ceilGrapheme(s: []const u8, at: u32) u32 {
    if (at == 0 or at == s.len) return at;
    if (std.ascii.isPrint(s[at - 1]) and std.ascii.isPrint(s[at])) return at;
    return @intCast(selection.graphemeRange(s, at - 1)[1]);
}

fn logicalCut(lay: Layout, el_w: f32, s: []const u8, middle: bool, room: f32) Cut {
    const avail = room - el_w - 0.5;
    if (!middle) return .{ .head = prefixFromLayout(lay, s, avail), .tail = @intCast(s.len) };
    const head = prefixFromLayout(lay, s, avail * 0.5);
    const left = avail - glyphX(lay, head);
    var tail: u32 = @intCast(s.len);
    if (left > 0) {
        var pen: f64 = 0;
        for (lay.glyphs, 0..) |g, i| {
            if (g.index >= head and lay.width - pen <= left and (i == 0 or lay.glyphs[i - 1].index != g.index)) {
                tail = g.index;
                break;
            }
            pen += g.advance;
        }
        while (tail < s.len and s[tail] & 0xC0 == 0x80) tail += 1;
    }
    return .{ .head = head, .tail = tail };
}

fn splice(c: *Context, s: []const u8, cut: Cut) []const u8 {
    const head = @min(s.len, cut.head);
    const tail = @min(s.len, @max(head, cut.tail));
    const out = c.alloc().alloc(u8, head + ellipsis.len + (s.len - tail)) catch return s;
    @memcpy(out[0..head], s[0..head]);
    @memcpy(out[head..][0..ellipsis.len], ellipsis);
    if (tail < s.len) @memcpy(out[head + ellipsis.len ..], s[tail..]);
    return out;
}

/// Keep paragraph offsets before the cut. The suffix moves behind a
/// base-style ellipsis, even if a single span crossed both cut edges.
fn cutSpans(c: *Context, spans: []const types.Span, start: usize, len: usize, cut: Cut) []const types.Span {
    if (spans.len == 0) return &.{};
    const head: u32 = @intCast(start + cut.head);
    // A nested span may end before the one containing it.
    for (spans) |sp| {
        if (sp.end > head) break;
    } else return spans;
    const tail: u32 = @intCast(start + cut.tail);
    const end: u32 = @intCast(start + len);
    var kept: std.ArrayList(types.Span) = .empty;
    for (spans) |sp| {
        if (sp.start >= head) continue;
        var left = sp;
        left.end = @min(sp.end, head);
        kept.append(c.alloc(), left) catch return &.{};
    }
    if (tail < end) for (spans) |sp| {
        if (sp.end <= tail or sp.start >= end) continue;
        var right = sp;
        const after = head + @as(u32, @intCast(ellipsis.len));
        right.start = after + (sp.start -| tail);
        right.end = after + (@min(sp.end, end) - tail);
        kept.append(c.alloc(), right) catch return &.{};
    };
    return kept.items;
}

fn sliceLayout(c: *Context, lay: Layout, el: Layout, cut: Cut) LayoutRef {
    // Splicing visual runs would leave their clusters in the old paragraph.
    if (has_geometry and lay.geometry != null) return .{};
    const saved = c.alloc().create(Layout) catch return .{};
    saved.* = sliceGlyphs(c.alloc(), lay, el, cut) orelse return .{};
    return .{ .ptr = saved, .generation = c.text.wraps.generation };
}

/// `lay` with the bytes `cut` removes replaced by the ellipsis's glyphs `el`.
/// Glyphs are copied whole, so what a text system adds to them (a
/// host-drawn cluster's length, `Glyph.host`) survives the cut.
pub fn sliceGlyphs(gpa: std.mem.Allocator, lay: anytype, el: @TypeOf(lay), cut: Cut) ?@TypeOf(lay) {
    const G = @typeInfo(@TypeOf(lay.glyphs)).pointer.child;
    if (@hasField(G, "cluster_end")) for (lay.glyphs) |g| {
        if (g.rtl or (g.index < cut.head and g.cluster_end > cut.head) or
            (g.index < cut.tail and g.cluster_end > cut.tail)) return null;
    };
    var head_n: usize = 0;
    for (lay.glyphs) |g| {
        if (g.index < cut.head) head_n += 1 else break;
    }
    var tail_start: usize = lay.glyphs.len;
    for (lay.glyphs, 0..) |g, i| {
        if (g.index >= cut.tail) {
            tail_start = i;
            break;
        }
    }
    const tail_n = lay.glyphs.len - tail_start;
    const out = gpa.alloc(G, head_n + el.glyphs.len + tail_n) catch return null;
    @memcpy(out[0..head_n], lay.glyphs[0..head_n]);
    const head_x = glyphX(lay, cut.head);
    for (el.glyphs, 0..) |g, i| {
        var o = g;
        o.x = head_x + g.x;
        o.index = cut.head;
        if (@hasField(G, "cluster_end")) o.cluster_end = cut.head + @as(u32, ellipsis.len);
        out[head_n + i] = o;
    }
    const tail_x = glyphX(lay, cut.tail);
    const dx = head_x + el.width - tail_x;
    const di: u32 = cut.head + @as(u32, @intCast(ellipsis.len));
    for (lay.glyphs[tail_start..], 0..) |g, i| {
        var o = g;
        o.x = g.x + dx;
        o.index = g.index - cut.tail + di;
        if (@hasField(G, "cluster_end")) o.cluster_end = g.cluster_end - cut.tail + di;
        out[head_n + el.glyphs.len + i] = o;
    }
    return .{ .width = head_x + el.width + (lay.width - tail_x), .glyphs = out };
}

/// Cuts text box `index` to `w` points (its padding included) if it is wider.
pub fn fit(c: *Context, index: u32, w: f32) void {
    const n = c.node(index);
    const t = &n.content.text;
    if (t.str.len == 0) return;
    const room = w - n.style.padding.horizontal();
    const middle = t.style.truncate == .middle;
    const k = cutKey(c.text, t, t.str, 0, room, if (middle) 1 else 0);
    const cached = c.truncates.get(k);
    if (cached) |cut| if (cut.head == fits_head) return;
    const lay = lineLayout(c.text, t.str, t.style, t.spans, 0);
    if (cached == null and lay.width <= room + 0.5) {
        putCut(c, k, .{ .head = fits_head, .tail = 0 });
        return;
    }
    const el = c.text.layout(ellipsis, t.style);
    const cut = cached orelse computeCut(c, t, t.str, 0, lay, el.width, middle, room);
    if (cached == null) putCut(c, k, cut);
    if (!rich.styled(t.spans)) t.cut_lay = sliceLayout(c, lay, el, cut);
    t.spans = cutSpans(c, t.spans, 0, t.str.len, cut);
    cutTo(t, splice(c, t.str, cut));
}

/// Wrapped text box `index` cut to `TextStyle.max_lines`.
pub fn fitLines(c: *Context, index: u32, w: f32) void {
    const n = c.node(index);
    const t = &n.content.text;
    if (!t.style.wrap or t.lines.len == 0) return;
    const last = t.lines[t.lines.len - 1];
    if (std.mem.trim(u8, t.str[last.end..], " \t\r\n").len == 0) return;
    const sub = t.str[last.start..last.end];
    const room = w - n.style.padding.horizontal();
    const k = cutKey(c.text, t, sub, last.start, room, 2);
    const cut = c.truncates.get(k) orelse blk: {
        // A soft wrap suppresses the last space and can add a hyphen.
        // Measure this new line with neither adjustment before adding "…".
        const lay = lineLayout(c.text, sub, t.style, t.spans, last.start);
        const el = c.text.layout(ellipsis, t.style);
        const computed = computeCut(c, t, sub, last.start, lay, el.width, false, room);
        putCut(c, k, computed);
        break :blk computed;
    };
    const tail = splice(c, sub, cut);
    const a = c.alloc();
    const str = a.alloc(u8, last.start + tail.len) catch return;
    const lines = a.dupe(Line, t.lines) catch return;
    @memcpy(str[0..last.start], t.str[0..last.start]);
    @memcpy(str[last.start..], tail);
    t.spans = cutSpans(c, t.spans, last.start, sub.len, cut);
    const width = lineLayout(c.text, tail, t.style, t.spans, last.start).width;
    lines[lines.len - 1] = .{ .start = last.start, .end = str.len, .width = width };
    cutTo(t, str);
    t.lines = lines;
}

/// Puts `cut` in place of text `t`'s string, keeping the string it replaces
/// for screen readers (`whole`): the first, if the text is cut again.
fn cutTo(t: *Text, cut: []const u8) void {
    if (t.whole.len == 0) t.whole = t.str;
    t.str = cut;
}
