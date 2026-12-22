//! Source lints for platform parity: the feature matrix, undeclared
//! `*_stub.zig` files, and GetProcAddress casts that skip `@alignCast`
//! (aarch64 function pointers are aligned). Building this also checks every
//! host's App methods and Options fields: `host_contract` does it at comptime.
const std = @import("std");
const matrix = @import("platform_matrix.zig");
const host_contract = @import("host_contract");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    try matrix.validate();

    var fail: usize = 0;
    fail += try checkEvidence(io, gpa);
    fail += try checkStubFiles(io, gpa);
    fail += try checkAlignCast(io, gpa);

    if (fail > 0) {
        std.debug.print("{d} platform-matrix check(s) failed\n", .{fail});
        std.process.exit(1);
    }
    std.debug.print("platform: matrix, {d} App/Options rows, stubs, and GetProcAddress alignCast ok\n", .{host_contract.features.len});
}

fn readSrc(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20));
}

fn containsIdent(src: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i + needle.len <= src.len) {
        if (std.mem.startsWith(u8, src[i..], needle) and !isIdentChar(if (i > 0) src[i - 1] else 0) and
            !isIdentChar(if (i + needle.len < src.len) src[i + needle.len] else 0))
            return true;
        i += 1;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn checkEvidence(io: std.Io, gpa: std.mem.Allocator) !usize {
    var fail: usize = 0;
    for (matrix.features) |f| {
        for (f.evidence) |ev| {
            const src = readSrc(io, gpa, ev.path) catch {
                // A file that does not exist yet cannot contain the needle.
                if (ev.want == .absent) continue;
                std.debug.print("platform: missing {s} (feature {s})\n", .{ ev.path, f.name });
                fail += 1;
                continue;
            };
            defer gpa.free(src);
            const found = switch (ev.want) {
                .called, .not_called => callsHook(src, ev.needle),
                .present, .absent => if (isIdentLike(ev.needle)) containsIdent(src, ev.needle) else std.mem.indexOf(u8, src, ev.needle) != null,
            };
            const want = ev.want == .present or ev.want == .called;
            if (found != want) {
                const issue = if (f.issue) |n| n else 0;
                const calls = ev.want == .called or ev.want == .not_called;
                std.debug.print("platform: {s}: {s} {s} {s}", .{
                    f.name,
                    ev.path,
                    if (want) (if (calls) "never calls" else "missing") else (if (calls) "now calls" else "now contains"),
                    ev.needle,
                });
                if (issue != 0) {
                    std.debug.print(" (#{d}: update the matrix when this gap closes)\n", .{issue});
                } else std.debug.print("\n", .{});
                fail += 1;
            }
        }
    }
    return fail;
}

/// Whether `src` calls the `App.Options` hook `name`: reads
/// `options.<name>` to call it — `orelse` (then `f(...)`), `) |f|`, or
/// `.?(`. A declaration (`name: ?*const fn …`), a test against null, or
/// an assignment is not a call.
fn callsHook(src: []const u8, name: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, "options.")) |at| {
        pos = at + "options.".len;
        if (!std.mem.startsWith(u8, src[pos..], name)) continue;
        const rest = src[pos + name.len ..];
        if (rest.len > 0 and isIdentChar(rest[0])) continue;
        if (std.mem.startsWith(u8, rest, ".?(") or std.mem.startsWith(u8, rest, ") |")) return true;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " \t\r\n"), "orelse")) return true;
    }
    return false;
}

test "a hook is called when it is read to be called, not when it is declared" {
    const cases = [_]struct { src: []const u8, called: bool }{
        .{ .src = "const f = app.options.on_active orelse return;", .called = true },
        .{ .src = "const f = app.options.on_active\n        orelse return;", .called = true },
        .{ .src = "if (self.options.on_active) |f| f(self.options.ctx, now);", .called = true },
        .{ .src = "app.options.on_active.?(app.options.ctx);", .called = true },
        .{ .src = "on_active: ?*const fn (ctx: ?*anyopaque, active: bool) void = null,", .called = false },
        .{ .src = "if (self.options.on_active == null) return;", .called = false },
        .{ .src = "self.options.on_active = null;", .called = false },
        .{ .src = "if (self.options.on_active_late) |f| f(ctx, true);", .called = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.called, callsHook(case.src, "on_active"));
}

fn isIdentLike(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn checkStubFiles(io: std.Io, gpa: std.mem.Allocator) !usize {
    var fail: usize = 0;
    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |p| gpa.free(p);
        found.deinit(gpa);
    }
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, "_stub.zig")) continue;
        const path = try std.fs.path.join(gpa, &.{ "src", entry.path });
        for (path) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        try found.append(gpa, path);
    }

    for (found.items) |path| {
        var listed = false;
        for (matrix.stub_files) |s| {
            if (std.mem.eql(u8, s.path, path)) listed = true;
        }
        if (!listed) {
            std.debug.print("platform: undeclared stub {s} — add it to stub_files with an issue or a why\n", .{path});
            fail += 1;
        }
    }
    for (matrix.stub_files) |s| {
        var exists = false;
        for (found.items) |path| if (std.mem.eql(u8, path, s.path)) {
            exists = true;
        };
        if (!exists) {
            std.debug.print("platform: listed stub {s} is gone", .{s.path});
            if (s.issue) |n| std.debug.print("; close #{d} and drop it from stub_files", .{n});
            std.debug.print("\n", .{});
            fail += 1;
        }
    }
    return fail;
}

