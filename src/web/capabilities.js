// Explicit embedder-owned browser capabilities: bounded file drops,
// gesture-gated clipboard access, and quota-checked local persistence.
// Workers have no DOM, clipboard, or synchronous localStorage and fail closed.
const encoder = new TextEncoder();

function hasDomWindow(doc) {
  return Boolean(doc && doc.defaultView && typeof doc.defaultView === "object");
}

function activationActive(win) {
  const act = win?.navigator?.userActivation;
  if (!act) return true;
  return act.isActive === true;
}

function utf8Length(text) {
  return encoder.encode(String(text)).length;
}

function hasDroppedFiles(dt) {
  if (!dt) return false;
  if (dt.types && typeof dt.types.includes === "function") return dt.types.includes("Files");
  if (dt.types && typeof dt.types.contains === "function") return dt.types.contains("Files");
  return (dt.files?.length ?? 0) > 0;
}

export function bindFileDrop(target, options = {}) {
  const { maxBytes = 64 * 1024 * 1024, maxFiles = 8, onOffer, onDrop, onCancel } = options;
  if (!target || typeof target.addEventListener !== "function" || typeof globalThis.document === "undefined") {
    return { ok: false, reason: "unavailable", detach() {} };
  }
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 0 || !Number.isSafeInteger(maxFiles) || maxFiles <= 0) {
    return { ok: false, reason: "invalid_limits", detach() {} };
  }
  let hovering = false;

  const onDrag = asyncOrSyncOffer => e => {
    if (!hasDroppedFiles(e.dataTransfer)) return;
    const allow = asyncOrSyncOffer ? asyncOrSyncOffer({ typeCount: e.dataTransfer?.items?.length ?? 0 }) !== false : true;
    if (!allow) {
      if (hovering) {
        hovering = false;
        onCancel?.();
      }
      return;
    }
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "copy";
    hovering = true;
  };

  const handleDragEnter = onDrag(onOffer);
  const handleDragOver = onDrag(onOffer);

  const handleDragLeave = e => {
    if (!hovering) return;
    if (e.relatedTarget && typeof target.contains === "function" && target.contains(e.relatedTarget)) return;
    hovering = false;
    onCancel?.();
  };

  const handleDrop = async e => {
    if (!hasDroppedFiles(e.dataTransfer)) {
      if (hovering) {
        hovering = false;
        onCancel?.();
      }
      return;
    }
    e.preventDefault();
    hovering = false;
    const list = e.dataTransfer?.files;
    if (!list || list.length === 0) {
      onDrop?.({ ok: false, reason: "empty" });
      return;
    }
    if (list.length > maxFiles) {
      onDrop?.({ ok: false, reason: "too_many" });
      return;
    }
    const files = [];
    for (let i = 0; i < list.length; i++) {
      const file = list[i];
      if (!file || typeof file.slice !== "function") {
        onDrop?.({ ok: false, reason: "read_failed" });
        return;
      }
      if (file.size > maxBytes) {
        onDrop?.({ ok: false, reason: "too_large" });
        return;
      }
      try {
        const bytes = new Uint8Array(await file.slice(0, maxBytes + 1).arrayBuffer());
        if (bytes.length > maxBytes) {
          onDrop?.({ ok: false, reason: "too_large" });
          return;
        }
        if (bytes.length !== file.size) {
          onDrop?.({ ok: false, reason: "read_failed" });
          return;
        }
        files.push({ name: file.name, type: file.type, bytes });
      } catch {
        onDrop?.({ ok: false, reason: "read_failed" });
        return;
      }
    }
    onDrop?.({ ok: true, files });
  };

  target.addEventListener("dragenter", handleDragEnter);
  target.addEventListener("dragover", handleDragOver);
  target.addEventListener("dragleave", handleDragLeave);
  target.addEventListener("drop", handleDrop);

  return {
    ok: true,
    detach() {
      hovering = false;
      target.removeEventListener("dragenter", handleDragEnter);
      target.removeEventListener("dragover", handleDragOver);
      target.removeEventListener("dragleave", handleDragLeave);
      target.removeEventListener("drop", handleDrop);
    },
  };
}

