//! A pen on a tablet or a pen display: what the pointer's latest event said
//! about the pen beyond its position (`Input.pen`). The hosts read their
//! own tablet fields (AppKit's `NSEvent`, Windows' `POINTER_PEN_INFO`,
//! UIKit's `UITouch` for an Apple Pencil) and convert them here, so every
//! platform reports the same units: the W3C Pointer Events conventions. A
//! browser's `PointerEvent` converts too, but the web host reads no pen yet.
const std = @import("std");

pub const Pen = struct {
    /// Tip pressure, 0..1; 0 while the pen hovers.
    pressure: f32 = 0,
    /// The airbrush finger wheel or a barrel control, -1..1.
    tangential_pressure: f32 = 0,
    /// Degrees from upright, -90..90: positive `tilt_x` leans right,
    /// positive `tilt_y` toward the user.
    tilt_x: f32 = 0,
    tilt_y: f32 = 0,
    /// Clockwise rotation about the pen's own axis, 0..360 degrees.
    twist: f32 = 0,
    /// The pen's eraser end is the one in use.
    eraser: bool = false,
    /// The first barrel switch is held.
    barrel: bool = false,
    /// The second barrel switch is held (macOS).
    barrel2: bool = false,
    /// The tip (or the eraser) touches the surface.
    contact: bool = false,
    /// How far above the surface a hovering pen is, 0..1 of the height it
    /// is sensed from (an Apple Pencil's hover); 0 in contact, or where
    /// the host doesn't say.
    distance: f32 = 0,
};

/// AppKit scales tilt to -1..1 over the pen's range; a Wacom pen leans
/// about 60 degrees either way, the scale Qt's Cocoa backend uses too.
pub const appkit_max_tilt: f32 = 60;

/// `NSEventButtonMask`'s pen bits.
pub const appkit_tip: u64 = 1;
pub const appkit_lower_side: u64 = 2;
pub const appkit_upper_side: u64 = 4;

/// From an AppKit tablet event's `pressure`, `tangentialPressure`, `tilt`,
/// `rotation` (degrees, counter-clockwise) and `buttonMask`. AppKit's tilt
/// y grows away from the user, so it is flipped.
pub fn fromAppKit(pressure: f32, tangential: f32, tilt_x: f32, tilt_y: f32, rotation: f32, button_mask: u64, eraser: bool) Pen {
    return .{
        .pressure = unit(pressure),
        .tangential_pressure = clampNaN(tangential, -1, 1),
        .tilt_x = clampNaN(tilt_x, -1, 1) * appkit_max_tilt,
        .tilt_y = -clampNaN(tilt_y, -1, 1) * appkit_max_tilt,
        .twist = degrees(360 - rotation),
        .eraser = eraser,
        .barrel = button_mask & appkit_lower_side != 0,
        .barrel2 = button_mask & appkit_upper_side != 0,
        .contact = button_mask & appkit_tip != 0,
    };
}

/// `PEN_FLAG_*` and `POINTER_FLAG_INCONTACT`.
pub const win_barrel: u32 = 0x1;
pub const win_inverted: u32 = 0x2;
pub const win_eraser: u32 = 0x4;
pub const win_in_contact: u32 = 0x4;
/// `POINTER_PEN_INFO.pressure`'s full scale.
pub const win_max_pressure: u32 = 1024;

/// From Windows' `POINTER_PEN_INFO`: `penFlags`, `pressure` (0..1024),
/// `rotation` (degrees clockwise), `tiltX`/`tiltY` (degrees, the Pointer
/// Events directions), and its `pointerInfo.pointerFlags`.
pub fn fromWindows(pen_flags: u32, pointer_flags: u32, pressure: u32, rotation: u32, tilt_x: i32, tilt_y: i32) Pen {
    return .{
        .pressure = @as(f32, @floatFromInt(@min(pressure, win_max_pressure))) / @as(f32, @floatFromInt(win_max_pressure)),
        .tilt_x = @floatFromInt(std.math.clamp(tilt_x, -90, 90)),
        .tilt_y = @floatFromInt(std.math.clamp(tilt_y, -90, 90)),
        .twist = degrees(@floatFromInt(rotation % 360)),
        .eraser = pen_flags & (win_inverted | win_eraser) != 0,
        .barrel = pen_flags & win_barrel != 0,
        .contact = pointer_flags & win_in_contact != 0,
    };
}

