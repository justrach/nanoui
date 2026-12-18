//! Wave 29 regression tests: ARM64 JIT coroutines (generators, async functions,
//! async generators, CbRunner & Proxy trap guards, resume-point jump targets),
//! AuxCell/slab_only/ext_objs GC & teardown, persistent PageReaper, and lexer 512-id cache.
const std = @import("std");
const testing = std.testing;
const Run = @import("tests_util.zig").Run;
const Page = @import("../page.zig").Page;
const PageReaper = @import("../page_reaper.zig").PageReaper;
const World = @import("world.zig").World;
const frames_mod = @import("../frames.zig");
const shape_mod = @import("../js/shape.zig");

test "w29: JIT generators, yield/throw/return/yield*, URLSearchParams/FormData & Iterator" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\window.__fin = 0;
        \\function* sub(x) { yield x + 100; return x + 200; }
        \\function* genStep(start) {
        \\  try {
        \\    const a = yield start;
        \\    const b = yield* [a + 1, a + 2];
        \\    const c = yield* sub(a);
        \\    return String(b) + ":" + c;
        \\  } catch (e) {
        \\    yield "caught:" + e;
        \\    return "afterCatch";
        \\  } finally {
        \\    window.__fin++;
        \\  }
        \\}
        \\const g1 = genStep(10);
        \\const s1 = [g1.next(), g1.next(5), g1.next(), g1.next(), g1.next()]
        \\  .map(res => res.value + ":" + res.done).join(",");
        \\const g2 = genStep(20);
        \\const t0 = g2.next().value;
        \\const t1 = g2.throw("boom");
        \\const t2 = g2.next();
        \\const g3 = genStep(30);
        \\const r0 = g3.next().value;
        \\const r1 = g3.return("retVal");
        \\function* countGen(n) {
        \\  let acc = 0;
        \\  for (let i = 0; i < 3; i++) acc += yield (n + i);
        \\  return acc;
        \\}
        \\function runHot() {
        \\  let total = 0;
        \\  for (let i = 0; i < 60; i++) {
        \\    const g = countGen(i);
        \\    total += g.next().value;
        \\    total += g.next(1).value;
        \\    total += g.next(2).value;
        \\    total += g.next(3).value;
        \\  }
        \\  return total;
        \\}
        \\const usp = [...new URLSearchParams("a=1&b=2").keys()].join(",");
        \\const fd = new FormData();
        \\fd.append("x", "1");
        \\fd.append("y", "2");
        \\const fdk = [...fd.keys()].join(",");
        \\const isIter = ((function*(){})() instanceof Iterator) && ([1, 2].values() instanceof Iterator);
        \\window.__w29Gen = [
        \\  s1,
        \\  t0 + "|" + t1.value + ":" + t1.done + "|" + t2.value + ":" + t2.done,
        \\  r0 + "|" + r1.value + ":" + r1.done,
        \\  window.__fin,
        \\  runHot(),
        \\  usp,
        \\  fdk,
        \\  isIter,
        \\].join(";");
        \\</script>
    );
    try r.expectJs(
        "window.__w29Gen",
        "10:false,6:false,7:false,105:false,undefined:205:true;20|caught:boom:false|afterCatch:true;30|retVal:true;3;5850;a,b;x,y;true",
    );
    try r.expectNoErrors();
}

