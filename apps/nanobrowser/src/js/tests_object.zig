//! Object statics and prototype, Reflect-independent property semantics, Symbol, Error.

const t = @import("tests_util.zig");

test "Object" {
    try t.expectAll(&.{
        .{ .src = "Object.keys({a:1,b:2}).join()", .want = "a,b" },
        .{ .src = "Object.values({a:1,b:2}).join()", .want = "1,2" },
        .{ .src = "Object.entries({a:1})[0].join()", .want = "a,1" },
        .{ .src = "Object.assign({a:1},{b:2},null,{c:3}).c", .want = "3" },
        .{ .src = "var o=Object.assign({},{get x(){return 5}}); Object.getOwnPropertyDescriptor(o,'x').value", .want = "5" },
        .{ .src = "Object.fromEntries([['a',1],['b',2]]).b", .want = "2" },
        .{ .src = "Object.fromEntries(new Map([['a',1]])).a", .want = "1" },
        .{ .src = "var d=Object.getOwnPropertyDescriptor({a:1},'a'); [d.value,d.writable,d.enumerable,d.configurable].join()", .want = "1,true,true,true" },
        .{ .src = "var d=Object.getOwnPropertyDescriptors({a:1,get b(){return 1}}); typeof d.b.get+d.a.value", .want = "function1" },
        .{ .src = "var o={}; Object.defineProperties(o,{a:{value:1,enumerable:true},b:{get(){return 2}}}); o.a+o.b+Object.keys(o).join()", .want = "3a" },
        .{ .src = "var o={}; Object.defineProperty(o,'a',{value:1}); var d=Object.getOwnPropertyDescriptor(o,'a'); d.writable+''+d.enumerable+d.configurable", .want = "falsefalsefalse" },
        .{ .src = "var o={}; Object.defineProperty(o,'a',{value:1}); try{Object.defineProperty(o,'a',{value:2})}catch(e){e.name}", .want = "TypeError" },
        .{ .src = "var o={}; Object.defineProperty(o,'a',{value:1}); Object.defineProperty(o,'a',{value:1}); o.a", .want = "1" },
        .{ .src = "var o={a:1}; Object.defineProperty(o,'a',{enumerable:false}); Object.keys(o).length+o.a", .want = "1" },
        .{ .src = "var o={a:1}; Object.defineProperty(o,'a',{get(){return 9}}); o.a", .want = "9" },
        .{ .src = "var a=[1,2]; Object.defineProperty(a,0,{value:5,enumerable:false}); a[0]+Object.keys(a).join()", .want = "51" },
        .{ .src = "var a=[1,2]; Object.defineProperty(a,0,{get(){return 7}}); a[0]+a[1]", .want = "9" },
        .{ .src = "var a=[]; Object.defineProperty(a,'length',{value:3}); a.length", .want = "3" },
        .{ .src = "var a=[1]; Object.defineProperty(a,'length',{writable:false}); a[1]=2; a.length", .want = "1" },
        .{ .src = "try{Object.defineProperty(1,'a',{})}catch(e){e.name}", .want = "TypeError" },
        .{ .src = "try{Object.defineProperty({},'a',{get(){},value:1})}catch(e){e.name}", .want = "TypeError" },
        .{ .src = "Object.isFrozen(Object.freeze({}))", .want = "true" },
        .{ .src = "Object.isFrozen({})", .want = "false" },
        .{ .src = "Object.isSealed(Object.seal({a:1}))", .want = "true" },
        .{ .src = "var o=Object.seal({a:1}); o.a=2; o.b=3; delete o.a; o.a+''+o.b", .want = "2undefined" },
        .{ .src = "var o=Object.preventExtensions({a:1}); o.b=1; Object.isExtensible(o)+''+o.b", .want = "falseundefined" },
        .{ .src = "Object.isFrozen(1)", .want = "true" },
        .{ .src = "Object.freeze(1)", .want = "1" },
        .{ .src = "Object.is(NaN,NaN)+''+Object.is(0,-0)", .want = "truefalse" },
        .{ .src = "Object.getPrototypeOf([])===Array.prototype", .want = "true" },
        .{ .src = "Object.getPrototypeOf(1)===Number.prototype", .want = "true" },
        .{ .src = "try{Object.getPrototypeOf(null)}catch(e){e.name}", .want = "TypeError" },
        .{ .src = "var p={}; Object.getPrototypeOf(Object.setPrototypeOf({},p))===p", .want = "true" },
        .{ .src = "Object.getOwnPropertyNames({a:1,[Symbol()]:2}).join()", .want = "a" },
        .{ .src = "Object.getOwnPropertySymbols({a:1,[Symbol.iterator]:2})[0]===Symbol.iterator", .want = "true" },
        .{ .src = "Object.hasOwn({a:1},'a')", .want = "true" },
        .{ .src = "Object.groupBy([1,2,3],x=>x%2?'o':'e').o.join()", .want = "1,3" },
        .{ .src = "Object.create({a:1},{b:{value:2}}).a", .want = "1" },
        .{ .src = "typeof Object(1)", .want = "object" },
        .{ .src = "Object(null) instanceof Object", .want = "true" },
        .{ .src = "var o={}; Object(o)===o", .want = "true" },
        .{ .src = "({}).toString()", .want = "[object Object]" },
        .{ .src = "Object.prototype.toString.call([])", .want = "[object Array]" },
        .{ .src = "Object.prototype.toString.call(null)", .want = "[object Null]" },
        .{ .src = "Object.prototype.toString.call(function(){})", .want = "[object Function]" },
        .{ .src = "Object.prototype.toString.call(new Date(0))", .want = "[object Date]" },
        .{ .src = "Object.prototype.toString.call(/a/)", .want = "[object RegExp]" },
        .{ .src = "Object.prototype.toString.call(1)", .want = "[object Number]" },
        .{ .src = "Object.prototype.toString.call(new Map)", .want = "[object Map]" },
        .{ .src = "Object.prototype.toString.call(Promise.resolve())", .want = "[object Promise]" },
        .{ .src = "Object.prototype.toString.call(Math)", .want = "[object Math]" },
        .{ .src = "({[Symbol.toStringTag]:'X'}).toString()", .want = "[object X]" },
        .{ .src = "({a:1}).hasOwnProperty('a')", .want = "true" },
        .{ .src = "[].hasOwnProperty('length')", .want = "true" },
        .{ .src = "Object.prototype.isPrototypeOf({})", .want = "true" },
        .{ .src = "({a:1}).propertyIsEnumerable('a')", .want = "true" },
        .{ .src = "({}).toLocaleString()", .want = "[object Object]" },
        .{ .src = "var o={}; o.valueOf()===o", .want = "true" },
        .{ .src = "var o={}; o.__defineGetter__('x',()=>1); o.x+typeof o.__lookupGetter__('x')", .want = "1function" },
        .{ .src = "Object.getOwnPropertyDescriptor(Object.prototype,'__proto__').get.call(1)===Number.prototype", .want = "true" },
    });
}

