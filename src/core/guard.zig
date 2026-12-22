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

fn hasTokenLower(low: []const u8, token: []const u8) bool {
    if (token.len > low.len) return false;
    var i: usize = 0;
    while (i + token.len <= low.len) : (i += 1) {
        if (!std.mem.eql(u8, low[i .. i + token.len], token)) continue;
        const left_ok = i == 0 or switch (low[i - 1]) {
            ' ', '\t', '\r', '\n', '&', '|', ';', '(', '"' => true,
            else => false,
        };
        const after = i + token.len;
        const right_ok = after == low.len or switch (low[after]) {
            ' ', '\t', '\r', '\n', '&', '|', ';', ')', '"', '/' => true,
            else => false,
        };
        if (left_ok and right_ok) return true;
    }
    return false;
}

/// Returns a human-readable refusal reason if `command` is destructive or touches
/// sensitive credential paths when `sandbox == "none"`. Returns null if allowed.
/// Note: shell pattern matching cannot stop arbitrary scripts (e.g. Python/Node
/// calling os.remove); strict filesystem isolation requires an OS sandbox.
pub fn destructiveReason(command: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return null;

    var lower_buf: [2048]u8 = undefined;
    const low = if (trimmed.len <= lower_buf.len) blk: {
        for (trimmed, 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
        break :blk lower_buf[0..trimmed.len];
    } else return destructiveReasonSlow(trimmed);

    return destructiveReasonLower(low);
}

fn destructiveReasonSlow(trimmed: []const u8) ?[]const u8 {
    // Fallback for commands >2 KiB: check with case-insensitive substring matching.
    for (sensitive_markers) |m| {
        if (containsCI(trimmed, m)) return "command references a sensitive credential directory";
    }
    if (containsCI(trimmed, "rm -rf ") or containsCI(trimmed, "rm -fr ") or containsCI(trimmed, "rm -rf /") or containsCI(trimmed, "rm -rf ~") or containsCI(trimmed, "rm -rf *")) {
        return "destructive recursive delete";
    }
    if (containsCI(trimmed, "git reset --hard") or containsCI(trimmed, "git clean -f") or containsCI(trimmed, "git push --force") or containsCI(trimmed, "git push -f ")) {
        return "destructive git operation";
    }
    if (hasCommandToken(trimmed, "format") or hasCommandToken(trimmed, "diskpart")) {
        return "destructive Windows disk command";
    }
    if ((hasCommandToken(trimmed, "rd") or hasCommandToken(trimmed, "rmdir")) and containsCI(trimmed, "/s")) {
        return "recursive Windows directory delete";
    }
    if (hasCommandToken(trimmed, "del") or hasCommandToken(trimmed, "erase") or hasCommandToken(trimmed, "remove-item")) {
        return "Windows file delete command";
    }
    return null;
}

fn destructiveReasonLower(low: []const u8) ?[]const u8 {
    // Sensitive credential directories referenced by command text.
    for (sensitive_markers) |m| {
        if (std.mem.indexOf(u8, low, m) != null) {
            return "command references a sensitive credential directory";
        }
    }

    // Unix / cross-platform destructive patterns.
    if (std.mem.indexOf(u8, low, "rm -rf ") != null or
        std.mem.indexOf(u8, low, "rm -fr ") != null or
        std.mem.indexOf(u8, low, "rm -rf /") != null or
        std.mem.indexOf(u8, low, "rm -rf ~") != null or
        std.mem.indexOf(u8, low, "rm -rf *") != null)
    {
        return "destructive recursive delete";
    }
    if (std.mem.indexOf(u8, low, "chmod -r") != null and (std.mem.indexOf(u8, low, " /") != null or std.mem.indexOf(u8, low, " ~") != null)) {
        return "recursive chmod on root or home";
    }
    if (std.mem.indexOf(u8, low, "chown -r") != null and (std.mem.indexOf(u8, low, " /") != null or std.mem.indexOf(u8, low, " ~") != null)) {
        return "recursive chown on root or home";
    }
    if (std.mem.indexOf(u8, low, "find ") != null and std.mem.indexOf(u8, low, "-delete") != null) {
        return "find with -delete";
    }
    if (std.mem.indexOf(u8, low, "mkfs") != null or std.mem.indexOf(u8, low, "dd if=") != null) {
        return "low-level disk write command";
    }
    if (std.mem.indexOf(u8, low, "shutdown") != null or std.mem.indexOf(u8, low, "reboot") != null) {
        return "system power command";
    }
    if (std.mem.indexOf(u8, low, "git reset --hard") != null or
        std.mem.indexOf(u8, low, "git clean -f") != null or
        std.mem.indexOf(u8, low, "git push --force") != null or
        std.mem.indexOf(u8, low, "git push -f ") != null)
    {
        return "destructive git operation";
    }

    // Windows destructive patterns (applies to both absolute and relative paths, any flag order).
    if (hasTokenLower(low, "format") or hasTokenLower(low, "diskpart")) {
        return "destructive Windows disk command";
    }
    if ((hasTokenLower(low, "rd") or hasTokenLower(low, "rmdir")) and std.mem.indexOf(u8, low, "/s") != null) {
        return "recursive Windows directory delete";
    }
    if (hasTokenLower(low, "del") or hasTokenLower(low, "erase") or hasTokenLower(low, "remove-item")) {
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
    try std.testing.expect(destructiveReason("rmdir /q /s temp_dir") != null);
    try std.testing.expect(destructiveReason("rd /q /s temp_dir") != null);
    try std.testing.expect(destructiveReason("Remove-Item foo.txt") != null);
    try std.testing.expect(destructiveReason("del foo.txt") != null);
    try std.testing.expect(destructiveReason("del /q *.tmp") != null);
    try std.testing.expect(destructiveReason("rm -rf build") != null);
    try std.testing.expect(destructiveReason("python model.py") == null);
    try std.testing.expect(destructiveReason("zig build test") == null);
    try std.testing.expectError(error.DestructiveCommandRequiresConfirmation, check("git reset --hard", false, false, false));
    try check("git reset --hard", true, false, false);
    try check("git reset --hard", false, true, false);
}
