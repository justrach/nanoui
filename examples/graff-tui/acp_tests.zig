//! In-memory peers: no processes, filesystem access, or live agent required.
const std = @import("std");
const acp = @import("acp.zig");
const wire = @import("acp_wire.zig");
const field = wire.field;
const expect = std.testing.expect;
const eql = std.testing.expectEqual;
const str = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const a = std.testing.allocator;
const cwd = "/sample-workspace";

const Peer = struct {
    session: acp.Session,
    events: std.ArrayList(acp.Event) = .empty,
    output: std.Io.Writer.Allocating = .init(a),
    arena: std.heap.ArenaAllocator = .init(a),
    consumed: usize = 0,

    fn init(resume_id: ?[]const u8) Peer {
        return .{ .session = .init(a, cwd, resume_id) };
    }

    fn deinit(p: *Peer) void {
        p.session.deinit();
        p.output.deinit();
        p.events.deinit(a);
        p.arena.deinit();
    }

    fn record(p: *Peer, event: acp.Event) !void {
        const pool = p.arena.allocator();
        const copy: acp.Event = switch (event) {
            .assistant => |s| .{ .assistant = try pool.dupe(u8, s) },
            .thought => |s| .{ .thought = try pool.dupe(u8, s) },
            .user_text => |s| .{ .user_text = try pool.dupe(u8, s) },
            .problem => |s| .{ .problem = try pool.dupe(u8, s) },
            .tool => |t| .{ .tool = .{
                .id = try pool.dupe(u8, t.id),
                .title = if (t.title) |s| try pool.dupe(u8, s) else null,
                .status = if (t.status) |s| try pool.dupe(u8, s) else null,
                .details = if (t.details) |s| try pool.dupe(u8, s) else null,
            } },
            .permission => |options| capture: {
                const saved = try pool.alloc(acp.Option, options.len);
                for (options, saved) |option, *item| item.* = .{ .label = try pool.dupe(u8, option.label) };
                break :capture .{ .permission = saved };
            },
            else => event,
        };
        try p.events.append(a, copy);
    }

    fn receive(p: *Peer, line: []const u8) !void {
        try p.session.receive(line, &p.output.writer, p, record);
    }

    fn next(p: *Peer) !wire.Value {
        const remaining = p.output.written()[p.consumed..];
        const end = std.mem.indexOfScalar(u8, remaining, '\n') orelse return error.NoCompleteFrame;
        p.consumed += end + 1;
        const v = try std.json.parseFromSliceLeaky(wire.Value, p.arena.allocator(), remaining[0..end], .{ .allocate = .alloc_always });
        try str("2.0", field(v, "jsonrpc").string);
        return v;
    }

    fn noOutput(p: *Peer) !void {
        try eql(p.consumed, p.output.written().len);
    }

    fn tags(p: *Peer, expected: []const std.meta.Tag(acp.Event)) !void {
        try eql(expected.len, p.events.items.len);
        for (expected, p.events.items) |tag, event| try eql(tag, std.meta.activeTag(event));
    }

    fn initialize(p: *Peer) !void {
        try p.session.begin(&p.output.writer);
        const request = try p.next();
        try str("initialize", field(request, "method").string);
        try eql(1, field(request, "id").integer);
        const params = field(request, "params");
        try eql(1, field(params, "protocolVersion").integer);
        try eql(0, field(params, "clientCapabilities").object.count());
    }

    fn establish(p: *Peer, image: bool) !void {
        try p.initialize();
        try p.receive(if (image)
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}}}}
        else
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        const request = try p.next();
        try str("session/new", field(request, "method").string);
        try eql(2, field(request, "id").integer);
        try checkDirectory(request);
        try p.receive(
            \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"example-session"}}
        );
        try p.tags(&.{.ready});
        try eql(image, p.session.can_image);
    }

    fn prompt(p: *Peer) !void {
        try p.session.prompt("Hello", null, &p.output.writer);
        const request = try p.next();
        try str("session/prompt", field(request, "method").string);
        try eql(3, field(request, "id").integer);
        try str("example-session", field(field(request, "params"), "sessionId").string);
    }
};

