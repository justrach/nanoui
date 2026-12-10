# Physical display presentation probe

On a Mac with a ProMotion display, use one window on that display at the
same resolution, render scale, refresh-rate setting and power mode in
both builds. Compile the same instrumentation into the release and the
current branch so both traces have input timestamps.

```sh
NANOUI_FRAMES=/tmp/presentation-main.jsonl zig build run-presentation-probe -Doptimize=ReleaseFast
python3 tools/presentation-probe.py /tmp/presentation-main.jsonl
```

1. Focus the text field. Pause two seconds, press one key, then wait two
   seconds again. Collect at least 20 cold samples.
2. Type a steady line for five seconds. Scroll over the rows with a wheel
   or trackpad for five seconds.
3. Start the animation, let it run for five seconds, then stop it.
4. Resize the window for five seconds. Let the window settle before
   closing it so the log includes the final Metal callbacks.
5. Repeat with a separate trace for the release and compare the reported
   counts and percentiles. Note visible tearing or delays separately.

The latency samples measure event receipt on the AppKit thread through
Metal's reported presentation time. Animation and live-resize intervals
use adjacent presented frames in their respective modes. The tool reports
missing and zero presentation timestamps separately. These values alone
have several possible causes, including the compositor replacing a frame
or a drawable size changing during resize. Use a display capture when
verifying what was shown. Use offscreen snapshots only to verify the view.
