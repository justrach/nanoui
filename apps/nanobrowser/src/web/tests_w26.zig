//! Wave 26 regression tests:
//! - Paint-only restyle / layout cache unpoisoning, containers, and style sharing
//! - Shadow DOM `:host`, multi-hop forwarded `::slotted`, and `@keyframes` on `restyleAll`
//! - `scrollTo(0, 0)` unscrolled fast-path and map entry removal when returning to origin
//! - `parseFragment` fragment cache clone isolation, `<form>` ancestor, and shadow DOM
//! - Inline SVG `<rect>` vs `<path>` pixel parity, rotated rect, and bitmap eviction

const std = @import("std");
const testing = std.testing;
const util = @import("tests_util.zig");
const Run = util.Run;

test "w26 paint-only restyle, layout cache unpoisoning, containers, and style sharing" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><html><head><style>
        \\  .wrap { width: 200px; container-type: inline-size; }
        \\  .card { height: 24px; color: rgb(10, 20, 30); }
        \\  .card.hot { color: rgb(220, 30, 40); opacity: 0.75; }
        \\  @container (min-width: 260px) { .card { height: 48px; } }
        \\</style></head><body>
        \\  <div id="wrap" class="wrap">
        \\    <div id="a" class="card">one</div>
        \\    <div id="b" class="card">two</div>
        \\    <div id="c" class="card">three</div>
        \\  </div>
        \\</body></html>
    );
    try r.expectJs(
        \\(() => {
        \\  const h0 = Math.round(b.getBoundingClientRect().height);
        \\  b.classList.add('hot');
        \\  const c1 = getComputedStyle(b).color;
        \\  const op1 = getComputedStyle(b).opacity;
        \\  const ca = getComputedStyle(a).color;
        \\  const cc = getComputedStyle(c).color;
        \\  wrap.style.width = '300px';
        \\  const h1 = Math.round(a.getBoundingClientRect().height);
        \\  const hb = Math.round(b.getBoundingClientRect().height);
        \\  return [h0, c1, op1, ca, cc, h1, hb].join('|');
        \\})()
    , "24|rgb(220, 30, 40)|0.75|rgb(10, 20, 30)|rgb(10, 20, 30)|48|48");

    r.page().doc.touchStyle();
    r.t.frame();
    try r.expectJs(
        \\[Math.round(a.getBoundingClientRect().height), getComputedStyle(b).color].join('|')
    , "48|rgb(220, 30, 40)");
}

test "w26 shadow :host, forwarded ::slotted, and @keyframes on restyleAll" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><html><head><style>
        \\  @keyframes fadeSlide { from { opacity: 0.25; } to { opacity: 1; } }
        \\  #anim { width: 40px; height: 40px; animation: fadeSlide 0.2s linear forwards; }
        \\</style></head><body>
        \\  <x-outer id="outer"><span id="fwd" class="hit">forwarded</span></x-outer>
        \\  <div id="anim"></div>
        \\  <script>
        \\    const rOut = outer.attachShadow({ mode: 'open' });
        \\    rOut.innerHTML = '<style>:host { display: block; padding-left: 12px; }</style><x-inner id="inner"><slot></slot></x-inner>';
        \\    const inner = rOut.getElementById('inner');
        \\    const rIn = inner.attachShadow({ mode: 'open' });
        \\    rIn.innerHTML = '<style>::slotted(span.hit) { color: rgb(255, 0, 128); }</style><slot></slot>';
        \\  </script>
        \\</body></html>
    );
    try r.expectJs(
        \\[getComputedStyle(outer).paddingLeft, getComputedStyle(fwd).color, getComputedStyle(anim).animationName].join('|')
    , "12px|rgb(255, 0, 128)|fadeSlide");

    r.page().doc.touchStyle();
    r.t.frame();
    r.spin(0.12);
    try r.expectJs(
        \\(() => {
        \\  const op = parseFloat(getComputedStyle(anim).opacity);
        \\  return op > 0.25 && getComputedStyle(fwd).color === 'rgb(255, 0, 128)';
        \\})()
    , "true");
}

test "w26 scrollTo(0, 0) unscrolled fast-path and map entry removal" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><html><head><style>
        \\  #sc { width: 120px; height: 80px; overflow: auto; }
        \\  #tall { height: 400px; }
        \\</style></head><body>
        \\  <div id="sc"><div id="tall"></div></div>
        \\</body></html>
    );
    const p = r.page();
    try testing.expectEqual(@as(usize, 0), p.scrolls.count());
    try r.expectJs("sc.scrollTo(0, 0); window.scrollTo(-4, -4); [sc.scrollTop, window.scrollY].join('|')", "0|0");
    try testing.expectEqual(@as(usize, 0), p.scrolls.count());

    try r.expectJs("sc.scrollTo(0, 120); sc.scrollTop", "120");
    try testing.expect(p.scrolls.count() > 0);

    try r.expectJs("sc.scrollTo(0, 0); sc.scrollTop", "0");
    try testing.expectEqual(@as(usize, 0), p.scrolls.count());
}

