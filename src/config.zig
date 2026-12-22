const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const default_port: u16 = 7676;
pub const default_hold_ms: u32 = 45_000;
pub const min_hold_ms: u32 = 500;
pub const max_hold_ms: u32 = 55_000;

pub const ConnectMode = enum {
    local,
    tailscale,
    cloudflare,
    public,

    pub fn parse(s: []const u8) ?ConnectMode {
        if (std.mem.eql(u8, s, "local")) return .local;
        if (std.mem.eql(u8, s, "tailscale")) return .tailscale;
        if (std.mem.eql(u8, s, "cloudflare")) return .cloudflare;
        if (std.mem.eql(u8, s, "public")) return .public;
        return null;
    }

    pub fn str(self: ConnectMode) []const u8 {
        return switch (self) {
            .local => "local",
            .tailscale => "tailscale",
            .cloudflare => "cloudflare",
            .public => "public",
        };
    }

    pub fn defaultListenHost(self: ConnectMode) []const u8 {
        return if (self == .public) "0.0.0.0" else "127.0.0.1";
    }
};

pub const Config = struct {
    connect: ConnectMode = .local,
    listen_port: u16 = default_port,
    listen_host: ?[]const u8 = null,
    public_base_url: ?[]const u8 = null,
    workspace: []const u8 = "",
    hold_ms: u32 = default_hold_ms,
    oauth_allowed_hosts: []const []const u8 = &.{},
    allow_outside_read: bool = false,

    pub fn effectiveListenHost(self: Config) []const u8 {
        if (self.listen_host) |h| {
            if (h.len > 0) return h;
        }
        return self.connect.defaultListenHost();
    }

    pub fn mcpUrl(self: Config, allocator: std.mem.Allocator) ![]const u8 {
        if (self.public_base_url) |base| {
            const trimmed = std.mem.trimEnd(u8, base, "/");
            if (trimmed.len > 0) {
                return std.fmt.allocPrint(allocator, "{s}/mcp", .{trimmed});
            }
        }
        return std.fmt.allocPrint(allocator, "http://{s}:{d}/mcp", .{
            self.effectiveListenHost(),
            self.listen_port,
        });
    }
};

/// Resolves an environment variable checking EXTRA_HANDS_*, GEMINI_HANDS_*, and optional fallback.
pub fn getEnvAny(env: *const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        if (env.get(name)) |val| {
            if (val.len > 0) return val;
        }
    }
    return null;
}

pub fn homeDir(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (getEnvAny(env, &.{ "HOME", "USERPROFILE" })) |h| {
        return allocator.dupe(u8, h);
    }
    if (env.get("HOMEDRIVE")) |drv| {
        if (env.get("HOMEPATH")) |p| {
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ drv, p });
        }
    }
    return allocator.dupe(u8, ".");
}

/// Returns ~/.extra-hands, honoring EXTRA_HANDS_HOME / GEMINI_HANDS_HOME / GEMINI_SPACE_HOME.
/// Never falls back to legacy ~/.gemini-hands so state files (oauth.json, owner.token, audit.jsonl)
/// never collide with or silently migrate away from extra-hands.
pub fn configDir(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    _ = io;
    if (getEnvAny(env, &.{ "EXTRA_HANDS_HOME", "GEMINI_HANDS_HOME", "GEMINI_SPACE_HOME" })) |override| {
        return allocator.dupe(u8, override);
    }
    const home = try homeDir(allocator, env);
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, ".extra-hands" });
}

/// Reads a `\n`-terminated line into `out`. Returns false at EOF with no further
/// bytes, true when a line (complete or final partial) was read.
pub fn readLine(reader: *Io.Reader, allocator: std.mem.Allocator, out: *std.ArrayList(u8), limit: usize) !bool {
    out.clearRetainingCapacity();
    while (out.items.len < limit) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return out.items.len > 0,
            else => return err,
        };
        if (b == '\n') return true;
        try out.append(allocator, b);
    }
    return error.LineTooLong;
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.statFile(Io.Dir.cwd(), io, path, .{}) catch return false;
    return true;
}

