//! What a text field takes (`Options`) and what it reports (`Result`).
const keymap = @import("keymap.zig");
const types = @import("types.zig");
const Caret = @import("textfield_lines.zig").Caret;

pub const Options = struct {
    /// Drawn in the empty field: an example or a hint ("Search…").
    placeholder: []const u8 = "",
    /// What a screen reader calls the field ("Email"); empty takes the
    /// placeholder.
    label: []const u8 = "",
    width: types.Length = .{ .px = 240 },
    size: f32 = 14,
    weight: types.Weight = .regular,
    mono: bool = false,
    /// Shows bullets instead of the text, and keeps it off the clipboard.
    password: bool = false,
    /// Underlines misspelled words while it has the keyboard, and tells
    /// screen readers of them (checked on macOS). Off: for names, code and
    /// command lines. The context menu offers guesses either way.
    spelling: bool = false,
    /// Text that would follow what is typed, drawn faintly after it, as a
    /// shell's autosuggestion: → (or End) at the end of the text takes it.
    suggestion: []const u8 = "",
    /// No box of its own (border, fill, focus ring): for a field inside a
    /// larger frame, as a chat composer.
    bare: bool = false,
    /// The editing keys: the system's, Emacs's or Vim's (keymap.zig).
    keys: keymap.Keymap = .system,
    /// The selection's fill (the accent at .28 when null) and the caret's
    /// color (the accent).
    selection_color: ?types.Color = null,
    caret_color: ?types.Color = null,
    /// The caret's shape; the default is a 1.5-point hairline.
    caret: Caret = .{},
    /// The typed text's color (the theme's text when null).
    color: ?types.Color = null,
    /// Gaining the focus selects all the text, as an address field.
    select_all_on_focus: bool = false,
    /// Wraps, and grows to `max_lines` before it scrolls; Shift-Return
    /// (or Option-Return) starts a new line, Return still submits.
    multiline: bool = false,
    max_lines: u16 = 8,
    /// Its lines' height in points (`TextStyle.line_height`); 0 is the font's.
    line_height: f32 = 0,
    /// The placeholder's color; the theme's muted text if null.
    placeholder_color: ?types.Color = null,
    /// What typed, pasted or composed-and-committed text keeps: each code
    /// point mapped (a full-width digit to ASCII) or dropped (null), before
    /// it reaches the text or the undo history. A key it drops entirely
    /// leaves the selection alone; a dropped composition is still taken
    /// out. A timecode field's digits, a number field's.
    filter: ?*const fn (cp: u21) ?u21 = null,
};

pub const Result = struct {
    changed: bool = false,
    /// Return was pressed.
    submitted: bool = false,
    focused: bool = false,
    /// The suggestion was taken into the text.
    accepted: bool = false,
    /// The caret's byte offset after this frame's edits.
    caret: usize = 0,
    /// Vim's normal mode is on, and visual mode in it (for a mode indicator).
    vim_normal: bool = false,
    vim_visual: bool = false,
    /// Vim's j and k in normal mode: -1 back through history, 1 forward.
    history: i8 = 0,
    /// The caret's line as drawn, of how many (one, unless multiline): an
    /// app's ↑ on the first or ↓ on the last goes to its history.
    line: usize = 0,
    lines: usize = 1,
};
