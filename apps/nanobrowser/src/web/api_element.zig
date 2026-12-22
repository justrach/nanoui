//! Element.prototype: attributes, markup, element navigation, selectors, and
//! the objects hanging off an element (`style`, `classList`, `dataset`, …).
const std = @import("std");
const js = @import("../js/js.zig");
const dom = @import("../dom.zig");
const html = @import("../html/html.zig");
const css = @import("../css/css.zig");
const bind = @import("bind.zig");
const mutate = @import("mutate.zig");
const scripts = @import("scripts.zig");
const collections = @import("api_collections.zig");
const style = @import("api_style.zig");
const classes = @import("classes.zig");
const world_mod = @import("world.zig");
const Node = dom.Node;
const Value = js.Value;
const Vm = js.Vm;
const Error = js.Error;
const World = bind.World;
const nodeOf = bind.thisNode;

fn elementOf(vm: *Vm, this: Value) Error!*Node {
    const n = try nodeOf(vm, this);
    if (n.kind != .element) return bind.illegal(vm);
    return n;
}

pub fn tagName(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    if (n.ns != .html) return if (n.tag.len <= 32) vm.internString(n.tag) else vm.newString(n.tag);
    var buf: [128]u8 = undefined;
    if (n.tag.len <= 32) return vm.internString(std.ascii.upperString(&buf, n.tag));
    if (n.tag.len <= buf.len) return vm.newString(std.ascii.upperString(&buf, n.tag));
    return vm.newString(n.tag);
}

fn localName(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const t = (try elementOf(vm, this)).tag;
    return if (t.len <= 32) vm.internString(t) else vm.newString(t);
}

fn namespaceURI(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    return vm.internString(switch (n.ns) {
        .html => "http://www.w3.org/1999/xhtml",
        .svg => "http://www.w3.org/2000/svg",
        .mathml => "http://www.w3.org/1998/Math/MathML",
    });
}

fn getAttribute(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const name = try bind.attrName(bind.world(vm), n, try bind.str(vm, args, 0));
    return bind.optStr(vm, n.attr(name));
}

fn setAttribute(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    if (args.len < 2) return vm.throwError(.TypeError, "setAttribute: 2 arguments required");
    const raw = try bind.str(vm, args, 0);
    if (raw.len == 0 or std.mem.indexOfAny(u8, raw, " \t\r\n\x0c/>=") != null) {
        return bind.throwDom(vm, "InvalidCharacterError", "'setAttribute': the name is not a valid attribute name.");
    }
    try mutate.setAttr(w, n, try bind.attrName(w, n, raw), try bind.str(vm, args, 1));
    return Value.undefined;
}

fn removeAttribute(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    try mutate.removeAttr(w, n, try bind.attrName(w, n, try bind.str(vm, args, 0)));
    return Value.undefined;
}

fn hasAttribute(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    return Value.fromBool(n.hasAttr(try bind.attrName(bind.world(vm), n, try bind.str(vm, args, 0))));
}

fn toggleAttribute(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    const name = try bind.attrName(w, n, try bind.str(vm, args, 0));
    const has = n.hasAttr(name);
    const want = if (args.len > 1 and !args[1].isUndefined()) vm.toBoolean(args[1]) else !has;
    if (want and !has) try mutate.setAttr(w, n, name, "");
    if (!want and has) try mutate.removeAttr(w, n, name);
    return Value.fromBool(want);
}

fn getAttributeNames(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const arr = try vm.newArray(&.{});
    for (n.attrs.items, 0..) |a, i| try arr.setIdx(vm, @intCast(i), try vm.newString(a.name));
    return arr.value();
}

fn hasAttributes(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.fromBool((try elementOf(vm, this)).attrs.items.len > 0);
}

fn id(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return vm.newString((try elementOf(vm, this)).attr("id") orelse "");
}

fn setId(vm: *Vm, this: Value, args: []const Value) Error!Value {
    try mutate.setAttr(bind.world(vm), try elementOf(vm, this), "id", try bind.str(vm, args, 0));
    return Value.undefined;
}

fn className(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return vm.newString((try elementOf(vm, this)).attr("class") orelse "");
}