pub fn configPath(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("EXTRA_HANDS_ENV_FILE")) |custom_env| {
        if (custom_env.len > 0) return allocator.dupe(u8, custom_env);
    }
    const isolated = getEnvAny(env, &.{ "EXTRA_HANDS_HOME", "GEMINI_HANDS_HOME", "GEMINI_SPACE_HOME" }) != null;
    if (!isolated and fileExists(io, ".env")) {
        return allocator.dupe(u8, ".env");
    }
    const dir = try configDir(allocator, io, env);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, ".env" });
}

pub fn expandWorkspace(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "~")) {
        return homeDir(allocator, env);
    }
    if (std.mem.startsWith(u8, trimmed, "~/") or std.mem.startsWith(u8, trimmed, "~\\")) {
        const home = try homeDir(allocator, env);
        defer allocator.free(home);
        return std.fs.path.join(allocator, &.{ home, trimmed[2..] });
    }
    return allocator.dupe(u8, trimmed);
}

pub fn clampHoldMs(ms: u32) u32 {
    if (ms < min_hold_ms) return min_hold_ms;
    if (ms > max_hold_ms) return max_hold_ms;
    return ms;
}

pub fn defaults(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !Config {
    return .{
        .connect = .local,
        .listen_port = default_port,
        .listen_host = null,
        .public_base_url = null,
        .workspace = try homeDir(allocator, env),
        .hold_ms = default_hold_ms,
        .oauth_allowed_hosts = &.{},
    };
}

fn stripQuotes(val: []const u8) []const u8 {
    if (val.len >= 2) {
        if ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\'')) {
            return val[1 .. val.len - 1];
        }
    }
    return val;
}

pub fn applyEnvPair(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *Config, raw_key: []const u8, raw_val: []const u8) !void {
    const key = std.mem.trim(u8, raw_key, " \t\r\n");
    const val = stripQuotes(std.mem.trim(u8, raw_val, " \t\r\n"));

    if (std.mem.eql(u8, key, "EXTRA_HANDS_CONNECT")) {
        if (val.len == 0) return;
        const mode = ConnectMode.parse(val) orelse return error.InvalidConnect;
        cfg.connect = mode;
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_PORT")) {
        if (val.len == 0) return;
        const p = try std.fmt.parseInt(u16, val, 10);
        if (p == 0) return error.InvalidPort;
        cfg.listen_port = p;
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_LISTEN_HOST")) {
        cfg.listen_host = if (val.len == 0) null else try allocator.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_PUBLIC_URL")) {
        cfg.public_base_url = if (val.len == 0) null else try allocator.dupe(u8, std.mem.trimEnd(u8, val, "/"));
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_WORKSPACE")) {
        if (val.len > 0) {
            cfg.workspace = try expandWorkspace(allocator, env, val);
        }
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_HOLD_MS")) {
        if (val.len == 0) return;
        const ms = try std.fmt.parseInt(u32, val, 10);
        cfg.hold_ms = clampHoldMs(ms);
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_OAUTH_HOSTS")) {
        var hosts: std.ArrayList([]const u8) = .empty;
        if (val.len > 0) {
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |part| {
                const t = std.mem.trim(u8, part, " \t");
                if (t.len > 0) {
                    try hosts.append(allocator, try allocator.dupe(u8, t));
                }
            }
        }
        cfg.oauth_allowed_hosts = try hosts.toOwnedSlice(allocator);
    } else if (std.mem.eql(u8, key, "EXTRA_HANDS_ALLOW_OUTSIDE_READ")) {
        cfg.allow_outside_read = std.mem.eql(u8, val, "1") or
            std.ascii.eqlIgnoreCase(val, "true") or
            std.ascii.eqlIgnoreCase(val, "yes") or
            std.ascii.eqlIgnoreCase(val, "on");
    }
}

