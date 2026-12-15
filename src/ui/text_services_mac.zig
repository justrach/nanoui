//! macOS AppKit native text services: NSSpellChecker spelling & autocorrect,
//! context menu with suggestions + Look Up ("Reveal in Dictionary"),
//! NSServicesMenuRequestor pasteboard send/return, and Writing Tools sync.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const text_services = @import("text_services.zig");
const text_spell = @import("text_spell.zig");
const textinput = @import("textinput.zig");
const wt_mac = @import("text_services_wt_mac.zig");
const Surface = @import("surface.zig").Surface;

const NSRange = textinput.NSRange;
const not_found: usize = @as(usize, std.math.maxInt(isize));
const pboard_utf8 = "public.utf8-plain-text";
const pboard_legacy = "NSStringPboardType";

const PendingSuggestion = struct {
    focus_id: u64 = 0,
    range: text_services.ByteRange = .{ .start = 0, .end = 0 },
    revision: u64 = 0,
    expected: [64]u8 = undefined,
    expected_len: usize = 0,
    replacement: [64]u8 = undefined,
    replacement_len: usize = 0,
};

pub const Host = struct {
    spell_tag: ?objc.NSInteger = null,
    pending: [5]PendingSuggestion = @splat(.{}),
    pending_count: usize = 0,
    wt: wt_mac.Host = .{},

    pub fn attach(h: *Host, s: *Surface) void {
        h.wt.attach(s);
    }

    pub fn afterFrame(h: *Host, s: *Surface) void {
        h.wt.sync(s);
        scanSpelling(s);
    }

    pub fn deinit(h: *Host, s: *Surface) void {
        h.wt.deinit(s);
        if (h.spell_tag) |tag| {
            const checker = objc.msg(objc.Object, objc.class("NSSpellChecker"), "sharedSpellChecker", .{});
            objc.msg(void, checker, "closeSpellDocumentWithTag:", .{tag});
            h.spell_tag = null;
        }
        h.pending_count = 0;
    }

    fn tagOf(h: *Host) objc.NSInteger {
        if (h.spell_tag) |t| return t;
        const t = objc.msg(objc.NSInteger, objc.class("NSSpellChecker"), "uniqueSpellDocumentTag", .{});
        h.spell_tag = t;
        return t;
    }
};

fn focusedOf(s: *Surface) ?@import("input.zig").FocusedText {
    return s.text_queue.focused(s.ctx.focused_text);
}

fn spellChecker() objc.Object {
    return objc.msg(objc.Object, objc.class("NSSpellChecker"), "sharedSpellChecker", .{});
}

fn languageObj(checker: objc.Object, language_opt: ?[]const u8) objc.Object {
    if (language_opt) |lang| return objc.nsString(lang);
    return objc.msg(objc.Object, checker, "language", .{});
}

/// Checks for the first misspelled range starting at UTF-8 `start_byte` in `f`.
/// Returns null on password fields or when spelling is disabled.
pub fn checkSpelling(s: *Surface, f: @import("input.zig").FocusedText, start_byte: usize, language_opt: ?[]const u8) ?text_services.ByteRange {
    if (text_services.isPassword(f, s.ctx.focused_password)) return null;
    if (!f.services.capabilities.allowsSpelling() or f.text.len == 0) return null;
    const pool = objc.Pool.push();
    defer pool.pop();
    const checker = spellChecker();
    const tag = s.text_services.tagOf();
    const lang = languageObj(checker, language_opt);
    const start16 = cf.utf16Offset(f.text, @min(start_byte, f.text.len));
    const word_count: ?*objc.NSInteger = null;
    const r = objc.msg(
        NSRange,
        checker,
        "checkSpellingOfString:startingAt:language:wrap:inSpellDocumentWithTag:wordCount:",
        .{ objc.nsString(f.text), start16, lang, objc.NO, tag, word_count },
    );
    if (r.location == not_found or r.length == 0) return null;
    const bytes = textinput.clampRange(f.text, r) orelse return null;
    return .{ .start = bytes[0], .end = bytes[1] };
}

