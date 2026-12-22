//! Which of a WebKitGTK view's loads has the headers of `Page.loadRequest`,
//! and where they may go. WebKit's signals name no load, and those of a load
//! that another replaced still arrive after the call that replaced it. The
//! view's URI does not tell them apart: from that call on it is the new
//! load's, even as the old one's `started` arrives. What does:
//!
//! - A policy decision shows its request, headers included: a redirect that
//!   carries a load's headers is that load's.
//! - Our own decision comes before our `started`. Of the loads before it,
//!   little but their end is still to come by then.
//! - No redirect follows `committed`, so nothing waits for `finished`, which
//!   a cancelled load has too.
//!
//! A replaced load is watched until the one that replaced it commits: in
//! WebKitGTK 6.0 it can be in a process of its own, and redirect there
//! while the new one starts.
const std = @import("std");
const page_request = @import("../page_request.zig");

const ActiveScope = page_request.ActiveScope;
const PageHeader = page_request.PageHeader;

/// What to answer a policy decision for a page (not a new window).
pub const Verdict = enum {
    allow,
    /// It would take headers to another origin: load its URL without them.
    strip,
    /// It is a replaced load's. The newer load is on its way: load nothing.
    refuse,
};

pub const LoadScope = struct {
    /// The app's latest load, if it has headers and may still redirect.
    current: ActiveScope = .{},
    /// Loads with headers that newer ones replaced before they committed.
    replaced: std.ArrayList(ActiveScope) = .empty,
    /// How far the app's latest load is known to be.
    stage: enum { idle, asked, decided, started } = .idle,

    pub fn deinit(self: *LoadScope, gpa: std.mem.Allocator) void {
        self.end(gpa);
        self.replaced.deinit(gpa);
    }

    /// Whether any load's headers are watched: if not, nothing here is needed.
    pub fn watching(self: *const LoadScope) bool {
        return self.stage != .idle;
    }

    /// The app asks for a load, with `headers` or none.
    pub fn begin(self: *LoadScope, gpa: std.mem.Allocator, url: []const u8, headers: []const PageHeader) error{OutOfMemory}!void {
        var next: ActiveScope = .{};
        next.set(gpa, url, headers);
        if (headers.len > 0 and next.origin_url == null) return error.OutOfMemory;
        errdefer next.clear(gpa);
        if (self.current.origin_url != null) try self.replaced.append(gpa, self.current);
        self.current = next;
        self.stage = if (headers.len > 0 or self.replaced.items.len > 0) .asked else .idle;
    }

    /// A load of `url` is being decided. `headers.has(name)` says whether its
    /// request has a header.
    pub fn deciding(self: *LoadScope, url: []const u8, redirected: bool, headers: anytype) void {
        if (self.stage != .asked or redirected) return;
        const ours = if (self.current.origin_url != null)
            carries(&self.current, headers) and self.current.allowsHeadersFor(url)
        else
            !self.carriesReplaced(headers);
        if (ours) self.stage = .decided;
    }

    pub fn verdict(self: *const LoadScope, url: []const u8, redirected: bool, headers: anytype) Verdict {
        const has_ours = carries(&self.current, headers);
        const allowed = self.current.allowsHeadersFor(url);
        // Both loads may use the same names. Ours is asked for at its own
        // origin, and redirects only once it has started.
        const ours = has_ours and if (redirected) self.stage == .started else allowed;
        if (!ours and self.carriesReplaced(headers)) return .refuse;
        return if (has_ours and !allowed) .strip else .allow;
    }

    pub fn started(self: *LoadScope) void {
        if (self.stage == .decided) self.stage = .started;
    }

    pub fn committed(self: *LoadScope, gpa: std.mem.Allocator) void {
        if (self.stage == .started) self.end(gpa);
    }

    /// `cancelled`: another load took its place. That may be ours, started in
    /// a new process while the one before it was still starting in its own.
    pub fn failed(self: *LoadScope, gpa: std.mem.Allocator, cancelled: bool) void {
        if (self.stage != .started) return;
        if (cancelled) self.stage = .decided else self.end(gpa);
    }

    fn end(self: *LoadScope, gpa: std.mem.Allocator) void {
        self.current.clear(gpa);
        for (self.replaced.items) |*scope| scope.clear(gpa);
        self.replaced.clearRetainingCapacity();
        self.stage = .idle;
    }

    fn carriesReplaced(self: *const LoadScope, headers: anytype) bool {
        for (self.replaced.items) |*scope| if (carries(scope, headers)) return true;
        return false;
    }
};

fn carries(scope: *const ActiveScope, headers: anytype) bool {
    for (scope.header_names) |name| if (headers.has(name)) return true;
    return false;
}

const testing = std.testing;