fn checkDirectory(request: wire.Value) !void {
    const params = field(request, "params");
    try str(cwd, field(params, "cwd").string);
    try eql(0, field(params, "mcpServers").array.items.len);
}

const assistant =
    \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"example-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"héllo"}}}}
;
const user_message =
    \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"example-session","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"earlier question"}}}}
;
const cancelled =
    \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}
;

const permission_params =
    \\{"sessionId":"example-session","toolCall":{"toolCallId":"sample-tool"},"options":[{"optionId":"yes\"once","name":"Allow once","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}
;
const permission_string =
    \\{"jsonrpc":"2.0","method":"session/request_permission","id":"request\n\"a","params":
++ permission_params ++ "}";
const permission_number =
    \\{"jsonrpc":"2.0","method":"session/request_permission","id":-9,"params":
++ permission_params ++ "}";
const permission_late =
    \\{"jsonrpc":"2.0","method":"session/request_permission","id":20,"params":
++ permission_params ++ "}";

fn expectCancelled(response: wire.Value) !void {
    const outcome = field(field(response, "result"), "outcome");
    try str("cancelled", field(outcome, "outcome").string);
    try expect(wire.get(outcome, "optionId") == null);
}

test "matches only its handshake and prompt responses and streams the active session" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.initialize();
    try p.receive(
        \\{"jsonrpc":"2.0","id":"1","result":{"protocolVersion":1}}
    );
    try p.receive(
        \\{"jsonrpc":"2.0","id":9,"result":{"protocolVersion":1}}
    );
    try p.noOutput();
    try p.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}\r\n");
    try checkDirectory(try p.next());
    try p.receive(
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"example-session"}}
    );
    try p.receive(assistant);
    try p.prompt();
    try expectError(error.SessionNotReady, p.session.prompt("Again", null, &p.output.writer));
    try p.receive(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ignore"}}}}
    );
    try p.receive(user_message);
    try p.receive(
        \\{"jsonrpc":"2.0","method":"unused/notification","params":{}}
    );
    try p.receive(
        \\{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}
    );
    try p.tags(&.{.ready});
    try p.receive(assistant);
    try p.receive(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"example-session","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"explanation"}}}}
    );
    try p.tags(&.{ .ready, .running, .assistant, .thought });
    try str("héllo", p.events.items[2].assistant);
    try str("explanation", p.events.items[3].thought);
    try p.receive(
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
    );
    try p.receive(assistant);
    try p.tags(&.{ .ready, .running, .assistant, .thought, .done });
    try p.noOutput();
}

test "replay uses only the advertised load method and the requested session" {
    var p: Peer = .init("example-session");
    defer p.deinit();
    try p.initialize();
    try p.receive(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}
    );
    const request = try p.next();
    try checkDirectory(request);
    try str("session/load", field(request, "method").string);
    try str("example-session", field(field(request, "params"), "sessionId").string);
    try p.receive(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"another-session","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"other history"}}}}
    );
    try p.receive(user_message);
    try p.receive(assistant);
    try p.receive(permission_number);
    try eql(-32602, field(field(try p.next(), "error"), "code").integer);
    try p.tags(&.{ .user_text, .assistant });
    try str("earlier question", p.events.items[0].user_text);
    try p.receive(
        \\{"jsonrpc":"2.0","id":2,"result":null}
    );
    try p.receive(user_message);
    try p.tags(&.{ .user_text, .assistant, .ready });
    try p.prompt();
}

test "unadvertised resume and incompatible ACP versions stop setup visibly" {
    var p: Peer = .init("example-session");
    defer p.deinit();
    try p.initialize();
    try p.receive(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try p.tags(&.{.problem});
    try p.noOutput();
    try expectError(error.SessionNotReady, p.session.prompt("hello", null, &p.output.writer));

    var incompatible: Peer = .init(null);
    defer incompatible.deinit();
    try incompatible.initialize();
    try incompatible.receive(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2}}
    );
    try incompatible.tags(&.{.problem});
    try incompatible.noOutput();
}

