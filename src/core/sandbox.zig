const std = @import("std");
const builtin = @import("builtin");

pub const Mode = enum {
    none,
    seatbelt,
    bwrap,

    pub fn str(self: Mode) []const u8 {
        return switch (self) {
            .none => "none",
            .seatbelt => "seatbelt",
            .bwrap => "bwrap",
        };
    }
};

/// Returns the active sandbox mode for this host.
/// On Windows, OS sandboxing is unavailable and `none` is returned so the static guard applies.
pub fn detect(force_disabled: bool) Mode {
    if (force_disabled) return .none;
    return switch (builtin.os.tag) {
        .windows => .none,
        .macos => .none, // Full Seatbelt probe wired in Unix sandbox follow-up
        .linux => .none, // Full bwrap probe wired in Unix sandbox follow-up
        else => .none,
    };
}