/// A request's headers, by name.
const Names = struct {
    names: []const []const u8 = &.{},

    fn has(self: Names, name: []const u8) bool {
        for (self.names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
        return false;
    }
};

const none: Names = .{};
const key: Names = .{ .names = &.{"x-key"} };
const other: Names = .{ .names = &.{"X-Other"} };
const app_url = "http://app.test/redir";
const away = "http://away.test/landed";
const with_key: []const PageHeader = &.{.{ .name = "X-Key", .value = "k" }};
const with_other: []const PageHeader = &.{.{ .name = "X-Other", .value = "o" }};

test "a replaced load's events neither start nor end the scope of the load that replaced it" {
    // What 4.1 and 6.0 send, where the old page's `started` is late.
    var s: LoadScope = .{};
    defer s.deinit(testing.allocator);
    try s.begin(testing.allocator, app_url, with_key);
    s.started();
    s.failed(testing.allocator, true);
    try testing.expect(s.current.origin_url != null);
    s.deciding(app_url, false, key);
    try testing.expectEqual(Verdict.allow, s.verdict(app_url, false, key));
    s.started();
    try testing.expectEqual(Verdict.strip, s.verdict(away, true, key));

    // Where it ends after our decision: replaced, broken, or whole.
    for ([_]?bool{ true, false, null }) |cancelled| {
        try s.begin(testing.allocator, app_url, with_key);
        s.committed(testing.allocator);
        s.deciding(app_url, false, key);
        if (cancelled) |c| s.failed(testing.allocator, c) else s.committed(testing.allocator);
        try testing.expect(s.current.origin_url != null);
        s.started();
        try testing.expectEqual(Verdict.strip, s.verdict(away, true, key));
    }

    // Where it started in a process of its own after our decision.
    try s.begin(testing.allocator, app_url, with_key);
    s.deciding(app_url, false, key);
    s.started();
    s.failed(testing.allocator, true);
    s.started();
    try testing.expectEqual(Verdict.strip, s.verdict(away, true, key));
}

test "a scope ends as its own load commits or fails" {
    var s: LoadScope = .{};
    defer s.deinit(testing.allocator);
    for ([_]bool{ true, false }) |commits| {
        try s.begin(testing.allocator, app_url, with_key);
        try testing.expect(s.watching());
        s.deciding(app_url, false, key);
        s.started();
        try testing.expectEqual(Verdict.allow, s.verdict("http://app.test/next", true, key));
        if (commits) s.committed(testing.allocator) else s.failed(testing.allocator, false);
        try testing.expect(!s.watching());
        try testing.expectEqual(@as(?[]u8, null), s.current.origin_url);
        try testing.expectEqual(Verdict.allow, s.verdict(away, false, none));
    }
}

test "a replaced load's redirect is refused, whichever headers the newer load has" {
    for ([_][]const PageHeader{ &.{}, with_other, with_key }, [_]Names{ none, other, key }) |headers, names| {
        var s: LoadScope = .{};
        defer s.deinit(testing.allocator);
        try s.begin(testing.allocator, app_url, with_key);
        s.deciding(app_url, false, key);
        s.started();
        try s.begin(testing.allocator, "http://new.test/", headers);
        // Before our decision and after it, to the newer load's origin too.
        for (0..2) |_| {
            try testing.expectEqual(Verdict.refuse, s.verdict(away, true, key));
            try testing.expectEqual(Verdict.refuse, s.verdict("http://new.test/x", true, key));
            s.deciding("http://new.test/", false, names);
            try testing.expectEqual(Verdict.allow, s.verdict("http://new.test/", false, names));
        }
        s.started();
        s.committed(testing.allocator);
        try testing.expect(!s.watching());
        try testing.expectEqual(@as(usize, 0), s.replaced.items.len);
    }
}

test "a load replaced before it was decided is refused, not loaded over the newer one" {
    var s: LoadScope = .{};
    defer s.deinit(testing.allocator);
    try s.begin(testing.allocator, away, with_key);
    try s.begin(testing.allocator, app_url, with_key);
    s.deciding(away, false, key);
    try testing.expectEqual(Verdict.refuse, s.verdict(away, false, key));
    s.deciding(app_url, false, key);
    try testing.expectEqual(Verdict.allow, s.verdict(app_url, false, key));
    s.started();
    try testing.expectEqual(Verdict.strip, s.verdict(away, true, key));
}

test "loads without the headers go where they like: frames, links, pages without any" {
    var s: LoadScope = .{};
    defer s.deinit(testing.allocator);
    try s.begin(testing.allocator, app_url, &.{});
    try testing.expect(!s.watching());
    try s.begin(testing.allocator, app_url, with_key);
    for (0..2) |_| {
        try testing.expectEqual(Verdict.allow, s.verdict(away, false, none));
        try testing.expectEqual(Verdict.allow, s.verdict(away, true, none));
        s.deciding(app_url, false, key);
        s.started();
    }
}

test "a load out of memory leaves the one before it watched" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var s: LoadScope = .{};
            defer s.deinit(gpa);
            try s.begin(gpa, app_url, with_key);
            s.deciding(app_url, false, key);
            s.started();
            s.begin(gpa, away, with_other) catch |err| {
                try testing.expectEqual(Verdict.strip, s.verdict(away, true, key));
                return err;
            };
        }
    }.run, .{});
}