/// After a frame: checks the focused text if it asks (`mark_spelling`) and
/// has changed since the last check.
fn scanSpelling(s: *Surface) void {
    const c = &s.ctx;
    const f = focusedOf(s) orelse return c.spellings.clear();
    if (text_services.isPassword(f, c.focused_password) or !f.services.capabilities.marksSpelling()) return c.spellings.clear();
    // A composition isn't words yet: checked when it is committed.
    if (f.marked != null or c.spellings.has(f.id, f.text)) return;
    var found: [text_spell.max_matches]text_services.ByteRange = undefined;
    text_spell.checked(c, f, found[0..misspelled(s, f, null, &found)]);
}

/// The misspelled words of `f`'s text, into `out`: of a long text, those
/// near the caret (`text_spell.scanWindow`). One NSString for them all.
pub fn misspelled(s: *Surface, f: @import("input.zig").FocusedText, language_opt: ?[]const u8, out: []text_services.ByteRange) usize {
    if (text_services.isPassword(f, s.ctx.focused_password) or !f.services.capabilities.allowsSpelling()) return 0;
    const w = text_spell.scanWindow(f.text, f.caret);
    const part = f.text[w.start..w.end];
    // Offsets are counted in UTF-8: text that isn't has none to give.
    if (part.len == 0 or !std.unicode.utf8ValidateSlice(part)) return 0;
    const pool = objc.Pool.push();
    defer pool.pop();
    const checker = spellChecker();
    const tag = s.text_services.tagOf();
    const lang = languageObj(checker, language_opt);
    const str = objc.nsString(part);
    const word_count: ?*objc.NSInteger = null;
    var n: usize = 0;
    var at: usize = 0;
    var at16: usize = 0;
    while (n < out.len and at < part.len) {
        const r = objc.msg(
            NSRange,
            checker,
            "checkSpellingOfString:startingAt:language:wrap:inSpellDocumentWithTag:wordCount:",
            .{ str, @as(objc.NSInteger, @intCast(at16)), lang, objc.NO, tag, word_count },
        );
        if (r.location == not_found or r.length == 0 or r.location < at16) break;
        const start = at + cf.byteOffset(part[at..], @intCast(r.location - at16));
        const end = start + cf.byteOffset(part[start..], @intCast(r.length));
        if (end <= at) break;
        out[n] = .{ .start = w.start + start, .end = w.start + end };
        n += 1;
        at = end;
        at16 = r.location + r.length;
    }
    return n;
}

/// Returns up to `max` AppKit spell-check guesses for `range` in `f`.
pub fn guessesForRange(
    s: *Surface,
    f: @import("input.zig").FocusedText,
    range: text_services.ByteRange,
    language_opt: ?[]const u8,
    arena: std.mem.Allocator,
    max: usize,
) [][]const u8 {
    if (text_services.isPassword(f, s.ctx.focused_password)) return &.{};
    if (!f.services.capabilities.allowsSpelling() or !range.validIn(f.text) or range.len() == 0) return &.{};
    const pool = objc.Pool.push();
    defer pool.pop();
    const checker = spellChecker();
    const tag = s.text_services.tagOf();
    const lang = languageObj(checker, language_opt);
    const a: usize = @intCast(cf.utf16Offset(f.text, range.start));
    const b: usize = @intCast(cf.utf16Offset(f.text, range.end));
    const arr = objc.msg(
        ?objc.Object,
        checker,
        "guessesForWordRange:inString:language:inSpellDocumentWithTag:",
        .{ NSRange{ .location = a, .length = b - a }, objc.nsString(f.text), lang, tag },
    ) orelse return &.{};
    const count = @min(max, objc.msg(objc.NSUInteger, arr, "count", .{}));
    const out = arena.alloc([]const u8, count) catch return &.{};
    var n: usize = 0;
    for (0..count) |i| {
        const str_obj = objc.msg(objc.Object, arr, "objectAtIndex:", .{i});
        out[n] = arena.dupe(u8, objc.fromNSString(str_obj)) catch break;
        n += 1;
    }
    return out[0..n];
}

