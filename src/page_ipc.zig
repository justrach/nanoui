//! Who in a page may call the app's services (`PageOptions.ipc_policy`):
//! decided before a call is dispatched, the same on every platform.
const std = @import("std");
const page = @import("page.zig");
const page_request = @import("page_request.zig");

/// nanoui's own origin as policies name it on every platform. WebView2 has no
/// such scheme: there the app's assets are on `page.origin`.
const own_origin = "nanoui://localhost";

/// Which documents in a page may call bound services. A call it refuses never
/// reaches the service. The main frame gets the error reply; a refused
/// subframe gets none, and its window messages are dropped too.
pub const PageIpcPolicy = struct {
    /// The origins that may call (`nanoui://localhost`, the app's own assets
    /// on every platform, or `https://app.example.com:8443`): scheme, host
    /// without regard to case, and port, a default one implied. An entry that
    /// is not `nanoui://`, `http://` or `https://` matches nothing. Empty:
    /// any origin.
    origins: []const []const u8 = &.{},
    /// Refuse calls from subframes (iframes), whatever their origin. One of
    /// the page's own origin can still call through `window.parent`.
    main_frame_only: bool = false,

    /// Whether a call from a document on `origin` (`Call.origin`) may be
    /// dispatched. An unknown or opaque origin is none of `origins`.
    pub fn allows(self: PageIpcPolicy, origin: []const u8, is_main_frame: bool) bool {
        if (self.main_frame_only and !is_main_frame) return false;
        if (self.origins.len == 0) return true;
        for (self.origins) |entry| if (matches(entry, origin)) return true;
        return false;
    }

    fn matches(entry: []const u8, origin: []const u8) bool {
        // `sameOrigin` would read either as a path on nanoui's own origin.
        if (!page_request.isAbsoluteUrl(entry) or !page_request.isAbsoluteUrl(origin)) return false;
        if (page_request.sameOrigin(entry, origin)) return true;
        return page_request.sameOrigin(entry, own_origin) and page_request.sameOrigin(page.origin, origin);
    }
};

/// WebKitGTK's script messages say neither which frame sent them nor from
/// where, so the top frame says it itself: a script injected there before the
/// page's own puts a secret and the document's origin in front of what the
/// page posts. A subframe cannot read either, and its posts come without.
pub const Tag = struct {
    token: [32]u8,

    pub const Message = struct {
        body: []const u8,
        /// The document's serialized origin ("null" for an opaque one); ""
        /// for a subframe.
        origin: []const u8 = "",
        main: bool = false,
    };

    // `origin` is the document's at its start, before it could redefine it;
    // the app's assets keep theirs where WebKit calls the scheme opaque. The
    // handler's wrapper is held by the window: WebKit collects one nothing
    // refers to, and the next would come without this `postMessage`.
    const before =
        \\(function(t){try{var w=window,h=w.webkit&&w.webkit.messageHandlers&&w.webkit.messageHandlers.nanoui;
        \\if(!h||w.__nanouiHandler)return;
        \\var o=w.origin;if((!o||o==="null")&&location.protocol==="nanoui:")o="nanoui://"+location.host;
        \\var p=t+"\n"+(o||"null")+"\n",s=h.postMessage.bind(h);
        \\h.postMessage=function(m){return s(p+(typeof m==="string"?m:JSON.stringify(m)));};
        \\Object.defineProperty(w,"__nanouiHandler",{value:h});
        \\}catch(e){}})("
    ;

    pub fn init(io: std.Io) Tag {
        var raw: [16]u8 = undefined;
        io.random(&raw);
        return .{ .token = std.fmt.bytesToHex(raw, .lower) };
    }

    /// The script for the top frame, with `bridge` after it.
    pub fn script(self: *const Tag, gpa: std.mem.Allocator, bridge: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}{s}\");{s}", .{ before, &self.token, bridge }, 0);
    }

    pub fn parse(self: *const Tag, text: []const u8) Message {
        const n = self.token.len;
        if (text.len <= n or text[n] != '\n' or !std.mem.eql(u8, text[0..n], &self.token)) return .{ .body = text };
        const rest = text[n + 1 ..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return .{ .body = text };
        return .{ .body = rest[end + 1 ..], .origin = rest[0..end], .main = true };
    }
};

/// The URL of a document on `origin`, where the view says `uri`. The view
/// gives the URL it is going to while that still loads and the old document
/// goes on posting, so `uri` counts only where its origin is the document's.
pub fn documentUrl(origin: []const u8, uri: []const u8) []const u8 {
    if (page_request.isAbsoluteUrl(origin) and page_request.isAbsoluteUrl(uri) and page_request.sameOrigin(origin, uri)) return uri;
    return origin;
}

const testing = std.testing;

test "an IPC policy without origins allows any caller" {
    const p: PageIpcPolicy = .{};
    try testing.expect(p.allows("nanoui://localhost", true));
    try testing.expect(p.allows("https://evil.example", false));
    try testing.expect(p.allows("", true));
}

test "an IPC policy lets only a listed origin call, matched whole" {
    const p: PageIpcPolicy = .{ .origins = &.{ "nanoui://localhost", "https://app.example.com" } };
    try testing.expect(p.allows("nanoui://localhost", true));
    try testing.expect(p.allows("https://app.example.com", true));
    try testing.expect(!p.allows("https://evil.example", true));
    // No prefixes either way: a longer host, a shorter one, another scheme.
    try testing.expect(!p.allows("https://app.example.com.evil.example", true));
    try testing.expect(!p.allows("https://app.example.co", true));
    try testing.expect(!p.allows("http://app.example.com", true));
    try testing.expect(!p.allows("", true));
}