/// `PointerEvent.buttons`' pen bits.
pub const web_tip: u32 = 1;
pub const web_barrel: u32 = 2;
pub const web_eraser: u32 = 32;

/// From a `PointerEvent` whose `pointerType` is "pen": its fields already
/// use these conventions.
pub fn fromWeb(pressure: f32, tangential: f32, tilt_x: f32, tilt_y: f32, twist: f32, buttons: u32) Pen {
    return .{
        .pressure = unit(pressure),
        .tangential_pressure = clampNaN(tangential, -1, 1),
        .tilt_x = clampNaN(tilt_x, -90, 90),
        .tilt_y = clampNaN(tilt_y, -90, 90),
        .twist = degrees(twist),
        .eraser = buttons & web_eraser != 0,
        .barrel = buttons & web_barrel != 0,
        // The eraser end in contact sets its own bit, not the tip's.
        .contact = buttons & (web_tip | web_eraser) != 0,
    };
}

/// From an Apple Pencil's `UITouch` (or a hover's
/// `UIHoverGestureRecognizer`): `force` over `maximumPossibleForce`,
/// `altitudeAngle` (radians, 0 flat on the glass, pi/2 upright),
/// `azimuthAngleInView:` (radians, the way the pen's top points, from the
/// view's +x toward its +y, down the screen), `rollAngle` (radians, the
/// Pencil Pro's barrel roll, 0 elsewhere) and `zOffset` (0..1, hovering).
pub fn fromUIKit(force: f64, max_force: f64, altitude: f64, azimuth: f64, roll: f64, contact: bool, z_offset: f64) Pen {
    const tilt = tiltOf(altitude, azimuth);
    const pressure: f32 = if (!contact) 0 else if (max_force > 0 and std.math.isFinite(force)) @floatCast(force / max_force) else 0.5;
    return .{
        .pressure = unit(pressure),
        .tilt_x = tilt[0],
        .tilt_y = tilt[1],
        .twist = degrees(@floatCast(std.math.radiansToDegrees(roll))),
        .contact = contact,
        .distance = if (contact) 0 else unit(@floatCast(z_offset)),
    };
}

/// Pointer Events' tilt (degrees, x then y) from a pen's altitude and
/// azimuth, as the W3C converts them: upright is no tilt, flat on the glass
/// is 90 degrees toward where it points.
pub fn tiltOf(altitude: f64, azimuth: f64) [2]f32 {
    if (!std.math.isFinite(altitude) or !std.math.isFinite(azimuth)) return .{ 0, 0 };
    const alt = std.math.clamp(altitude, 0, std.math.pi / 2.0);
    const t = @tan(alt);
    const x = std.math.radiansToDegrees(std.math.atan2(@cos(azimuth), t));
    const y = std.math.radiansToDegrees(std.math.atan2(@sin(azimuth), t));
    return .{ @floatCast(std.math.clamp(x, -90, 90)), @floatCast(std.math.clamp(y, -90, 90)) };
}

fn unit(v: f32) f32 {
    return clampNaN(v, 0, 1);
}

fn clampNaN(v: f32, lo: f32, hi: f32) f32 {
    if (std.math.isNan(v)) return 0;
    return std.math.clamp(v, lo, hi);
}

fn degrees(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0;
    const r = @mod(v, 360);
    return if (r >= 360) 0 else r;
}

const testing = std.testing;

test "AppKit pens flip tilt y and turn rotation clockwise" {
    const p = fromAppKit(0.5, 0.25, 0.5, 0.5, 90, appkit_tip | appkit_upper_side, false);
    try testing.expectEqual(@as(f32, 0.5), p.pressure);
    try testing.expectEqual(@as(f32, 0.25), p.tangential_pressure);
    try testing.expectApproxEqAbs(@as(f32, 30), p.tilt_x, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -30), p.tilt_y, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 270), p.twist, 1e-4);
    try testing.expect(p.contact and !p.barrel and p.barrel2 and !p.eraser);
    try testing.expectEqual(@as(f32, 0), fromAppKit(0, 0, 0, 0, 0, 0, true).twist);
    try testing.expect(fromAppKit(2, 0, 0, 0, 0, 0, true).eraser);
    try testing.expectEqual(@as(f32, 1), fromAppKit(2, 0, 0, 0, 0, 0, true).pressure);
}