test "w26 parseFragment clone isolation, form ancestor, and shadow template" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><body>
        \\  <div id="a"></div><div id="b"></div><div id="c"></div>
        \\  <form id="f"><div id="fd"></div></form>
        \\  <div id="h1"></div><div id="h2"></div>
        \\</body></html>
    );
    try r.expectJs(
        \\(() => {
        \\  const markup = '<div class="card" data-x="1"><span>hello</span><b>world</b></div>';
        \\  a.innerHTML = markup;
        \\  b.innerHTML = markup;
        \\  a.firstChild.setAttribute('data-x', '999');
        \\  a.firstChild.firstChild.textContent = 'mutated';
        \\  a.firstChild.removeChild(a.firstChild.lastChild);
        \\  c.innerHTML = markup;
        \\  const isoOk = b.firstChild.getAttribute('data-x') === '1' &&
        \\    b.firstChild.firstChild.textContent === 'hello' &&
        \\    b.firstChild.childNodes.length === 2 &&
        \\    c.firstChild.getAttribute('data-x') === '1' &&
        \\    c.firstChild.lastChild.textContent === 'world';
        \\  fd.innerHTML = '<form id="nested"><p>ok</p></form><input name="x">';
        \\  const formOk = fd.querySelector('form') === null && fd.querySelector('p').textContent === 'ok';
        \\  const tplMarkup = '<template><span class="sh">dsd</span></template><template shadowrootmode="open"><span>stay</span></template>';
        \\  h1.innerHTML = tplMarkup;
        \\  h2.innerHTML = tplMarkup;
        \\  h1.firstChild.content.firstChild.textContent = 'changed-tpl';
        \\  const tplOk = h2.firstChild.content.firstChild.textContent === 'dsd' &&
        \\    h1.lastChild.shadowRoot === null && h2.querySelector('template') !== null;
        \\  const sr = h1.attachShadow({ mode: 'open' });
        \\  sr.innerHTML = markup;
        \\  const shadowOk = sr.firstChild.getAttribute('data-x') === '1' && sr.host === h1;
        \\  return [isoOk, formOk, tplOk, shadowOk].join('|');
        \\})()
    , "true|true|true|true");
}

test "w26 inline SVG rect vs path parity, rotated rect, and bitmap eviction" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><body style="margin:0;background:#ffffff">
        \\  <svg id="s" width="60" height="40" viewBox="0 0 60 40" style="display:block">
        \\    <rect id="r1" x="4" y="4" width="12" height="12" fill="#e11d48"/>
        \\    <path d="M22 4 H34 V16 H22 Z" fill="#e11d48"/>
        \\    <rect x="44" y="4" width="12" height="12" transform="rotate(30 50 10)" fill="#2563eb"/>
        \\  </svg>
        \\</body></html>
    );
    r.t.frame();
    const px = try r.t.render(testing.allocator);
    defer px.deinit(testing.allocator);
    const orig = r.page().origin;
    const scale: usize = @intFromFloat(r.t.scale);
    const ox: usize = @as(usize, @intFromFloat(orig[0])) * scale;
    const oy: usize = @as(usize, @intFromFloat(orig[1])) * scale;
    const at = struct {
        fn p(im: @TypeOf(px), sx: usize, sy: usize, x: usize, y: usize, s: usize) [4]u8 {
            return im.bytes[((sy + y * s) * im.width + sx + x * s) * 4 ..][0..4].*;
        }
    }.p;
    const rect_mid = at(px, ox, oy, 10, 10, scale);
    const path_mid = at(px, ox, oy, 28, 10, scale);
    try testing.expectEqualSlices(u8, &path_mid, &rect_mid);
    const rot_mid = at(px, ox, oy, 50, 10, scale);
    try testing.expect(rot_mid[0] > 180 and rot_mid[2] < 80);

    const decoded_before = r.t.text.images.decoded.count();
    const bytes_before = r.t.text.images.kept_bytes;
    for (0..8) |step| {
        var buf: [64]u8 = undefined;
        const js_src = try std.fmt.bufPrint(&buf, "r1.setAttribute('width', '{d}'); 0", .{10 + step});
        _ = try r.eval(js_src);
        r.t.frame();
    }
    try testing.expectEqual(decoded_before, r.t.text.images.decoded.count());
    try testing.expectEqual(bytes_before, r.t.text.images.kept_bytes);
}
