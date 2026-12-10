const std = @import("std");

pub const version = "0.1.0-rebuild.1";
pub const usage =
    \\Usage: graff-tui [--cwd DIR] [--resume SESSION]
    \\       graff-tui --demo [--plain]
    \\       graff-tui --help | --version
    \\
    \\Run a terminal workspace using the installed graff ACP engine in safe mode.
    \\  --cwd DIR         Open DIR instead of the current working directory.
    \\  --resume SESSION  Resume the given ACP session instead of starting one.
    \\  --demo            Print a deterministic demo without a terminal or engine.
    \\  --plain           Print the demo without ANSI styling.
    \\
;

pub const Options = struct {
    mode: enum { interactive, demo, help, version } = .interactive,
    cwd: ?[]const u8 = null,
    resume_id: ?[]const u8 = null,
    plain: bool = false,
};

pub const ParseError = error{
    UnknownOption,
    MissingDirectory,
    MissingSession,
    RepeatedOption,
    IncompatibleOptions,
};

pub fn parse(args: []const []const u8) ParseError!Options {
    var opt: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const flag = if (std.mem.indexOfScalar(u8, arg, '=')) |offset| arg[0..offset] else arg;
        if (eq(flag, "--cwd")) {
            if (opt.cwd != null) return error.RepeatedOption;
            opt.cwd = value(args, &i, flag) orelse return error.MissingDirectory;
        } else if (eq(flag, "--resume")) {
            if (opt.resume_id != null) return error.RepeatedOption;
            opt.resume_id = value(args, &i, flag) orelse return error.MissingSession;
        } else if (eq(arg, "--demo")) {
            if (opt.mode != .interactive) return error.RepeatedOption;
            opt.mode = .demo;
        } else if (eq(arg, "--plain")) {
            if (opt.plain) return error.RepeatedOption;
            opt.plain = true;
        } else if (eq(arg, "--help") or eq(arg, "-h") or eq(arg, "--version")) {
            if (args.len != 1) return error.IncompatibleOptions;
            opt.mode = if (eq(arg, "--version")) .version else .help;
        } else return error.UnknownOption;
    }
    if (opt.plain and opt.mode != .demo) return error.IncompatibleOptions;
    if (opt.mode == .demo and (opt.cwd != null or opt.resume_id != null)) return error.IncompatibleOptions;
    return opt;
}

fn value(args: []const []const u8, index: *usize, flag: []const u8) ?[]const u8 {
    const arg = args[index.*];
    if (arg.len > flag.len) {
        const str = arg[flag.len + 1 ..];
        return if (str.len != 0) str else null;
    }
    if (index.* + 1 >= args.len) return null;
    index.* += 1;
    const str = args[index.*];
    return if (str.len != 0 and !std.mem.startsWith(u8, str, "-")) str else null;
}

fn eq(lhs: []const u8, rhs: []const u8) bool {
    return std.mem.eql(u8, lhs, rhs);
}

pub fn diagnostic(err: ParseError) []const u8 {
    return switch (err) {
        error.UnknownOption => "unknown option",
        error.MissingDirectory => "--cwd requires a directory",
        error.MissingSession => "--resume requires a session ID",
        error.RepeatedOption => "option specified more than once",
        error.IncompatibleOptions => "options cannot be combined",
    };
}

test "workspace and resume options accept literal arguments" {
    const opts = try parse(&.{ "--cwd", "sample workspace", "--resume=sample-session" });
    try std.testing.expectEqual(.interactive, opts.mode);
    try std.testing.expectEqualStrings("sample workspace", opts.cwd.?);
    try std.testing.expectEqualStrings("sample-session", opts.resume_id.?);
}

test "incomplete or contradictory calls fail before starting the workspace" {
    try std.testing.expectError(error.MissingDirectory, parse(&.{ "--cwd", "--demo" }));
    try std.testing.expectError(error.MissingSession, parse(&.{"--resume="}));
    try std.testing.expectError(error.RepeatedOption, parse(&.{ "--cwd=one", "--cwd=two" }));
    try std.testing.expectError(error.IncompatibleOptions, parse(&.{"--plain"}));
    try std.testing.expectError(error.IncompatibleOptions, parse(&.{ "--demo", "--resume=sample" }));
    try std.testing.expect((try parse(&.{ "--plain", "--demo" })).plain);
}
