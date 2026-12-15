//! Source lints for platform parity: the feature matrix, App.Options field
//! gaps, undeclared `*_stub.zig` files, and GetProcAddress casts that skip
//! `@alignCast` (aarch64 function pointers, #515).
const std = @import("std");
const matrix = @import("platform_matrix.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    try matrix.validate();

    var fail: usize = 0;
    fail += try checkEvidence(io, gpa);
    fail += try checkOptionGaps(io, gpa);
    fail += try checkStubFiles(io, gpa);
    fail += try checkAlignCast(io, gpa);

    if (fail > 0) {
        std.debug.print("{d} platform-matrix check(s) failed\n", .{fail});
        std.process.exit(1);
    }
    std.debug.print("platform: matrix, Options gaps, stubs, and GetProcAddress alignCast ok\n", .{});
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
            const found = if (isIdentLike(ev.needle)) containsIdent(src, ev.needle) else std.mem.indexOf(u8, src, ev.needle) != null;
            const want = ev.want == .present;
            if (found != want) {
                const issue = if (f.issue) |n| n else 0;
                std.debug.print("platform: {s}: {s} {s} {s}", .{
                    f.name,
                    ev.path,
                    if (want) "missing" else "now contains",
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

fn isIdentLike(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn checkOptionGaps(io: std.Io, gpa: std.mem.Allocator) !usize {
    var fail: usize = 0;
    var fields_by_host: [matrix.option_hosts.len]std.ArrayList([]const u8) = undefined;
    for (&fields_by_host, 0..) |*list, i| {
        list.* = .empty;
        const src = try readSrc(io, gpa, matrix.option_hosts[i].path);
        defer gpa.free(src);
        try collectOptionsFields(src, list, gpa);
    }
    defer {
        for (&fields_by_host) |*list| {
            for (list.items) |name| gpa.free(name);
            list.deinit(gpa);
        }
    }

    var all: std.StringHashMapUnmanaged(void) = .empty;
    defer all.deinit(gpa);
    for (fields_by_host) |list| {
        for (list.items) |name| try all.put(gpa, name, {});
    }

    var it = all.keyIterator();
    while (it.next()) |key| {
        const field = key.*;
        var actual_absent: std.ArrayList(matrix.Host) = .empty;
        defer actual_absent.deinit(gpa);
        for (matrix.option_hosts, 0..) |h, i| {
            if (!hasName(fields_by_host[i].items, field))
                try actual_absent.append(gpa, h.host);
        }
        if (actual_absent.items.len == 0) {
            if (findOptionGap(field)) |g| {
                if (g.absent.len > 0) {
                    std.debug.print("platform: App.Options.{s} is now on every host", .{field});
                    if (g.issue) |n| std.debug.print("; close #{d} and drop the option_gaps row", .{n});
                    std.debug.print("\n", .{});
                    fail += 1;
                }
            }
            continue;
        }
        if (actual_absent.items.len == matrix.option_hosts.len) continue;
        const gap = findOptionGap(field);
        if (gap == null) {
            std.debug.print("platform: App.Options.{s} is missing on", .{field});
            for (actual_absent.items) |h| std.debug.print(" {s}", .{@tagName(h)});
            std.debug.print(" — add it to option_gaps with an issue or a why\n", .{});
            fail += 1;
            continue;
        }
        if (!sameHosts(gap.?.absent, actual_absent.items)) {
            std.debug.print("platform: App.Options.{s} absence does not match option_gaps", .{field});
            if (gap.?.issue) |n| std.debug.print(" (#{d})", .{n});
            std.debug.print("\n", .{});
            fail += 1;
        }
    }

    for (matrix.option_gaps) |g| {
        if (all.get(g.field) == null) {
            std.debug.print("platform: option_gaps lists {s}, which no Options struct has\n", .{g.field});
            fail += 1;
        }
    }
    return fail;
}

fn findOptionGap(field: []const u8) ?matrix.OptionGap {
    for (matrix.option_gaps) |g| {
        if (std.mem.eql(u8, g.field, field)) return g;
    }
    return null;
}

fn sameHosts(a: []const matrix.Host, b: []const matrix.Host) bool {
    if (a.len != b.len) return false;
    for (a) |h| {
        var found = false;
        for (b) |o| if (h == o) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    return true;
}

fn hasName(names: []const []const u8, field: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, field)) return true;
    return false;
}

fn collectOptionsFields(src: []const u8, out: *std.ArrayList([]const u8), gpa: std.mem.Allocator) !void {
    const start_pat = "pub const Options = struct {";
    const start = std.mem.indexOf(u8, src, start_pat) orelse return;
    var rest = src[start + start_pat.len ..];
    var depth: u32 = 1;
    while (rest.len > 0) {
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..line_end];
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "//")) {
            for (line) |ch| {
                if (ch == '{') depth += 1;
                if (ch == '}') {
                    if (depth == 1) return;
                    depth -= 1;
                }
            }
            if (depth == 1) if (fieldName(trimmed)) |name| {
                try out.append(gpa, try gpa.dupe(u8, name));
            };
        }
        rest = if (line_end < rest.len) rest[line_end + 1 ..] else "";
    }
}

fn fieldName(trimmed: []const u8) ?[]const u8 {
    if (trimmed.len == 0) return null;
    if (!std.ascii.isAlphabetic(trimmed[0]) and trimmed[0] != '_') return null;
    var i: usize = 1;
    while (i < trimmed.len and (std.ascii.isAlphanumeric(trimmed[i]) or trimmed[i] == '_')) i += 1;
    if (i >= trimmed.len or trimmed[i] != ':') return null;
    return trimmed[0..i];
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
            std.debug.print("platform: undeclared stub {s} — add it to stub_files with an issue\n", .{path});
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

fn checkAlignCast(io: std.Io, gpa: std.mem.Allocator) !usize {
    var fail: usize = 0;
    const paths = [_][]const u8{
        "src/windows/task_dialog.zig",
        "src/windows/webview2.zig",
        "src/ui/d3d11_glue.zig",
    };
    var allowed_hit: [matrix.aligncast_allow.len]bool = @splat(false);
    for (paths) |path| {
        const src = readSrc(io, gpa, path) catch continue;
        defer gpa.free(src);
        if (std.mem.indexOf(u8, src, "GetProcAddress") == null) continue;
        var idents: std.ArrayList([]const u8) = .empty;
        defer idents.deinit(gpa);
        try collectGetProcIdents(src, &idents, gpa);
        for (idents.items) |ident| {
            if (rawPtrCast(src, ident)) |at| {
                const line = lineNo(src, at);
                var allowed = false;
                for (matrix.aligncast_allow, 0..) |a, i| {
                    if (std.mem.eql(u8, a.path, path) and std.mem.eql(u8, a.ident, ident)) {
                        allowed = true;
                        allowed_hit[i] = true;
                    }
                }
                if (allowed) {
                    std.debug.print("platform: expected failure #515: {s}:{d} @ptrCast({s}) without @alignCast\n", .{ path, line, ident });
                    continue;
                }
                std.debug.print("platform: {s}:{d} @ptrCast({s}) after GetProcAddress needs @alignCast (aarch64 fn ptrs)\n", .{ path, line, ident });
                fail += 1;
            }
        }
    }
    for (matrix.aligncast_allow, 0..) |a, i| {
        if (!allowed_hit[i]) {
            std.debug.print("platform: #{d} alignCast allowance for {s} ({s}) is unused; drop it\n", .{ a.issue, a.path, a.ident });
            fail += 1;
        }
    }
    return fail;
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
