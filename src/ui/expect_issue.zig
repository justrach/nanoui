//! Expected failures tied to an open GitHub issue. The test *passes* while
//! the bug is still present, and *fails* once the bug is gone so the
//! allowance is dropped in the same PR that fixes it.
const std = @import("std");

pub fn open(issue: u32, still_broken: bool, what: []const u8) !void {
    if (still_broken) {
        std.debug.print("open #{d}: {s}\n", .{ issue, what });
        return;
    }
    std.debug.print("#{d} appears fixed ({s}); drop the expected-failure allowance\n", .{ issue, what });
    return error.ExpectedFailureResolved;
}

pub fn missingDecl(comptime T: type, comptime name: []const u8, comptime issue: u32) !void {
    if (@hasDecl(T, name)) {
        std.debug.print("{s} is now public; close #{d} and drop this allowance\n", .{ name, issue });
        return error.ExpectedGapResolved;
    }
}

pub fn missingField(comptime T: type, comptime name: []const u8, comptime issue: u32) !void {
    if (@hasField(T, name)) {
        std.debug.print("{s}.{s} exists; close #{d} and drop this allowance\n", .{ @typeName(T), name, issue });
        return error.ExpectedGapResolved;
    }
}
