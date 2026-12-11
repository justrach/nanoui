//! AppKit Writing Tools bridge (`NSWritingToolsCoordinator`, macOS 15.2+).
//! Dynamically attaches when available, enforces password and stale-state
//! exclusions, and routes accepted replacements and selections through `textinput`.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const text_services = @import("text_services.zig");
const textinput = @import("textinput.zig");
const Surface = @import("surface.zig").Surface;

const NSRange = textinput.NSRange;
const not_found: usize = @as(usize, std.math.maxInt(isize));

const BlockHeader = extern struct {
    isa: ?*anyopaque,
    flags: i32,
    reserved: i32,
    invoke: *const anyopaque,
};

fn callBlock0(block: objc.Object) void {
    const hdr: *const BlockHeader = @ptrCast(@alignCast(block));
    const f: *const fn (*anyopaque) callconv(.c) void = @ptrCast(@alignCast(hdr.invoke));
    f(@ptrCast(block));
}

fn callBlock1(block: objc.Object, arg: ?objc.Object) void {
    const hdr: *const BlockHeader = @ptrCast(@alignCast(block));
    const f: *const fn (*anyopaque, ?objc.Object) callconv(.c) void = @ptrCast(@alignCast(hdr.invoke));
    f(@ptrCast(block), arg);
}

pub const Host = struct {
    coordinator: ?objc.Object = null,
    delegate: ?objc.Object = null,
    session: text_services.WritingToolsSession = .{},
    last_behavior: i8 = -2,
    active_uuid: ?objc.Object = null,
    applying: bool = false,

    pub fn attach(h: *Host, s: *Surface) void {
        const coord_cls = objc.classOpt("NSWritingToolsCoordinator") orelse return;
        if (!objc.msg(objc.BOOL, s.nsview, "respondsToSelector:", .{objc.sel("setWritingToolsCoordinator:")})) return;
        const del_cls = objc.defineClass(.{
            .name = "NanoUIWritingToolsDelegate",
            .superclass = "NSObject",
            .methods = &delegate_methods,
        });
        const del = objc.msg(objc.Object, objc.msg(objc.Object, del_cls, "alloc", .{}), "init", .{});
        objc.setZig(del, s);
        const coord = objc.msg(objc.Object, objc.msg(objc.Object, coord_cls, "alloc", .{}), "initWithDelegate:", .{del});
        h.delegate = del;
        h.coordinator = coord;
        objc.msg(void, s.nsview, "setWritingToolsCoordinator:", .{coord});
        h.sync(s);
    }

    pub fn sync(h: *Host, s: *Surface) void {
        const coord = h.coordinator orelse return;
        const f_opt = s.ctx.focused_text;
        const want: text_services.WritingToolsBehavior = if (f_opt) |f|
            if (text_services.isPassword(f, s.ctx.focused_password)) .none else f.services.capabilities.allowsWritingTools()
        else
            .none;
        const raw: i8 = @backingInt(want);
        if (raw != h.last_behavior) {
            h.last_behavior = raw;
            objc.msg(void, coord, "setPreferredBehavior:", .{@as(objc.NSInteger, raw)});
        }
        if (!h.applying and h.session.sync(f_opt, s.ctx.focused_password)) {
            h.clearContext();
            objc.msg(void, coord, "stopWritingTools", .{});
        }
    }

    pub fn deinit(h: *Host, s: *Surface) void {
        if (h.coordinator) |coord| {
            objc.msg(void, coord, "stopWritingTools", .{});
            if (objc.msg(objc.BOOL, s.nsview, "respondsToSelector:", .{objc.sel("setWritingToolsCoordinator:")})) {
                objc.msg(void, s.nsview, "setWritingToolsCoordinator:", .{@as(?objc.Object, null)});
            }
            objc.release(coord);
            h.coordinator = null;
        }
        if (h.delegate) |del| {
            objc.setZig(del, null);
            objc.release(del);
            h.delegate = null;
        }
        h.clearContext();
        h.session.reset();
    }

    fn clearContext(h: *Host) void {
        if (h.active_uuid) |u| {
            objc.release(u);
            h.active_uuid = null;
        }
    }

    fn matchesContext(h: *const Host, ctx_obj: objc.Object) bool {
        const active = h.active_uuid orelse return false;
        const id_obj = objc.msg(?objc.Object, ctx_obj, "identifier", .{}) orelse return false;
        return objc.msg(objc.BOOL, active, "isEqual:", .{id_obj});
    }

    pub fn writingToolsState(h: *const Host) text_services.WritingToolsState {
        return h.session.state;
    }
};

