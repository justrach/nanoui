//! Wave 27 regression tests: JIT OOL elem/IC/array-cb stubs, super-fusions,
//! runtime caches (non-dict delete, neg_proto_set, hasOwnProperty, Proxy 4-way,
//! JSON.parse trans cache), fused getBoundingClientRect, .hit elision & CSS vars.
const Run = @import("tests_util.zig").Run;

const testing = @import("std").testing;

test "w27: jit ool elem stubs (dense, holes, oob, typed arrays, strings, mega_ic)" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\function elemHarness() {
        \\  const arr = [10, , 30];
        \\  let sum = 0;
        \\  for (let i = 0; i < 200; i++) {
        \\    const idx = i % 5;
        \\    const v = arr[idx];
        \\    sum += (v === undefined ? 1 : v);
        \\    if (i < 5) arr[idx + 5] = idx;
        \\  }
        \\  const ta = new Int32Array(8);
        \\  for (let i = 0; i < 200; i++) {
        \\    const idx = i % 10;
        \\    ta[idx] = i;
        \\    const r = ta[idx];
        \\    if (idx >= 8 && r !== undefined) return -1;
        \\    if (idx < 8 && r !== i) return -2;
        \\  }
        \\  let sch = "";
        \\  const s = "abcd";
        \\  for (let i = 0; i < 100; i++) {
        \\    sch = s[i % 6];
        \\    if ((i % 6) < 4 && !sch) return -3;
        \\    if ((i % 6) >= 4 && sch !== undefined) return -4;
        \\  }
        \\  const dyn = {};
        \\  let dsum = 0;
        \\  for (let i = 0; i < 300; i++) {
        \\    const k = "k" + (i % 80);
        \\    dyn[k] = i;
        \\    dsum += dyn[k];
        \\  }
        \\  window.__res = [sum, arr.length, ta[3], s[2], dsum].join(",");
        \\}
        \\elemHarness();
        \\</script>
    );
    // idx=0..4 -> [10,1,30,1,1] x 40 plus writes to idx 5..9: wait at idx=5..9, arr[5..9]=0..4?
    // Wait: loop only reads idx=0..4! In loop i=0..4: idx=0..4, writes arr[5..9]=0..4 (arr.length becomes 10),
    // reads only idx 0..4 => 40*(10+1+30+1+1) = 40*43 = 1720.
    // ta[3]: last i where i%10==3 in 0..199 is 193.
    // dsum: sum 0..299 = 44850.
    try r.expectJs("window.__res", "1720,10,193,c,44850");
    try r.expectNoErrors();
}

test "w27: jit super-fusions (get_env depth0, get_field chains, put_field+pop, pure+ret)" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\function outer(seed) {
        \\  let acc = seed;
        \\  function retPure() { return 7; }
        \\  function retField(o) { return o.x; }
        \\  function run() {
        \\    const deep = { a: { b: { c: 3 } } };
        \\    const box = { v: 0 };
        \\    const leaf = { x: 2 };
        \\    let total = 0;
        \\    for (let i = 0; i < 300; i++) {
        \\      box.v = i;
        \\      total += acc + deep.a.b.c + retPure() + retField(leaf);
        \\    }
        \\    acc += 1;
        \\    return total + box.v + acc;
        \\  }
        \\  return run;
        \\}
        \\const fn = outer(5);
        \\let out = 0;
        \\for (let k = 0; k < 50; k++) out = fn();
        \\window.__out = out;
        \\</script>
    );
    // At k=49, seed starts 5, increments 49 times before k=49 -> acc=54 during loop, becomes 55 after.
    // Per iter: 54 + 3 + 7 + 2 = 66 => 300*66 = 19800; + box.v(299) + acc(55) = 20154.
    try r.expectJs("String(window.__out)", "20154");
    try r.expectNoErrors();
}

