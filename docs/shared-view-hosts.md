# Run one view on two hosts

[Counter](../examples/counter/main.zig) defines its state and view once.
A desktop window and the browser mount both take the same
`ui.View.init(&state, Counter.view)`. The host branch stays in `main`.

## Desktop

```sh
zig build counter
zig-out/bin/counter --nanoui-snapshot=zig-out/counter.png --nanoui-script='click:Increment'
```

The desktop branch creates the app, attaches the view to a window, and
runs the app loop. Keep the state alive until the loop returns. The
window owns its size, input focus, and close events.

## Browser

```sh
zig build web-demo
node tools/web/serve.mjs
```

Open `/index.html` at the loopback address printed by the server, for
example `http://127.0.0.1:8080/index.html`. The browser branch
registers bundled fonts, mounts the same view into the canvas, then
runs the web host. The JavaScript shell schedules frames, resizes the
canvas, and forwards input. A user gesture can give the canvas focus.
When replacing an embedded instance, call the runtime's `destroy()`
before discarding its canvas or host listeners.

Keep native window actions in the desktop branch. For example, a view
can expose Reset on both hosts because it changes only state. A native
system menu or window close belongs to the desktop host; the browser
shell owns its corresponding navigation and teardown.

Run `node tools/web/browser.mjs` after installing the browser test
dependencies to exercise the built WASM counter. It checks click
dispatch, idle frame behavior, resize, renderer recovery, and teardown.

## Browser capabilities

| Capability | Owner |
| --- | --- |
| Pointer, wheel, pinch and keyboard input | A document canvas wires listeners through the browser host. An offscreen worker receives these events from the page that transferred the canvas. |
| Accessibility tree and text composition | The document host projects semantic controls into the DOM. An offscreen canvas has no document to own these controls. |
| File selection | The document host can open the browser picker. The Zig bridge reads bounded bytes and JavaScript callers can read the selected file incrementally. A picker selection does not provide a native filesystem path. |
| Clipboard, external file drops and persistence | The semantic editor handles text-field clipboard events. General clipboard access, external file drops and application persistence belong to the embedding page; [capabilities.js](../src/web/capabilities.js) provides explicit opt-in helpers (`bindFileDrop`, `createClipboard`, `createStorage`) that enforce size/quota limits and user-gesture checks without touching filesystem paths. |

The browser fixtures exercise page and worker hosts separately:
- `node tools/web/browser.mjs`: counter rendering, idle frame behavior, resize, device loss, WebGL2 rendering and context loss, and Worker canvas lifecycle.
- `node tools/web/picker_browser.mjs`: `collection-picker` IME composition, ARIA listbox/combobox semantics, scoped editor clipboard, and bounded file picker (`WebGPU` + `Canvas 2D`).
- `node tools/web/capabilities_browser.mjs`: [capabilities_probe.zig](../tools/web/capabilities_probe.zig) verifying bounded `bindFileDrop`, gesture-gated `createClipboard`, quota-checked `createStorage` across reloads, and Worker non-ownership (`WebGPU` + `Canvas 2D`). Passing pointer input in a worker does not establish that it owns a DOM keyboard target, text composition, clipboard, storage, or a file dialog.
