//! Platform-free contract for custom text views participating in native text
//! services: UTF-8 range/point geometry, capability flags, stale-selection and
//! password exclusions, spelling/autocorrect/Services replacements, and Writing
//! Tools session tracking.
const std = @import("std");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const input = @import("input.zig");
const text_selection = @import("text_selection.zig");
const textfield = @import("textfield.zig");

pub const Replacement = input.Replacement;
pub const ReplacementSource = input.Source;

/// AppKit Writing Tools opt-in level (`NSWritingToolsBehavior` raw values).
pub const WritingToolsBehavior = enum(i8) {
    none = -1,
    default = 0,
    complete = 1,
    limited = 2,
};

/// Native text services a focused text view permits. Password views always deny
/// spell checking, autocorrection, Look Up, Services, and Writing Tools.
pub const Capabilities = struct {
    editable: bool = true,
    password: bool = false,
    /// Guesses for the word under a context menu.
    spelling: bool = true,
    /// The whole text is checked after it changes, for squiggles and screen
    /// readers (`FocusedText.misspellings`). Off unless asked for: a
    /// command line or a code view is not prose.
    mark_spelling: bool = false,
    autocorrect: bool = false,
    lookup: bool = true,
    services: bool = true,
    writing_tools: WritingToolsBehavior = .default,

    pub fn allowsSpelling(c: Capabilities) bool {
        return !c.password and c.editable and c.spelling;
    }

    pub fn marksSpelling(c: Capabilities) bool {
        return c.mark_spelling and c.allowsSpelling();
    }

    pub fn allowsAutocorrect(c: Capabilities) bool {
        return !c.password and c.editable and c.autocorrect;
    }

    pub fn allowsLookup(c: Capabilities) bool {
        return !c.password and c.lookup;
    }

    pub fn allowsServicesRead(c: Capabilities) bool {
        return !c.password and c.services;
    }

    pub fn allowsServicesWrite(c: Capabilities) bool {
        return !c.password and c.editable and c.services;
    }

    pub fn allowsWritingTools(c: Capabilities) WritingToolsBehavior {
        if (c.password or !c.editable) return .none;
        return c.writing_tools;
    }
};

/// A UTF-8 byte interval `[start, end)`.
pub const ByteRange = struct {
    start: usize,
    end: usize,

    pub fn len(r: ByteRange) usize {
        return r.end -| r.start;
    }

    /// True when `r` is ordered, within `text.len`, and ends lie on UTF-8 scalar boundaries.
    pub fn validIn(r: ByteRange, text: []const u8) bool {
        if (r.start > r.end or r.end > text.len) return false;
        return utf8.floorBoundary(text, r.start) == r.start and utf8.floorBoundary(text, r.end) == r.end;
    }

    /// Clamps and floors both endpoints onto UTF-8 scalar boundaries in `text`.
    pub fn clampIn(r: ByteRange, text: []const u8) ByteRange {
        const lo = utf8.floorBoundary(text, @min(r.start, r.end));
        const hi = utf8.floorBoundary(text, @max(r.start, r.end));
        return .{ .start = lo, .end = @max(lo, hi) };
    }
};

/// Screen/view-space bounding box returned for a requested byte range plus the
/// clamped range the rectangle covers.
pub const RangeRect = struct {
    rect: types.Rect,
    actual: ByteRange,
};

/// A run of a custom editor's text drawn in one style (`Callbacks.style_run`).
pub const StyleRun = struct {
    range: ByteRange,
    /// With the color it is drawn in set.
    style: types.TextStyle,
};

/// Callbacks and metadata a custom text view attaches to `FocusedText.services`.
pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    rect_for_range: ?*const fn (?*anyopaque, ByteRange) ?RangeRect = null,
    index_for_point: ?*const fn (?*anyopaque, types.Point) ?usize = null,
    /// For an editor that draws its text in more than one style: the run in
    /// one style that holds byte `offset`, for screen readers' text
    /// attributes (`access_range.runs`). Null, or no answer, is
    /// `FocusedText.style`.
    style_run: ?*const fn (?*anyopaque, usize) ?StyleRun = null,
    revision: u64 = 0,
    capabilities: Capabilities = .{},
};

/// A misspelled word location in a field's UTF-8 buffer.
pub const SpellMatch = struct {
    range: ByteRange,
    word: []const u8,
};

