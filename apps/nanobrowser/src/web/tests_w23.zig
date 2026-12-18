//! Wave 23 regression tests:
//! - Cross-frame Proxy fast paths (`fastRemoteGet`/`Set`/`Call`/`Construct`) and detached-iframe orphan fallback
//! - Dense `Array` hole writes in Baseline JIT + `Array.prototype` indexed setter `proto_dirty` guard
//! - `JSON.parse` polymorphic object transition cache and 25–56 byte inline strings
//! - CSS cascade presentational hints (`hints.zig`), `!important` `@layer` order, and multi-class `rule_index` bloom filters
//! - `map`/`filter` into a species' array the callback changes: no batch stub writes it

const std = @import("std");
const util = @import("tests_util.zig");
const Run = util.Run;

test "w23 cross-frame proxy fast paths and detached orphan preservation" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html>
        \\<iframe id="f"
        \\  srcdoc="<!doctype html><div id='inner'>hello</div><script>window.arr=[10,20,30];window.box={x:1};window.add=function(a,b){return a+b;};</script>"
        \\  onload="window._fDone = (window._fDone || 0) + 1"></iframe>
    );
    try r.waitJs("window._fDone === 1");

    try r.expectJs(
        \\(() => {
        \\  const f = document.getElementById("f");
        \\  const fw = f.contentWindow;
        \\  const SavedEvent = fw.Event;
        \\  let sameCtor = 0, evOk = 0, keOk = 0, arrSum = 0, fnSum = 0;
        \\  for (let i = 0; i < 150; i++) {
        \\    if (fw.Event === SavedEvent) sameCtor++;
        \\    const ev = new fw.Event("custom");
        \\    if (ev.type === "custom") evOk++;
        \\    const ke = new fw.KeyboardEvent("keydown", { key: "a" });
        \\    if (ke.key === "a") keOk++;
        \\    arrSum += fw.arr[0] + fw.arr[1];
        \\    fw.box.x = i;
        \\    fnSum += fw.add(i, 1);
        \\  }
        \\  const boxX = fw.box.x;
        \\  f.remove();
        \\  const afterEv = new SavedEvent("after");
        \\  const detachedNull = f.contentWindow === null;
        \\  const afterProxyType = typeof fw.arr;
        \\  return [sameCtor, evOk, keOk, arrSum, boxX, fnSum, afterEv.type, detachedNull, afterProxyType !== "number"].join("|");
        \\})()
    , "150|150|150|4500|149|11325|after|true|true");
}

test "w23 dense array hole writes in JIT and Array.prototype setter guard" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  let total = 0, lenOk = true, holeOk = true;
        \\  for (let iter = 0; iter < 150; iter++) {
        \\    const a = new Array(32);
        \\    for (let j = 0; j < 32; j += 2) a[j] = j * 3;
        \\    if (a.length !== 32) lenOk = false;
        \\    if ((1 in a) || a[1] !== undefined) holeOk = false;
        \\    for (let j = 0; j < 32; j += 2) total += a[j];
        \\  }
        \\  let backOk = true;
        \\  for (let iter = 0; iter < 150; iter++) {
        \\    const h = new Array(100);
        \\    h[80] = 5;
        \\    h[10] = 9;
        \\    if (h[80] !== 5 || h[10] !== 9 || (50 in h) || h.length !== 100) backOk = false;
        \\  }
        \\  function testProtoSetter() {
        \\    let log = 0;
        \\    Object.defineProperty(Array.prototype, "4", {
        \\      set(v) { log += v; },
        \\      configurable: true
        \\    });
        \\    try {
        \\      const b = new Array(10);
        \\      for (let i = 0; i < 150; i++) b[4] = 99;
        \\      return log + ":" + Object.prototype.hasOwnProperty.call(b, "4");
        \\    } finally {
        \\      delete Array.prototype[4];
        \\    }
        \\  }
        \\  return [total, lenOk, holeOk, backOk, testProtoSetter()].join("|");
        \\})()
    , "108000|true|true|true|14850:false");
}

test "w23 JSON.parse polymorphic object cache and 25-56B inline strings" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  const items = [];
        \\  for (let i = 0; i < 120; i++) {
        \\    if ((i & 1) === 0) {
        \\      items.push({ a: i, msg: "abcdefghijklmnopqrstuvwxyz0123456789" });
        \\    } else {
        \\      items.push({ b: i, tag: "short_ascii_key_test_value_35_bytes", u: "h\u00e9llo_w\u00f6rld_25_to_56_bytes_\u20ac\u20ac\u20ac" });
        \\    }
        \\  }
        \\  const payload = JSON.stringify(items);
        \\  let sum = 0, ok = true;
        \\  for (let pass = 0; pass < 10; pass++) {
        \\    const arr = JSON.parse(payload);
        \\    if (arr.length !== 120) ok = false;
        \\    if (arr[0].msg.length !== 36) ok = false;
        \\    if (arr[1].tag !== "short_ascii_key_test_value_35_bytes") ok = false;
        \\    if (arr[1].u !== "h\u00e9llo_w\u00f6rld_25_to_56_bytes_\u20ac\u20ac\u20ac") ok = false;
        \\    for (let i = 0; i < arr.length; i++) {
        \\      sum += (i & 1) === 0 ? arr[i].a : arr[i].b;
        \\    }
        \\  }
        \\  return ok + "|" + sum;
        \\})()
    , "true|71400");
}

test "w23 CSS cascade hints, !important layers, and multi-class bloom filters" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html>
        \\<style>
        \\  @layer a, b;
        \\  @layer a { .c1.c2 { color: rgb(10, 20, 30) !important; } }
        \\  @layer b { .c1.c2 { color: rgb(40, 50, 60); } .c1.c3 { width: 77px; } }
        \\</style>
        \\<table cellpadding="6"><tr><td id="cell" nowrap bgcolor="#112233" class="u1 u2 c1 c2 u3">x</td></tr></table>
        \\<hr id="rule" noshade size="4">
    );
    try r.expectJs(
        \\(() => {
        \\  const csCell = getComputedStyle(document.getElementById("cell"));
        \\  const csRule = getComputedStyle(document.getElementById("rule"));
        \\  return [
        \\    csCell.paddingTop,
        \\    csCell.whiteSpace,
        \\    csCell.backgroundColor,
        \\    csCell.color,
        \\    csCell.width !== "77px",
        \\    csRule.height
        \\  ].join("|");
        \\})()
    , "6px|nowrap|rgb(17, 34, 51)|rgb(10, 20, 30)|true|2px");
}

test "w23 map and filter into a species' array the callbacks change" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  const held = [];
        \\  const src = [1.5, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
        \\  src.constructor = { [Symbol.species]: function () { return held; } };
        \\  const out = src.filter(function (v) { while (held.length < 16) held.push(0); return true; });
        \\  return [out === held, out.length, out[0], out[15]].join("|");
        \\})()
    , "true|16|1.5|16");
    try r.expectJs(
        \\(() => {
        \\  const held = [];
        \\  const src = [0, 1, 2, 3];
        \\  src.constructor = { [Symbol.species]: function () { return held; } };
        \\  const out = src.map(function (v, i) {
        \\    if (i === 1) { held.length = 0; for (let k = 0; k < 100000; k++) ({}); }
        \\    return { v: v };
        \\  });
        \\  return [out === held, held.length, 0 in held, held[3].v].join("|");
        \\})()
    , "true|4|false|3");
}
