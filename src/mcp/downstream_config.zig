const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");

pub const default_timeout_ms: u32 = 30_000;
pub const min_timeout_ms: u32 = 1_000;
pub const max_timeout_ms: u32 = 120_000;

pub const Transport = enum {
    stdio,
    streamable_http,
    sse,

    pub fn label(self: Transport) []const u8 {
        return switch (self) {
            .stdio => "stdio",
            .streamable_http => "http",
            .sse => "sse",
        };
    }
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const ServerSpec = struct {
    name: []const u8,
    transport: Transport = .stdio,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const EnvEntry = &.{},
    url: ?[]const u8 = null,
    headers: []const Header = &.{},
    allow_insecure_http: bool = false,
    enabled: bool = true,
    timeout_ms: u32 = default_timeout_ms,
    allow_tools: []const []const u8,
    deny_tools: []const []const u8,

    pub fn deinit(self: *ServerSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.command.len > 0) allocator.free(self.command);
        for (self.args) |a| allocator.free(a);
        if (self.args.len > 0) allocator.free(self.args);
        for (self.env) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        if (self.env.len > 0) allocator.free(self.env);
        if (self.url) |u| allocator.free(u);
        for (self.headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        if (self.headers.len > 0) allocator.free(self.headers);
        for (self.allow_tools) |t| allocator.free(t);
        if (self.allow_tools.len > 0) allocator.free(self.allow_tools);
        for (self.deny_tools) |t| allocator.free(t);
        if (self.deny_tools.len > 0) allocator.free(self.deny_tools);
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
    const env_path = try config.configPath(allocator, io, env);
    defer allocator.free(env_path);
    const env_dir = std.fs.path.dirname(env_path) orelse ".";
    const env_sibling = try std.fs.path.join(allocator, &.{ env_dir, "mcp.json" });
    if (config.fileExists(io, env_sibling)) {
        return env_sibling;
    }
    allocator.free(env_sibling);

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

fn hasCrlf(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") != null;
}

fn isLoopbackHost(host: []const u8) bool {
    const trimmed = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']')
        host[1 .. host.len - 1]
    else
        host;
    return std.ascii.eqlIgnoreCase(trimmed, "localhost") or
        std.mem.eql(u8, trimmed, "127.0.0.1") or
        std.mem.eql(u8, trimmed, "::1");
}

fn validateRemoteUrl(raw_url: []const u8, allow_insecure_http: bool) !void {
    if (raw_url.len == 0 or hasCrlf(raw_url)) return error.InvalidUrl;
    const uri = std.Uri.parse(raw_url) catch return error.InvalidUrl;
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const is_http = std.ascii.eqlIgnoreCase(uri.scheme, "http");
    if (!is_https and !is_http) return error.InvalidUrl;
    const host_comp = uri.host orelse return error.InvalidUrl;
    const host = switch (host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (host.len == 0) return error.InvalidUrl;
    if (is_http and !isLoopbackHost(host) and !allow_insecure_http) {
        return error.InsecureHttpNotAllowed;
    }
}

fn expandEnvValue(allocator: std.mem.Allocator, raw: []const u8, env: ?*const std.process.Environ.Map) ![]const u8 {
    if (std.mem.indexOf(u8, raw, "${") == null) return allocator.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (i + 1 < raw.len and raw[i] == '$' and raw[i + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, raw, i + 2, '}') orelse return error.InvalidHeader;
            const var_name = raw[i + 2 .. close];
            if (var_name.len == 0) return error.InvalidHeader;
            const env_map = env orelse return error.MissingEnvVar;
            const val = env_map.get(var_name) orelse return error.MissingEnvVar;
            if (hasCrlf(val)) return error.InvalidHeader;
            try out.appendSlice(allocator, val);
            i = close + 1;
        } else {
            try out.append(allocator, raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn dupHeaders(allocator: std.mem.Allocator, v_opt: ?std.json.Value, env: ?*const std.process.Environ.Map) ![]const Header {
    const v = v_opt orelse return &.{};
    if (v != .object) return error.InvalidConfig;
    var list: std.ArrayList(Header) = .empty;
    errdefer {
        for (list.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        list.deinit(allocator);
    }
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (key.len == 0 or hasCrlf(key)) return error.InvalidHeader;
        if (kv.value_ptr.* != .string) return error.InvalidConfig;
        const raw_val = kv.value_ptr.*.string;
        if (hasCrlf(raw_val)) return error.InvalidHeader;
        const expanded = try expandEnvValue(allocator, raw_val, env);
        errdefer allocator.free(expanded);
        if (hasCrlf(expanded)) return error.InvalidHeader;
        try list.append(allocator, .{
            .name = try allocator.dupe(u8, key),
            .value = expanded,
        });
    }
    return list.toOwnedSlice(allocator);
}

pub fn parseJson(allocator: std.mem.Allocator, bytes: []const u8) !Config {
    return parseJsonWithEnv(allocator, bytes, null);
}

pub fn parseJsonWithEnv(allocator: std.mem.Allocator, bytes: []const u8, env_opt: ?*const std.process.Environ.Map) !Config {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidConfig;
    const servers_val = parsed.value.object.get("servers") orelse parsed.value.object.get("mcpServers") orelse return Config.empty();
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

        var transport: Transport = .stdio;
        if (obj.get("transport")) |tv| {
            if (tv != .string) return error.InvalidConfig;
            if (std.mem.eql(u8, tv.string, "stdio")) {
                transport = .stdio;
            } else if (std.mem.eql(u8, tv.string, "streamable-http")) {
                transport = .streamable_http;
            } else if (std.mem.eql(u8, tv.string, "sse")) {
                transport = .sse;
            } else {
                return error.UnsupportedTransport;
            }
        }

        const allow_insecure_http: bool = if (obj.get("allow_insecure_http")) |av|
            (if (av == .bool) av.bool else return error.InvalidConfig)
        else
            false;

        var spec_cmd: []const u8 = "";
        errdefer if (spec_cmd.len > 0) allocator.free(spec_cmd);
        var args: []const []const u8 = &.{};
        errdefer {
            for (args) |a| allocator.free(a);
            if (args.len > 0) allocator.free(args);
        }
        var env_entries: []const EnvEntry = &.{};
        errdefer {
            for (env_entries) |e| {
                allocator.free(e.key);
                allocator.free(e.value);
            }
            if (env_entries.len > 0) allocator.free(env_entries);
        }
        var spec_url: ?[]const u8 = null;
        errdefer if (spec_url) |u| allocator.free(u);
        var headers: []const Header = &.{};
        errdefer {
            for (headers) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
            if (headers.len > 0) allocator.free(headers);
        }

        const enabled: bool = if (obj.get("enabled")) |ev| (if (ev == .bool) ev.bool else return error.InvalidConfig) else true;

        switch (transport) {
            .stdio => {
                if (obj.get("url") != null) return error.InvalidConfig;
                const cmd_v = obj.get("command") orelse return error.MissingCommand;
                if (cmd_v != .string or cmd_v.string.len == 0) return error.MissingCommand;
                spec_cmd = try allocator.dupe(u8, cmd_v.string);
                args = try dupStringArray(allocator, obj.get("args"));
                env_entries = try dupEnvArray(allocator, obj.get("env"));
            },
            .streamable_http, .sse => {
                if (obj.get("command") != null or obj.get("args") != null) return error.InvalidConfig;
                const url_v = obj.get("url") orelse return error.InvalidUrl;
                if (url_v != .string or url_v.string.len == 0) return error.InvalidUrl;
                try validateRemoteUrl(url_v.string, allow_insecure_http);
                spec_url = try allocator.dupe(u8, url_v.string);
                headers = if (enabled) try dupHeaders(allocator, obj.get("headers"), env_opt) else &.{};
            },
        }

        const timeout_ms: u32 = if (obj.get("timeout_ms")) |tv| switch (tv) {
            .integer => |n| clampTimeoutMs(n),
            else => return error.InvalidConfig,
        } else default_timeout_ms;

        const spec_name = try allocator.dupe(u8, name);
        errdefer allocator.free(spec_name);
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
            .transport = transport,
            .command = spec_cmd,
            .args = args,
            .env = env_entries,
            .url = spec_url,
            .headers = headers,
            .allow_insecure_http = allow_insecure_http,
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
    return parseJsonWithEnv(allocator, bytes, env);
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

test "parseJsonWithEnv supports streamable-http and sse with validation" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("TEST_MCP_TOKEN", "secret-xyz");

    const raw_http =
        \\{"servers":{"remote":{"transport":"streamable-http","url":"https://mcp.example.com/mcp","headers":{"Authorization":"Bearer ${TEST_MCP_TOKEN}","X-Custom":"ok"},"timeout_ms":5000}}}
    ;
    var cfg = try parseJsonWithEnv(a, raw_http, &env);
    defer cfg.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), cfg.servers.len);
    const s = &cfg.servers[0];
    try std.testing.expectEqual(Transport.streamable_http, s.transport);
    try std.testing.expectEqualStrings("https://mcp.example.com/mcp", s.url.?);
    try std.testing.expectEqual(@as(usize, 2), s.headers.len);

    var found_auth = false;
    for (s.headers) |h| {
        if (std.mem.eql(u8, h.name, "Authorization")) {
            try std.testing.expectEqualStrings("Bearer secret-xyz", h.value);
            found_auth = true;
        }
    }
    try std.testing.expect(found_auth);

    // Loopback HTTP allowed without flag
    var cfg_loop = try parseJsonWithEnv(a, "{\"servers\":{\"local\":{\"transport\":\"streamable-http\",\"url\":\"http://127.0.0.1:9000/mcp\"}}}", &env);
    defer cfg_loop.deinit(a);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/mcp", cfg_loop.servers[0].url.?);

    // Non-loopback HTTP requires allow_insecure_http
    try std.testing.expectError(error.InsecureHttpNotAllowed, parseJsonWithEnv(a, "{\"servers\":{\"bad\":{\"transport\":\"streamable-http\",\"url\":\"http://example.com/mcp\"}}}", &env));
    var cfg_insec = try parseJsonWithEnv(a, "{\"servers\":{\"ok\":{\"transport\":\"streamable-http\",\"url\":\"http://example.com/mcp\",\"allow_insecure_http\":true}}}", &env);
    defer cfg_insec.deinit(a);
    try std.testing.expect(cfg_insec.servers[0].allow_insecure_http);

    // Missing env var rejected
    try std.testing.expectError(error.MissingEnvVar, parseJsonWithEnv(a, "{\"servers\":{\"m\":{\"transport\":\"streamable-http\",\"url\":\"https://mcp.example.com/mcp\",\"headers\":{\"Authorization\":\"Bearer ${NO_SUCH_VAR}\"}}}}", &env));

    // CRLF injection rejected
    try std.testing.expectError(error.InvalidHeader, parseJsonWithEnv(a, "{\"servers\":{\"c\":{\"transport\":\"streamable-http\",\"url\":\"https://mcp.example.com/mcp\",\"headers\":{\"X-Bad\":\"a\\r\\nb\"}}}}", &env));

    // Reject command on streamable-http and bad scheme
    try std.testing.expectError(error.InvalidConfig, parseJsonWithEnv(a, "{\"servers\":{\"c\":{\"transport\":\"streamable-http\",\"url\":\"https://mcp.example.com/mcp\",\"command\":\"python\"}}}", &env));
    try std.testing.expectError(error.InvalidUrl, parseJsonWithEnv(a, "{\"servers\":{\"c\":{\"transport\":\"sse\",\"url\":\"file:///tmp/x\"}}}", &env));

    // sse config accepted with https URL
    var cfg_sse = try parseJsonWithEnv(a, "{\"servers\":{\"s\":{\"transport\":\"sse\",\"url\":\"https://mcp.example.com/sse\"}}}", &env);
    defer cfg_sse.deinit(a);
    try std.testing.expectEqual(Transport.sse, cfg_sse.servers[0].transport);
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

test "parseJson accepts mcpServers fallback key" {
    const a = std.testing.allocator;
    const raw =
        \\{"mcpServers":{"demo":{"command":"python","args":["srv.py"]}}}
    ;
    var cfg = try parseJson(a, raw);
    defer cfg.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), cfg.servers.len);
    try std.testing.expectEqualStrings("demo", cfg.servers[0].name);
    try std.testing.expectEqualStrings("python", cfg.servers[0].command);
}

test "parseJsonWithEnv skips header env expansion for disabled server" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const raw =
        \\{"servers":{"active":{"transport":"stdio","command":"python","args":["srv.py"],"enabled":true},"disabled_remote":{"transport":"streamable-http","url":"https://mcp.example.com/mcp","headers":{"Authorization":"Bearer ${UNSET_DISABLED_TOKEN}"},"enabled":false}}}
    ;
    var cfg = try parseJsonWithEnv(a, raw, &env);
    defer cfg.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), cfg.servers.len);

    var saw_disabled = false;
    for (cfg.servers) |s| {
        if (std.mem.eql(u8, s.name, "disabled_remote")) {
            try std.testing.expect(!s.enabled);
            try std.testing.expectEqual(@as(usize, 0), s.headers.len);
            saw_disabled = true;
        }
    }
    try std.testing.expect(saw_disabled);
}