/// Every file under src/ that calls GetProcAddress.
fn checkAlignCast(io: std.Io, gpa: std.mem.Allocator) !usize {
    var fail: usize = 0;
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const src = try dir.readFileAlloc(io, entry.path, gpa, .limited(16 << 20));
        defer gpa.free(src);
        if (std.mem.indexOf(u8, src, "GetProcAddress") == null) continue;
        var at: std.ArrayList(usize) = .empty;
        defer at.deinit(gpa);
        try rawProcCasts(src, &at, gpa);
        for (at.items) |pos| {
            std.debug.print("platform: src/{s}:{d} @ptrCast after GetProcAddress needs @alignCast (aarch64 fn ptrs)\n", .{ entry.path, lineNo(src, pos) });
            fail += 1;
        }
    }
    return fail;
}

/// Where `src` casts what GetProcAddress returned without `@alignCast`: the
/// call itself inside the cast, or a name it was assigned to.
fn rawProcCasts(src: []const u8, out: *std.ArrayList(usize), gpa: std.mem.Allocator) !void {
    var idents: std.ArrayList([]const u8) = .empty;
    defer idents.deinit(gpa);
    try collectGetProcIdents(src, &idents, gpa);
    for (idents.items) |ident| {
        if (rawPtrCast(src, ident)) |at| try out.append(gpa, at);
    }
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, "@ptrCast(")) |at| {
        pos = at + "@ptrCast(".len;
        var end = pos;
        while (end < src.len and (isIdentChar(src[end]) or src[end] == '.')) end += 1;
        if (std.mem.endsWith(u8, src[pos..end], "GetProcAddress")) try out.append(gpa, at);
    }
}

test "a raw cast of GetProcAddress's result is found by name and inline" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { src: []const u8, n: usize }{
        .{ .src = "const p = GetProcAddress(m, \"F\");\nconst f: F = @ptrCast(p.?);\n", .n = 1 },
        .{ .src = "const p = GetProcAddress(m, \"F\");\nconst f: F = @ptrCast(@alignCast(p.?));\n", .n = 0 },
        .{ .src = "return @ptrCast(w.GetProcAddress(m, \"F\") orelse return null);\n", .n = 1 },
        .{ .src = "return @ptrCast(@alignCast(w.GetProcAddress(m, \"F\") orelse return null));\n", .n = 0 },
    };
    for (cases) |case| {
        var at: std.ArrayList(usize) = .empty;
        defer at.deinit(gpa);
        try rawProcCasts(case.src, &at, gpa);
        try std.testing.expectEqual(case.n, at.items.len);
    }
}

fn collectGetProcIdents(src: []const u8, out: *std.ArrayList([]const u8), gpa: std.mem.Allocator) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, "GetProcAddress")) |at| {
        const line_start = if (std.mem.lastIndexOfScalar(u8, src[0..at], '\n')) |n| n + 1 else 0;
        if (identBeforeEq(src[line_start..at])) |name| try out.append(gpa, name);
        pos = at + 14;
    }
}

fn identBeforeEq(line: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    var i = eq;
    while (i > 0 and std.ascii.isWhitespace(line[i - 1])) i -= 1;
    const end = i;
    while (i > 0 and (std.ascii.isAlphanumeric(line[i - 1]) or line[i - 1] == '_')) i -= 1;
    if (i == end) return null;
    return line[i..end];
}

fn rawPtrCast(src: []const u8, ident: []const u8) ?usize {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, "@ptrCast(")) |at| {
        const after = src[at + "@ptrCast(".len ..];
        if (std.mem.startsWith(u8, after, "@alignCast(")) {
            pos = at + 1;
            continue;
        }
        var i: usize = 0;
        while (i < after.len and std.ascii.isWhitespace(after[i])) i += 1;
        if (std.mem.startsWith(u8, after[i..], ident)) {
            const rest = after[i + ident.len ..];
            if (rest.len == 0 or rest[0] == ')' or rest[0] == '.' or rest[0] == ',' or std.ascii.isWhitespace(rest[0]))
                return at;
        }
        pos = at + 1;
    }
    return null;
}

fn lineNo(src: []const u8, at: usize) usize {
    return std.mem.count(u8, src[0..at], "\n") + 1;
}