test "Symbol" {
    try t.expectAll(&.{
        .{ .src = "Symbol('a').toString()", .want = "Symbol(a)" },
        .{ .src = "Symbol('a').description", .want = "a" },
        .{ .src = "Symbol().description", .want = "undefined" },
        .{ .src = "String(Symbol('b'))", .want = "Symbol(b)" },
        .{ .src = "Symbol.for('x')===Symbol.for('x')", .want = "true" },
        .{ .src = "Symbol.keyFor(Symbol.for('x'))", .want = "x" },
        .{ .src = "Symbol.keyFor(Symbol('x'))", .want = "undefined" },
        .{ .src = "try{new Symbol}catch(e){e.name}", .want = "TypeError" },
        .{ .src = "typeof Symbol.iterator", .want = "symbol" },
        .{ .src = "typeof Symbol.asyncIterator+typeof Symbol.toPrimitive+typeof Symbol.hasInstance+typeof Symbol.toStringTag", .want = "symbolsymbolsymbolsymbol" },
        .{ .src = "var s=Symbol(),o={[s]:1}; o[s]+Object.keys(o).length", .want = "1" },
        .{ .src = "var o={[Symbol.iterator]:function*(){yield 1}}; [...o][0]", .want = "1" },
        .{ .src = "Object(Symbol('q')).toString()", .want = "Symbol(q)" },
        .{ .src = "var s=Symbol(); Object(s)==s", .want = "true" },
        .{ .src = "try{`${Symbol()}`}catch(e){e.name}", .want = "TypeError" },
        .{ .src = "class E{static [Symbol.hasInstance](v){return v==1}}; 1 instanceof E", .want = "true" },
    });
}