test "Windows pens scale pressure and read the eraser and contact flags" {
    const p = fromWindows(win_barrel, win_in_contact, 512, 370, 100, -20);
    try testing.expectEqual(@as(f32, 0.5), p.pressure);
    try testing.expectEqual(@as(f32, 90), p.tilt_x);
    try testing.expectEqual(@as(f32, -20), p.tilt_y);
    try testing.expectEqual(@as(f32, 10), p.twist);
    try testing.expect(p.contact and p.barrel and !p.eraser);
    const flipped = fromWindows(win_inverted, 0, 5000, 0, 0, 0);
    try testing.expect(flipped.eraser and !flipped.contact);
    try testing.expectEqual(@as(f32, 1), flipped.pressure);
}

test "browser pens pass through, the eraser counting as contact" {
    const p = fromWeb(0.25, -2, -15, 45, 359, web_eraser);
    try testing.expectEqual(@as(f32, 0.25), p.pressure);
    try testing.expectEqual(@as(f32, -1), p.tangential_pressure);
    try testing.expectEqual(@as(f32, -15), p.tilt_x);
    try testing.expectEqual(@as(f32, 359), p.twist);
    try testing.expect(p.eraser and p.contact);
    try testing.expect(fromWeb(0.1, 0, 0, 0, 0, web_tip | web_barrel).barrel);
    try testing.expectEqual(@as(f32, 0), fromWeb(std.math.nan(f32), 0, 0, 0, 720, 0).pressure);
    try testing.expectEqual(@as(f32, 0), fromWeb(0, 0, 0, 0, 720, 0).twist);
}

test "Apple Pencils scale force and turn altitude and azimuth into tilt" {
    const pi = std.math.pi;
    const upright = fromUIKit(2, 4, pi / 2.0, 0, 0, true, 0.7);
    try testing.expectEqual(@as(f32, 0.5), upright.pressure);
    try testing.expectApproxEqAbs(@as(f32, 0), upright.tilt_x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), upright.tilt_y, 1e-3);
    try testing.expect(upright.contact and !upright.eraser);
    try testing.expectEqual(@as(f32, 0), upright.distance);
    // Leaning 45 degrees, its top toward the right: tilt x alone.
    const right = fromUIKit(1, 4, pi / 4.0, 0, pi / 2.0, true, 0);
    try testing.expectApproxEqAbs(@as(f32, 45), right.tilt_x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), right.tilt_y, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 90), right.twist, 1e-3);
    // Its top toward the user (down the screen): tilt y.
    const near = fromUIKit(1, 4, pi / 4.0, pi / 2.0, 0, true, 0);
    try testing.expectApproxEqAbs(@as(f32, 0), near.tilt_x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 45), near.tilt_y, 1e-3);
    // Flat on the glass, pointing up and left.
    const flat = tiltOf(0, 5 * pi / 4.0);
    try testing.expectApproxEqAbs(@as(f32, -90), flat[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -90), flat[1], 1e-3);
}

test "a hovering Apple Pencil presses nothing and says how high it is" {
    const h = fromUIKit(3, 4, 1, 1, -std.math.pi / 2.0, false, 2);
    try testing.expectEqual(@as(f32, 0), h.pressure);
    try testing.expectEqual(@as(f32, 1), h.distance);
    try testing.expectApproxEqAbs(@as(f32, 270), h.twist, 1e-3);
    try testing.expect(!h.contact);
    // No force sensor: a press reads half, as Pointer Events have it.
    try testing.expectEqual(@as(f32, 0.5), fromUIKit(0, 0, 1, 0, 0, true, 0).pressure);
    try testing.expectEqual(@as(f32, 0), fromUIKit(std.math.nan(f64), 4, std.math.nan(f64), 0, 0, true, 0).tilt_x);
}
