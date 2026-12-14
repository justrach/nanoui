//! Public API that apps currently reach around. Expected-missing until the
//! matching issue lands; `@hasDecl` becoming true without dropping the
//! allowance fails the test.
const ui = @import("ui.zig");
const kit = @import("../kit/kit.zig");
const picker = @import("../kit/picker.zig");
const expect_issue = @import("expect_issue.zig");

test "ui.decodeImage is public" {
    try expect_issue.missingDecl(ui, "decodeImage", 498);
}

test "ui.registerIcons is public" {
    try expect_issue.missingDecl(ui, "registerIcons", 504);
}

test "ui.measureText and ui.measureIcon are public" {
    try expect_issue.missingDecl(ui, "measureText", 527);
    try expect_issue.missingDecl(ui, "measureIcon", 527);
}

test "Context.focusedId, focusId and wasFocusable are public" {
    try expect_issue.missingDecl(ui.Context, "focusedId", 526);
    try expect_issue.missingDecl(ui.Context, "focusId", 526);
    try expect_issue.missingDecl(ui.Context, "wasFocusable", 526);
}

test "kit.picker ships a drawn view" {
    try expect_issue.missingDecl(picker, "View", 503);
    try expect_issue.missingDecl(kit, "pickerView", 503);
}
