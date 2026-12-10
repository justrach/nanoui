//! A terminal-only grid, keyboard decoder, and POSIX terminal session.
const frame = @import("tui/frame.zig");
const decoder = @import("tui/decoder.zig");
const terminal = @import("tui/terminal.zig");

pub const Style = frame.Style;
pub const Frame = frame.Frame;
pub const Key = decoder.Key;
pub const Decoder = decoder.Decoder;
pub const Terminal = terminal.Terminal;
pub const Ready = terminal.Ready;

test {
    _ = frame;
    _ = decoder;
    if (terminal.supported) _ = terminal;
}