test "an IPC policy's origins compare ports as sameOrigin does" {
    const p: PageIpcPolicy = .{ .origins = &.{ "http://localhost:5173", "https://app.example.com" } };
    try testing.expect(p.allows("http://localhost:5173", true));
    try testing.expect(!p.allows("http://localhost", true));
    try testing.expect(!p.allows("http://localhost:51730", true));
    try testing.expect(p.allows("https://app.example.com:443", true));
    try testing.expect(!p.allows("https://app.example.com:8443", true));
}

test "an IPC policy's origins ignore case and a trailing slash" {
    const p: PageIpcPolicy = .{ .origins = &.{"https://App.Example.com/"} };
    try testing.expect(p.allows("https://app.example.com", true));
    try testing.expect(p.allows("HTTPS://APP.EXAMPLE.COM", true));
    // An unknown origin is none of them, even nanoui's own.
    const own: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"} };
    try testing.expect(!own.allows("", true));
}

test "an IPC policy refuses subframes only when main_frame_only" {
    const any: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"} };
    try testing.expect(any.allows("nanoui://localhost", false));
    const main: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"}, .main_frame_only = true };
    try testing.expect(main.allows("nanoui://localhost", true));
    try testing.expect(!main.allows("nanoui://localhost", false));
    // Without a list of origins it still holds.
    const frames: PageIpcPolicy = .{ .main_frame_only = true };
    try testing.expect(frames.allows("https://evil.example", true));
    try testing.expect(!frames.allows("nanoui://localhost", false));
}

test "an IPC policy takes no blob, data, file or about document for nanoui's own" {
    const originOf = @import("ipc.zig").originOf;
    const p: PageIpcPolicy = .{ .origins = &.{ "nanoui://localhost", page.origin, "https://app.example.com" } };
    for ([_][]const u8{
        "blob:https://evil.example/0f0f",
        "blob:nanoui://localhost/0f0f",
        "data:text/html,<a href=https://app.example.com>",
        "data:text/html,nanoui://localhost",
        "file:///etc/passwd",
        "about:blank#https://app.example.com",
        "about:srcdoc",
        "null",
    }) |url| {
        try testing.expect(!p.allows(originOf(url), true));
        try testing.expect(!p.allows(url, true));
    }
    const tail: [4096]u8 = @splat('a');
    try testing.expect(!p.allows("blob:https://evil.example/" ++ &tail, true));
}

test "an IPC policy's entry without a scheme grants nothing" {
    for ([_][]const u8{ "app.example.com", "*", "", "/", "null", "file://", "blob:https://app.example.com", "app://x" }) |entry| {
        const p: PageIpcPolicy = .{ .origins = &.{entry} };
        for ([_][]const u8{ page.origin, "nanoui://localhost", "https://app.example.com", "", "null", "file://" }) |origin|
            try testing.expect(!p.allows(origin, true));
    }
}

test "an IPC policy names the app's own origin the same on every platform" {
    const p: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"} };
    try testing.expect(p.allows(page.origin, true));
    const other: PageIpcPolicy = .{ .origins = &.{"https://app.example.com"} };
    try testing.expect(!other.allows(page.origin, true));
}

test "a tagged message is the main frame's, and says its document's origin" {
    const tag: Tag = .{ .token = "0123456789abcdef0123456789abcdef".* };
    const t = tag.parse(&tag.token ++ "\nnanoui://localhost\n{\"t\":\"call\"}");
    try testing.expect(t.main);
    try testing.expectEqualStrings("nanoui://localhost", t.origin);
    try testing.expectEqualStrings("{\"t\":\"call\"}", t.body);
    const empty = tag.parse(&tag.token ++ "\nnull\n");
    try testing.expect(empty.main);
    try testing.expectEqualStrings("", empty.body);
}

test "a message without the whole tag is a subframe's" {
    const tag: Tag = .{ .token = "0123456789abcdef0123456789abcdef".* };
    const guess: [32]u8 = @splat('x');
    for ([_][]const u8{ "{\"t\":\"call\"}", "", &tag.token, &tag.token ++ "\n", &tag.token ++ "\n{\"t\":\"call\"}", &guess ++ "\nnanoui://localhost\n{}" }) |text| {
        const m = tag.parse(text);
        try testing.expect(!m.main);
        try testing.expectEqualStrings("", m.origin);
        try testing.expectEqualStrings(text, m.body);
    }
    const script = try tag.script(testing.allocator, "bridge()");
    defer testing.allocator.free(script);
    try testing.expect(std.mem.endsWith(u8, script, "(\"" ++ &tag.token ++ "\");bridge()"));
}

test "a pending navigation does not lend its origin to the document that started it" {
    const policy: PageIpcPolicy = .{ .origins = &.{ "nanoui://localhost", "https://app.example.com" } };
    for ([_][]const u8{ "https://app.example.com/slow", "nanoui://localhost/", "blob:https://evil.example/1", "" }) |uri| {
        const url = documentUrl("https://evil.example", uri);
        try testing.expectEqualStrings("https://evil.example", url);
        try testing.expect(!policy.allows(@import("ipc.zig").originOf(url), true));
    }
    // An opaque document is nobody's, wherever the view says it is.
    try testing.expectEqualStrings("null", documentUrl("null", "https://app.example.com/sandboxed"));
    // The document's own URL keeps its path.
    try testing.expectEqualStrings("https://app.example.com:443/a?b", documentUrl("https://app.example.com", "https://app.example.com:443/a?b"));
}
