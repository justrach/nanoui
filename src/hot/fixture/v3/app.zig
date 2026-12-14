//! The `app` module after a second edit: it goes on with the variable the
//! first edit added.

pub var counter: u32 = 0;
pub var table: [4]u64 = .{ 1, 2, 3, 4 };
threadlocal var calls: u32 = 0;
var added: u32 = 5;

pub fn view(x: u32) u32 {
    added += 1;
    return x + added * 1_000_000;
}

pub fn label() []const u8 {
    return "three";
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
    return .{ "kept", "three" };
}