/// Outcome of validating a service/spelling/Writing Tools replacement.
pub const ValidationError = enum {
    ok,
    password_blocked,
    not_editable,
    stale_revision,
    stale_range,
    stale_text,
};

/// Returns true when either the context or the field's service capabilities mark it password-protected.
pub fn isPassword(f: input.FocusedText, focused_password: bool) bool {
    return focused_password or f.services.capabilities.password;
}

/// Validates a replacement against capabilities, revision, UTF-8 range, and expected slice.
pub fn validateReplacement(text: []const u8, revision: u64, caps: Capabilities, rep: input.Replacement) ValidationError {
    if (caps.password) return .password_blocked;
    if (!caps.editable) return .not_editable;
    if (rep.expected_revision) |rev| if (rev != revision) return .stale_revision;
    const br: ByteRange = .{ .start = rep.start, .end = rep.end };
    if (!br.validIn(text)) return .stale_range;
    if (rep.expected_text) |exp| if (!std.mem.eql(u8, text[br.start..br.end], exp)) return .stale_text;
    return .ok;
}

/// Applies a validated `TextOp.replace_range` to a stock `TextBuffer` and `EditState`.
pub fn applyReplacement(
    buffer: *textfield.TextBuffer,
    e: *input.EditState,
    rep: input.Replacement,
    filter: ?*const fn (u21) ?u21,
    password: bool,
    result: *textfield.Result,
) void {
    if (password and rep.source != .edit) return;
    const s = buffer.text();
    const br: ByteRange = .{ .start = rep.start, .end = rep.end };
    if (!br.validIn(s)) return;
    if (rep.expected_text) |exp| if (!std.mem.eql(u8, s[br.start..br.end], exp)) return;
    var fbuf: [1024]u8 = undefined;
    const t = if (filter) |f| textfield.filtered(f, rep.text, &fbuf) else rep.text;
    if (t.len == 0 and rep.text.len > 0) return;
    const n = buffer.replace(br.start, br.end, t);
    if (t.len > 0 and n == 0) return;
    e.caret = br.start + n;
    e.anchor = e.caret;
    e.marked = null;
    result.changed = true;
}

/// Validates and applies a replacement directly to an `ArrayList(u8)`-backed custom editor.
pub fn applyToList(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    revision: *u64,
    caret: *usize,
    anchor: *usize,
    marked: *?[2]usize,
    caps: Capabilities,
    rep: input.Replacement,
) ValidationError {
    const v = validateReplacement(buf.items, revision.*, caps, rep);
    if (v != .ok) return v;
    buf.replaceRange(gpa, rep.start, rep.end - rep.start, rep.text) catch return .stale_range;
    revision.* += 1;
    caret.* = rep.start + rep.text.len;
    anchor.* = caret.*;
    marked.* = null;
    return .ok;
}

/// Returns the clamped ordered selection range of `f`.
pub fn selectedRange(f: input.FocusedText) ByteRange {
    return (ByteRange{ .start = f.anchor, .end = f.caret }).clampIn(f.text);
}

/// Returns the selected UTF-8 slice of `f`, or empty for password fields or empty selections.
pub fn selectedText(f: input.FocusedText, focused_password: bool) []const u8 {
    if (isPassword(f, focused_password)) return "";
    const r = selectedRange(f);
    return f.text[r.start..r.end];
}

/// Resolves view-point bounding geometry for `range` using custom callbacks first,
/// falling back to clause/selection/caret rects reported by the frame.
pub fn rectForRange(f: input.FocusedText, range: ByteRange) RangeRect {
    const req = range.clampIn(f.text);
    if (f.services.rect_for_range) |cb| if (cb(f.services.ctx, req)) |rr| {
        return .{ .rect = rr.rect, .actual = rr.actual.clampIn(f.text) };
    };
    if (f.marked != null) if (f.clause_rect) |cr| {
        return .{ .rect = cr, .actual = req };
    };
    if (f.ends) |ends| {
        const sel = selectedRange(f);
        if (req.len() > 0 and std.meta.eql(req, sel)) {
            const same_line = @abs(ends[0].y - ends[1].y) < 0.5 and ends[1].x >= ends[0].x;
            const rect: types.Rect = if (same_line)
                .{ .x = ends[0].x, .y = ends[0].y, .w = ends[1].x - ends[0].x, .h = @max(ends[0].h, ends[1].h) }
            else
                ends[0];
            return .{ .rect = rect, .actual = req };
        }
    }
    return .{ .rect = f.caret_rect, .actual = .{ .start = req.start, .end = req.start } };
}