test "permissions preserve exact IDs, never select automatically, and answer once through cancel" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    try p.prompt();
    try p.receive(permission_string);
    try p.receive(permission_string);
    try p.tags(&.{ .ready, .running, .permission });
    const options = p.events.items[2].permission;
    try eql(2, options.len);
    try str("Allow once", options[0].label);
    try str("Reject", options[1].label);
    try expectError(error.InvalidOption, p.session.reply(2, &p.output.writer));
    try p.noOutput();
    try p.session.reply(0, &p.output.writer);
    const selected = try p.next();
    try str("request\n\"a", field(selected, "id").string);
    const outcome = field(field(selected, "result"), "outcome");
    try str("selected", field(outcome, "outcome").string);
    try str("yes\"once", field(outcome, "optionId").string);
    try expectError(error.NoPermission, p.session.reply(0, &p.output.writer));
    try p.receive(permission_string);
    try p.noOutput();
    try p.receive(permission_number);
    try p.session.cancel(&p.output.writer);
    const response = try p.next();
    try eql(-9, field(response, "id").integer);
    try expectCancelled(response);
    const cancel_notice = try p.next();
    try str("session/cancel", field(cancel_notice, "method").string);
    try expect(wire.get(cancel_notice, "id") == null);
    try str("example-session", field(field(cancel_notice, "params"), "sessionId").string);
    try expectError(error.NoPermission, p.session.reply(0, &p.output.writer));
    try p.session.cancel(&p.output.writer);
    try p.receive(permission_number);
    try p.noOutput();
    try p.receive(permission_late);
    const late = try p.next();
    try eql(20, field(late, "id").integer);
    try expectCancelled(late);
    try p.receive(permission_late);
    try p.receive(assistant);
    try p.receive(cancelled);
    try p.receive(permission_late);
    try p.tags(&.{ .ready, .running, .permission, .permission, .done });
    try p.noOutput();
}

test "extra permissions are cancelled and null reply dismisses the visible choice" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    try p.prompt();
    try p.receive(permission_number);
    try p.receive(permission_late);
    const extra = try p.next();
    try eql(20, field(extra, "id").integer);
    try expectCancelled(extra);
    try p.tags(&.{ .ready, .running, .permission });
    try p.session.reply(null, &p.output.writer);
    const dismissed = try p.next();
    try eql(-9, field(dismissed, "id").integer);
    try expectCancelled(dismissed);
    try expectError(error.NoPermission, p.session.reply(0, &p.output.writer));
    try p.noOutput();
}

test "disconnect clears an unanswered permission without writing" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(true);
    try p.prompt();
    try p.receive(permission_number);
    try p.session.disconnected(&p, Peer.record);
    try p.session.disconnected(&p, Peer.record);
    try p.tags(&.{ .ready, .running, .permission, .clear_permission, .problem, .done });
    try expect(!p.session.can_image);
    try expectError(error.NoPermission, p.session.reply(0, &p.output.writer));
    try p.noOutput();
}

test "a failed cancel write cannot leave an approvable request" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    try p.prompt();
    try p.receive(permission_number);
    var broken: std.Io.Writer = .failing;
    try expectError(error.WriteFailed, p.session.cancel(&broken));
    try expectError(error.NoPermission, p.session.reply(0, &p.output.writer));
    try p.session.cancel(&p.output.writer);
    try p.receive(permission_number);
    try p.noOutput();
    try p.session.disconnected(&p, Peer.record);
    try p.tags(&.{ .ready, .running, .permission, .problem, .done });
}

test "prompt failure closes an unanswered request before reporting the error" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    try p.prompt();
    try p.receive(permission_number);
    try p.receive(
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"Example agent error"}}
    );
    try expectCancelled(try p.next());
    try p.tags(&.{ .ready, .running, .permission, .clear_permission, .problem, .done });
    try str("Example agent error", p.events.items[4].problem);
    try expectError(error.NoPermission, p.session.reply(0, &p.output.writer));
    try p.receive(permission_late);
    try eql(-32602, field(field(try p.next(), "error"), "code").integer);
    try p.noOutput();
}

