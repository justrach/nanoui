//! The last appearance queued for the current Android window.
const testing = @import("std").testing;

pub const Appearance = struct {
    light_background: ?bool = null,

    pub fn needsUpdate(self: Appearance, light_background: bool) bool {
        return self.light_background != light_background;
    }

    pub fn queued(self: *Appearance, light_background: bool) void {
        self.light_background = light_background;
    }

    pub fn reset(self: *Appearance) void {
        self.light_background = null;
    }
};

test "Android bars retry a missed request and reapply the same theme to a new window" {
    var appearance: Appearance = .{};
    try testing.expect(appearance.needsUpdate(true));
    // The activity rejected the job, so the next presentation retries it.
    try testing.expect(appearance.needsUpdate(true));
    appearance.queued(true);
    try testing.expect(!appearance.needsUpdate(true));
    try testing.expect(appearance.needsUpdate(false));
    appearance.reset();
    try testing.expect(appearance.needsUpdate(true));
}
