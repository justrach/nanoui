//! The `app` module after an edit: another function behind the constant
//! table, another string, a variable the program never had.

pub var counter: u32 = 0;
pub var table: [4]u64 = .{ 1, 2, 3, 4 };
threadlocal var calls: u32 = 0;
var added: u32 = 5;

const Shape = struct { area: *const fn (u32) u32 };

fn cube(x: u32) u32 {
    return x * x * x;
}

const shape: Shape = .{ .area = cube };

pub fn view(x: u32) u32 {
    counter += 1;
    calls += 1;
    added += 1;
    table[0] += 10;
    return shape.area(x) + counter * 100 + calls * 10_000 + added * 1_000_000;
}

pub fn label() []const u8 {
    return "two";
}

/// A function only this version has, by its address.
pub fn only() usize {
    return @intFromPtr(&cube);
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
    return .{ "kept", "two" };
}
