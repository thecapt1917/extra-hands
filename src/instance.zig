const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const config = @import("config.zig");

pub const Record = struct {
    pid: u32,
    host: []const u8,
    port: u16,
    url: []const u8,
};

pub fn path(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "http.json" });
}

fn currentPid() u32 {
    if (builtin.os.tag == .windows) {
        return std.os.windows.GetCurrentProcessId();
    }
    return @intCast(std.c.getpid());
}

pub fn lockPath(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "server.lock" });
}

/// Atomically acquires an exclusive single-instance lock. Returns the held file
/// (release with unlock+close) or null if another process holds it.
pub fn tryAcquireLock(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !?Io.File {
    const p = try lockPath(allocator, io, env);
    defer allocator.free(p);
    if (std.fs.path.dirname(p)) |dir| {
        _ = Io.Dir.createDirPathStatus(Io.Dir.cwd(), io, dir, config.secretDirPermissions()) catch {};
    }
    const file = Io.Dir.createFile(Io.Dir.cwd(), io, p, .{
        .read = true,
        .truncate = false,
        .permissions = config.secretFilePermissions(),
    }) catch return null;
    const locked = file.tryLock(io, .exclusive) catch {
        file.close(io);
        return error.LockFailed;
    };
    if (!locked) {
        file.close(io);
        return null;
    }
    return file;
}

pub fn write(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, host: []const u8, port: u16, url: []const u8) !void {
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    _ = Io.Dir.createDirPathStatus(Io.Dir.cwd(), io, dir, config.secretDirPermissions()) catch {};
    const p = try std.fs.path.join(allocator, &.{ dir, "http.json" });
    defer allocator.free(p);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const pid = currentPid();
    const head = try std.fmt.allocPrint(allocator, "{{\"pid\":{d},\"port\":{d},\"host\":", .{ pid, port });
    defer allocator.free(head);
    try out.appendSlice(allocator, head);
    try config.appendJsonString(allocator, &out, host);
    try out.appendSlice(allocator, ",\"url\":");
    try config.appendJsonString(allocator, &out, url);
    try out.appendSlice(allocator, "}\n");
    try config.writeSecretFile(allocator, io, p, out.items);
}

pub fn read(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !?Record {
    const p = try path(allocator, io, env);
    defer allocator.free(p);
    const raw = Io.Dir.readFileAlloc(Io.Dir.cwd(), io, p, allocator, .limited(8192)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const pid_v = obj.get("pid") orelse return null;
    const port_v = obj.get("port") orelse return null;
    const host_v = obj.get("host") orelse return null;
    const url_v = obj.get("url") orelse return null;
    if (pid_v != .integer or port_v != .integer or host_v != .string or url_v != .string) return null;
    return .{
        .pid = @intCast(pid_v.integer),
        .port = @intCast(port_v.integer),
        .host = try allocator.dupe(u8, host_v.string),
        .url = try allocator.dupe(u8, url_v.string),
    };
}

pub fn clear(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) void {
    const p = path(allocator, io, env) catch return;
    defer allocator.free(p);
    Io.Dir.deleteFile(Io.Dir.cwd(), io, p) catch {};
}

/// Reports whether `pid` is currently alive.
pub fn isAlive(allocator: std.mem.Allocator, io: Io, pid: u32) bool {
    if (pid == 0) return false;
    if (builtin.os.tag == .windows) {
        const filter = std.fmt.allocPrint(allocator, "PID eq {d}", .{pid}) catch return false;
        defer allocator.free(filter);
        const res = std.process.run(allocator, io, .{
            .argv = &.{ "tasklist", "/FI", filter, "/NH" },
        }) catch return false;
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        return containsAsciiToken(res.stdout, filter["PID eq ".len..]);
    }
    const null_signal: std.posix.SIG = @enumFromInt(0);
    std.posix.kill(@intCast(pid), null_signal) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

fn containsAsciiToken(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (!std.mem.eql(u8, haystack[i .. i + needle.len], needle)) continue;
        const left_ok = i == 0 or !std.ascii.isAlphanumeric(haystack[i - 1]);
        const right = i + needle.len;
        const right_ok = right == haystack.len or !std.ascii.isAlphanumeric(haystack[right]);
        if (left_ok and right_ok) return true;
    }
    return false;
}

fn containsCI(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn commandLineOf(allocator: std.mem.Allocator, io: Io, pid: u32) ?[]u8 {
    if (builtin.os.tag == .windows) {
        const filter = std.fmt.allocPrint(allocator, "PID eq {d}", .{pid}) catch return null;
        defer allocator.free(filter);
        const res = std.process.run(allocator, io, .{
            .argv = &.{ "tasklist", "/FI", filter, "/FO", "CSV", "/NH" },
        }) catch return null;
        defer allocator.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) {
            allocator.free(res.stdout);
            return null;
        }
        return res.stdout;
    }
    const pid_str = std.fmt.allocPrint(allocator, "{d}", .{pid}) catch return null;
    defer allocator.free(pid_str);
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "ps", "-p", pid_str, "-o", "command=" },
    }) catch return null;
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        allocator.free(res.stdout);
        return null;
    }
    return res.stdout;
}

/// Heuristic ownership check so `stop` never kills an unrelated recycled PID.
pub fn isOurs(allocator: std.mem.Allocator, io: Io, pid: u32) bool {
    if (!isAlive(allocator, io, pid)) return false;
    const cmd = commandLineOf(allocator, io, pid) orelse return false;
    defer allocator.free(cmd);
    if (containsCI(cmd, "cloudflared")) return false;
    const names = [_][]const u8{ "extra-hands", "extra_hands", "gemini-hands", "gemini_hands", "gemini-space", "gemini_space" };
    var found = false;
    for (names) |n| {
        if (containsCI(cmd, n)) {
            found = true;
            break;
        }
    }
    if (!found) return false;
    if (containsCI(cmd, " stdio") or containsCI(cmd, "/stdio")) return false;
    return true;
}

/// Returns the recorded live instance, clearing a stale `http.json` record when
/// the PID is no longer alive or no longer looks like an extra-hands server.
pub fn findLive(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !?Record {
    const rec = try read(allocator, io, env) orelse return null;
    if (isOurs(allocator, io, rec.pid)) return rec;
    clear(allocator, io, env);
    return null;
}

pub fn stopRecorded(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !?Record {
    const rec = try read(allocator, io, env) orelse return null;
    if (!isOurs(allocator, io, rec.pid)) {
        clear(allocator, io, env);
        return null;
    }
    if (builtin.os.tag == .windows) {
        const pid_str = try std.fmt.allocPrint(allocator, "{d}", .{rec.pid});
        defer allocator.free(pid_str);
        const res = std.process.run(allocator, io, .{
            .argv = &.{ "taskkill", "/PID", pid_str, "/T", "/F" },
        }) catch null;
        if (res) |r| {
            allocator.free(r.stdout);
            allocator.free(r.stderr);
        }
    } else {
        const pid_str = try std.fmt.allocPrint(allocator, "{d}", .{rec.pid});
        defer allocator.free(pid_str);
        const res = std.process.run(allocator, io, .{
            .argv = &.{ "kill", "-TERM", pid_str },
        }) catch null;
        if (res) |r| {
            allocator.free(r.stdout);
            allocator.free(r.stderr);
        }
    }
    clear(allocator, io, env);
    return rec;
}