test "unknown, malformed and out-of-session requests get immediate errors" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    try p.prompt();
    try p.receive(
        \\{"jsonrpc":"2.0","id":999999999999999999999,"method":"fs/read_text_file","params":{}}
    );
    const unknown = try p.next();
    try str("999999999999999999999", field(unknown, "id").number_string);
    try eql(-32601, field(field(unknown, "error"), "code").integer);
    try p.receive(
        \\{"jsonrpc":"2.0","id":1.5,"method":"session/request_permission","params":{}}
    );
    const bad_id = try p.next();
    try expect(field(bad_id, "id") == .null);
    try eql(-32600, field(field(bad_id, "error"), "code").integer);
    try p.receive(
        \\{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"example-session","toolCall":{"toolCallId":"one"},"options":[{"optionId":"dup","name":"Yes","kind":"allow_once"},{"optionId":"dup","name":"No","kind":"reject_once"}]}}
    );
    try eql(-32602, field(field(try p.next(), "error"), "code").integer);
    try p.receive(
        \\{"jsonrpc":"2.0","id":8,"method":"session/request_permission","params":{"sessionId":"other-session","toolCall":{"toolCallId":"one"},"options":[{"optionId":"yes","name":"Yes","kind":"allow_once"}]}}
    );
    try eql(-32602, field(field(try p.next(), "error"), "code").integer);
    try p.tags(&.{.ready});
    try p.noOutput();
}

test "structured tool updates use the same ID and emit replacement details" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    try p.prompt();
    try p.receive(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"example-session","update":{"sessionUpdate":"tool_call","toolCallId":"one","title":"Edit note","status":"pending","rawOutput":{"ignore":"not display content"}}}}
    );
    try p.receive(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"example-session","update":{"sessionUpdate":"tool_call_update","toolCallId":"one","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Updated"}},{"type":"diff","path":"note.txt","oldText":"Before text","newText":"After text"}]}}}
    );
    try p.receive(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"example-session","update":{"sessionUpdate":"tool_call_update","toolCallId":"one","content":[]}}}
    );
    try p.tags(&.{ .ready, .running, .tool, .tool, .tool });
    const start = p.events.items[2].tool;
    const update = p.events.items[3].tool;
    const clear = p.events.items[4].tool;
    try str("Edit note", start.title.?);
    try expect(start.details == null);
    try str(start.id, update.id);
    try str(start.id, clear.id);
    try expect(update.title == null);
    try str("completed", update.status.?);
    try str("Updated\nBefore note.txt:\nBefore text\nAfter note.txt:\nAfter text", update.details.?);
    try str("", clear.details.?);
}

test "image capability gates base64 PNG prompts and JSON escaping round trips" {
    const png: acp.Image = .{ .mime_type = "image/png", .data = "\x89PNG\r\n\x1a\n" };
    const text = "sample \"quote\" \\ slashes\n\r\t\x00 café";
    var capable: Peer = .init(null);
    defer capable.deinit();
    try capable.establish(true);
    try capable.session.prompt(text, png, &capable.output.writer);
    const prompt = field(field(try capable.next(), "params"), "prompt").array.items;
    try eql(2, prompt.len);
    try str("text", field(prompt[0], "type").string);
    try str(text, field(prompt[0], "text").string);
    try str("image", field(prompt[1], "type").string);
    try str("image/png", field(prompt[1], "mimeType").string);
    try str("iVBORw0KGgo=", field(prompt[1], "data").string);
    try capable.noOutput();

    var plain: Peer = .init(null);
    defer plain.deinit();
    try plain.establish(false);
    try expectError(error.ImageNotSupported, plain.session.prompt(text, png, &plain.output.writer));
    try plain.noOutput();
    try plain.session.prompt(text, null, &plain.output.writer);
    try eql(1, field(field(try plain.next(), "params"), "prompt").array.items.len);
}

test "expanded JSON is bounded before anything reaches the output writer" {
    var p: Peer = .init(null);
    defer p.deinit();
    try p.establish(false);
    const payload = try a.alloc(u8, acp.max_frame_bytes / 6 + 1);
    defer a.free(payload);
    @memset(payload, 0);
    try expectError(error.FrameTooLarge, p.session.prompt(payload, null, &p.output.writer));
    try expectError(error.InvalidUtf8, p.session.prompt("\xff", null, &p.output.writer));
    try p.noOutput();
    try p.receive("{}\n{}\n");
    try p.tags(&.{ .ready, .problem });
}