test "Error" {
    try t.expectAll(&.{
        .{ .src = "new Error('m').message", .want = "m" },
        .{ .src = "new Error('m').name", .want = "Error" },
        .{ .src = "new Error('m').toString()", .want = "Error: m" },
        .{ .src = "new TypeError('t').toString()", .want = "TypeError: t" },
        .{ .src = "Error('x') instanceof Error", .want = "true" },
        .{ .src = "new RangeError('r') instanceof Error", .want = "true" },
        .{ .src = "new SyntaxError('s').name+new ReferenceError('s').name+new EvalError('s').name+new URIError('s').name", .want = "SyntaxErrorReferenceErrorEvalErrorURIError" },
        .{ .src = "new Error('m',{cause:5}).cause", .want = "5" },
        .{ .src = "'cause' in new Error('m')", .want = "false" },
        .{ .src = "typeof new Error('m').stack", .want = "string" },
        .{ .src = "new Error('m').stack.split('\\n')[0]", .want = "Error: m" },
        .{ .src = "function foo(){return new Error('x').stack}; foo().indexOf('at foo (test.js:1:')>0", .want = "true" },
        .{ .src = "Object.keys(new Error('x')).length", .want = "0" },
        .{ .src = "var o={name:'N',message:'M'}; Error.prototype.toString.call(o)", .want = "N: M" },
        .{ .src = "var o={}; Error.captureStackTrace(o); typeof o.stack", .want = "string" },
        .{ .src = "new AggregateError([1,2],'m').errors.length", .want = "2" },
        .{ .src = "try{null.x}catch(e){e instanceof TypeError}", .want = "true" },
        .{ .src = "Object.getPrototypeOf(TypeError)===Error", .want = "true" },
        .{ .src = "try{throw {a:1}}catch(e){e.a}", .want = "1" },
    });
}

test "polymorphic IC, 12 inline slots, prebuilt arguments, and bound JIT calls" {
    try t.expectAll(&.{
        .{
            .src =
            \\class Base { get val() { return this.x; } }
            \\class C1 extends Base { constructor(x){super();this.a=1;this.x=x;} }
            \\class C2 extends Base { constructor(x){super();this.b=2;this.x=x;} }
            \\class C3 extends Base { constructor(x){super();this.c=3;this.x=x;} }
            \\class C4 extends Base { constructor(x){super();this.d=4;this.x=x;} }
            \\class C5 extends Base { constructor(x){super();this.e=5;this.x=x;} }
            \\class C6 extends Base { constructor(x){super();this.f=6;this.x=x;} }
            \\var arr = [new C1(1), new C2(2), new C3(3), new C4(4), new C5(5), new C6(6)];
            \\function sumPoly(items) { var s = 0; for (var i = 0; i < items.length; i++) s += items[i].val + items[i].x; return s; }
            \\var total = 0; for (var k = 0; k < 20; k++) total = sumPoly(arr);
            \\total
            ,
            .want = "42",
        },
        .{
            .src =
            \\function make12(i) {
            \\  var o = {};
            \\  o.p0 = i; o.p1 = 1; o.p2 = 2; o.p3 = 3; o.p4 = 4; o.p5 = 5;
            \\  o.p6 = 6; o.p7 = 7; o.p8 = 8; o.p9 = 9; o.p10 = 10; o.p11 = 11;
            \\  return o.p0 + o.p11;
            \\}
            \\var s = 0; for (var i = 0; i < 20; i++) s += make12(i);
            \\s
            ,
            .want = "410",
        },
        .{
            .src =
            \\function add3(a, b, c) { return a + b + c; }
            \\var b2 = add3.bind(null, 10, 20);
            \\function forward() { return b2.apply(null, arguments) + arguments.length; }
            \\var acc = 0; for (var i = 0; i < 20; i++) acc += forward(i);
            \\acc
            ,
            .want = "810",
        },
    });
}