/// Parses `.env` content (comments, blank lines, optional `export `, quoted values, CRLF)
/// and overlays recognized keys onto `cfg`.
pub fn applyDotEnv(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *Config, data: []const u8) !void {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) {
            line = std.mem.trim(u8, line["export ".len..], " \t");
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        try applyEnvPair(allocator, env, cfg, line[0..eq], line[eq + 1 ..]);
    }
}

fn applyDotEnvFile(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, cfg: *Config, path: []const u8) !void {
    const data = Io.Dir.readFileAlloc(Io.Dir.cwd(), io, path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer allocator.free(data);
    try applyDotEnv(allocator, env, cfg, data);
}

fn applyProcessEnvOverrides(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *Config) !void {
    const EnvKey = struct { canonical: []const u8, names: []const []const u8 };
    const keys = [_]EnvKey{
        .{ .canonical = "EXTRA_HANDS_CONNECT", .names = &.{ "EXTRA_HANDS_CONNECT", "GEMINI_HANDS_CONNECT" } },
        .{ .canonical = "EXTRA_HANDS_PORT", .names = &.{ "EXTRA_HANDS_PORT", "GEMINI_HANDS_PORT" } },
        .{ .canonical = "EXTRA_HANDS_LISTEN_HOST", .names = &.{ "EXTRA_HANDS_LISTEN_HOST", "GEMINI_HANDS_LISTEN_HOST" } },
        .{ .canonical = "EXTRA_HANDS_PUBLIC_URL", .names = &.{ "EXTRA_HANDS_PUBLIC_URL", "GEMINI_HANDS_PUBLIC_URL", "PUBLIC_URL", "PUBLIC_BASE_URL" } },
        .{ .canonical = "EXTRA_HANDS_WORKSPACE", .names = &.{ "EXTRA_HANDS_WORKSPACE", "GEMINI_HANDS_WORKSPACE" } },
        .{ .canonical = "EXTRA_HANDS_HOLD_MS", .names = &.{ "EXTRA_HANDS_HOLD_MS", "GEMINI_HANDS_HOLD_MS" } },
        .{ .canonical = "EXTRA_HANDS_OAUTH_HOSTS", .names = &.{ "EXTRA_HANDS_OAUTH_HOSTS", "GEMINI_HANDS_OAUTH_HOSTS", "OAUTH_ALLOWED_HOSTS" } },
        .{ .canonical = "EXTRA_HANDS_ALLOW_OUTSIDE_READ", .names = &.{"EXTRA_HANDS_ALLOW_OUTSIDE_READ"} },
    };
    for (keys) |k| {
        if (getEnvAny(env, k.names)) |v| {
            try applyEnvPair(allocator, env, cfg, k.canonical, v);
        }
    }
}

pub fn load(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !Config {
    var cfg = try defaults(allocator, env);

    // 1. <configDir>/.env
    const dir = try configDir(allocator, io, env);
    defer allocator.free(dir);
    const home_env = try std.fs.path.join(allocator, &.{ dir, ".env" });
    defer allocator.free(home_env);
    try applyDotEnvFile(allocator, io, env, &cfg, home_env);

    // 2. Explicit env file or legacy project-local ./.env (only EXTRA_HANDS_* keys are recognized).
    const isolated = getEnvAny(env, &.{ "EXTRA_HANDS_HOME", "GEMINI_HANDS_HOME", "GEMINI_SPACE_HOME" }) != null;
    if (env.get("EXTRA_HANDS_ENV_FILE")) |custom_env| {
        if (custom_env.len > 0) try applyDotEnvFile(allocator, io, env, &cfg, custom_env);
    } else if (!isolated) {
        try applyDotEnvFile(allocator, io, env, &cfg, ".env");
    }

    // 3. Process environment variables always take highest precedence.
    try applyProcessEnvOverrides(allocator, env, &cfg);
    return cfg;
}

pub fn toEnvAlloc(allocator: std.mem.Allocator, cfg: Config) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const header = try std.fmt.allocPrint(
        allocator,
        "EXTRA_HANDS_CONNECT={s}\nEXTRA_HANDS_PORT={d}\nEXTRA_HANDS_LISTEN_HOST={s}\nEXTRA_HANDS_PUBLIC_URL={s}\nEXTRA_HANDS_WORKSPACE={s}\nEXTRA_HANDS_HOLD_MS={d}\nEXTRA_HANDS_OAUTH_HOSTS=",
        .{
            cfg.connect.str(),
            cfg.listen_port,
            cfg.listen_host orelse "",
            cfg.public_base_url orelse "",
            cfg.workspace,
            cfg.hold_ms,
        },
    );
    defer allocator.free(header);
    try out.appendSlice(allocator, header);
    for (cfg.oauth_allowed_hosts, 0..) |host, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, host);
    }
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