test "w27: batch forEach/map/filter (sparse holes, mutation, budget bail, falsy, empty)" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\function emptyTest() {
        \\  let hit = 0;
        \\  const e = [];
        \\  e.forEach(() => hit++);
        \\  const em = e.map(x => { hit++; return x; });
        \\  const ef = e.filter(x => { hit++; return x; });
        \\  const ev = e.every(() => { hit++; return false; });
        \\  const so = e.some(() => { hit++; return true; });
        \\  const fi = e.find(() => { hit++; return true; });
        \\  return [hit, em.length, ef.length, ev, so, fi === undefined].join(",");
        \\}
        \\function sparseAndFilter() {
        \\  const sp = [10, , 30];
        \\  const mapped = sp.map((v, i) => v + i);
        \\  const holeOk = !(1 in mapped) && mapped.length === 3 && mapped[0] === 10 && mapped[2] === 32;
        \\  let seen = [];
        \\  sp.forEach((v, i) => seen.push(i + ":" + v));
        \\  const falsyArr = [0, "", null, undefined, false, "ok", { k: 1 }, 42];
        \\  const truthy = falsyArr.filter(x => x);
        \\  const mut = [1, 2, 3, 4, 5];
        \\  const res = [];
        \\  mut.forEach((v, i, a) => { res.push(v); if (i === 1) a.length = 3; });
        \\  // Large callback work forces VM budget exhaustion & fallback inside JIT array_cb.
        \\  const big = [1, 2, 3].map(x => {
        \\    let s = 0;
        \\    for (let i = 0; i < 150000; i++) s += (i & 3);
        \\    return s + x;
        \\  });
        \\  return [holeOk, seen.join("|"), truthy.length, res.join("-"), big.join(",")].join(";");
        \\}
        \\let warm = "";
        \\for (let t = 0; t < 60; t++) warm = sparseAndFilter();
        \\window.__empty = emptyTest();
        \\window.__batch = warm;
        \\</script>
    );
    try r.expectJs("window.__empty", "0,0,0,true,false,true");
    // sum_{i=0..149999} (i & 3) = 37500 * (0+1+2+3) = 225000 => 225001,225002,225003
    try r.expectJs("window.__batch", "true;0:10|2:30;3;1-2-3;225001,225002,225003");
    try r.expectNoErrors();
}

test "w27: non-dict delete, neg_proto_set, hasOwnProperty, Proxy 4-way, JSON trans" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\function readD(o) { return o.d; }
        \\function deleteHarness() {
        \\  let s = 0;
        \\  for (let i = 0; i < 150; i++) {
        \\    const x = { a: 1, b: 2 };
        \\    delete x.b;
        \\    if ("b" in x) return "last-fail";
        \\    x.c = 9;
        \\    const y = { a: 10, b: 20, c: 30, d: 40 };
        \\    delete y.b;
        \\    s += readD(y) + y.a + y.c + x.a + x.c + ("b" in y ? 1000 : 0);
        \\  }
        \\  return String(s);
        \\}
        \\function protoSetTest() {
        \\  const setX = (o, v) => { o.px = v; };
        \\  for (let i = 0; i < 150; i++) setX({}, i);
        \\  let log = 0;
        \\  Object.defineProperty(Object.prototype, "px", {
        \\    configurable: true,
        \\    set(v) { log += v; }
        \\  });
        \\  for (let i = 0; i < 100; i++) setX({}, 3);
        \\  delete Object.prototype.px;
        \\  return String(log);
        \\}
        \\function hasOwnTest() {
        \\  const obj = { a: 1, 0: 9 };
        \\  let hits = 0;
        \\  for (let i = 0; i < 200; i++) {
        \\    if (obj.hasOwnProperty("a")) hits++;
        \\    if (obj.hasOwnProperty("0")) hits++;
        \\    if (obj.hasOwnProperty("toString")) hits += 1000;
        \\    if (obj.hasOwnProperty("miss_" + i)) hits += 1000;
        \\    if (obj.hasOwnProperty("99")) hits += 1000;
        \\  }
        \\  return String(hits);
        \\}
        \\function proxyTest() {
        \\  const target = { a: 10, b: 20 };
        \\  function HP() {}
        \\  HP.prototype.get = (t, k) => (t[k] || 0) + 1;
        \\  const h1 = new HP();
        \\  const h2 = { get(t, k) { return (t[k] || 0) + 2; } };
        \\  const h3 = { get(t, k) { return (t[k] || 0) + 3; } };
        \\  const h4 = {};
        \\  const ps = [new Proxy(target, h1), new Proxy(target, h2), new Proxy(target, h3), new Proxy(target, h4)];
        \\  let before = 0;
        \\  for (let i = 0; i < 100; i++) before += ps[i & 3].a;
        \\  HP.prototype.get = (t, k) => (t[k] || 0) + 100;
        \\  let after = 0;
        \\  for (let i = 0; i < 40; i++) after += ps[0].a;
        \\  return before + "," + after;
        \\}
        \\function jsonTest() {
        \\  let sum = 0;
        \\  for (let i = 0; i < 80; i++) {
        \\    const o = JSON.parse('{"x":1,"y":2,"n":{"z":3}}');
        \\    o.x += i;
        \\    sum += o.x + o.y + o.n.z;
        \\  }
        \\  return String(sum);
        \\}
        \\window.__del = deleteHarness();
        \\window.__pset = protoSetTest();
        \\window.__has = hasOwnTest();
        \\window.__px = proxyTest();
        \\window.__json = jsonTest();
        \\</script>
    );
    // delete: 150 * (40 + 10 + 30 + 1 + 9) = 150 * 90 = 13500
    try r.expectJs("window.__del", "13500");
    try r.expectJs("window.__pset", "300");
    try r.expectJs("window.__has", "400");
    // before: 25*(11+12+13+10) = 25*46 = 1150; after: 40*110 = 4400
    try r.expectJs("window.__px", "1150,4400");
    // json: sum_{0..79} (1+i + 2 + 3) = 80*6 + 79*80/2 = 480 + 3160 = 3640
    try r.expectJs("window.__json", "3640");
    try r.expectNoErrors();
}