test "w29: JIT async functions & async generators (resolve, throw, await, try/catch, for await)" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\window.__w29AsyncDone = false;
        \\window.__agenFin = 0;
        \\async function syncOk(x) { return x * 3; }
        \\async function syncErr(msg) { throw new Error(msg); }
        \\async function multiAwait(n) {
        \\  let sum = 0;
        \\  for (let i = 0; i < n; i++) {
        \\    try {
        \\      if (i === 2) await Promise.reject("e2");
        \\      else sum += await Promise.resolve(i + 1);
        \\    } catch (e) {
        \\      sum += 100;
        \\    }
        \\  }
        \\  return sum;
        \\}
        \\async function* asyncGen(n) {
        \\  try {
        \\    for (let i = 0; i < n; i++) {
        \\      const v = await Promise.resolve(i + 1);
        \\      yield v * 10;
        \\    }
        \\  } finally {
        \\    window.__agenFin++;
        \\  }
        \\}
        \\(async () => {
        \\  const oks = [];
        \\  for (let i = 0; i < 40; i++) oks.push(syncOk(i));
        \\  const okVals = await Promise.all(oks);
        \\  let okSum = 0;
        \\  for (const v of okVals) okSum += v;
        \\  const errs = [];
        \\  for (let i = 0; i < 10; i++) errs.push(syncErr("m" + i).catch(e => e.message));
        \\  const errVals = await Promise.all(errs);
        \\  const mRes = await Promise.all([multiAwait(5), multiAwait(5)]);
        \\  const agOut = [];
        \\  for await (const x of asyncGen(4)) agOut.push(x);
        \\  window.__w29AsyncRes = [okSum, errVals[0] + "," + errVals[9], mRes.join(","), agOut.join(","), window.__agenFin].join("|");
        \\  window.__w29AsyncDone = true;
        \\})();
        \\</script>
    );
    try r.waitJs("window.__w29AsyncDone");
    try r.expectJs("window.__w29AsyncRes", "2340|m0,m9|112,112|10,20,30,40|1");
    try r.expectNoErrors();
}

test "w29: CbRunner and Proxy trap coroutines (async & generator callbacks/traps)" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\window.__w29CbDone = false;
        \\const gArr = [1, 2].map(function*(x) { yield x; yield x + 10; });
        \\const gArrStr = [...gArr[0]].join(",") + "|" + [...gArr[1]].join(",");
        \\const genProxy = new Proxy({ n: 3 }, {
        \\  *get(t, k) {
        \\    if (k === "seq") {
        \\      for (let j = 0; j < t.n; j++) yield j + 1;
        \\    }
        \\  }
        \\});
        \\let gsum = 0;
        \\for (let i = 0; i < 40; i++) {
        \\  for (const v of genProxy.seq) gsum += v;
        \\}
        \\const asyncProxy = new Proxy({ a: 5, b: 6 }, {
        \\  async get(t, k) {
        \\    const base = await Promise.resolve(t[k]);
        \\    return base + 1;
        \\  }
        \\});
        \\(async () => {
        \\  const mapped = await Promise.all([1, 2, 3].map(async x => x * 2));
        \\  const ap = [];
        \\  for (let i = 0; i < 40; i++) ap.push(asyncProxy[i % 2 === 0 ? "a" : "b"]);
        \\  const apVals = await Promise.all(ap);
        \\  let asum = 0;
        \\  for (const v of apVals) asum += v;
        \\  window.__w29CbRes = [gArrStr, gsum, mapped.join(","), asum].join(";");
        \\  window.__w29CbDone = true;
        \\})();
        \\</script>
    );
    try r.waitJs("window.__w29CbDone");
    try r.expectJs("window.__w29CbRes", "1,11|2,12;240;2,4,6;260");
    try r.expectNoErrors();
}