/// Returns AppKit's top autocorrection for `range` when enabled, else null.
pub fn autocorrectForRange(
    s: *Surface,
    f: @import("input.zig").FocusedText,
    range: text_services.ByteRange,
    language_opt: ?[]const u8,
    arena: std.mem.Allocator,
) ?[]const u8 {
    if (text_services.isPassword(f, s.ctx.focused_password)) return null;
    if (!f.services.capabilities.allowsAutocorrect() or !range.validIn(f.text) or range.len() == 0) return null;
    const pool = objc.Pool.push();
    defer pool.pop();
    const checker = spellChecker();
    const tag = s.text_services.tagOf();
    const lang = languageObj(checker, language_opt);
    const a: usize = @intCast(cf.utf16Offset(f.text, range.start));
    const b: usize = @intCast(cf.utf16Offset(f.text, range.end));
    const corr = objc.msg(
        ?objc.Object,
        checker,
        "correctionForWordRange:inString:language:inSpellDocumentWithTag:",
        .{ NSRange{ .location = a, .length = b - a }, objc.nsString(f.text), lang, tag },
    ) orelse return null;
    return arena.dupe(u8, objc.fromNSString(corr)) catch null;
}

fn addMenuItem(m: objc.Object, title: []const u8, selector: [:0]const u8, target: ?objc.Object, tag_val: objc.NSInteger) void {
    const it = objc.msg(objc.Object, objc.alloc("NSMenuItem"), "initWithTitle:action:keyEquivalent:", .{
        objc.nsString(title), objc.sel(selector), objc.nsString(""),
    });
    defer objc.release(it);
    if (target) |tgt| objc.msg(void, it, "setTarget:", .{tgt});
    if (tag_val >= 0) objc.msg(void, it, "setTag:", .{tag_val});
    objc.msg(void, m, "addItem:", .{it});
}

fn storePending(h: *Host, f: @import("input.zig").FocusedText, range: text_services.ByteRange, guess: []const u8) ?usize {
    if (h.pending_count >= h.pending.len) return null;
    const expected = f.text[range.start..range.end];
    if (expected.len > 64 or guess.len > 64) return null;
    const idx = h.pending_count;
    h.pending[idx] = .{ .focus_id = f.id, .range = range, .revision = f.services.revision, .expected_len = expected.len, .replacement_len = guess.len };
    @memcpy(h.pending[idx].expected[0..expected.len], expected);
    @memcpy(h.pending[idx].replacement[0..guess.len], guess);
    h.pending_count += 1;
    return idx;
}

/// Builds an owned `NSMenu` for the current focus/selection with spelling
/// suggestions, "Look Up", and Cut/Copy/Paste/Select All. Caller must release.
pub fn buildMenu(s: *Surface, language_opt: ?[]const u8) objc.Object {
    const m = objc.new("NSMenu");
    const f_opt = focusedOf(s);
    const click_off: ?usize = if (f_opt) |f| text_services.indexForPoint(f, s.ctx.input.mouse, s.ctx.focused_password) else null;
    const spec = text_services.contextMenuSpec(f_opt, s.ctx.focused_password, s.ctx.selection.text.items.len, click_off);

    s.text_services.pending_count = 0;
    if (f_opt) |f| {
        if (spec.can_spelling) if (spec.spelling_range) |sr| {
            if (sr.validIn(f.text) and sr.len() > 0) {
                if (checkSpelling(s, f, sr.start, language_opt)) |miss| {
                    if (miss.start < sr.end and miss.end > sr.start) {
                        var arena = std.heap.ArenaAllocator.init(s.gpa);
                        defer arena.deinit();
                        const guesses = guessesForRange(s, f, miss, language_opt, arena.allocator(), 3);
                        for (guesses) |g| {
                            if (storePending(&s.text_services, f, miss, g)) |slot| {
                                addMenuItem(m, g, "applySpellingSuggestion:", s.nsview, @intCast(slot));
                            }
                        }
                        if (s.text_services.pending_count > 0)
                            objc.msg(void, m, "addItem:", .{objc.msg(objc.Object, objc.class("NSMenuItem"), "separatorItem", .{})});
                    }
                }
            }
        };
        if (spec.can_lookup) if (spec.lookup_range) |lr| {
            if (lr.validIn(f.text) and lr.len() > 0) {
                var title_buf: [80]u8 = undefined;
                const cap_end = @import("utf8.zig").floorBoundary(f.text, @min(lr.end, lr.start + 32));
                const snippet = f.text[lr.start..cap_end];
                const label = std.fmt.bufPrint(&title_buf, "Look Up \"{s}\"", .{snippet}) catch "Look Up";
                addMenuItem(m, label, "lookUpSelection:", s.nsview, -1);
                objc.msg(void, m, "addItem:", .{objc.msg(objc.Object, objc.class("NSMenuItem"), "separatorItem", .{})});
            }
        };
    }
    addMenuItem(m, "Cut", "cut:", null, -1);
    addMenuItem(m, "Copy", "copy:", null, -1);
    addMenuItem(m, "Paste", "paste:", null, -1);
    objc.msg(void, m, "addItem:", .{objc.msg(objc.Object, objc.class("NSMenuItem"), "separatorItem", .{})});
    addMenuItem(m, "Select All", "selectAll:", null, -1);
    return m;
}

