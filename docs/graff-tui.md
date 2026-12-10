# `graff-tui`

An experimental terminal workspace for the Graff ACP engine on macOS and
Linux. It has Chat, Review, and Session views and does not open a window.

## Build and preview

From the nanoui checkout, with Zig 0.17:

```sh
zig build graff-tui -Doptimize=ReleaseSafe
zig-out/bin/graff-tui --version       # graff-tui 0.1.0-rebuild.1
zig-out/bin/graff-tui --demo          # styled sample frame
zig-out/bin/graff-tui --demo --plain  # same frame without ANSI
```

Both demos use the live workspace renderer with deterministic sample data.
They print once and exit; neither needs a TTY, `graff`, or credentials.

For a live session, run `zig-out/bin/graff-tui --cwd .` in a terminal with
`graff` on `PATH`. The client starts `graff acp --safe` in the resolved workspace
directory and opens an ACP v1 session. To load an existing session, add
`--resume SESSION_ID`; the engine must advertise `session/load` support.
The client does not browse sessions or store its own history on disk.

## Work in the terminal

| Key or command | Action |
| --- | --- |
| Enter | Run a local slash command or send the draft. |
| Ctrl+J, Alt+Enter, or Shift+Enter where distinguishable | Insert a newline without sending. |
| Arrows, Home, End, Backspace, Delete | Edit the Chat draft. |
| Ctrl+W or Ctrl+Backspace | Delete the preceding word. |
| Ctrl+U or Super+Backspace (Cmd+Backspace on macOS) | Delete back to the start of the line. |
| Tab; F2–F4 or Alt+1–3 | Cycle or switch directly to Chat, Review, or Session. `/chat`, `/review`, and `/session` also work. |
| Page Up / Page Down | Scroll the active view. |
| Ctrl+P, F1, or `/help` | Show the command picker. |
| F5, Alt+4, or `/preview` | Preview the staged PNG in the terminal. |
| Ctrl+C | Cancel an active turn; quit when not in a turn or modal. |
| Ctrl+D | Quit with an empty composer and no staged PNG, outside a modal. |

Modified Backspace works when the terminal reports the modifier (for example,
with Kitty/CSI-u or xterm `modifyOtherKeys`); otherwise use Ctrl+W or Ctrl+U.
If a terminal intercepts other shortcuts, use Ctrl+J for newlines or the
corresponding slash command for navigation. Bracketed text paste is inserted as
a draft, not sent on its own.

Chat renders a Markdown subset in assistant replies: headings, ordered and
bulleted lists, bold spans, inline code, and fenced code blocks. It does not
interpret HTML, run code, or open links. Review shows tool activity; Session
shows workspace and connection state. The draft and visible history are bounded.

Permission requests are only actionable for the active prompt and session. The
picker starts without a selection: choose an option with the arrows or its
number (1–9), then press Enter to confirm, or press Esc to dismiss it. A number by
itself, plain Enter with no selection, or pasted text does not approve a request.
Read the option label before confirming, especially if the engine offers an
always-allow choice. `--safe` is an engine mode, not an OS sandbox; the installed
engine remains responsible for its actions and any remote requests. This client
does not implement ACP host filesystem or terminal tools.

## Attach a PNG

Enter `/attach path/to/tile.png` on its own line or on the last line of a draft.
Relative paths resolve against `--cwd`. This stages one PNG in memory without
sending. `/preview` shows an approximate thumbnail made of colored half-blocks,
with two vertical color samples per terminal cell. A successful new attachment
replaces the staged one; `/remove` clears it. If the engine advertises image
support, the prompt includes the original PNG bytes, not the thumbnail. The
client retains the draft and attachment if it cannot send.

PNG clipboard paste is optional. Ctrl+V can stage PNG data when the macOS
pasteboard offers it or when an available `wl-paste` (Wayland) or `xclip` (X11)
can read it on Linux. Plain clipboard text inserts into the draft; filenames in
clipboard text are not opened. Use `/attach` if clipboard PNG is unavailable.
Other image formats are not supported.

Staging accepts up to **5 MiB (5,242,880 bytes)** of encoded PNG data from a
file or the clipboard, before base64. Images can be up to 8192 pixels per side
and 16,777,216 pixels total. The separate 8 MiB ACP message limit includes
base64 and JSON framing.

## Test without an engine or clipboard

```sh
zig build test-tui
# Or run just the PTY integration against an already built binary:
python3 -I -B tools/test_graff_tui.py zig-out/bin/graff-tui
```

The native macOS/Linux integration uses Python's standard library. It runs the
actual binary in a temporary controlling PTY with a synthetic `graff` executable
as the only one on `PATH`. It checks the exact safe invocation, session setup and
absolute cwd, editing, local PNG staging and the sent image block, Markdown
streaming before turn completion, permission scoping and explicit confirmation,
idle cleanup, and terminal restoration. It uses no real engine, provider,
clipboard, or GUI. It does not verify interoperability with a live backend or
terminal-emulator-specific shortcuts.
