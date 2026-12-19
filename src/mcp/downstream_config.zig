const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");

pub const default_timeout_ms: u32 = 30_000;
pub const min_timeout_ms: u32 = 1_000;
pub const max_timeout_ms: u32 = 120_000;

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const ServerSpec = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8,
    env: []const EnvEntry,
    enabled: bool = true,
    timeout_ms: u32 = default_timeout_ms,
    allow_tools: []const []const u8,
    deny_tools: []const []const u8,

    pub fn deinit(self: *ServerSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.command);
        for (self.args) |a| allocator.free(a);
        allocator.free(self.args);
        for (self.env) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        allocator.free(self.env);
        for (self.allow_tools) |t| allocator.free(t);
        allocator.free(self.allow_tools);
        for (self.deny_tools) |t| allocator.free(t);
        allocator.free(self.deny_tools);
    }
};

pub const Config = struct {
    servers: []ServerSpec,

    pub fn empty() Config {
        return .{ .servers = &.{} };
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        for (self.servers) |*s| s.deinit(allocator);
        if (self.servers.len > 0) allocator.free(self.servers);
        self.servers = &.{};
    }
};

pub fn isValidServerName(name: []const u8) bool {
    if (name.len == 0 or name.len > 48) return false;
    if (std.mem.indexOf(u8, name, "__") != null) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn clampTimeoutMs(raw: i64) u32 {
    if (raw < min_timeout_ms) return min_timeout_ms;
    if (raw > max_timeout_ms) return max_timeout_ms;
    return @intCast(raw);
}

pub fn toolAllowed(spec: *const ServerSpec, tool_name: []const u8) bool {
    for (spec.deny_tools) |d| {
        if (std.mem.eql(u8, d, tool_name)) return false;
    }
    if (spec.allow_tools.len == 0) return true;
    for (spec.allow_tools) |a| {
        if (std.mem.eql(u8, a, tool_name)) return true;
    }
    return false;
}

pub fn resolvePath(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    if (config.getEnvAny(env, &.{ "EXTRA_HANDS_MCP_CONFIG" })) |override| {
        if (override.len > 0) return allocator.dupe(u8, override);
    }
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "mcp.json" });
}

fn dupStringArray(allocator: std.mem.Allocator, v_opt: ?std.json.Value) ![]const []const u8 {
    const v = v_opt orelse return &.{};
    if (v != .array) return error.InvalidConfig;
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }
    for (v.array.items) |item| {
        if (item != .string) return error.InvalidConfig;
        try list.append(allocator, try allocator.dupe(u8, item.string));
    }
    return list.toOwnedSlice(allocator);
}

fn dupEnvArray(allocator: std.mem.Allocator, v_opt: ?std.json.Value) ![]const EnvEntry {
    const v = v_opt orelse return &.{};
    if (v != .object) return error.InvalidConfig;
    var list: std.ArrayList(EnvEntry) = .empty;
    errdefer {
        for (list.items) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        list.deinit(allocator);
    }
    var it = v.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) return error.InvalidConfig;
        try list.append(allocator, .{
            .key = try allocator.dupe(u8, kv.key_ptr.*),
            .value = try allocator.dupe(u8, kv.value_ptr.*.string),
        });
    }
    return list.toOwnedSlice(allocator);
}

