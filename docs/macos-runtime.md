# macOS runtime startup

The precompiled macOS runtime supplies the default NanoUI panic and debug
signal handling. An app that owns its own crash capture can pass
`.runtime_segfault_handler = false` to `App.create`. This preserves existing
signal handlers during creation. Zig's process startup options still
control any handler installed before `main`.

`nanoui.Init` is Zig's minimal process input on macOS. Apps that forward
`nanoui.std_options_debug_threaded_io` get no standard debug I/O on that
host. Use an app-owned `std.Options.logFn` or debug I/O if the app needs
standard-library logging.