test "w29: AuxCell, slab_only_head, ext_objs & extra_u16s GC sweep and teardown" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\function baseAdd(a, b, c) { return this.x + a + b + c; }
        \\const ctx = { x: 100 };
        \\function allocBatch(n) {
        \\  const keep = [];
        \\  for (let i = 0; i < n; i++) {
        \\    const b0 = baseAdd.bind(ctx);
        \\    const b2 = baseAdd.bind(ctx, 1, 2);
        \\    const px = new Proxy({ v: i }, { get(t, k) { return t[k]; } });
        \\    const it1 = [i, i + 1].values();
        \\    const it2 = new Map([[i, i * 2]]).entries();
        \\    const it3 = new Set([i]).values();
        \\    const it4 = "ab"[Symbol.iterator]();
        \\    const it5 = "ababa".matchAll(/a/g);
        \\    const obj = {};
        \\    for (let k = 0; k < 16; k++) obj["k" + k] = k + i;
        \\    const arr = [];
        \\    for (let k = 0; k < 24; k++) arr.push(k);
        \\    const u16 = "\u{1F600}hi" + i;
        \\    const cp = u16.codePointAt(0);
        \\    if (i === n - 1) keep.push(b0(1, 2, 3), b2(3), px.v, it1.next().value, it2.next().value[1], it3.next().value, it4.next().value, it5.next().value[0], obj.k15, arr[23], cp);
        \\  }
        \\  return keep;
        \\}
        \\window.__keep = allocBatch(40);
        \\</script>
    );
    const w = r.world();
    w.enter();
    w.vm.collect();
    w.leave();
    _ = try r.eval("window.__temp = allocBatch(40); window.__temp = null;");
    w.enter();
    w.vm.collect();
    w.leave();
    try r.expectJs("window.__keep.join('|')", "106|106|39|39|78|39|a|a|54|23|128512");
    try r.expectNoErrors();
}

test "w29: persistent PageReaper multi-batch reuse and lexer 512-entry identifier cache" {
    // Part 1: multiple real navigations through Run with async_reap enabled.
    {
        var r: Run = undefined;
        try r.start();
        defer r.stop();
        r.b.async_reap = true;
        for (0..6) |idx| {
            var buf: [200]u8 = undefined;
            const markup = try std.fmt.bufPrint(&buf, "<!doctype html><div id='d'>{d}</div><script>window.v = {d} * 2;</script>", .{ idx, idx });
            try r.html(markup);
            r.t.frame();
        }
    }

    // Part 2: persistent PageReaper worker across separate submission batches.
    const Dummy = struct {
        fn nav(_: *anyopaque, _: *Page, _: Page.Navigation) void {}
        fn redraw(_: *anyopaque) void {}
        fn loaded(_: *anyopaque, _: *Page) void {}
        fn uiCtx(_: *anyopaque) ?*@import("nanoui").ui.Context {
            return null;
        }
        fn vp(_: *anyopaque) [2]f32 {
            return .{ 800, 600 };
        }
        fn url(_: *anyopaque, _: *Page, _: bool) void {}
        fn hist(_: *anyopaque, _: *Page, _: i32) void {}
        fn retire(_: *anyopaque, p: *Page) void {
            p.busy -= 1;
        }
    };
    var dummy: u8 = 0;
    const host: Page.Host = .{
        .ctx = &dummy,
        .navigate = Dummy.nav,
        .redraw = Dummy.redraw,
        .loaded = Dummy.loaded,
        .uiContext = Dummy.uiCtx,
        .viewport = Dummy.vp,
        .urlChanged = Dummy.url,
        .history = Dummy.hist,
        .retire = Dummy.retire,
    };
    var reaper: PageReaper = .{};
    defer reaper.deinit();
    for (0..2) |_| {
        for (0..3) |_| {
            const p = try Page.create(testing.allocator, host);
            const w = try World.create(p);
            _ = try w.vm.eval("let acc = 0; for (let i = 0; i < 16; i++) acc += i; acc;", "<test>");
            p.destroy();
            try testing.expect(p.tryDetachForReap());
            reaper.submit(p);
        }
    }
    reaper.deinit();

    // Part 3: lexer 512-entry identifier table collision/eviction integrity.
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div></div>");
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendSlice(testing.allocator, "(() => { ");
    for (0..650) |i| {
        var line: [48]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "let id_{d} = {d}; ", .{ i, i });
        try src.appendSlice(testing.allocator, s);
    }
    try src.appendSlice(testing.allocator, "let sum = 0; ");
    for (0..650) |i| {
        var line: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "sum += id_{d}; ", .{i});
        try src.appendSlice(testing.allocator, s);
    }
    for (0..100) |i| {
        var line: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "sum += id_{d}; ", .{i});
        try src.appendSlice(testing.allocator, s);
    }
    try src.appendSlice(testing.allocator, "return sum; })()");
    try r.expectJs(src.items, "215875");
    try r.expectNoErrors();
}

