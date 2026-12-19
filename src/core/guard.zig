const std = @import("std");

const sensitive_markers = [_][]const u8{
    ".ssh",
    ".gnupg",
    ".aws",
    ".kube",
    ".docker",
    ".gemini",
    ".extra-hands",
    ".gemini-hands",
    ".config/gh",
    ".config\\gh",
    ".config/gcloud",
    ".config\\gcloud",
};

fn containsCI(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn hasCommandToken(haystack: []const u8, token: []const u8) bool {
    if (token.len > haystack.len) return false;
    var i: usize = 0;
    while (i + token.len <= haystack.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(haystack[i .. i + token.len], token)) continue;
        const left_ok = i == 0 or switch (haystack[i - 1]) {
            ' ', '\t', '\r', '\n', '&', '|', ';', '(', '"' => true,
            else => false,
        };
        const after = i + token.len;
        const right_ok = after == haystack.len or switch (haystack[after]) {
            ' ', '\t', '\r', '\n', '&', '|', ';', ')', '"', '/' => true,
            else => false,
        };
        if (left_ok and right_ok) return true;
    }
    return false;
}

/// Returns a human-readable refusal reason if `command` is destructive or touches
/// sensitive credential paths when `sandbox == "none"`. Returns null if allowed.
pub fn destructiveReason(command: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return null;

    // Sensitive credential directories referenced by command text.
    for (sensitive_markers) |m| {
        if (containsCI(trimmed, m)) {
            return "command references a sensitive credential directory";
        }
    }

    // Unix / cross-platform destructive patterns.
    if (containsCI(trimmed, "rm -rf ") or containsCI(trimmed, "rm -fr ") or containsCI(trimmed, "rm -rf /") or containsCI(trimmed, "rm -rf ~") or containsCI(trimmed, "rm -rf *")) {
        return "destructive recursive delete";
    }
    if (containsCI(trimmed, "chmod -R") and (containsCI(trimmed, " /") or containsCI(trimmed, " ~"))) {
        return "recursive chmod on root or home";
    }
    if (containsCI(trimmed, "chown -R") and (containsCI(trimmed, " /") or containsCI(trimmed, " ~"))) {
        return "recursive chown on root or home";
    }
    if (containsCI(trimmed, "find ") and containsCI(trimmed, "-delete")) {
        return "find with -delete";
    }
    if (containsCI(trimmed, "mkfs") or containsCI(trimmed, "dd if=")) {
        return "low-level disk write command";
    }
    if (containsCI(trimmed, "shutdown") or containsCI(trimmed, "reboot")) {
        return "system power command";
    }
    if (containsCI(trimmed, "git reset --hard") or containsCI(trimmed, "git clean -f") or containsCI(trimmed, "git push --force") or containsCI(trimmed, "git push -f ")) {
        return "destructive git operation";
    }

    // Windows destructive patterns (applies to both absolute and relative paths).
    if (hasCommandToken(trimmed, "format") or hasCommandToken(trimmed, "diskpart")) {
        return "destructive Windows disk command";
    }
    if (containsCI(trimmed, "rd /s") or containsCI(trimmed, "rmdir /s")) {
        return "recursive Windows directory delete";
    }
    if (hasCommandToken(trimmed, "del") or hasCommandToken(trimmed, "erase")) {
        return "Windows file delete command";
    }
    return null;
}

pub fn check(command: []const u8, confirm: bool, yolo: bool, sandbox_active: bool) !void {
    if (yolo or sandbox_active) return;
    if (destructiveReason(command)) |_| {
        if (!confirm) return error.DestructiveCommandRequiresConfirmation;
    }
}

test "guard catches destructive and credential commands" {
    try std.testing.expect(destructiveReason("rm -rf /") != null);
    try std.testing.expect(destructiveReason("git reset --hard HEAD~1") != null);
    try std.testing.expect(destructiveReason("type C:\\Users\\me\\.ssh\\id_rsa") != null);
    try std.testing.expect(destructiveReason("rmdir /s /q C:\\Windows") != null);
    try std.testing.expect(destructiveReason("rmdir /s /q temp_dir") != null);
    try std.testing.expect(destructiveReason("del foo.txt") != null);
    try std.testing.expect(destructiveReason("del /q *.tmp") != null);
    try std.testing.expect(destructiveReason("rm -rf build") != null);
    try std.testing.expect(destructiveReason("python model.py") == null);
    try std.testing.expect(destructiveReason("zig build test") == null);
    try std.testing.expectError(error.DestructiveCommandRequiresConfirmation, check("git reset --hard", false, false, false));
    try check("git reset --hard", true, false, false);
    try check("git reset --hard", false, true, false);
}
