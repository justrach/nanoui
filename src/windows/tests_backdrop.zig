//! What a backdrop becomes on a given Windows build. The DWM calls themselves
//! need a real window and are checked by running the gallery; these check the
//! decisions around them.
const std = @import("std");
const testing = std.testing;
const backdrop = @import("backdrop.zig");
const types = @import("../window_types.zig");

test "Backdrop: Windows materials and aliases map to DWM values" {
    try testing.expectEqual(null, backdrop.dwmSystemBackdropType(.none));
    try testing.expectEqual(@as(?u32, 2), backdrop.dwmSystemBackdropType(.mica));
    try testing.expectEqual(@as(?u32, 2), backdrop.dwmSystemBackdropType(.auto));
    try testing.expectEqual(@as(?u32, 3), backdrop.dwmSystemBackdropType(.acrylic));
    try testing.expectEqual(@as(?u32, 3), backdrop.dwmSystemBackdropType(.blur));
    try testing.expectEqual(@as(?u32, 4), backdrop.dwmSystemBackdropType(.mica_alt));
    try testing.expectEqual(@as(?u32, 4), backdrop.dwmSystemBackdropType(.tabbed));
}

test "Backdrop: only a material is one" {
    try testing.expect(!types.Backdrop.none.isMaterial());
    for ([_]types.Backdrop{ .mica, .acrylic, .mica_alt, .tabbed }) |b| try testing.expect(b.isMaterial());
}

test "Backdrop: resolve aliases before version fallback and ignore foreign names" {
    try testing.expectEqual(types.Backdrop.mica, backdrop.effectiveAt(22621, .auto));
    try testing.expectEqual(types.Backdrop.acrylic, backdrop.effectiveAt(22621, .blur));
    try testing.expectEqual(types.Backdrop.mica, backdrop.effectiveAt(22000, .blur));
    try testing.expectEqual(types.Backdrop.none, backdrop.effectiveAt(19045, .auto));
    try testing.expect(backdrop.supportedAt(22000, .auto));
    try testing.expect(!backdrop.supportedAt(22000, .blur));
    try testing.expect(backdrop.supportedAt(22621, .blur));
    for ([_]types.Backdrop{ .vibrancy, .liquid_glass, .background_effect }) |b| {
        try testing.expectEqual(types.Backdrop.none, backdrop.effectiveAt(22621, b));
        try testing.expect(!backdrop.supportedAt(22621, b));
        try testing.expectEqual(null, backdrop.dwmSystemBackdropType(b));
    }
}

test "effective: what a build can draw, and what it falls back to" {
    // The decisions, as `effective` makes them for a build number, without
    // asking this machine's (the helper is the same switch `supported` uses).
    const Case = struct { build: u32, want: types.Backdrop, got: types.Backdrop };
    const cases = [_]Case{
        // Windows 10 and earlier: no material at all.
        .{ .build = 19045, .want = .mica, .got = .none },
        .{ .build = 19045, .want = .acrylic, .got = .none },
        // Windows 11 21H2: Mica only; the rest fall back to it.
        .{ .build = 22000, .want = .mica, .got = .mica },
        .{ .build = 22000, .want = .acrylic, .got = .mica },
        .{ .build = 22000, .want = .tabbed, .got = .mica },
        // 22H2 and later: all of them.
        .{ .build = 22621, .want = .mica, .got = .mica },
        .{ .build = 22621, .want = .acrylic, .got = .acrylic },
        .{ .build = 22621, .want = .mica_alt, .got = .mica_alt },
        .{ .build = 26100, .want = .tabbed, .got = .tabbed },
        // Nothing asked for, nothing drawn.
        .{ .build = 26100, .want = .none, .got = .none },
    };
    for (cases) |c| try testing.expectEqual(c.got, backdrop.effectiveAt(c.build, c.want));
}