test "resolvePath prefers override, then .env sibling, then configDir fallback" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const home_dir = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home_dir);
    const proj_dir = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(proj_dir);
    try Io.Dir.createDirPath(Io.Dir.cwd(), io, home_dir);
    try Io.Dir.createDirPath(Io.Dir.cwd(), io, proj_dir);

    const env_file = try std.fs.path.join(a, &.{ proj_dir, ".env" });
    defer a.free(env_file);
    const proj_mcp = try std.fs.path.join(a, &.{ proj_dir, "mcp.json" });
    defer a.free(proj_mcp);
    const home_mcp = try std.fs.path.join(a, &.{ home_dir, "mcp.json" });
    defer a.free(home_mcp);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("EXTRA_HANDS_HOME", home_dir);
    try env.put("EXTRA_HANDS_ENV_FILE", env_file);

    // 1. No sibling mcp.json -> fallback to configDir/mcp.json.
    const fallback = try resolvePath(a, io, &env);
    defer a.free(fallback);
    try std.testing.expectEqualStrings(home_mcp, fallback);

    // 2. Sibling mcp.json next to .env -> preferred over configDir/mcp.json.
    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = proj_mcp, .data = "{}" });
    const sibling = try resolvePath(a, io, &env);
    defer a.free(sibling);
    try std.testing.expectEqualStrings(proj_mcp, sibling);

    // 3. Explicit EXTRA_HANDS_MCP_CONFIG -> highest precedence.
    try env.put("EXTRA_HANDS_MCP_CONFIG", "custom/override.json");
    const explicit = try resolvePath(a, io, &env);
    defer a.free(explicit);
    try std.testing.expectEqualStrings("custom/override.json", explicit);
}
