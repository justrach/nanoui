//! Scaffold a cross-host App feature: a host_contract row, optional stubs
//! on every App, a headless test, and an import. Default is dry-run.
//!
//!   zig build new-feature -- --name foo --kind app-fn
//!   zig build new-feature -- --name foo --kind app-fn --write
//!   zig build new-feature -- --name on_foo --kind options-field --issue 123 --write
const std = @import("std");

const usage =
    \\scaffold a public App/Options feature on every host
    \\
    \\  zig build new-feature -- --name NAME --kind app-fn|options-field [--issue N] [--write]
    \\
    \\Without --write, prints the patches. --write applies them.
    \\Without --issue, every host is `.yes` and the next compile fails until
    \\each App (or Options) has the ident, or you mark it `.unsupported`.
    \\
;

const Kind = enum { app_fn, options_field };

const HostFile = struct { host: []const u8, path: []const u8 };

const hosts = [_]HostFile{
    .{ .host = "macos", .path = "src/app.zig" },
    .{ .host = "ios", .path = "src/ios/app.zig" },
    .{ .host = "linux", .path = "src/linux/app.zig" },
    .{ .host = "windows", .path = "src/windows/app.zig" },
    .{ .host = "android", .path = "src/android/app.zig" },
};

const contract_path = "src/host_contract.zig";
const contract_marker = "    // new-feature inserts the next row above this line\n";
const ui_path = "src/ui/ui.zig";
const ui_marker = "    _ = @import(\"../host_contract.zig\");\n";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);

    var name: ?[]const u8 = null;
    var kind: ?Kind = null;
    var issue: ?u32 = null;
    var write = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eql(a, "-h") or eql(a, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (eql(a, "--write")) {
            write = true;
        } else if (eql(a, "--name") or eql(a, "--kind") or eql(a, "--issue")) {
            i += 1;
            if (i >= args.len) return fail("missing value for {s}", .{a});
            if (eql(a, "--name")) name = args[i] else if (eql(a, "--kind")) {
                kind = parseKind(args[i]) orelse
                    return fail("--kind must be app-fn or options-field", .{});
            } else issue = std.fmt.parseInt(u32, args[i], 10) catch
                return fail("--issue must be a GitHub issue number", .{});
        } else return fail("unknown arg {s}", .{a});
    }
    const feat = name orelse return fail("need --name", .{});
    const k = kind orelse return fail("need --kind app-fn or options-field", .{});
    if (!isIdent(feat)) return fail("{s} is not a Zig identifier", .{feat});

    const row = try featureRow(gpa, feat, k, issue);
    defer gpa.free(row);
    const test_src = try testFile(gpa, feat, k);
    defer gpa.free(test_src);
    const test_path = try std.fmt.allocPrint(gpa, "src/ui/tests_{s}.zig", .{feat});
    defer gpa.free(test_path);
    const ui_line = try std.fmt.allocPrint(gpa, "    _ = @import(\"tests_{s}.zig\");\n", .{feat});
    defer gpa.free(ui_line);

    std.debug.print("feature {s} ({s})", .{ feat, @tagName(k) });
    if (issue) |n| std.debug.print(" unsupported #{d} on every host until you flip cells to .yes", .{n}) else std.debug.print(" .yes on every host (compile fails until each host has it)", .{});
    std.debug.print("\n", .{});

    try patch(io, gpa, contract_path, contract_marker, row, .before, write);
    try patch(io, gpa, ui_path, ui_marker, ui_line, .before, write);
    if (write) {
        try writeNew(io, test_path, test_src);
    } else {
        std.debug.print("would write {s}\n", .{test_path});
    }

    for (hosts) |h| {
        const stub = try hostStub(gpa, k, feat, issue);
        defer gpa.free(stub);
        const marker = if (k == .app_fn) "pub const App = struct {\n" else "pub const Options = struct {\n";
        try patch(io, gpa, h.path, marker, stub, .after, write);
    }

    std.debug.print("\nnext:\n", .{});
    std.debug.print("  replace stubs with a real implementation, or mark a host `.unsupported = ISSUE`\n", .{});
    std.debug.print("  fill in {s} (role, name, focus) once the feature has UI\n", .{test_path});
    std.debug.print("  zig build platform && zig build test -Dtest-filter={s}\n", .{feat});
    if (!write) std.debug.print("  re-run with --write to apply\n", .{});
}

