# Web pages on Windows

The same pages macOS shows in WKWebView, in Microsoft Edge's WebView2. The
public API does not change: `content = .{ .page = ... }`, `app.bind`,
`nanoui.Event`, and `/nanoui.js` are the same on both.

See [page navigation and request policy](page-navigation.md) for backend scope.

## What you need

- The **WebView2 Evergreen Runtime**. Windows 11 has it; Windows 10 usually
  does (Edge installs it). A machine without it opens the window with a
  native notice and a link to the download page instead of failing.
- **`WebView2Loader.dll`**, beside the executable. `zig build` installs it
  there from the WebView2 SDK for the target's architecture (`-Dwebview2=sdk`,
  the default). Left at the default, a build that finds no SDK installs
  nothing and says nothing (an app without pages doesn't need it, and a page
  then shows the notice); passed explicitly, `-Dwebview2=sdk` warns. To use
  a copy of your own, `-Dwebview2=<folder>`; to build without it,
  `-Dwebview2=none`.

The SDK is found in the NuGet cache (`%USERPROFILE%\.nuget\packages\
microsoft.web.webview2\<version>\build\native\x64`, or `~/.nuget/...` when
cross-compiling from macOS or Linux) — installing the `Microsoft.Web.WebView2`
package once with any NuGet client is enough. The folder is the target's:
`x64` for `x86_64`, `arm64` for `aarch64`, `x86` for `x86`.
`-Dwebview2-sdk=<build/native/<arch>>` names one directly.

Nothing is linked at build time: `src/windows/webview2.zig` loads the loader
with `LoadLibraryW` and calls every COM interface through its vtable, the way
`ui/d3d11_glue.zig` calls Direct3D. That keeps both Windows ABIs — Zig's
default `-gnu` and `-msvc` — building the same way. The SDK's
`WebView2LoaderStatic.lib` cannot do this: it is MSVC's C++ and its static CRT,
which will not link into a `-gnu` binary.

## How a page is served

WKWebView gets a custom scheme (`nanoui://localhost`). Chromium needs one it
knows, so Windows pages live on **`https://nanoui.local`**, and every request
to it is answered by `WebView2WebResourceRequested` from the app's asset
table — the same table, the same `/nanoui.js`. Both origins are
`page.zig`'s `origin`; a page that uses relative URLs needs no change.

The bridge is one file for both (`src/bridge.js`): it posts through
`chrome.webview.postMessage` when the page has it, and through
`window.webkit.messageHandlers` otherwise. The `requestIdleCallback` it
supplies to WebKit ([linux-pages.md](linux-pages.md)) is left out here:
WebView2 has its own.

## Switching between pages

A page cannot navigate the webview away from itself without losing the
bridge that made the call, so the app does it:

```zig
.content = .{ .page = .{
    .url = "/",
    .assets = &assets,
    .pages = &.{
        .{ .title = "Local page", .url = "/" },
        .{ .title = "WebView2 docs", .url = "https://learn.microsoft.com/microsoft-edge/webview2/" },
    },
} },
```

`pages` puts a bar in the corner of **every** document the window shows — the
app's own and any remote page — with one button per entry and the current one
marked. `window.setPageUrl(url)` and `window.showPage(i)` do the same from Zig.

An absolute `http(s)://` URL loads as it is; anything else is a path in the
app's assets.

## A custom title bar

With `title_bar = .hidden`, the page reaches the top of the window.
nanoui draws the caption buttons in a layered child window over WebView2.
Leave room for them using `--nanoui-titlebar-left`,
`--nanoui-titlebar-right` and `--nanoui-titlebar-height` on the document
root, in CSS pixels.

For [layered child windows](https://learn.microsoft.com/windows/win32/winmsg/using-windows#using-layered-windows),
declare Windows 10 support in your app's manifest. Windows 10 and 11 use
the same `supportedOS` entry. See the `compatibility` section of the
[examples' manifest](../examples/windows.manifest).

If the page draws its own buttons, set `hide_caption_buttons = true`.
The frame and resize edges stay in place. With the default title bar,
Windows draws both the bar and its buttons.

With a material (`backdrop`, or `composition_ready`) a window with a hidden
title bar has no system frame. The window's outer few pixels are then its
resize edges, over the page too: a press there doesn't reach it.

### Upgrading from 0.15

This changes what an existing app with `title_bar = .hidden` looks like, a
native view as much as a page:

- On Windows, such a window had no buttons. It now has nanoui's, at the top
  right. An app that draws its own (`kit.captionButtons`) shows two sets until
  it sets `hide_caption_buttons = true`.
- On Linux, `.hidden` was ignored and the window kept the system's title bar.
  Its content now reaches the top, with GTK's buttons over it.
- On both, keep controls out from under the buttons: `c.title_bar_insets` in a
  native view, the `--nanoui-titlebar-*` properties in a page. Both are zero on
  macOS, where the traffic lights are where they were.
- A double click on the title bar zooms a resizable window. In a borderless one
  (`decorations = false`), a `window_drag` box still gets its double clicks.

## What is not there yet

- A page and native UI in the same window. `Content` is one or the other;
  pages get their whole window.
- Input methods that compose text: the software keyboard types what
  `WM_CHAR` gives.
- The profile folder is `%LOCALAPPDATA%\<app>\WebView2`, or
  `NANOUI_WEBVIEW_PROFILE`. If that folder cannot be made (a run from a
  directory Windows denies writes to), the runtime's own default is used
  rather than failing the window.
- **`PageOptions.download` differences**: Returning `false` from
  `should_download` cancels before `decide_destination` without invoking
  `on_complete` (matching WKWebView and WebKitGTK). Navigating the WebView2
  page cancels any pending or in-flight intercepted downloads cleanly and keeps
  existing files intact, whereas WKWebView and WebKitGTK allow transfers to
  continue across navigation. If the runtime lacks download APIs, the opt-in
  page tears down its controller and reports `on_load_error`.

## Checking a page without a window

```sh
zig-out/bin/hello --nanoui-eval='nanoui.log(document.title)' --nanoui-wait=6
```

`--nanoui-eval` runs once the page's navigation completes, and `nanoui.log`
prints to stderr. `--nanoui-hidden` keeps the window off the screen.