fn setClassName(vm: *Vm, this: Value, args: []const Value) Error!Value {
    try mutate.setAttr(bind.world(vm), try elementOf(vm, this), "class", try bind.str(vm, args, 0));
    return Value.undefined;
}

fn classList(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return collections.tokenList(bind.world(vm), try elementOf(vm, this), "class", .class_list);
}

fn relList(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return collections.tokenList(bind.world(vm), try elementOf(vm, this), "rel", .rel_list);
}

fn attributes(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return collections.attributes(bind.world(vm), try elementOf(vm, this));
}

fn dataset(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return collections.dataset(bind.world(vm), try elementOf(vm, this));
}

/// `element.classList = "..."` sets the class, as `className` does.
fn setClassList(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    try mutate.setAttr(bind.world(vm), n, "class", try bind.strNullEmpty(vm, args, 0));
    return Value.undefined;
}

fn styleOf(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return style.inlineStyle(bind.world(vm), try elementOf(vm, this));
}

/// `el.style = "…"` sets its text, as `el.style.cssText` does.
fn setStyleOf(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const text = try bind.strNullEmpty(vm, args, 0);
    const w = bind.world(vm);
    if (text.len == 0) try mutate.removeAttr(w, n, "style") else try mutate.setAttr(w, n, "style", text);
    return Value.undefined;
}

/// A template's markup is its content's.
fn contentRoot(w: *World, n: *Node) *Node {
    if (n.isTag("template")) if (collections.templateContent(w, n)) |f| return f;
    return n;
}

fn serializeChildren(w: *World, n: *Node) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const a = w.gpa;
    defer out.deinit(a);
    const root = contentRoot(w, n);
    var k = bind.firstChild(root);
    while (k) |c| : (k = c.next) {
        const piece = try html.serialize(w.page.arena(), c, true);
        try out.appendSlice(a, piece);
    }
    return w.page.arena().dupe(u8, out.items);
}

fn innerHTML(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try nodeOf(vm, this);
    return vm.newString(try serializeChildren(bind.world(vm), n));
}

/// Parses markup for an element; scripts in it never run.
fn parseFor(w: *World, context: *Node, text: []const u8) Error!*Node {
    const f = try html.parseFragment(context.doc, context, text);
    try scripts.markStarted(w, f);
    return f;
}

fn isNormalInnerHtmlContainer(n: *const Node) bool {
    if (n.kind != .element or n.ns != .html or bind.isShadow(n)) return false;
    const t = n.tag;
    return std.mem.eql(u8, t, "div") or std.mem.eql(u8, t, "span") or std.mem.eql(u8, t, "p") or
        std.mem.eql(u8, t, "li") or std.mem.eql(u8, t, "a") or std.mem.eql(u8, t, "button") or
        std.mem.eql(u8, t, "label") or std.mem.eql(u8, t, "td") or std.mem.eql(u8, t, "th") or
        std.mem.eql(u8, t, "h1") or std.mem.eql(u8, t, "h2") or std.mem.eql(u8, t, "h3") or
        std.mem.eql(u8, t, "section") or std.mem.eql(u8, t, "article") or std.mem.eql(u8, t, "header") or
        std.mem.eql(u8, t, "footer") or std.mem.eql(u8, t, "main") or std.mem.eql(u8, t, "nav") or
        std.mem.eql(u8, t, "ul") or std.mem.eql(u8, t, "ol") or std.mem.eql(u8, t, "strong") or
        std.mem.eql(u8, t, "em") or std.mem.eql(u8, t, "b") or std.mem.eql(u8, t, "i");
}

pub fn setInnerHTML(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try nodeOf(vm, this);
    const w = bind.world(vm);
    const text = try bind.strNullEmpty(vm, args, 0);
    const root = contentRoot(w, n);
    if (text.len == 0) {
        try mutate.replaceAllWith(w, root, null);
        return Value.undefined;
    }
    if (isNormalInnerHtmlContainer(root) and std.mem.indexOfAny(u8, text, "<&\r\x00") == null) {
        try mutate.replaceWithText(w, root, text);
        return Value.undefined;
    }
    const context = if (n.kind == .element and n.isTag("template"))
        n
    else if (bind.isShadow(root))
        (if (root.parent) |host| (if (host.kind == .element) host else try n.doc.createElement("div")) else try n.doc.createElement("div"))
    else if (root.kind == .element)
        root
    else
        try n.doc.createElement("div");
    const f = try parseFor(w, context, text);
    try mutate.replaceAllWith(w, root, f);
    return Value.undefined;
}

