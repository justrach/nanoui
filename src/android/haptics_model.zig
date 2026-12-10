//! Which of Android's HapticFeedbackConstants a haptic asks for: nanoui's
//! impacts, selection ticks and notices (`basics/haptics.zig`) as view
//! feedback (`android/haptics.zig`). Platform-free, so it is tested on any host.
const haptics = @import("../basics/haptics.zig");

/// HapticFeedbackConstants available at the APK's minimum of API 29,
/// plus confirm and reject from API 30.
pub const Effect = enum(i32) {
    long_press = 0,
    tick = 4,
    click = 6,
    confirm = 16,
    reject = 17,
};

/// The first API level with CONFIRM and REJECT.
pub const confirm_api: i32 = 30;

/// Android 11 added Vibrator.areEffectsSupported.
pub const effect_support_api: i32 = 30;

/// VibrationEffect's click, double-click, and tick IDs.
pub const standard_vibration_effects = [_]i32{ 0, 1, 2 };

/// Preserve the requested view effect when support is mixed or unknown.
pub fn needsCoarseFeedback(support: [standard_vibration_effects.len]i32) bool {
    const unsupported = 2; // Vibrator.VIBRATION_EFFECT_SUPPORT_NO.
    for (support) |value| if (value != unsupported) return false;
    return true;
}

pub fn ofImpact(weight: haptics.Impact) Effect {
    return switch (weight) {
        .soft, .light => .tick,
        .medium, .rigid => .click,
        .heavy => .long_press,
    };
}

pub fn ofNotice(n: haptics.Notice) Effect {
    return switch (n) {
        .success => .confirm,
        .warning => .long_press,
        .failure => .reject,
    };
}

/// The constant `performHapticFeedback` gets on API level `sdk`: before 30,
/// confirm is a click and reject a long press, as Android's own views fall back.
pub fn constant(effect: Effect, sdk: i32) i32 {
    const compatible: Effect = if (sdk >= confirm_api) effect else switch (effect) {
        .confirm => .click,
        .reject => .long_press,
        else => effect,
    };
    return @backingInt(compatible);
}

const testing = @import("std").testing;

test "android haptics: impacts, the selection tick and notices map to view feedback" {
    try testing.expectEqual(Effect.tick, ofImpact(.light));
    try testing.expectEqual(Effect.tick, ofImpact(.soft));
    try testing.expectEqual(Effect.click, ofImpact(.medium));
    try testing.expectEqual(Effect.click, ofImpact(.rigid));
    try testing.expectEqual(Effect.long_press, ofImpact(.heavy));
    try testing.expectEqual(Effect.confirm, ofNotice(.success));
    try testing.expectEqual(Effect.long_press, ofNotice(.warning));
    try testing.expectEqual(Effect.reject, ofNotice(.failure));
}

test "android haptics: confirm and reject fall back below API 30" {
    // HapticFeedbackConstants' values.
    try testing.expectEqual(@as(i32, 16), constant(.confirm, 30));
    try testing.expectEqual(@as(i32, 17), constant(.reject, 31));
    try testing.expectEqual(@as(i32, 6), constant(.confirm, 29));
    try testing.expectEqual(@as(i32, 0), constant(.reject, 29));
    // The rest are the same on every level.
    for ([_]Effect{ .long_press, .tick, .click }) |e| {
        try testing.expectEqual(@backingInt(e), constant(e, 29));
        try testing.expectEqual(@backingInt(e), constant(e, 34));
    }
}

test "android haptics: use coarse feedback only when all standard effects are unsupported" {
    try testing.expect(needsCoarseFeedback(.{ 2, 2, 2 }));
    try testing.expect(!needsCoarseFeedback(.{ 2, 1, 2 }));
    try testing.expect(!needsCoarseFeedback(.{ 0, 2, 2 }));
}