/// Resolves a view-point coordinate to a clamped UTF-8 byte offset via `index_for_point`.
pub fn indexForPoint(f: input.FocusedText, point: types.Point, focused_password: bool) ?usize {
    if (isPassword(f, focused_password)) return null;
    const cb = f.services.index_for_point orelse return null;
    const raw = cb(f.services.ctx, point) orelse return null;
    if (raw >= f.text.len) return f.text.len;
    return utf8.floorBoundary(f.text, raw);
}

fn isAllWhitespace(slice: []const u8) bool {
    if (slice.len == 0) return true;
    for (slice) |b| switch (b) {
        ' ', '\t', '\n', '\r' => {},
        else => return false,
    };
    return true;
}

/// Returns the non-whitespace word range around UTF-8 byte `offset`, or null if none.
pub fn wordAt(text: []const u8, offset: usize) ?ByteRange {
    if (text.len == 0) return null;
    const pos = utf8.floorBoundary(text, offset);
    if (pos < text.len) {
        const r = text_selection.wordRange(text, pos);
        if (!isAllWhitespace(text[r[0]..r[1]])) return .{ .start = r[0], .end = r[1] };
    }
    if (pos > 0) {
        const r = text_selection.wordRange(text, pos - 1);
        if (!isAllWhitespace(text[r[0]..r[1]])) return .{ .start = r[0], .end = r[1] };
    }
    return null;
}

/// Menu actions and target ranges computed for a context menu / Look Up / Services query.
pub const ContextMenuSpec = struct {
    can_cut: bool = false,
    can_copy: bool = false,
    can_paste: bool = false,
    can_select_all: bool = false,
    can_lookup: bool = false,
    can_services: bool = false,
    can_spelling: bool = false,
    lookup_range: ?ByteRange = null,
    spelling_range: ?ByteRange = null,
};

/// Computes context-menu, Look Up, Services, and spelling availability from focus,
/// password state, and selection/click location.
pub fn contextMenuSpec(
    f_opt: ?input.FocusedText,
    focused_password: bool,
    page_selection_len: usize,
    click_offset: ?usize,
) ContextMenuSpec {
    const ft = f_opt orelse return .{
        .can_copy = page_selection_len > 0,
        .can_services = page_selection_len > 0,
    };
    const pw = isPassword(ft, focused_password);
    if (pw) return .{
        .can_paste = ft.services.capabilities.editable,
        .can_select_all = ft.text.len > 0,
    };
    const sel = selectedRange(ft);
    const has_sel = sel.len() > 0;
    const caps = ft.services.capabilities;
    const probe = if (click_offset) |off| utf8.floorBoundary(ft.text, off) else sel.start;
    const word = wordAt(ft.text, probe);
    const lookup_r: ?ByteRange = if (caps.allowsLookup()) (if (has_sel) sel else word) else null;
    const spell_r: ?ByteRange = if (caps.allowsSpelling()) word else null;
    const can_read_svc = caps.allowsServicesRead() and (has_sel or page_selection_len > 0);
    const can_write_svc = caps.allowsServicesWrite();
    return .{
        .can_cut = caps.editable and has_sel,
        .can_copy = has_sel or page_selection_len > 0,
        .can_paste = caps.editable,
        .can_select_all = ft.text.len > 0,
        .can_lookup = lookup_r != null,
        .can_services = can_read_svc or can_write_svc,
        .can_spelling = spell_r != null,
        .lookup_range = lookup_r,
        .spelling_range = spell_r,
    };
}

/// AppKit Writing Tools coordinator state (`NSWritingToolsCoordinatorState` raw values).
pub const WritingToolsState = enum(i8) {
    inactive = 0,
    noninteractive = 1,
    interactive_resting = 2,
    interactive_streaming = 3,
};