fn hostOf(obj: objc.Object) ?struct { s: *Surface, h: *Host } {
    const s = objc.getZig(Surface, obj) orelse return null;
    if (s.dead) return null;
    return .{ .s = s, .h = &s.text_services.wt };
}

fn emptyArray() objc.Object {
    return objc.msg(objc.Object, objc.class("NSArray"), "array", .{});
}

fn requestsContexts(obj: objc.Object, _: objc.SEL, _: objc.Object, scope: objc.NSInteger, completion: objc.Object) callconv(.c) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const pair = hostOf(obj) orelse return callBlock1(completion, emptyArray());
    const f = pair.s.ctx.focused_text orelse return callBlock1(completion, emptyArray());
    const snap = pair.h.session.begin(f, pair.s.ctx.focused_password, scope != 0) orelse return callBlock1(completion, emptyArray());
    const ctx_cls = objc.classOpt("NSWritingToolsCoordinatorContext") orelse return callBlock1(completion, emptyArray());

    const slice = f.text[snap.range.start..snap.range.end];
    const as = objc.msg(objc.Object, objc.class("NSAttributedString"), "alloc", .{});
    const attr_str = objc.msg(objc.Object, as, "initWithString:", .{objc.nsString(slice)});
    defer objc.release(attr_str);

    const sel = text_services.selectedRange(f);
    const rel_lo: usize = if (sel.start >= snap.range.start and sel.start <= snap.range.end)
        @intCast(cf.utf16Offset(slice, sel.start - snap.range.start))
    else
        0;
    const rel_hi: usize = if (sel.end >= snap.range.start and sel.end <= snap.range.end)
        @intCast(cf.utf16Offset(slice, sel.end - snap.range.start))
    else
        rel_lo;

    const wt_ctx = objc.msg(
        objc.Object,
        objc.msg(objc.Object, ctx_cls, "alloc", .{}),
        "initWithAttributedString:range:",
        .{ attr_str, NSRange{ .location = rel_lo, .length = rel_hi -| rel_lo } },
    );
    defer objc.release(wt_ctx);

    pair.h.clearContext();
    if (objc.msg(?objc.Object, wt_ctx, "identifier", .{})) |id_obj| {
        pair.h.active_uuid = objc.retain(id_obj);
    }
    const arr = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{wt_ctx});
    callBlock1(completion, arr);
}

fn replaceRange(
    obj: objc.Object,
    _: objc.SEL,
    _: objc.Object,
    range: NSRange,
    ctx_obj: objc.Object,
    proposed: objc.Object,
    _: objc.NSInteger,
    _: ?objc.Object,
    completion: objc.Object,
) callconv(.c) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const pair = hostOf(obj) orelse return callBlock1(completion, null);
    if (!pair.h.matchesContext(ctx_obj)) return callBlock1(completion, null);
    const f = pair.s.ctx.focused_text orelse return callBlock1(completion, null);
    if (!pair.h.session.scope_range.validIn(f.text)) return callBlock1(completion, null);
    const scope_slice = f.text[pair.h.session.scope_range.start..pair.h.session.scope_range.end];
    const rel_bytes = textinput.clampRange(scope_slice, range) orelse return callBlock1(completion, null);

    const new_ns = if (objc.msg(objc.BOOL, proposed, "isKindOfClass:", .{objc.class("NSAttributedString")}))
        objc.msg(?objc.Object, proposed, "string", .{})
    else
        proposed;
    const new_str = objc.fromNSString(new_ns);
    const rep = pair.h.session.planReplacement(
        f,
        pair.s.ctx.focused_password,
        pair.h.session.context_id,
        .{ .start = rel_bytes[0], .end = rel_bytes[1] },
        new_str,
    ) orelse return callBlock1(completion, null);

    pair.h.applying = true;
    defer pair.h.applying = false;
    textinput.pushReplacement(pair.s, rep);
    const post_rev = if (pair.s.ctx.focused_text) |nf| nf.services.revision else pair.h.session.revision;
    pair.h.session.noteApplied(post_rev, .{ .start = rel_bytes[0], .end = rel_bytes[1] }, new_str.len);
    callBlock1(completion, proposed);
}