/// Pops up the text context menu on screen when the surface is visible.
pub fn popMenu(s: *Surface) void {
    if (!s.visible()) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const m = buildMenu(s, null);
    defer objc.release(m);
    const at: objc.CGPoint = .{ .x = s.ctx.input.mouse.x, .y = s.ctx.input.mouse.y };
    _ = objc.msg(objc.BOOL, m, "popUpMenuPositioningItem:atLocation:inView:", .{ @as(?objc.Object, null), at, s.nsview });
}

pub const LookupTarget = struct { text: []const u8, point: objc.CGPoint };

/// Resolves the Look Up slice and view-space anchor point without showing UI.
pub fn lookupTarget(s: *Surface) ?LookupTarget {
    const f = focusedOf(s) orelse return null;
    if (text_services.isPassword(f, s.ctx.focused_password) or !f.services.capabilities.allowsLookup()) return null;
    const click_off = text_services.indexForPoint(f, s.ctx.input.mouse, s.ctx.focused_password);
    const spec = text_services.contextMenuSpec(f, s.ctx.focused_password, s.ctx.selection.text.items.len, click_off);
    const lr = spec.lookup_range orelse return null;
    if (!lr.validIn(f.text) or lr.len() == 0) return null;
    const rr = text_services.rectForRange(f, lr);
    return .{ .text = f.text[lr.start..lr.end], .point = .{ .x = rr.rect.x, .y = rr.rect.y + rr.rect.h } };
}

fn applySpellingSuggestion(obj: objc.Object, _: objc.SEL, sender: objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    const idx = objc.msg(objc.NSInteger, sender, "tag", .{});
    if (idx < 0 or @as(usize, @intCast(idx)) >= s.text_services.pending_count) return;
    const sug = s.text_services.pending[@intCast(idx)];
    const f = focusedOf(s) orelse return;
    if (text_services.isPassword(f, s.ctx.focused_password) or !f.services.capabilities.allowsSpelling()) return;
    if (f.id != sug.focus_id or f.services.revision != sug.revision) return;
    if (!sug.range.validIn(f.text)) return;
    const exp = sug.expected[0..sug.expected_len];
    if (!std.mem.eql(u8, f.text[sug.range.start..sug.range.end], exp)) return;
    s.text_services.pending_count = 0;
    textinput.pushReplacement(s, .{
        .start = sug.range.start,
        .end = sug.range.end,
        .text = sug.replacement[0..sug.replacement_len],
        .expected_revision = sug.revision,
        .expected_text = exp,
        .source = .spelling,
    });
}

fn lookUpSelection(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    if (!s.visible()) return;
    const tgt = lookupTarget(s) orelse return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const as = objc.msg(objc.Object, objc.class("NSAttributedString"), "alloc", .{});
    const attr_str = objc.msg(objc.Object, as, "initWithString:", .{objc.nsString(tgt.text)});
    defer objc.release(attr_str);
    objc.msg(void, obj, "showDefinitionForAttributedString:atPoint:", .{ attr_str, tgt.point });
}

fn supportedPasteboardType(t_obj: objc.Object) ?[:0]const u8 {
    const name = objc.fromNSString(t_obj);
    if (std.mem.eql(u8, name, pboard_utf8)) return pboard_utf8;
    if (std.mem.eql(u8, name, pboard_legacy)) return pboard_legacy;
    return null;
}

fn arrayHasSupportedType(arr: objc.Object) ?[:0]const u8 {
    const count = objc.msg(objc.NSUInteger, arr, "count", .{});
    for (0..count) |i| {
        const item = objc.msg(objc.Object, arr, "objectAtIndex:", .{i});
        if (supportedPasteboardType(item)) |t| return t;
    }
    return null;
}