/// Tracks an active Writing Tools context relative to focused view identity,
/// document revision, and password exclusions.
pub const WritingToolsSession = struct {
    pub const Snapshot = struct {
        context_id: u64,
        focus_id: u64,
        range: ByteRange,
        revision: u64,
    };

    active: bool = false,
    next_id: u64 = 1,
    context_id: u64 = 0,
    focus_id: u64 = 0,
    scope_range: ByteRange = .{ .start = 0, .end = 0 },
    revision: u64 = 0,
    state: WritingToolsState = .inactive,

    /// Starts a context for `f` over the full text or current selection unless excluded.
    pub fn begin(s: *WritingToolsSession, f: input.FocusedText, focused_password: bool, whole_document: bool) ?Snapshot {
        if (isPassword(f, focused_password) or f.services.capabilities.allowsWritingTools() == .none) return null;
        const sel = selectedRange(f);
        const range: ByteRange = if (!whole_document and sel.len() > 0) sel else .{ .start = 0, .end = f.text.len };
        s.context_id = s.next_id;
        s.next_id += 1;
        s.focus_id = f.id;
        s.scope_range = range;
        s.revision = f.services.revision;
        s.active = true;
        return .{
            .context_id = s.context_id,
            .focus_id = s.focus_id,
            .range = s.scope_range,
            .revision = s.revision,
        };
    }

    /// Converts a session-relative replacement into a validated document `Replacement`,
    /// or returns null if the context, focus, revision, or password state is invalid.
    pub fn planReplacement(
        s: *const WritingToolsSession,
        f: input.FocusedText,
        focused_password: bool,
        context_id: u64,
        rel_range: ByteRange,
        replacement: []const u8,
    ) ?input.Replacement {
        if (isPassword(f, focused_password) or f.services.capabilities.allowsWritingTools() == .none) return null;
        if (!s.active or s.context_id != context_id or s.focus_id != f.id) return null;
        if (s.revision != f.services.revision) return null;
        if (!s.scope_range.validIn(f.text)) return null;
        if (rel_range.start > rel_range.end) return null;
        const start = s.scope_range.start +| rel_range.start;
        const end = s.scope_range.start +| rel_range.end;
        if (end > s.scope_range.end or start > end) return null;
        const doc_range: ByteRange = .{ .start = start, .end = end };
        if (!doc_range.validIn(f.text)) return null;
        return .{
            .start = doc_range.start,
            .end = doc_range.end,
            .text = replacement,
            .expected_revision = s.revision,
            .expected_text = f.text[doc_range.start..doc_range.end],
            .source = .writing_tools,
        };
    }

    /// Updates session scope/revision immediately after an accepted in-session replacement.
    pub fn noteApplied(s: *WritingToolsSession, new_revision: u64, rel_range: ByteRange, replacement_len: usize) void {
        if (!s.active) return;
        s.revision = new_revision;
        const old_len = rel_range.len();
        s.scope_range.end = s.scope_range.end - old_len + replacement_len;
    }

    /// Converts a session-relative selection range to valid document UTF-8 byte offsets.
    pub fn planSelection(
        s: *const WritingToolsSession,
        f: input.FocusedText,
        focused_password: bool,
        context_id: u64,
        rel_range: ByteRange,
    ) ?ByteRange {
        if (isPassword(f, focused_password) or f.services.capabilities.allowsWritingTools() == .none) return null;
        if (!s.active or s.context_id != context_id or s.focus_id != f.id) return null;
        if (s.revision != f.services.revision) return null;
        if (!s.scope_range.validIn(f.text)) return null;
        if (rel_range.start > rel_range.end) return null;
        const start = s.scope_range.start +| rel_range.start;
        const end = s.scope_range.start +| rel_range.end;
        if (end > s.scope_range.end or start > end) return null;
        const doc_range: ByteRange = .{ .start = start, .end = end };
        if (!doc_range.validIn(f.text)) return null;
        return doc_range;
    }

    pub fn setState(s: *WritingToolsSession, st: WritingToolsState) void {
        s.state = st;
        if (st == .inactive) s.active = false;
    }

    /// Checks whether an active session must be stopped because focus changed, moved
    /// to a password/non-editable view, or the underlying revision changed externally.
    pub fn sync(s: *WritingToolsSession, f_opt: ?input.FocusedText, focused_password: bool) bool {
        if (!s.active) return false;
        const f = f_opt orelse {
            s.reset();
            return true;
        };
        if (isPassword(f, focused_password) or
            f.services.capabilities.allowsWritingTools() == .none or
            f.id != s.focus_id or
            f.services.revision != s.revision or
            !s.scope_range.validIn(f.text))
        {
            s.reset();
            return true;
        }
        return false;
    }

    pub fn reset(s: *WritingToolsSession) void {
        s.active = false;
        s.context_id = 0;
        s.focus_id = 0;
        s.scope_range = .{ .start = 0, .end = 0 };
        s.revision = 0;
        s.state = .inactive;
    }
};

test {
    _ = @import("tests_text_services.zig");
}