pub fn parseJson(allocator: std.mem.Allocator, bytes: []const u8) !Config {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidConfig;
    const servers_val = parsed.value.object.get("servers") orelse return Config.empty();
    if (servers_val != .object) return error.InvalidConfig;

    var list: std.ArrayList(ServerSpec) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(allocator);
        list.deinit(allocator);
    }

    var it = servers_val.object.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (!isValidServerName(name)) return error.InvalidServerName;
        if (kv.value_ptr.* != .object) return error.InvalidConfig;
        const obj = kv.value_ptr.*.object;

        if (obj.get("transport")) |tv| {
            if (tv != .string) return error.InvalidConfig;
            if (!std.mem.eql(u8, tv.string, "stdio")) return error.UnsupportedTransport;
        }
        const cmd_v = obj.get("command") orelse return error.MissingCommand;
        if (cmd_v != .string or cmd_v.string.len == 0) return error.MissingCommand;

        const enabled: bool = if (obj.get("enabled")) |ev| (if (ev == .bool) ev.bool else return error.InvalidConfig) else true;
        const timeout_ms: u32 = if (obj.get("timeout_ms")) |tv| switch (tv) {
            .integer => |n| clampTimeoutMs(n),
            else => return error.InvalidConfig,
        } else default_timeout_ms;

        const spec_name = try allocator.dupe(u8, name);
        errdefer allocator.free(spec_name);
        const spec_cmd = try allocator.dupe(u8, cmd_v.string);
        errdefer allocator.free(spec_cmd);
        const args = try dupStringArray(allocator, obj.get("args"));
        errdefer {
            for (args) |a| allocator.free(a);
            if (args.len > 0) allocator.free(args);
        }
        const env = try dupEnvArray(allocator, obj.get("env"));
        errdefer {
            for (env) |e| {
                allocator.free(e.key);
                allocator.free(e.value);
            }
            if (env.len > 0) allocator.free(env);
        }
        const allow_tools = try dupStringArray(allocator, obj.get("allow_tools"));
        errdefer {
            for (allow_tools) |t| allocator.free(t);
            if (allow_tools.len > 0) allocator.free(allow_tools);
        }
        const deny_tools = try dupStringArray(allocator, obj.get("deny_tools"));
        errdefer {
            for (deny_tools) |t| allocator.free(t);
            if (deny_tools.len > 0) allocator.free(deny_tools);
        }

        try list.append(allocator, .{
            .name = spec_name,
            .command = spec_cmd,
            .args = args,
            .env = env,
            .enabled = enabled,
            .timeout_ms = timeout_ms,
            .allow_tools = allow_tools,
            .deny_tools = deny_tools,
        });
    }
    return .{ .servers = try list.toOwnedSlice(allocator) };
}

pub fn load(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !Config {
    const path = try resolvePath(allocator, io, env);
    defer allocator.free(path);
    const bytes = Io.Dir.readFileAlloc(Io.Dir.cwd(), io, path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return Config.empty(),
        else => return err,
    };
    defer allocator.free(bytes);
    return parseJson(allocator, bytes);
}

test "isValidServerName enforces safe identifiers" {
    try std.testing.expect(isValidServerName("mock"));
    try std.testing.expect(isValidServerName("my-srv_1"));
    try std.testing.expect(!isValidServerName(""));
    try std.testing.expect(!isValidServerName("a__b"));
    try std.testing.expect(!isValidServerName("a b"));
    try std.testing.expect(!isValidServerName("a/b"));
    try std.testing.expect(!isValidServerName("a.b"));
}

test "parseJson parses valid server config and rejects unsupported transport" {
    const a = std.testing.allocator;
    const raw =
        \\{"servers":{"mock":{"transport":"stdio","command":"python","args":["srv.py"],"env":{"FOO":"bar"},"enabled":true,"timeout_ms":500,"allow_tools":["echo","add"],"deny_tools":["add"]}}}
    ;
    var cfg = try parseJson(a, raw);
    defer cfg.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), cfg.servers.len);
    const s = &cfg.servers[0];
    try std.testing.expectEqualStrings("mock", s.name);
    try std.testing.expectEqualStrings("python", s.command);
    try std.testing.expectEqual(@as(u32, min_timeout_ms), s.timeout_ms);
    try std.testing.expect(toolAllowed(s, "echo"));
    try std.testing.expect(!toolAllowed(s, "add"));
    try std.testing.expect(!toolAllowed(s, "other"));

    try std.testing.expectError(error.UnsupportedTransport, parseJson(a, "{\"servers\":{\"x\":{\"transport\":\"http\",\"command\":\"a\"}}}"));
    try std.testing.expectError(error.InvalidServerName, parseJson(a, "{\"servers\":{\"a__b\":{\"command\":\"a\"}}}"));
}

test "load returns empty config when file missing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("EXTRA_HANDS_MCP_CONFIG", "nonexistent_mcp_config_xyz_12345.json");
    var cfg = try load(a, io, &env);
    defer cfg.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), cfg.servers.len);
}
