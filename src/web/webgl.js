// OpenGL ES 3 imports for ui/gl.zig, on a WebGL2 context. Decisions live in
// Zig; this module owns the objects, which OpenGL names by number.
export function createGL({ memory }) {
  let gl;
  const values = [null], free = [], locations = new Map();
  const decoder = new TextDecoder(), encoder = new TextEncoder();
  const put = value => { const h = free.pop() ?? values.length; values[h] = value; return h; };
  // 0 is no object, and -1 no uniform.
  const get = h => values[h] ?? null;
  const drop = h => { if (h && values[h]) { values[h] = null; free.push(h); } };
  const bytes = (ptr, len) => new Uint8Array(memory().buffer, ptr, len);
  const ints = (ptr, len = 1) => new Int32Array(memory().buffer, ptr, len);
  const words = (ptr, len = 1) => new Uint32Array(memory().buffer, ptr, len);
  const text = (ptr, len) => decoder.decode(bytes(ptr, len));
  const texels = (ptr, w, h, format) => ptr ? bytes(ptr, w * h * (format === gl.RED ? 1 : 4)) : null;
  const generate = create => (n, out) => words(out, n).forEach((_, i, names) => { names[i] = put(create()); });
  const remove = destroy => (n, ptr) => words(ptr, n).forEach(h => { destroy(get(h)); drop(h); });
  const writeLog = (log, max, len, out) => {
    const { written } = encoder.encodeInto(log ?? "", bytes(out, max));
    if (len) ints(len)[0] = written;
  };

  const imports = {
    glGetError: () => gl.getError(),
    glGetString: () => 0,
    glGetIntegerv(name, out) { ints(out)[0] = gl.getParameter(name); },
    glViewport: (x, y, w, h) => gl.viewport(x, y, w, h),
    glClearColor: (r, g, b, a) => gl.clearColor(r, g, b, a),
    glClear: mask => gl.clear(mask),
    glEnable: cap => gl.enable(cap),
    glDisable: cap => gl.disable(cap),
    glBlendFunc: (src, dst) => gl.blendFunc(src, dst),
    glCreateShader: kind => put(gl.createShader(kind)),
    glShaderSource(h, count, sources, lengths) {
      const lens = ints(lengths, count);
      gl.shaderSource(get(h), Array.from(words(sources, count), (ptr, i) => text(ptr, lens[i])).join(""));
    },
    glCompileShader: h => gl.compileShader(get(h)),
    glGetShaderiv(h, name, out) { ints(out)[0] = Number(gl.getShaderParameter(get(h), name)); },
    glGetShaderInfoLog: (h, max, len, out) => writeLog(gl.getShaderInfoLog(get(h)), max, len, out),
    glDeleteShader(h) { gl.deleteShader(get(h)); drop(h); },
    glCreateProgram() {
      const h = put(gl.createProgram());
      locations.set(h, new Map());
      return h;
    },
    glAttachShader: (h, shader) => gl.attachShader(get(h), get(shader)),
    glLinkProgram: h => gl.linkProgram(get(h)),
    glGetProgramiv(h, name, out) { ints(out)[0] = Number(gl.getProgramParameter(get(h), name)); },
    glGetProgramInfoLog: (h, max, len, out) => writeLog(gl.getProgramInfoLog(get(h)), max, len, out),
    glUseProgram: h => gl.useProgram(get(h)),
    glDeleteProgram(h) {
      gl.deleteProgram(get(h));
      locations.get(h)?.forEach(drop);
      locations.delete(h);
      drop(h);
    },
    // The renderer asks at every draw. Its names are string literals, so
    // their addresses stand for them.
    glGetUniformLocation(h, name) {
      const known = locations.get(h);
      let at = known.get(name);
      if (at === undefined) {
        const len = bytes(name).indexOf(0);
        const location = gl.getUniformLocation(get(h), text(name, len));
        at = location ? put(location) : -1;
        known.set(name, at);
      }
      return at;
    },
    glUniform1i: (at, v) => gl.uniform1i(get(at), v),
    glUniform1f: (at, v) => gl.uniform1f(get(at), v),
    glUniform2f: (at, x, y) => gl.uniform2f(get(at), x, y),
    glUniform4f: (at, x, y, z, w) => gl.uniform4f(get(at), x, y, z, w),
    glUniform2i: (at, x, y) => gl.uniform2i(get(at), x, y),
    glUniform4i: (at, x, y, z, w) => gl.uniform4i(get(at), x, y, z, w),
    glGenVertexArrays: generate(() => gl.createVertexArray()),
    glBindVertexArray: h => gl.bindVertexArray(get(h)),
    glDeleteVertexArrays: remove(value => gl.deleteVertexArray(value)),
    glGenBuffers: generate(() => gl.createBuffer()),
    glBindBuffer: (target, h) => gl.bindBuffer(target, get(h)),
    glBufferData: (target, size, ptr, usage) => gl.bufferData(target, ptr ? bytes(ptr, size) : size, usage),
    glDeleteBuffers: remove(value => gl.deleteBuffer(value)),
    glVertexAttribPointer: (index, size, kind, normalized, stride, offset) => gl.vertexAttribPointer(index, size, kind, !!normalized, stride, offset),
    glEnableVertexAttribArray: index => gl.enableVertexAttribArray(index),
    glVertexAttribDivisor: (index, divisor) => gl.vertexAttribDivisor(index, divisor),
    glDrawArrays: (mode, first, count) => gl.drawArrays(mode, first, count),
    glDrawArraysInstanced: (mode, first, count, instances) => gl.drawArraysInstanced(mode, first, count, instances),
    glGenTextures: generate(() => gl.createTexture()),
    glBindTexture: (target, h) => gl.bindTexture(target, get(h)),
    glActiveTexture: unit => gl.activeTexture(unit),
    glTexImage2D: (target, level, internal, w, h, border, format, kind, ptr) =>
      gl.texImage2D(target, level, internal, w, h, border, format, kind, texels(ptr, w, h, format)),
    glTexSubImage2D: (target, level, x, y, w, h, format, kind, ptr) =>
      gl.texSubImage2D(target, level, x, y, w, h, format, kind, texels(ptr, w, h, format)),
    glTexParameteri: (target, name, v) => gl.texParameteri(target, name, v),
    glDeleteTextures: remove(value => gl.deleteTexture(value)),
    glPixelStorei: (name, v) => gl.pixelStorei(name, v),
    glGenFramebuffers: generate(() => gl.createFramebuffer()),
    glBindFramebuffer: (target, h) => gl.bindFramebuffer(target, get(h)),
    glFramebufferTexture2D: (target, attachment, textarget, h, level) => gl.framebufferTexture2D(target, attachment, textarget, get(h), level),
    glCheckFramebufferStatus: target => gl.checkFramebufferStatus(target),
    glDeleteFramebuffers: remove(value => gl.deleteFramebuffer(value)),
    glBlitFramebuffer: (sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1, mask, filter) => gl.blitFramebuffer(sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1, mask, filter),
    glReadPixels: (x, y, w, h, format, kind, ptr) => gl.readPixels(x, y, w, h, format, kind, texels(ptr, w, h, format)),
  };
  return {
    imports,
    setContext(next) { gl = next; },
    get size() { return values.length - free.length - 1; },
  };
}