fn selectRanges(obj: objc.Object, _: objc.SEL, _: objc.Object, ranges: objc.Object, ctx_obj: objc.Object, completion: objc.Object) callconv(.c) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    defer callBlock0(completion);
    const pair = hostOf(obj) orelse return;
    if (!pair.h.matchesContext(ctx_obj)) return;
    const f = pair.s.ctx.focused_text orelse return;
    if (objc.msg(objc.NSUInteger, ranges, "count", .{}) == 0) return;
    if (!pair.h.session.scope_range.validIn(f.text)) return;
    const scope_slice = f.text[pair.h.session.scope_range.start..pair.h.session.scope_range.end];
    const val = objc.msg(objc.Object, ranges, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const r = objc.msg(NSRange, val, "rangeValue", .{});
    const rel_bytes = textinput.clampRange(scope_slice, r) orelse return;
    const doc_r = pair.h.session.planSelection(
        f,
        pair.s.ctx.focused_password,
        pair.h.session.context_id,
        .{ .start = rel_bytes[0], .end = rel_bytes[1] },
    ) orelse return;
    textinput.pushSelect(pair.s, doc_r.start, doc_r.end);
}

fn requestsPaths(obj: objc.Object, _: objc.SEL, _: objc.Object, range: NSRange, ctx_obj: objc.Object, completion: objc.Object) callconv(.c) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const pair = hostOf(obj) orelse return callBlock1(completion, emptyArray());
    if (!pair.h.matchesContext(ctx_obj)) return callBlock1(completion, emptyArray());
    const f = pair.s.ctx.focused_text orelse return callBlock1(completion, emptyArray());
    if (text_services.isPassword(f, pair.s.ctx.focused_password)) return callBlock1(completion, emptyArray());
    if (!pair.h.session.scope_range.validIn(f.text)) return callBlock1(completion, emptyArray());
    const scope_slice = f.text[pair.h.session.scope_range.start..pair.h.session.scope_range.end];
    const rel_bytes = textinput.clampRange(scope_slice, range) orelse return callBlock1(completion, emptyArray());
    const doc_range: text_services.ByteRange = .{
        .start = pair.h.session.scope_range.start + rel_bytes[0],
        .end = pair.h.session.scope_range.start + rel_bytes[1],
    };
    const rr = text_services.rectForRange(f, doc_range);
    const cg: objc.CGRect = .{ .origin = .{ .x = rr.rect.x, .y = rr.rect.y }, .size = .{ .width = @max(1, rr.rect.w), .height = @max(1, rr.rect.h) } };
    const path = objc.msg(objc.Object, objc.class("NSBezierPath"), "bezierPathWithRect:", .{cg});
    const arr = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{path});
    callBlock1(completion, arr);
}

fn prepareAnimation(_: objc.Object, _: objc.SEL, _: objc.Object, _: objc.NSInteger, _: NSRange, _: objc.Object, completion: objc.Object) callconv(.c) void {
    callBlock0(completion);
}

fn finishAnimation(_: objc.Object, _: objc.SEL, _: objc.Object, _: objc.NSInteger, _: NSRange, _: objc.Object, completion: objc.Object) callconv(.c) void {
    callBlock0(completion);
}

fn willChangeToState(obj: objc.Object, _: objc.SEL, _: objc.Object, state_raw: objc.NSInteger, completion: objc.Object) callconv(.c) void {
    defer callBlock0(completion);
    const pair = hostOf(obj) orelse return;
    const st: text_services.WritingToolsState = switch (state_raw) {
        1 => .noninteractive,
        2 => .interactive_resting,
        3 => .interactive_streaming,
        else => .inactive,
    };
    pair.h.session.setState(st);
    if (st == .inactive) pair.h.clearContext();
}

const delegate_methods = [_]objc.Method{
    .{ .name = "writingToolsCoordinator:requestsContextsForScope:completion:", .imp = &requestsContexts, .types = "v@:@q@" },
    .{ .name = "writingToolsCoordinator:replaceRange:inContext:proposedText:reason:animationParameters:completion:", .imp = &replaceRange, .types = "v@:@{_NSRange=QQ}@@q@@" },
    .{ .name = "writingToolsCoordinator:selectRanges:inContext:completion:", .imp = &selectRanges, .types = "v@:@@@" },
    .{ .name = "writingToolsCoordinator:requestsBoundingBezierPathsForRange:inContext:completion:", .imp = &requestsPaths, .types = "v@:@{_NSRange=QQ}@@" },
    .{ .name = "writingToolsCoordinator:requestsUnderlinePathsForRange:inContext:completion:", .imp = &requestsPaths, .types = "v@:@{_NSRange=QQ}@@" },
    .{ .name = "writingToolsCoordinator:prepareForTextAnimation:forRange:inContext:completion:", .imp = &prepareAnimation, .types = "v@:@q{_NSRange=QQ}@@" },
    .{ .name = "writingToolsCoordinator:finishTextAnimation:forRange:inContext:completion:", .imp = &finishAnimation, .types = "v@:@q{_NSRange=QQ}@@" },
    .{ .name = "writingToolsCoordinator:willChangeToState:completion:", .imp = &willChangeToState, .types = "v@:@q@" },
};