test "arm64 pure-push get_field and put_field_pop fusions" {
    try t.expectAll(&.{
        .{
            .src =
            \\class Box {
            \\  constructor(v) { this.x = v; this.flag = (v & 1) === 0; }
            \\  step(n) {
            \\    var sum = 0;
            \\    for (var i = 0; i < n; i++) {
            \\      if (this.flag) { var v = this.x; this.x = v + 2; }
            \\      else { this.x = this.x + 1; }
            \\      var cur = this.x;
            \\      sum += cur;
            \\    }
            \\    return sum;
            \\  }
            \\}
            \\var b = new Box(2);
            \\var out = 0;
            \\for (var k = 0; k < 25; k++) out = b.step(4);
            \\out + ',' + b.x
            ,
            .want = "796,202",
        },
        .{
            .src =
            \\var o = { get boom() { throw new Error('ok'); }, get val() { return this.k + 1; }, k: 40 };
            \\function readLoc(x) { var v = x.val; if (!x.missing) return v; return 0; }
            \\function hitBoom(x) { try { return x.boom; } catch (e) { return e.message; } }
            \\var r = 0, h = '';
            \\for (var i = 0; i < 25; i++) { r = readLoc(o); h = hitBoom(o); }
            \\r + ',' + h
            ,
            .want = "41,ok",
        },
        .{
            .src =
            \\Object.prototype.inheritedProp = 9;
            \\var a = { own: 1, get acc() { return 2; } };
            \\var b = Object.create(null);
            \\b.x = 3;
            \\var hits = 0;
            \\for (var i = 0; i < 40; i++) {
            \\  if (Object.hasOwn(a, 'own') && !Object.hasOwn(a, 'inheritedProp') &&
            \\      !Object.hasOwn(a, 'missing') && a.hasOwnProperty('acc') &&
            \\      Object.hasOwn(b, 'x') && !Object.hasOwn(b, 'toString')) hits++;
            \\}
            \\var bad = 0;
            \\try { Object.hasOwn(null, { toString() { bad = 99; return 'a'; } }); } catch (e) { bad++; }
            \\hits + ',' + Object.hasOwn([7], 0) + ',' + Object.hasOwn('hi', 1) + ',' + bad
            ,
            .want = "40,true,true,1",
        },
        .{
            .src =
            \\class PrivBox {
            \\  #x = 1;
            \\  #y;
            \\  constructor(v) { this.#y = v; }
            \\  #double(k) { return k * 2; }
            \\  get #sum() { return this.#x + this.#y; }
            \\  set #sum(v) { this.#x = v; }
            \\  step(d) { this.#sum = this.#x + d; return this.#sum + this.#double(1); }
            \\}
            \\function runHot() {
            \\  var acc = 0, s = 'aZ0', arr = [];
            \\  var f = function(a, b) { return this.k + a + b; };
            \\  var ctx = { k: 10 };
            \\  for (var i = 0; i < 150; i++) {
            \\    var pb = new PrivBox(i);
            \\    acc += pb.step(2);
            \\    if (Array.isArray(arr) && !Array.isArray(ctx)) acc++;
            \\    if (!Object.is(-0, 0) && Object.is(-0, -0) && Object.is(NaN, NaN)) acc++;
            \\    arr.push(i & 7);
            \\    acc += arr.pop();
            \\    acc += Math.abs(-3) + Math.floor(2.9) + Math.ceil(1.1) + Math.trunc(-2.9);
            \\    acc += Math.min(4, 9) + Math.max(1, 3);
            \\    acc += s.charCodeAt(i % 3);
            \\    acc += f.call(ctx, 1, 2) + f.apply(ctx, [3, 4]);
            \\    var d = i % 10;
            \\    var ds = `${d}`;
            \\    if (ds.length === 1) acc += (d ** 2);
            \\    if (1 / (-false) === -Infinity && 1 / (-null) === -Infinity && -true === -1 && Number.isNaN(-undefined)) acc++;
            \\    if (1 / Math.min(-0, +0) === -Infinity && 1 / Math.max(-0, +0) === Infinity) acc++;
            \\    var o = { ...null, ...undefined, a: 1 };
            \\    delete o['a'];
            \\    if (typeof undeclaredW14 === 'undefined' && !('a' in o)) acc++;
            \\  }
            \\  var bigSq = 0;
            \\  for (var j = 0; j < 130; j++) bigSq = 50000 ** 2;
            \\  return acc + '|' + bigSq + '|' + [...[7, 8]].join(',');
            \\}
            \\runHot()
            ,
            .want = "35519|2500000000|7,8",
        },
    });
}