fn outerHTML(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    return vm.newString(try html.serialize(bind.world(vm).page.arena(), n, true));
}

fn setOuterHTML(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    const parent = n.parent orelse return Value.undefined;
    const ctx = if (parent.kind == .element) parent else try n.doc.createElement("body");
    const f = try parseFor(w, ctx, try bind.strNullEmpty(vm, args, 0));
    const next = n.next;
    try mutate.remove(w, parent, n);
    try mutate.insert(w, parent, f, next);
    return Value.undefined;
}

fn insertAdjacentHTML(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    const where = try bind.str(vm, args, 0);
    const text = try bind.str(vm, args, 1);
    if (std.ascii.eqlIgnoreCase(where, "beforebegin") or std.ascii.eqlIgnoreCase(where, "afterend")) {
        const parent = n.parent orelse return bind.throwDom(vm, "NoModificationAllowedError", "The element has no parent.");
        const ctx = if (parent.kind == .element) parent else try n.doc.createElement("body");
        const f = try parseFor(w, ctx, text);
        try mutate.insert(w, parent, f, if (std.ascii.eqlIgnoreCase(where, "beforebegin")) n else n.next);
    } else if (std.ascii.eqlIgnoreCase(where, "afterbegin") or std.ascii.eqlIgnoreCase(where, "beforeend")) {
        const f = try parseFor(w, n, text);
        try mutate.insert(w, n, f, if (std.ascii.eqlIgnoreCase(where, "afterbegin")) bind.firstChild(n) else null);
    } else return bind.throwDom(vm, "SyntaxError", "The value provided is not one of 'beforeBegin', 'afterBegin', 'beforeEnd', or 'afterEnd'.");
    return Value.undefined;
}

fn children(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return collections.children(bind.world(vm), try nodeOf(vm, this));
}

fn childElementCount(vm: *Vm, this: Value, _: []const Value) Error!Value {
    var c: i32 = 0;
    var k = bind.firstChild(try nodeOf(vm, this));
    while (k) |x| : (k = x.next) {
        if (x.kind == .element) c += 1;
    }
    return Value.fromInt(c);
}

fn firstElementChild(vm: *Vm, this: Value, _: []const Value) Error!Value {
    var k = bind.firstChild(try nodeOf(vm, this));
    while (k) |x| : (k = x.next) if (x.kind == .element) return bind.wrap(vm, x);
    return Value.null;
}

fn lastElementChild(vm: *Vm, this: Value, _: []const Value) Error!Value {
    var k = bind.lastChild(try nodeOf(vm, this));
    while (k) |x| : (k = x.prev) {
        if (x.kind == .element) return bind.wrap(vm, x);
    }
    return Value.null;
}

fn nextElementSibling(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return bind.wrap(vm, (try nodeOf(vm, this)).nextElement());
}

fn previousElementSibling(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const e = (try nodeOf(vm, this)).prevElement() orelse return Value.null;
    return bind.wrap(vm, e);
}

fn selectorError(vm: *Vm, e: css.QueryError, selector: []const u8) Error {
    if (e == error.InvalidSelector) {
        var buf: [200]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "'{s}' is not a valid selector.", .{selector[0..@min(selector.len, 120)]}) catch "not a valid selector";
        return bind.throwDom(vm, "SyntaxError", msg);
    }
    return error.OutOfMemory;
}

inline fn resetQueryArena(w: *World) void {
    if (w.query_arena.state.used_list != null) _ = w.query_arena.reset(.retain_capacity);
}

/// Flushes nothing: selectors read attributes and the tree.
pub fn querySelector(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try nodeOf(vm, this);
    const w = bind.world(vm);
    const sel = try bind.str(vm, args, 0);
    defer resetQueryArena(w);
    const found = css.querySelector(n, sel, w.query_arena.allocator()) catch |e| return selectorError(vm, e, sel);
    return bind.wrap(vm, found);
}

