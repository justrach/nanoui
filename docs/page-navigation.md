# Page navigation and request policy

Use `PageOptions.defer_initial_load` when the first URL depends on app state.
Once that state is ready, call `loadPageRequest` with the destination and any
headers for that load. The headers are scoped to that navigation and stripped on
a cross-origin redirect. Use `setPageUrl` for later loads that need no headers.

The webview backends expose different policy controls.

| Backend | Public controls | Scope |
| --- | --- | --- |
| WKWebView on macOS and iOS | `navigation_policy` and `configure` (`WKContentRuleList`) | `navigation_policy` filters main-frame, redirect (`is_redirect`), subframe (`!is_main_frame`), and new-window actions (`is_new_window`) while keeping NanoUI's scoped headers, downloads, and load-error hooks active. `configure` can also attach WebKit content rules. |
| WebView2 | `navigation_policy` and `allow_request` | `navigation_policy` filters main-frame (`NavigationStarting`), subframe (`FrameNavigationStarting`), redirect (`is_redirect`), and new-window (`NewWindowRequested`) requests. `allow_request` filters all-frame resource requests (blocking if `ICoreWebView2_22` is absent; WebSockets bypass it). |
| WebKitGTK | `navigation_policy` and `allow_request` | `navigation_policy` filters navigation (`decision_type == 0`, including redirects via `webkit_navigation_action_is_redirect`) and new-window (`is_new_window`) policy decisions alongside `allow_request` and `download`. |

App-internal asset URLs (`nanoui://localhost/...`) always bypass `navigation_policy`. Return `.cancel` to block navigation; closing the window inside `navigation_policy.decide` is safe on all backends.

For WKWebView, use `navigation_policy` (and `configure` content rules) rather than replacing `WKNavigationDelegate` directly so NanoUI's scoped headers, downloads, and error callbacks stay intact.

## Trusted typed IPC

`Call.page` and `Call.label` identify the NanoUI page instance, while `Call.url`
and `Call.origin()` carry the sending document's URL/origin on backends that
report frame URLs (see the table below). A subframe the backend cannot name
has no origin. Without an `ipc_policy`, a main-frame call with none reported
falls back to `Page.queue.current_url`. The app's own assets are on
`nanoui://localhost`, and on `https://nanoui.local` in WebView2. Gate
sensitive methods using both `call.label` and `call.origin()`:

```zig
const AuthService = struct {
    trusted_origin: []const u8,

    pub fn getToken(self: *AuthService, call: *nanoui.Call) ![]const u8 {
        if (!std.mem.eql(u8, call.label, "auth-host") or
            !std.mem.eql(u8, call.origin(), self.trusted_origin))
        {
            return error.UnauthorizedOrigin;
        }
        return "session-ok";
    }
};
```

A page that loads remote or mixed content can refuse callers before any
service sees them, instead of checking in every method, with
`PageOptions.ipc_policy`:

```zig
.content = .{ .page = .{
    .url = "/",
    .assets = &assets,
    .ipc_policy = .{ .origins = &.{ "nanoui://localhost", "https://app.example.com" }, .main_frame_only = true },
} },
```

A refused call never reaches the service. The main frame gets the usual error
reply (`"Auth.getToken: CallerNotAllowed"`). A refused subframe gets no reply
and cannot act on the window either (close, title, drag, page bar).

- `origins` are compared with `call.origin()` by scheme, host without regard
  to case, and port, `https://a.com` being `https://a.com:443`. The entry
  `nanoui://localhost` is the app's own assets on every platform, WebView2
  included. Empty `origins` allows any origin.
- Only `nanoui://`, `http://` and `https://` origins can match. `blob:`,
  `data:`, `file:` and `about:` documents, opaque origins, and origins the
  webview does not report match nothing, and neither does an entry without one
  of those schemes (`app.example.com`, `*`).
- `main_frame_only` refuses every subframe's own posts. A subframe of the
  **same origin** as the page can still call through the parent
  (`parent.nanoui.call(…)`), which is then the main frame's call: no policy
  can tell them apart. Give untrusted frames another origin, or
  `<iframe sandbox>` without `allow-same-origin`.
- A frame sandboxed at a listed URL still has that URL's origin here on
  WKWebView and WebView2, which report its URL. `main_frame_only` refuses it.
- Replies are delivered to the main frame, so under a policy a subframe that
  may call gets none.
- The main frame's window messages are not covered, whatever its origin: the
  page bar has to work in every document the window shows.

Without a policy every call that arrives is served, as before. WebKit delivers
subframes' posts; NanoUI listens to WebView2's only when a policy is set.

| Backend | Origin | Frame |
| --- | --- | --- |
| WKWebView (macOS, iOS) | `frameInfo.request.URL`, or `securityOrigin` when the request has no URL | `frameInfo.isMainFrame` |
| WebView2 | the message's `Source` | The core view's `WebMessageReceived` is the main frame. With a policy, an iframe's `chrome.webview.postMessage` is `ICoreWebView2Frame2.WebMessageReceived` (`is_main_frame` false); frames nested deeper are not heard. |
| WebKitGTK | the main frame's own `window.origin`, taken before the page's scripts run; the view's URI gives the path only when its origin is the same, since a pending navigation changes it early. A subframe has none, so `origins` refuses every subframe. | `script-message-received` names no frame. A script in the top frame puts a secret token in front of what it posts; a message without it is a subframe's. |
