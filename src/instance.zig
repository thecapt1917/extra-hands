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
    return @intCast(std.os.linux.getpid());
}

pub fn write(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, host: []const u8, port: u16, url: []const u8) !void {
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    Io.Dir.createDirPath(Io.Dir.cwd(), io, dir) catch {};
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
    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = p, .data = out.items });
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

pub fn stopRecorded(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !?Record {
    const rec = try read(allocator, io, env) orelse return null;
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