test "w27: jit getBoundingClientRect, .hit elision & CSS var() restyleAll" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<style>
        \\  :root { --bg: rgb(10, 20, 30); }
        \\  * { margin: 0; padding: 0; }
        \\  #sc { width: 200px; height: 100px; overflow: auto; }
        \\  #pad { height: 300px; position: relative; }
        \\  #target { position: absolute; left: 20px; top: 80px; width: 40px; height: 30px; transform: translate(10px, 5px); }
        \\  #fix { position: fixed; left: 5px; top: 5px; width: 20px; height: 20px; transform: translate(2px, 3px); }
        \\  #solid { position: fixed; left: 100px; top: 10px; width: 60px; height: 60px; background: var(--bg); }
        \\  #ghost { position: fixed; left: 110px; top: 20px; width: 30px; height: 30px; background: #fff; pointer-events: none; }
        \\  #clear { position: fixed; left: 100px; top: 80px; width: 60px; height: 60px; background: transparent; }
        \\</style>
        \\<div id="sc"><div id="pad"><div id="target"></div></div></div>
        \\<div id="fix"></div>
        \\<div id="solid"></div><div id="ghost"></div><div id="clear"></div>
        \\<script>
        \\  const sc = document.getElementById("sc");
        \\  const tgt = document.getElementById("target");
        \\  const fix = document.getElementById("fix");
        \\  sc.scrollTop = 25;
        \\  function hotRect(el) { return el.getBoundingClientRect(); }
        \\  let rt = null, rf = null;
        \\  for (let i = 0; i < 150; i++) {
        \\    rt = hotRect(tgt);
        \\    rf = hotRect(fix);
        \\  }
        \\  sc.scrollTop = 45;
        \\  const rt2 = hotRect(tgt);
        \\  const rf2 = hotRect(fix);
        \\  const hSolid = document.elementFromPoint(125, 35).id;
        \\  const hClear = document.elementFromPoint(120, 100).id;
        \\  document.documentElement.style.setProperty("--bg", "rgb(40, 50, 60)");
        \\  const col = getComputedStyle(document.getElementById("solid")).backgroundColor;
        \\  window.__dom = [rt.left, rt.top, rt2.top, rf.left, rf2.top, hSolid, hClear, col].join("|");
        \\</script>
    );
    try r.expectJs("window.__dom", "30|60|40|7|8|solid|clear|rgb(40, 50, 60)");
    try r.expectNoErrors();
}
