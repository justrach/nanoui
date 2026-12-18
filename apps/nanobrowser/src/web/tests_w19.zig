//! Wave 19 tests: fast_fragment throughput & trimmed class, disconnected shadow
//! host preservation, SVG external-ref targeted invalidation, DOM JIT intrinsics,
//! and Proxy handler slot IC + throttled stack guard.

const std = @import("std");
const dom = @import("../dom.zig");
const html = @import("../html/html.zig");
const fast_fragment = @import("../html/fast_fragment.zig");
const util = @import("tests_util.zig");
const Run = util.Run;

fn expectSameTree(a: *const dom.Node, b: *const dom.Node) anyerror!void {
    try std.testing.expectEqual(a.kind, b.kind);
    try std.testing.expectEqual(a.ns, b.ns);
    try std.testing.expectEqualStrings(a.tag, b.tag);
    try std.testing.expectEqualStrings(a.data, b.data);
    try std.testing.expectEqual(a.attrs.items.len, b.attrs.items.len);
    for (a.attrs.items, b.attrs.items) |aa, ba| {
        try std.testing.expectEqualStrings(aa.name, ba.name);
        try std.testing.expectEqualStrings(aa.value, ba.value);
    }
    var ca = a.first_child;
    var cb = b.first_child;
    while (ca != null or cb != null) {
        try std.testing.expect(ca != null and cb != null);
        try expectSameTree(ca.?, cb.?);
        ca = ca.?.next;
        cb = cb.?.next;
    }
}

test "w19 fast_fragment whitespace interning, unknown attrs, long uuids, and trimmed single class" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><style>.completed { color: rgb(7, 8, 9); }</style><div id=\"host\"></div>");

    const doc = r.page().doc;
    const host = doc.getElementById("host").?;
    const snippet =
        "\n      <span class=\" completed \" data-custom-flag=\"yes\" data-uuid=\"123e4567-e89b-12d3-a456-426614174000\">a</span>" ++
        "\n      <span class=\"   \" data-custom-flag=\"no\" data-uuid=\"987e6543-e21b-34c5-b654-426614174111\">b</span>" ++
        "\n    ";
    const fast = (try fast_fragment.tryParseFragment(doc, host, snippet)).?;
    const slow = try html.parseFragment(doc, host, snippet);
    try expectSameTree(fast, slow);

    const first = fast.first_child.?.next.?;
    try std.testing.expect(first.class_single);
    try std.testing.expectEqualStrings("completed", first.class_src[0..first.class_src_len]);
    const second = first.next.?.next.?;
    try std.testing.expect(!second.class_single);
    try std.testing.expectEqual(@as(usize, 0), second.class_src_len);

    try r.expectJs(
        \\(() => {
        \\  const h = document.getElementById('host');
        \\  h.innerHTML = '\n      <span id="s1" class=" completed " data-custom-key="1">x</span>\n      <span id="s2" class="   " data-custom-key="2">y</span>\n    ';
        \\  const s1 = document.getElementById('s1');
        \\  const s2 = document.getElementById('s2');
        \\  if (s1.className !== ' completed ') return 'cn:' + JSON.stringify(s1.className);
        \\  if (!s1.classList.contains('completed')) return 'cl:missing';
        \\  if (getComputedStyle(s1).color !== 'rgb(7, 8, 9)') return 'css:' + getComputedStyle(s1).color;
        \\  if (document.querySelectorAll('.completed').length !== 1) return 'qsa';
        \\  if (s2.classList.length !== 0) return 'empty:' + s2.classList.length;
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w19 disconnected shadow host removal preserves light DOM style sharing" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<style>.row { color: rgb(11, 22, 33); }</style>
        \\<div id="list"><div id="r1" class="row">1</div><div id="r2" class="row">2</div></div>
        \\<div id="sh"></div>
    );
    try r.expectJs(
        \\(() => {
        \\  const sh = document.getElementById('sh');
        \\  const sr = sh.attachShadow({ mode: 'open' });
        \\  sr.innerHTML = '<style>.inside { color: rgb(90, 0, 0); }</style><span class="inside">x</span>';
        \\  getComputedStyle(sh).color;
        \\  sh.remove();
        \\  const r3 = document.createElement('div');
        \\  r3.id = 'r3';
        \\  r3.className = 'row';
        \\  r3.textContent = '3';
        \\  document.getElementById('list').appendChild(r3);
        \\  return getComputedStyle(r3).color;
        \\})()
    ,
        "rgb(11, 22, 33)",
    );
    const p = r.page();
    try std.testing.expectEqual(p.doc.getElementById("r1").?.computed.?, p.doc.getElementById("r3").?.computed.?);
    try r.expectNoErrors();
}

test "w19 svg external ref cache skips unrelated mutations and rebuilds on target change" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<svg id="defs_svg" width="0" height="0"><symbol id="sprite" viewBox="0 0 20 20"><circle id="dot" cx="10" cy="10" r="4" fill="red"/></symbol></svg>
        \\<svg id="use_svg" width="20" height="20"><use href="#sprite"/></svg>
        \\<svg id="other_svg" width="20" height="20"><rect id="box" width="5" height="5" fill="blue"/></svg>
    );
    r.t.frame();
    const p = r.page();
    const use_svg = p.doc.getElementById("use_svg").?;
    try std.testing.expect(use_svg.image.len > 0);
    const key0 = try r.b.gpa.dupe(u8, use_svg.image_key);
    defer r.b.gpa.free(key0);
    const bytes0 = use_svg.image.ptr;

    try r.expectJs("document.getElementById('box').setAttribute('width', '12'); 'ok'", "ok");
    r.t.frame();
    try std.testing.expectEqualStrings(key0, use_svg.image_key);
    try std.testing.expectEqual(bytes0, use_svg.image.ptr);
    try std.testing.expect(p.svgs.map.getPtr(use_svg).?.ext_ids.len == 1);

    try r.expectJs("document.getElementById('dot').setAttribute('r', '9'); 'ok'", "ok");
    r.t.frame();
    try std.testing.expect(!std.mem.eql(u8, key0, use_svg.image_key));
    try std.testing.expect(std.mem.indexOf(u8, use_svg.image, "r=\"9\"") != null);
    try r.expectNoErrors();
}