export function createClipboard(doc, options = {}) {
  const { maxBytes = 64 * 1024, clipboard } = options;
  const unsupported = {
    supported: false,
    async writeText() { return { ok: false, reason: "worker_unsupported" }; },
    async readText() { return { ok: false, reason: "worker_unsupported" }; },
  };
  if (!hasDomWindow(doc)) return unsupported;
  const win = doc.defaultView;

  function apiOrReason() {
    if (!Number.isSafeInteger(maxBytes) || maxBytes < 0) return { reason: "invalid_limits" };
    if (!activationActive(win)) return { reason: "gesture_required" };
    const api = clipboard ?? win.navigator?.clipboard;
    if (!api) return { reason: "unavailable" };
    return { api };
  }

  return {
    supported: true,
    async writeText(text) {
      const guard = apiOrReason();
      if (!guard.api) return { ok: false, reason: guard.reason };
      const str = String(text);
      if (utf8Length(str) > maxBytes) return { ok: false, reason: "too_large" };
      if (typeof guard.api.writeText !== "function") return { ok: false, reason: "unavailable" };
      try {
        await guard.api.writeText(str);
        return { ok: true };
      } catch (e) {
        const denied = e?.name === "NotAllowedError" || e?.name === "SecurityError";
        return { ok: false, reason: denied ? "permission_denied" : "unavailable" };
      }
    },
    async readText() {
      const guard = apiOrReason();
      if (!guard.api) return { ok: false, reason: guard.reason };
      if (typeof guard.api.readText !== "function") return { ok: false, reason: "unavailable" };
      try {
        const text = String(await guard.api.readText());
        if (utf8Length(text) > maxBytes) return { ok: false, reason: "too_large" };
        return { ok: true, text };
      } catch (e) {
        const denied = e?.name === "NotAllowedError" || e?.name === "SecurityError";
        return { ok: false, reason: denied ? "permission_denied" : "unavailable" };
      }
    },
  };
}

export function createStorage(storageOrGetter, options = {}) {
  const { prefix = "nanoui:", maxBytes = 64 * 1024, maxKeyBytes = 128, maxTotalBytes = 256 * 1024 } = options;
  const unsupported = {
    supported: false,
    get() { return { ok: false, reason: "worker_unsupported" }; },
    set() { return { ok: false, reason: "worker_unsupported" }; },
    remove() { return { ok: false, reason: "worker_unsupported" }; },
    clear() { return { ok: false, reason: "worker_unsupported" }; },
  };
  if (typeof globalThis.document === "undefined" || !storageOrGetter) return unsupported;

  function resolve() {
    try {
      const s = typeof storageOrGetter === "function" ? storageOrGetter() : storageOrGetter;
      if (!s || typeof s.getItem !== "function" || typeof s.setItem !== "function") return null;
      return s;
    } catch {
      return null;
    }
  }

  function validKey(key) {
    const len = utf8Length(key);
    return len > 0 && len <= maxKeyBytes;
  }

  function totalBytes(s, excludeFullKey) {
    let total = 0;
    for (let i = 0; i < s.length; i++) {
      const k = s.key(i);
      if (!k || !k.startsWith(prefix) || k === excludeFullKey) continue;
      const v = s.getItem(k);
      if (v != null) total += utf8Length(k.slice(prefix.length)) + utf8Length(v);
    }
    return total;
  }

  return {
    supported: true,
    get(key) {
      if (!validKey(key)) return { ok: false, reason: "invalid_key" };
      const s = resolve();
      if (!s) return { ok: false, reason: "storage_unavailable" };
      try {
        const value = s.getItem(prefix + key);
        if (value == null) return { ok: true, value: null };
        if (utf8Length(value) > maxBytes) return { ok: false, reason: "quota_exceeded" };
        return { ok: true, value };
      } catch {
        return { ok: false, reason: "storage_unavailable" };
      }
    },
    set(key, value) {
      if (!validKey(key)) return { ok: false, reason: "invalid_key" };
      const str = String(value);
      const valBytes = utf8Length(str);
      const keyBytes = utf8Length(key);
      if (valBytes > maxBytes) return { ok: false, reason: "quota_exceeded" };
      const s = resolve();
      if (!s) return { ok: false, reason: "storage_unavailable" };
      const fullKey = prefix + key;
      try {
        const existingTotal = totalBytes(s, fullKey);
        if (existingTotal + keyBytes + valBytes > maxTotalBytes) {
          return { ok: false, reason: "quota_exceeded" };
        }
        s.setItem(fullKey, str);
        return { ok: true };
      } catch (e) {
        const quota = e?.name === "QuotaExceededError" || e?.code === 22;
        return { ok: false, reason: quota ? "quota_exceeded" : "storage_unavailable" };
      }
    },
    remove(key) {
      if (!validKey(key)) return { ok: false, reason: "invalid_key" };
      const s = resolve();
      if (!s) return { ok: false, reason: "storage_unavailable" };
      try {
        s.removeItem(prefix + key);
        return { ok: true };
      } catch {
        return { ok: false, reason: "storage_unavailable" };
      }
    },
    clear() {
      const s = resolve();
      if (!s) return { ok: false, reason: "storage_unavailable" };
      try {
        const keys = [];
        for (let i = 0; i < s.length; i++) {
          const k = s.key(i);
          if (k && k.startsWith(prefix)) keys.push(k);
        }
        for (const k of keys) s.removeItem(k);
        return { ok: true };
      } catch {
        return { ok: false, reason: "storage_unavailable" };
      }
    },
  };
}