/// 0600 on POSIX hosts; no-op default attributes on Windows.
pub fn secretFilePermissions() Io.File.Permissions {
    return switch (builtin.os.tag) {
        .windows => .default_file,
        else => Io.File.Permissions.fromMode(0o600),
    };
}

/// 0700 on POSIX hosts; no-op default attributes on Windows.
pub fn secretDirPermissions() Io.File.Permissions {
    return switch (builtin.os.tag) {
        .windows => .default_dir,
        else => Io.File.Permissions.fromMode(0o700),
    };
}

/// Creates parent directories (best-effort 0700 on POSIX) and writes `data` to
/// `path` with mode 0600. Used for auth.json, oauth.json, http.json.
pub fn writeSecretFile(allocator: std.mem.Allocator, io: Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        _ = Io.Dir.createDirPathStatus(Io.Dir.cwd(), io, dir, secretDirPermissions()) catch {};
    }
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp);
    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{
        .sub_path = tmp,
        .data = data,
        .flags = .{ .permissions = secretFilePermissions() },
    });
    if (Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), path, io)) |_| {} else |_| {
        Io.Dir.deleteFile(Io.Dir.cwd(), io, path) catch {};
        try Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), path, io);
    }
    switch (builtin.os.tag) {
        .windows => {},
        else => Io.Dir.setFilePermissions(Io.Dir.cwd(), io, path, secretFilePermissions(), .{}) catch {},
    }
}

pub fn write(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, cfg: Config) ![]const u8 {
    const path = try configPath(allocator, io, env);
    if (std.fs.path.dirname(path)) |dir| {
        Io.Dir.createDirPath(Io.Dir.cwd(), io, dir) catch {};
    }
    const env_bytes = try toEnvAlloc(allocator, cfg);
    defer allocator.free(env_bytes);
    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = path, .data = env_bytes });
    return path;
}

pub fn applySetPair(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *Config, pair: []const u8) !void {
    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidKeyValue;
    const key = std.mem.trim(u8, pair[0..eq], " \t");
    const val = std.mem.trim(u8, pair[eq + 1 ..], " \t");
    if (std.mem.eql(u8, key, "connect")) {
        const mode = ConnectMode.parse(val) orelse return error.InvalidConnect;
        if (mode != cfg.connect) {
            cfg.public_base_url = null;
        }
        cfg.connect = mode;
    } else if (std.mem.eql(u8, key, "port")) {
        const p = try std.fmt.parseInt(u16, val, 10);
        if (p == 0) return error.InvalidPort;
        cfg.listen_port = p;
    } else if (std.mem.eql(u8, key, "workspace")) {
        cfg.workspace = try expandWorkspace(allocator, env, val);
    } else if (std.mem.eql(u8, key, "public-url")) {
        cfg.public_base_url = if (val.len == 0) null else try allocator.dupe(u8, std.mem.trimEnd(u8, val, "/"));
    } else if (std.mem.eql(u8, key, "listen-host")) {
        cfg.listen_host = if (val.len == 0) null else try allocator.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "hold-ms")) {
        const ms = try std.fmt.parseInt(u32, val, 10);
        cfg.hold_ms = clampHoldMs(ms);
    } else if (std.mem.eql(u8, key, "oauth-hosts")) {
        var hosts: std.ArrayList([]const u8) = .empty;
        if (val.len > 0) {
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |part| {
                const t = std.mem.trim(u8, part, " \t");
                if (t.len > 0) {
                    try hosts.append(allocator, try allocator.dupe(u8, t));
                }
            }
        }
        cfg.oauth_allowed_hosts = try hosts.toOwnedSlice(allocator);
    } else {
        return error.UnknownConfigKey;
    }
}

pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            else => {
                if (ch < 0x20) {
                    const esc = try std.fmt.allocPrint(allocator, "\\u{x:0>4}", .{ch});
                    defer allocator.free(esc);
                    try out.appendSlice(allocator, esc);
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

pub fn appendJsonValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |n| {
            const s = try std.fmt.allocPrint(allocator, "{d}", .{n});
            defer allocator.free(s);
            try out.appendSlice(allocator, s);
        },
        .float => |f| {
            const s = try std.fmt.allocPrint(allocator, "{d}", .{f});
            defer allocator.free(s);
            try out.appendSlice(allocator, s);
        },
        .number_string => |ns| try out.appendSlice(allocator, ns),
        .string => |s| try appendJsonString(allocator, out, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendJsonValue(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            try out.append(allocator, '{');
            var first = true;
            var it = obj.iterator();
            while (it.next()) |kv| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try appendJsonString(allocator, out, kv.key_ptr.*);
                try out.append(allocator, ':');
                try appendJsonValue(allocator, out, kv.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}

test "applyDotEnv parses comments, quotes, export, and CRLF" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = std.process.Environ.Map.init(a);
    var cfg = try defaults(a, &env);
    const dotenv =
        "# comment line\r\n" ++
        "EXTRA_HANDS_CONNECT=cloudflare\r\n" ++
        "export EXTRA_HANDS_PORT=\"9090\"\r\n" ++
        "EXTRA_HANDS_PUBLIC_URL='https://demo.example.com/'\r\n" ++
        "EXTRA_HANDS_WORKSPACE=D:\\DEV\\demo\r\n" ++
        "EXTRA_HANDS_HOLD_MS=999999\r\n" ++
        "EXTRA_HANDS_OAUTH_HOSTS=a.example.com, b.example.com\r\n" ++
        "PORT=1234\r\n" ++
        "WORKSPACE=C:\\elsewhere\r\n";
    try applyDotEnv(a, &env, &cfg, dotenv);
    try std.testing.expectEqual(ConnectMode.cloudflare, cfg.connect);
    try std.testing.expectEqual(@as(u16, 9090), cfg.listen_port);
    try std.testing.expectEqualStrings("https://demo.example.com", cfg.public_base_url.?);
    try std.testing.expectEqualStrings("D:\\DEV\\demo", cfg.workspace);
    try std.testing.expectEqual(@as(u32, max_hold_ms), cfg.hold_ms);
    try std.testing.expectEqual(@as(usize, 2), cfg.oauth_allowed_hosts.len);
    try std.testing.expectEqualStrings("a.example.com", cfg.oauth_allowed_hosts[0]);
    try std.testing.expectEqualStrings("b.example.com", cfg.oauth_allowed_hosts[1]);

    // Bare generic keys in .env are ignored; empty EXTRA_HANDS_PUBLIC_URL clears it.
    try applyDotEnv(a, &env, &cfg, "EXTRA_HANDS_PUBLIC_URL=\n");
    try std.testing.expect(cfg.public_base_url == null);
}

test "process env accepts legacy GEMINI_HANDS and PUBLIC_URL aliases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("GEMINI_HANDS_PORT", "7900");
    try env.put("PUBLIC_URL", "https://legacy.example.com/");
    var cfg = try defaults(a, &env);
    try applyProcessEnvOverrides(a, &env, &cfg);
    try std.testing.expectEqual(@as(u16, 7900), cfg.listen_port);
    try std.testing.expectEqualStrings("https://legacy.example.com", cfg.public_base_url.?);
}
