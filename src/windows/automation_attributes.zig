//! UI Automation text attributes of a text range: its value over the range
//! (`GetAttributeValue`), UIA's mixed value where the range's style runs
//! differ (`access_range.runs`), and the run `FindAttribute` finds.
const std = @import("std");
const access = @import("../ui/access.zig");
const access_range = @import("../ui/access_range.zig");
const w = @import("win32.zig");
const model = @import("automation_model.zig");
const core = @import("automation.zig");
const annotations = @import("automation_annotations.zig");

const HR = core.HR;
const ok = core.ok;
const ByteRange = access_range.ByteRange;
const A = model.TextAttributeId;

/// Attribute `id` of `range` (bytes) of `item`'s text: a font attribute
/// from its style runs, its annotation types from its misspellings, its
/// read-only state, the caret's place. UIA's not-supported object for an
/// attribute not kept, or for text that is not focused (only its
/// read-only state is known then). The caller owns what `out` holds.
pub fn value(s: *core.Surface, item: access.Element, range: ByteRange, id: i32, arena: std.mem.Allocator, out: *core.Variant) HR {
    out.* = .{};
    if (id == A.annotation_types) return annotations.types(&s.ctx, item.id, range, out) orelse notSupported(out);
    if (isStyle(id)) return styleValue(s, item, range, id, arena, out);
    var name: [128]u8 = undefined;
    const found = access_range.attributesAt(&s.ctx, item.id, range.start, &name);
    switch (id) {
        A.is_read_only => out.* = .boolean(model.isValueReadOnly(item) or (found != null and found.?.read_only)),
        A.caret_position => {
            const place = access_range.caretPosition(&s.ctx, item.id) orelse return notSupported(out);
            out.* = .integer(model.caretPosition(place));
        },
        // nanoui's own text lays every line out left to right.
        A.caret_bidi_mode => {
            if (found == null) return notSupported(out);
            out.* = .integer(0); // CaretBidiMode_LTR
        },
        else => return notSupported(out),
    }
    return ok;
}

/// The part of `range` that `FindAttribute` finds for attribute `id` at
/// `want`: the first run that has it (or with `backward` the last), or the
/// whole range when the attribute is the same over all of it. Null when
/// none has it.
pub fn find(s: *core.Surface, item: access.Element, range: ByteRange, id: i32, want: core.Variant, backward: bool, arena: std.mem.Allocator, out: *?ByteRange) HR {
    out.* = null;
    if (range.start == range.end) return ok;
    if (id == A.annotation_types) {
        const misspelled = annotations.wanted(want) orelse return ok;
        out.* = access_range.spellingRun(&s.ctx, item.id, range, misspelled, backward);
        return ok;
    }
    if (isStyle(id)) return findStyle(s, item, range, id, want, backward, arena, out);
    var have: core.Variant = .{};
    const hr = value(s, item, range, id, arena, &have);
    if (hr != ok) return hr;
    defer free(have);
    if (sameValue(have, want)) out.* = range;
    return ok;
}

/// The attributes a style tells, which may differ from run to run.
fn isStyle(id: i32) bool {
    return id == A.font_name or id == A.font_size or id == A.font_weight or id == A.is_italic or id == A.foreground_color;
}

/// A font attribute over the range: the first run's, or UIA's mixed value
/// when a later run's differs.
fn styleValue(s: *core.Surface, item: access.Element, range: ByteRange, id: i32, arena: std.mem.Allocator, out: *core.Variant) HR {
    var it = access_range.runs(&s.ctx, item.id, range) orelse return notSupported(out);
    var name: [128]u8 = undefined;
    const first = it.next(&name) orelse return notSupported(out);
    var hr = runValue(first.attributes, id, arena, out);
    if (hr != ok) return hr;
    while (it.next(&name)) |run| {
        var other: core.Variant = .{};
        hr = runValue(run.attributes, id, arena, &other);
        if (hr != ok) {
            free(out.*);
            out.* = .{};
            return hr;
        }
        defer free(other);
        if (sameValue(out.*, other)) continue;
        free(out.*);
        return mixed(out);
    }
    return ok;
}

fn findStyle(s: *core.Surface, item: access.Element, range: ByteRange, id: i32, want: core.Variant, backward: bool, arena: std.mem.Allocator, out: *?ByteRange) HR {
    var it = access_range.runs(&s.ctx, item.id, range) orelse return ok;
    var name: [128]u8 = undefined;
    // Whether the last run had the value, so a next one that has it too
    // goes on the same match.
    var open = false;
    while (it.next(&name)) |run| {
        var have: core.Variant = .{};
        const hr = runValue(run.attributes, id, arena, &have);
        if (hr != ok) return hr;
        const match = sameValue(have, want);
        free(have);
        if (match) {
            if (open) out.*.?.end = run.range.end else out.* = run.range;
            open = true;
        } else {
            if (open and !backward) return ok;
            open = false;
        }
    }
    return ok;
}

/// Font attribute `id` of one run.
fn runValue(a: access_range.TextAttributes, id: i32, arena: std.mem.Allocator, out: *core.Variant) HR {
    switch (id) {
        A.font_name => {
            if (a.font_name.len == 0) return notSupported(out);
            var ptr: ?*anyopaque = null;
            const hr = core.allocBstr(arena, a.font_name, &ptr);
            if (hr != ok) return hr;
            out.* = .bstr(ptr);
        },
        A.font_size => out.* = .real(model.fontPoints(a.size)),
        A.font_weight => out.* = .integer(a.weight),
        A.is_italic => out.* = .boolean(a.italic),
        A.foreground_color => out.* = .integer(model.colorRef(a.color)),
        else => return notSupported(out),
    }
    return ok;
}

/// Whether two attribute values are equal: the same reserved object (not
/// supported, mixed) is.
fn sameValue(a: core.Variant, b: core.Variant) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        3 => a.value.integer == b.value.integer,
        5 => a.value.real == b.value.real,
        11 => (a.value.boolean != 0) == (b.value.boolean != 0),
        8 => std.mem.eql(u16, bstrSlice(a.value.string), bstrSlice(b.value.string)),
        13 => a.value.unknown == b.value.unknown,
        else => false,
    };
}

fn bstrSlice(p: ?*anyopaque) []const u16 {
    const wide: [*:0]const u16 = @ptrCast(@alignCast(p orelse return &.{}));
    return std.mem.span(wide);
}

/// Frees what a value owns: a BSTR, or a list.
fn free(v: core.Variant) void {
    switch (v.kind) {
        8 => w.SysFreeString(v.value.string),
        0x2003 => _ = w.SafeArrayDestroy(v.value.unknown),
        else => {},
    }
}

fn notSupported(out: *core.Variant) HR {
    var unk: ?*anyopaque = null;
    const hr = w.UiaGetReservedNotSupportedValue(&unk);
    if (hr < 0) return hr;
    out.* = .unknown(unk);
    return ok;
}

fn mixed(out: *core.Variant) HR {
    var unk: ?*anyopaque = null;
    const hr = w.UiaGetReservedMixedAttributeValue(&unk);
    if (hr < 0) return hr;
    out.* = .unknown(unk);
    return ok;
}
