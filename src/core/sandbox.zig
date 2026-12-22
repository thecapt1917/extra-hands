const std = @import("std");
const builtin = @import("builtin");

pub const Mode = enum {
    none,

    pub fn str(self: Mode) []const u8 {
        return switch (self) {
            .none => "none",
        };
    }
};

/// Returns the active sandbox mode for this host.
/// OS sandboxing is not wired yet, so `none` is returned and the static guard applies.
pub fn detect(_: bool) Mode {
    return .none;
}