pub fn querySelectorAll(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try nodeOf(vm, this);
    const w = bind.world(vm);
    const sel = try bind.str(vm, args, 0);
    defer resetQueryArena(w);
    var out: std.ArrayList(*Node) = .empty;
    css.querySelectorAll(n, sel, w.query_arena.allocator(), &out) catch |e| return selectorError(vm, e, sel);
    return collections.staticList(w, n, out.items);
}

pub fn matches(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    const sel = try bind.str(vm, args, 0);
    defer resetQueryArena(w);
    return Value.fromBool(css.matchesSelector(n, sel, w.query_arena.allocator()) catch |e| return selectorError(vm, e, sel));
}

pub fn closest(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    const sel = try bind.str(vm, args, 0);
    defer resetQueryArena(w);
    const found = css.closest(n, sel, w.query_arena.allocator()) catch |e| return selectorError(vm, e, sel);
    return bind.wrap(vm, found);
}

fn getElementsByTagName(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return collections.byTag(bind.world(vm), try nodeOf(vm, this), try bind.str(vm, args, 0));
}

fn getElementsByClassName(vm: *Vm, this: Value, args: []const Value) Error!Value {
    return collections.byClass(bind.world(vm), try nodeOf(vm, this), try bind.str(vm, args, 0));
}

/// `attachShadow`: the root is a `display: contents` element (a `<slot>` to the
/// style sheet) that hangs off its host, in none of its host's child lists. Layout
/// renders it in place of the host's children, which go where its `<slot>`s say
/// (`layout/gen.zig`); the rules that match inside it are its own (`css/cascade.zig`).
fn attachShadow(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const w = bind.world(vm);
    var closed = false;
    if (bind.arg(args, 0).isObject()) {
        const mode = try args[0].asObject().get(vm, "mode");
        if (mode.isString()) closed = std.mem.eql(u8, try vm.toStringSlice(mode), "closed");
    }
    if (n.shadow_root) |root| {
        // One the parser made is the script's to take over, emptied.
        if (!root.shadow_declarative) return bind.throwDom(vm, "NotSupportedError", "Shadow root cannot be created on a host which already hosts a shadow tree.");
        root.shadow_declarative = false;
        root.shadow_closed = closed;
        try mutate.removeAllChildren(w, root);
        return bind.wrap(vm, root);
    }
    return bind.wrap(vm, try n.attachShadow(closed, false));
}

fn shadowRoot(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    const root = n.shadow_root orelse return Value.null;
    if (root.shadow_closed) return Value.null;
    return bind.wrap(vm, root);
}

fn shadowHost(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return bind.wrap(vm, (try nodeOf(vm, this)).parent);
}

fn templateContentGet(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try elementOf(vm, this);
    return bind.wrap(vm, collections.templateContent(bind.world(vm), n));
}