test "w29: recycled Shape resets detached=false so dead child shapes unlink on GC" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<script>
        \\window.__p = { __w29_a: 1, __w29_b: 2 };
        \\window.__c = null;
        \\</script>
    );
    const w = r.world();
    var p_shape: *shape_mod.Shape = undefined;
    var dirty_recycled: *shape_mod.Shape = undefined;
    {
        w.enter();
        defer w.leave();
        const p_val = try w.vm.getNamed(w.vm.global_obj, "__p");
        p_shape = p_val.asObject().shape;
        try testing.expect(p_shape.single == null);
        // Drain pre-existing dead shapes so `dirty_recycled` lands at the top of `free_list[.shape]`.
        w.vm.collect();
        // Simulate dirty free-list/slab bytes by freeing a dictionary shape with `detached = true`.
        dirty_recycled = try shape_mod.toDict(w.vm, p_shape, null);
        dirty_recycled.detached = true;
        w.vm.collect();
    }
    _ = try r.eval("window.__c = { __w29_a: 1, __w29_b: 2, __w29_c: 3 }; 0");
    {
        w.enter();
        defer w.leave();
        const c_val = try w.vm.getNamed(w.vm.global_obj, "__c");
        const c_shape = c_val.asObject().shape;
        try testing.expectEqual(dirty_recycled, c_shape);
        try testing.expect(!c_shape.detached);
        try testing.expectEqual(c_shape, p_shape.single.?);
    }
    _ = try r.eval("window.__c = null; 0");
    {
        w.enter();
        defer w.leave();
        w.vm.collect();
        try testing.expect(p_shape.single == null);
    }
    try r.expectJs(
        \\(() => {
        \\  function sumObj(o) { return o.__w29_a + o.__w29_b + o.__w29_c; }
        \\  let total = 0;
        \\  for (let i = 0; i < 60; i++) {
        \\    total += sumObj({ __w29_a: i, __w29_b: i + 1, __w29_c: i + 2 });
        \\  }
        \\  return String(total);
        \\})()
    , "5490");
    try r.expectNoErrors();
}

test "w29: detaching/dropping iframe mid-task clears child.frame & child.host without UAF" {
    // Part 1: direct mid-task iframe destruction while child world is entered.
    {
        var r: Run = undefined;
        try r.start();
        defer r.stop();
        try r.html("<!doctype html><iframe id='f' srcdoc=\"<script>window.x = 1;</script>\"></iframe>");
        const child = r.page().frames.list.items[0].page.?;
        const cw = child.js.?;
        cw.enter();
        _ = try cw.vm.eval("Promise.resolve().then(() => { window.ran = 1; }); 0", "<t>");
        frames_mod.destroyAll(r.page());
        try testing.expect(child.frame == null);
        try testing.expect(child.dead);
        try testing.expect(cw.stopped);
        cw.leave();
    }

    // Part 2: JS timer inside an iframe removes its own frame element while microtasks/reap run.
    {
        var r: Run = undefined;
        try r.start();
        defer r.stop();
        r.b.async_reap = true;
        try r.html(
            \\<!doctype html>
            \\<script>window.__timerDone = false;</script>
            \\<iframe id="victim" srcdoc="<script>setTimeout(function () { Promise.resolve().then(function () { window.x = 1; }); parent.__timerDone = true; var el = parent.document.getElementById('victim'); if (el) el.remove(); parent.document.body.offsetWidth; }, 0);</script>"></iframe>
        );
        try r.waitJs("window.__timerDone");
        r.spin(0.02);
        try r.expectJs("String(document.getElementById('victim') === null)", "true");
        try r.expectNoErrors();
    }
}
