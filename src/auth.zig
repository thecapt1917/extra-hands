const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");

pub fn authPath(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "auth.json" });
}

/// Constant-time string equality check to avoid timing side channels.
pub fn match(provided: []const u8, expected: []const u8) bool {
    if (provided.len == 0 or expected.len == 0) return false;
    if (provided.len != expected.len) return false;
    var diff: u8 = 0;
    for (provided, expected) |a, b| {
        diff |= a ^ b;
    }
    return diff == 0;
}

pub fn loadOwnerToken(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    const path = try authPath(allocator, io, env);
    defer allocator.free(path);
    const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, path, allocator, .limited(16 * 1024));
    defer allocator.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuthFile;
    const tok = parsed.value.object.get("ownerToken") orelse return error.InvalidAuthFile;
    if (tok != .string or tok.string.len == 0) return error.InvalidAuthFile;
    return allocator.dupe(u8, tok.string);
}

pub fn rotateOwnerToken(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    var bytes: [24]u8 = undefined;
    io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    const tok = try allocator.dupe(u8, &hex);
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    _ = Io.Dir.createDirPathStatus(Io.Dir.cwd(), io, dir, config.secretDirPermissions()) catch {};
    const path = try std.fs.path.join(allocator, &.{ dir, "auth.json" });
    defer allocator.free(path);
    const json = try std.fmt.allocPrint(allocator, "{{\"ownerToken\":\"{s}\"}}\n", .{tok});
    defer allocator.free(json);
    try config.writeSecretFile(allocator, io, path, json);
    return tok;
}

pub fn ensureOwnerToken(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !struct { token: []const u8, created: bool } {
    if (loadOwnerToken(allocator, io, env)) |tok| {
        return .{ .token = tok, .created = false };
    } else |_| {}

    var bytes: [24]u8 = undefined;
    io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    const tok = try allocator.dupe(u8, &hex);

    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    _ = Io.Dir.createDirPathStatus(Io.Dir.cwd(), io, dir, config.secretDirPermissions()) catch {};
    const path = try std.fs.path.join(allocator, &.{ dir, "auth.json" });
    defer allocator.free(path);

    const json = try std.fmt.allocPrint(allocator, "{{\"ownerToken\":\"{s}\"}}\n", .{tok});
    defer allocator.free(json);
    try config.writeSecretFile(allocator, io, path, json);
    return .{ .token = tok, .created = true };
}

test "constant-time match" {
    try std.testing.expect(match("abc123", "abc123"));
    try std.testing.expect(!match("abc123", "abc124"));
    try std.testing.expect(!match("abc", "abcd"));
    try std.testing.expect(!match("", ""));
}
