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
report frame URLs (WKWebView `frameInfo.request.URL`, WebView2 `Source`, falling
back to `Page.queue.current_url` when none is reported). Gate sensitive methods
using both `call.label` and `call.origin()`:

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
