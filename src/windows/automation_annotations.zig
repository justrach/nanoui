//! UI Automation's spelling-error annotations on text ranges:
//! `UIA_AnnotationTypesAttributeId` from `access_range.spelling`, and what
//! `FindAttribute` looks for when asked for it (`access_range.spellingRun`).
const access_range = @import("../ui/access_range.zig");
const Context = @import("../ui/context.zig").Context;
const w = @import("win32.zig");
const model = @import("automation_model.zig");
const core = @import("automation.zig");

/// The annotation types over `range` of element `id`'s text: a list of
/// `AnnotationType_SpellingError` when all of it is misspelled, an empty
/// list when none of it is, UIA's mixed value when part of it is. Null when
/// the element is not the focused text, whose misspellings alone are known.
pub fn types(c: *Context, id: u64, range: access_range.ByteRange, out: *core.Variant) ?core.HR {
    const p = access_range.spelling(c, id, range) orelse return null;
    if (p == .mixed) {
        var mixed: ?*anyopaque = null;
        const hr = w.UiaGetReservedMixedAttributeValue(&mixed);
        if (hr < 0) return hr;
        out.* = .unknown(mixed);
        return core.ok;
    }
    const n: u32 = if (p == .all) 1 else 0;
    const arr = w.SafeArrayCreateVector(3, 0, n) orelse return core.out_of_memory; // VT_I4
    if (n == 1 and w.SafeArrayPutElement(arr, &@as(i32, 0), &model.annotation_spelling_error) < 0) {
        _ = w.SafeArrayDestroy(arr);
        return core.failed;
    }
    out.* = .intArray(arr);
    return core.ok;
}

/// What `FindAttribute` for annotation types `value` looks for: misspelled
/// text (SpellingError, alone or a list of it), text with no annotation (an
/// empty list), or null for annotations nanoui never makes.
pub fn wanted(value: core.Variant) ?bool {
    switch (value.kind) {
        3 => return if (value.value.integer == model.annotation_spelling_error) true else null,
        0x2003 => {
            const arr = value.value.unknown orelse return false;
            var lo: i32 = 0;
            var hi: i32 = -1;
            if (w.SafeArrayGetLBound(arr, 1, &lo) < 0 or w.SafeArrayGetUBound(arr, 1, &hi) < 0) return null;
            if (hi < lo) return false;
            if (hi != lo) return null;
            var kind: i32 = 0;
            if (w.SafeArrayGetElement(arr, &lo, &kind) < 0) return null;
            return if (kind == model.annotation_spelling_error) true else null;
        },
        else => return null,
    }
}