pub fn install(w: *World) Error!void {
    const vm = w.vm;
    const element = classes.proto(w, "Element");
    try bind.accessors(vm, element, &.{
        .{ .name = "tagName", .get = tagName, .intr = .dom_tag_name },
        .{ .name = "localName", .get = localName },
        .{ .name = "namespaceURI", .get = namespaceURI },
        .{ .name = "id", .get = id, .set = setId, .intr = .dom_id, .set_intr = .dom_set_id },
        .{ .name = "className", .get = className, .set = setClassName, .intr = .dom_class_name, .set_intr = .dom_set_class_name },
        .{ .name = "classList", .get = classList, .set = setClassList, .intr = .dom_el_class_list },
        .{ .name = "attributes", .get = attributes },
        .{ .name = "innerHTML", .get = innerHTML, .set = setInnerHTML, .set_intr = .dom_set_inner_html },
        .{ .name = "outerHTML", .get = outerHTML, .set = setOuterHTML },
        .{ .name = "nextElementSibling", .get = nextElementSibling, .intr = .dom_next_elem_sibling },
        .{ .name = "previousElementSibling", .get = previousElementSibling, .intr = .dom_prev_elem_sibling },
        .{ .name = "shadowRoot", .get = shadowRoot },
    });
    try bind.methods(vm, element, &.{
        .{ .name = "getAttribute", .arity = 1, .f = getAttribute, .intr = .dom_get_attribute },
        .{ .name = "setAttribute", .arity = 2, .f = setAttribute, .intr = .dom_set_attribute },
        .{ .name = "removeAttribute", .arity = 1, .f = removeAttribute, .intr = .dom_remove_attribute },
        .{ .name = "hasAttribute", .arity = 1, .f = hasAttribute, .intr = .dom_has_attribute },
        .{ .name = "toggleAttribute", .arity = 1, .f = toggleAttribute },
        .{ .name = "getAttributeNames", .arity = 0, .f = getAttributeNames },
        .{ .name = "hasAttributes", .arity = 0, .f = hasAttributes },
        .{ .name = "insertAdjacentHTML", .arity = 2, .f = insertAdjacentHTML },
        .{ .name = "matches", .arity = 1, .f = matches, .intr = .dom_matches },
        .{ .name = "closest", .arity = 1, .f = closest, .intr = .dom_closest },
        .{ .name = "getElementsByTagName", .arity = 1, .f = getElementsByTagName },
        .{ .name = "getElementsByClassName", .arity = 1, .f = getElementsByClassName },
        .{ .name = "attachShadow", .arity = 1, .f = attachShadow },
    });
    // What Document, DocumentFragment and Element share.
    for ([_]*js.Object{ element, classes.proto(w, "Document"), classes.proto(w, "DocumentFragment") }) |o| {
        try bind.accessors(vm, o, &.{
            .{ .name = "children", .get = children, .intr = .dom_children },
            .{ .name = "childElementCount", .get = childElementCount },
            .{ .name = "firstElementChild", .get = firstElementChild, .intr = .dom_first_elem_child },
            .{ .name = "lastElementChild", .get = lastElementChild, .intr = .dom_last_elem_child },
        });
        try bind.methods(vm, o, &.{
            .{ .name = "querySelector", .arity = 1, .f = querySelector, .intr = .dom_query_selector },
            .{ .name = "querySelectorAll", .arity = 1, .f = querySelectorAll, .intr = .dom_query_selector_all },
        });
    }
    const doc = classes.proto(w, "Document");
    try bind.methods(vm, doc, &.{
        .{ .name = "getElementsByTagName", .arity = 1, .f = getElementsByTagName },
        .{ .name = "getElementsByClassName", .arity = 1, .f = getElementsByClassName },
    });
    try bind.accessors(vm, classes.proto(w, "ShadowRoot"), &.{
        .{ .name = "host", .get = shadowHost },
        .{ .name = "innerHTML", .get = innerHTML, .set = setInnerHTML, .set_intr = .dom_set_inner_html },
    });
    try bind.accessors(vm, classes.proto(w, "DocumentFragment"), &.{
        .{ .name = "nextElementSibling", .get = nextElementSibling, .intr = .dom_next_elem_sibling },
        .{ .name = "previousElementSibling", .get = previousElementSibling, .intr = .dom_prev_elem_sibling },
    });
    try bind.accessors(vm, classes.proto(w, "CharacterData"), &.{
        .{ .name = "nextElementSibling", .get = nextElementSibling, .intr = .dom_next_elem_sibling },
        .{ .name = "previousElementSibling", .get = previousElementSibling, .intr = .dom_prev_elem_sibling },
    });
    try bind.accessors(vm, w.protos.html, &.{
        .{ .name = "style", .get = styleOf, .set = setStyleOf, .intr = .dom_el_style },
        .{ .name = "dataset", .get = dataset },
    });
    try bind.accessors(vm, w.protos.svg, &.{
        .{ .name = "style", .get = styleOf, .set = setStyleOf, .intr = .dom_el_style },
        .{ .name = "dataset", .get = dataset },
    });
    try bind.accessors(vm, w.protos.mathml, &.{
        .{ .name = "style", .get = styleOf, .set = setStyleOf, .intr = .dom_el_style },
        .{ .name = "dataset", .get = dataset },
    });
    try bind.accessors(vm, classes.proto(w, "HTMLTemplateElement"), &.{.{ .name = "content", .get = templateContentGet }});
    for ([_]*js.Object{ classes.proto(w, "HTMLAnchorElement"), classes.proto(w, "HTMLLinkElement"), classes.proto(w, "HTMLAreaElement") }) |o| {
        try bind.accessors(vm, o, &.{.{ .name = "relList", .get = relList }});
    }
}