fn featureRow(gpa: std.mem.Allocator, name: []const u8, kind: Kind, issue: ?u32) ![]u8 {
    if (issue) |n| {
        return std.fmt.allocPrint(gpa,
            \\    .{{
            \\        .name = "{s}",
            \\        .kind = .{s},
            \\        .macos = .{{ .unsupported = {d} }},
            \\        .ios = .{{ .unsupported = {d} }},
            \\        .linux = .{{ .unsupported = {d} }},
            \\        .windows = .{{ .unsupported = {d} }},
            \\        .android = .{{ .unsupported = {d} }},
            \\    }},
            \\
        , .{ name, @tagName(kind), n, n, n, n, n });
    }
    return std.fmt.allocPrint(gpa,
        \\    .{{
        \\        .name = "{s}",
        \\        .kind = .{s},
        \\    }},
        \\
    , .{ name, @tagName(kind) });
}

fn hostStub(gpa: std.mem.Allocator, kind: Kind, name: []const u8, issue: ?u32) ![]u8 {
    return switch (kind) {
        .app_fn => if (issue) |n|
            std.fmt.allocPrint(gpa,
                \\    /// Scaffolded by zig build new-feature. #{d}: implement or keep unsupported.
                \\    pub fn {s}(self: *App) error{{Unsupported}}!void {{
                \\        _ = self;
                \\        return error.Unsupported;
                \\    }}
                \\
            , .{ n, name })
        else
            std.fmt.allocPrint(gpa,
                \\    /// Scaffolded by zig build new-feature. Replace this stub.
                \\    pub fn {s}(self: *App) void {{
                \\        _ = self;
                \\    }}
                \\
            , .{name}),
        .options_field => std.fmt.allocPrint(gpa, "    {s}: bool = false,\n", .{name}),
    };
}

fn testFile(gpa: std.mem.Allocator, name: []const u8, kind: Kind) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\//! Headless contract for {s}.{s}. Expand with role/name/focus once it has UI.
        \\const std = @import("std");
        \\const testing = std.testing;
        \\const host_contract = @import("../host_contract.zig");
        \\
        \\test "{s} is in the host contract" {{
        \\    try testing.expect(host_contract.hasFeature("{s}"));
        \\}}
        \\
    , .{ if (kind == .app_fn) "App" else "Options", name, name, name });
}

const Place = enum { before, after };

fn patch(io: std.Io, gpa: std.mem.Allocator, path: []const u8, marker: []const u8, insert: []const u8, place: Place, write: bool) !void {
    const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
        return fail("read {s}: {s}", .{ path, @errorName(err) });
    };
    defer gpa.free(src);
    if (std.mem.indexOf(u8, src, insert) != null) {
        std.debug.print("skip {s}: already contains the patch\n", .{path});
        return;
    }
    const at = std.mem.indexOf(u8, src, marker) orelse
        return fail("{s} is missing the insert marker", .{path});
    if (!write) {
        std.debug.print("would patch {s}\n", .{path});
        return;
    }
    const cut = if (place == .after) at + marker.len else at;
    const out = try std.mem.concat(gpa, u8, &.{ src[0..cut], insert, src[cut..] });
    defer gpa.free(out);
    if (std.mem.count(u8, out, "\n") + 1 > 600) {
        std.debug.print("skip {s}: patch would exceed 600 lines; put the method in a sibling file\n", .{path});
        return;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out });
    std.debug.print("patched {s}\n", .{path});
}

fn writeNew(io: std.Io, path: []const u8, contents: []const u8) !void {
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |_| {
        std.debug.print("skip {s}: already exists\n", .{path});
        return;
    } else |_| {}
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
    std.debug.print("wrote {s}\n", .{path});
}

fn parseKind(s: []const u8) ?Kind {
    if (eql(s, "app-fn") or eql(s, "app_fn")) return .app_fn;
    if (eql(s, "options-field") or eql(s, "options_field")) return .options_field;
    return null;
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn fail(comptime fmt: []const u8, args: anytype) error{FeatureScaffold} {
    std.debug.print("new-feature: " ++ fmt ++ "\n", args);
    std.debug.print("{s}", .{usage});
    return error.FeatureScaffold;
}