test "w19 jit dom intrinsics hot loop parity and errors" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div id=\"root\"></div>");
    try r.expectJs(
        \\(() => {
        \\  const root = document.getElementById('root');
        \\  for (let i = 0; i < 80; i++) {
        \\    const el = document.createElement('span');
        \\    el.setAttribute('data-idx', i);
        \\    el.setAttribute('DATA-MIX', true);
        \\    if (el.getAttribute('data-idx') !== String(i)) return 'attr:' + i;
        \\    if (el.getAttribute('data-mix') !== 'true') return 'mix:' + i;
        \\    el.removeAttribute('data-idx');
        \\    if (el.hasAttribute('data-idx')) return 'rem:' + i;
        \\    const t = document.createTextNode(i);
        \\    el.appendChild(t);
        \\    const s = document.createElementNS('http://www.w3.org/2000/svg', 'svg:path');
        \\    s.setAttribute('viewBox', '0 0 10 10');
        \\    if (s.namespaceURI !== 'http://www.w3.org/2000/svg' || s.tagName !== 'path') return 'svgns:' + s.tagName;
        \\    if (s.getAttribute('viewBox') !== '0 0 10 10') return 'svgcase';
        \\    root.appendChild(el);
        \\    root.insertBefore(s, el);
        \\    root.insertBefore(s, s);
        \\    root.removeChild(el);
        \\    root.removeChild(s);
        \\  }
        \\  const d = document.createElement('div');
        \\  let errs = 0;
        \\  try { d.setAttribute('bad name', '1'); } catch (e) { if (e.name === 'InvalidCharacterError') errs++; }
        \\  try { document.createElement('bad<tag'); } catch (e) { if (e.name === 'InvalidCharacterError') errs++; }
        \\  try { root.removeChild(d); } catch (e) { if (e.name === 'NotFoundError') errs++; }
        \\  try { d.appendChild(d); } catch (e) { if (e.name === 'HierarchyRequestError') errs++; }
        \\  return errs === 4 && root.childNodes.length === 0 ? 'ok' : 'err:' + errs;
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w19 proxy handler slot ic and cyclic prototype stack guard" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  const target = { x: 1 };
        \\  const handler = {
        \\    get(t, k) { return t[k] * 2; },
        \\    set(t, k, v) { t[k] = v + 1; return true; }
        \\  };
        \\  const p = new Proxy(target, handler);
        \\  let sum = 0;
        \\  for (let i = 0; i < 80; i++) {
        \\    p.x = i;
        \\    sum += p.x;
        \\  }
        \\  if (sum !== 6480) return 'sum:' + sum;
        \\  handler.extra = 42;
        \\  p.x = 5;
        \\  if (p.x !== 12) return 'shape:' + p.x;
        \\  handler.get = undefined;
        \\  if (p.x !== 6) return 'undef:' + p.x;
        \\  const base = {};
        \\  const loop = new Proxy(base, {});
        \\  Object.setPrototypeOf(base, loop);
        \\  let guarded = false;
        \\  try { void loop.missing; } catch (e) { guarded = e instanceof RangeError; }
        \\  return guarded ? 'ok' : 'no-guard';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}
