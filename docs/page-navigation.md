# Page navigation and request policy

Use `PageOptions.defer_initial_load` when the first URL depends on app state.
Once that state is ready, call `loadPageRequest` with the destination and any
headers for that load. The headers are scoped to that navigation and stripped on
a cross-origin redirect. Use `setPageUrl` for later loads that need no headers.

The webview backends expose different policy controls.

| Backend | Public controls | Scope |
| --- | --- | --- |
| WKWebView on macOS and iOS | `configure` can attach a `WKContentRuleList` to the content controller | Rules are evaluated by WebKit. NanoUI's own navigation delegate handles request header scope, downloads and load errors. |
| WebView2 | `allow_request` | Filters resource requests from all frames other than NanoUI assets. WebSocket connections bypass this callback. The page stays blank if the runtime lacks all-frame filtering support. |
| WebKitGTK | `allow_request` | Filters navigation, redirects and new windows. WebKitGTK does not expose subresource requests such as scripts, images and fetches to this callback. |

Use the configuration hook for WebKit content rules. Replacing the WebKit
navigation delegate also replaces handling for NanoUI's scoped headers,
downloads and load errors.

IPC routing and navigation policy serve different purposes. `Call.page` and
`Call.label` identify the NanoUI page instance shared by its frames. On
WKWebView, `Call.url` uses the sending frame's request URL when the engine
provides it. `Call.origin()` extracts the origin from that URL. If the
engine supplies no URL, NanoUI falls back to the last requested page URL, so
the field alone cannot guarantee native frame attribution on every backend.