fn validRequestor(obj: objc.Object, _: objc.SEL, send_type: ?objc.Object, return_type: ?objc.Object) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    if (send_type == null and return_type == null) return null;
    if (send_type) |st| if (supportedPasteboardType(st) == null) return null;
    if (return_type) |rt| if (supportedPasteboardType(rt) == null) return null;
    const f_opt = focusedOf(s);
    const pw = if (f_opt) |f| text_services.isPassword(f, s.ctx.focused_password) else s.ctx.focused_password;
    if (pw) return null;
    if (send_type != null) {
        if (f_opt) |f| {
            if (!f.services.capabilities.allowsServicesRead()) return null;
            if (text_services.selectedRange(f).len() == 0 and s.ctx.selection.text.items.len == 0) return null;
        } else if (s.ctx.selection.text.items.len == 0) return null;
    }
    if (return_type != null) {
        const f = f_opt orelse return null;
        if (!f.services.capabilities.allowsServicesWrite()) return null;
    }
    return obj;
}

fn writeSelectionToPasteboard(obj: objc.Object, _: objc.SEL, pboard: objc.Object, types: objc.Object) callconv(.c) objc.BOOL {
    const pool = objc.Pool.push();
    defer pool.pop();
    const s = objc.getZig(Surface, obj) orelse return objc.NO;
    const pb_type = arrayHasSupportedType(types) orelse return objc.NO;
    const f_opt = focusedOf(s);
    if (f_opt) |f| {
        if (text_services.isPassword(f, s.ctx.focused_password) or !f.services.capabilities.allowsServicesRead()) return objc.NO;
    } else if (s.ctx.focused_password) return objc.NO;
    const slice: []const u8 = if (f_opt) |f| blk: {
        const sel = text_services.selectedText(f, s.ctx.focused_password);
        break :blk if (sel.len > 0) sel else s.ctx.selection.text.items;
    } else s.ctx.selection.text.items;
    if (slice.len == 0) return objc.NO;
    _ = objc.msg(objc.NSInteger, pboard, "clearContents", .{});
    const type_str = objc.nsString(pb_type);
    const type_arr = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{type_str});
    _ = objc.msg(objc.NSInteger, pboard, "declareTypes:owner:", .{ type_arr, @as(?objc.Object, null) });
    return objc.msg(objc.BOOL, pboard, "setString:forType:", .{ objc.nsString(slice), type_str });
}

fn readSelectionFromPasteboard(obj: objc.Object, _: objc.SEL, pboard: objc.Object) callconv(.c) objc.BOOL {
    const pool = objc.Pool.push();
    defer pool.pop();
    const s = objc.getZig(Surface, obj) orelse return objc.NO;
    const f = focusedOf(s) orelse return objc.NO;
    if (text_services.isPassword(f, s.ctx.focused_password) or !f.services.capabilities.allowsServicesWrite()) return objc.NO;
    const str_obj = objc.msg(?objc.Object, pboard, "stringForType:", .{objc.nsString(pboard_utf8)}) orelse
        objc.msg(?objc.Object, pboard, "stringForType:", .{objc.nsString(pboard_legacy)}) orelse
        return objc.NO;
    const text = objc.fromNSString(str_obj);
    const sel = text_services.selectedRange(f);
    textinput.pushReplacement(s, .{
        .start = sel.start,
        .end = sel.end,
        .text = text,
        .expected_revision = f.services.revision,
        .expected_text = f.text[sel.start..sel.end],
        .source = .service,
    });
    return objc.YES;
}

pub const methods = [_]objc.Method{
    .{ .name = "applySpellingSuggestion:", .imp = &applySpellingSuggestion, .types = "v@:@" },
    .{ .name = "lookUpSelection:", .imp = &lookUpSelection, .types = "v@:@" },
    .{ .name = "validRequestorForSendType:returnType:", .imp = &validRequestor, .types = "@@:@@" },
    .{ .name = "writeSelectionToPasteboard:types:", .imp = &writeSelectionToPasteboard, .types = "c@:@@" },
    .{ .name = "readSelectionFromPasteboard:", .imp = &readSelectionFromPasteboard, .types = "c@:@" },
};
