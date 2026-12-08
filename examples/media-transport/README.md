# Media transport example

Run `zig build run-media-transport` to try the controls. The view advances a
generated 12-second tone using the frame clock and displays its waveform,
position, duration, and volume setting. Use **Unload clip** to check the
unavailable state. The controls simulate transport state. Audio output and
video textures are future work.

Run `zig test examples/media-transport/transport.zig` to see the same
transport with a fake clock. The tests cover play, pause, seek, end of clip,
replay and a missing clip.
