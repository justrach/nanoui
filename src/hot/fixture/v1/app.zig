//! The fixture's `app` module as the program is built with it.

pub var counter: u32 = 0;
pub var table: [4]u64 = .{ 1, 2, 3, 4 };
threadlocal var calls: u32 = 0;

const Shape = struct { area: *const fn (u32) u32 };

fn square(x: u32) u32 {
    return x * x;
}

const shape: Shape = .{ .area = square };

pub fn view(x: u32) u32 {
    counter += 1;
    calls += 1;
    return shape.area(x) + counter * 100 + calls * 10_000;
}

pub fn label() []const u8 {
    return "one";
}

/// No function only this version has.
pub fn only() usize {
    return 0;
}

/// The same in every version: a reload that has the program's never loads it again.
pub fn stable(x: u32) u32 {
    return x + 1;
}

pub fn tag() []const u8 {
    return "kept";
}

/// Changed in every version, with a constant that is not.
pub fn both() [2][]const u8 {
    return .{ "kept", "one" };
}
