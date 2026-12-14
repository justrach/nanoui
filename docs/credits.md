# Credits

nanoui stands on the shoulders of these projects:

- **[mygo](https://github.com/egoist/mygo)** by [egoist](https://github.com/egoist):
  nanoui began as a port of its core to Zig, and keeps its architecture. That
  means:
  - the Objective-C runtime called directly, with runtime classes for
    delegates;
  - a batched outbox (one evaluation per main-loop turn), held events;
  - a generated, typed client, and native UI drawn by the framework;
  - Liquid Glass drawn by its own renderers, ported from mygo's glass plugin.
- **[GPUI](https://github.com/zed-industries/zed/tree/main/crates/gpui)** by
  [Zed Industries](https://zed.dev). From GPUI, nanoui takes:
  - elements styled by method chains, and the virtualized `uniform_list`;
  - layouts cached across frames, with glyphs rasterized once into an atlas;
  - Gaussian shadows;
  - its general idea of a fast, GPU-drawn native UI.
- **[gpui-motion](https://github.com/1bye/gpui-motion)** by
  [1keep](https://github.com/1bye): `ui.motion` follows its model and API.
  That covers interruptible targets, presence, keyframes, stagger, layout
  animation, its exact springs and its easing curves.
- **[GPUI Kit](https://github.com/longbridge/gpui-component)** by [Longbridge](https://github.com/longbridge): `nanoui.kit` follows its components, their variants and their names.
