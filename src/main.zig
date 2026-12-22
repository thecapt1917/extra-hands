const std = @import("std");
const Io = std.Io;

const version = @import("version.zig");
const config = @import("config.zig");
const auth = @import("auth.zig");
const instance = @import("instance.zig");
const runtime_mod = @import("core/runtime.zig");
const shell_mod = @import("core/shell.zig");
const codemode_mod = @import("core/codemode.zig");
const downstream_config = @import("mcp/downstream_config.zig");
const gateway_mod = @import("mcp/gateway.zig");
const stdio_mod = @import("mcp/stdio.zig");
const oauth_mod = @import("http/oauth.zig");
const http_server = @import("http/server.zig");

comptime {
    _ = @import("config.zig");
    _ = @import("auth.zig");
    _ = @import("audit.zig");
    _ = @import("instance.zig");
    _ = @import("core/path.zig");
    _ = @import("core/files.zig");
    _ = @import("core/search.zig");
    _ = @import("core/outline.zig");
    _ = @import("core/guard.zig");
    _ = @import("core/sandbox.zig");
    _ = @import("core/shell.zig");
    _ = @import("core/codemode.zig");
    _ = @import("core/skills.zig");
    _ = @import("core/runtime.zig");
    _ = @import("tools/registry.zig");
    _ = @import("mcp/stdio.zig");
    _ = @import("mcp/downstream_config.zig");
    _ = @import("mcp/http_transport.zig");
    _ = @import("mcp/sse_transport.zig");
    _ = @import("mcp/gateway.zig");
    _ = @import("http/oauth.zig");
    _ = @import("http/web.zig");
    _ = @import("http/server.zig");
}

const help_text =
    \\extra-hands v
++ version.version ++
    \\ — local MCP server
    \\author: 
++ version.author ++ " (" ++ version.repo ++ ")" ++
    \\
    \\
    \\Usage:
    \\  extra-hands <command> [flags]
    \\
    \\Commands:
    \\  serve [flags]          Start HTTP MCP + OAuth + local /web dashboard
    \\  stdio [flags]          Run MCP server over stdio
    \\  init [flags]           Create default .env configuration
    \\  config [show|path|set] Inspect or update configuration
    \\  doctor | status        Inspect config, URL, and running server
    \\  url                    Print MCP URL
    \\  password               Print owner password
    \\  rotate-password        Rotate owner password and revoke OAuth tokens
    \\  revoke [flags]         Revoke tokens (--all | --client <id> | --token <tok>)
    \\  stop                   Stop running HTTP server
    \\  version                Print version
    \\  help                   Show this help
    \\
    \\Flags (serve / stdio / init):
    \\  --workspace <path>     Workspace root directory
    \\  --hold-ms <n>          Hold timeout in ms (500..55000)
    \\  --outside-read         Allow read tools outside workspace (sensitive paths stay blocked)
    \\  --port <n>             Listen port for serve/init (default: 7676)
    \\  --listen-host <host>   Listen host for serve (default: 127.0.0.1)
    \\  --public-url <url>     Public base URL for MCP/OAuth discovery (init)
    \\  --bearer-token <tok>   Static bearer token accepted alongside OAuth (serve)
    \\  --audit-log <path>     Audit JSONL file path (off/none to disable)
    \\  --no-audit-log         Disable audit logging
    \\  --no-sandbox           Force sandbox=none
    \\  --yolo                 Disable guards, approvals, and workspace boundaries (DESTRUCTIVE)
    \\
    \\Environment:
    \\  Configured via .env or process env (EXTRA_HANDS_*). Run `extra-hands config path`.
    \\
;

fn writeStdout(io: Io, text: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .init(.stdout(), io, &buf);
    try w.interface.writeAll(text);
    try w.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        std.debug.print("{s}", .{help_text});
        std.process.exit(2);
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "__extra-hands-code-worker")) {
        return @import("codemode/worker.zig").run(io);
    }
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-version")) {
        const line = try std.fmt.allocPrint(arena, "{s} {s}\n", .{ version.app_name, version.version });
        try writeStdout(io, line);
        return;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try writeStdout(io, help_text);
        return;
    }
    if (std.mem.eql(u8, cmd, "config")) {
        try runConfig(arena, io, env, args[2..]);
        return;
    }
    if (std.mem.eql(u8, cmd, "init")) {
        try runInit(arena, io, env, args[2..]);
        return;
    }
    if (std.mem.eql(u8, cmd, "url")) {
        const cfg = try config.load(arena, io, env);
        const u = try cfg.mcpUrl(arena);
        const line = try std.fmt.allocPrint(arena, "{s}\n", .{u});
        try writeStdout(io, line);
        return;
    }
    if (std.mem.eql(u8, cmd, "password")) {
        const res = try auth.ensureOwnerToken(arena, io, env);
        const line = try std.fmt.allocPrint(arena, "{s}\n", .{res.token});
        try writeStdout(io, line);
        return;
    }
    if (std.mem.eql(u8, cmd, "revoke")) {
        try runRevoke(arena, io, env, args[2..]);
        return;
    }
    if (std.mem.eql(u8, cmd, "rotate-password")) {
        const new_tok = try auth.rotateOwnerToken(arena, io, env);
        var provider = try loadOauthProvider(arena, io, env, "");
        defer provider.deinit();
        const removed = provider.revokeAllTokens();
        const msg = try std.fmt.allocPrint(arena, "New owner password: {s}\nRevoked {d} OAuth token(s). Restart a running server (extra-hands stop && extra-hands serve) to apply.\n", .{ new_tok, removed });
        try writeStdout(io, msg);
        return;
    }
    if (std.mem.eql(u8, cmd, "stop")) {
        if (try instance.stopRecorded(arena, io, env)) |rec| {
            const msg = try std.fmt.allocPrint(arena, "Stopped extra-hands (pid={d}, url={s})\n", .{ rec.pid, rec.url });
            try writeStdout(io, msg);
        } else {
            try writeStdout(io, "No running extra-hands server recorded.\n");
        }
        return;
    }
    if (std.mem.eql(u8, cmd, "doctor") or std.mem.eql(u8, cmd, "status")) {
        try runDoctor(arena, io, env);
        return;
    }
    if (std.mem.eql(u8, cmd, "stdio")) {
        try runStdio(arena, io, env, args[2..]);
        return;
    }
    if (std.mem.eql(u8, cmd, "serve")) {
        for (args[2..]) |a| {
            if (std.mem.eql(u8, a, "--stdio")) {
                try runStdio(arena, io, env, args[2..]);
                return;
            }
        }
        try runServe(arena, io, env, args[2..]);
        return;
    }

    std.debug.print("Unknown command: {s}\n\n{s}", .{ cmd, help_text });
    std.process.exit(2);
}

fn loadOauthProvider(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, owner_token: []const u8) !oauth_mod.Provider {
    const dir = try config.configDir(allocator, io, env);
    defer allocator.free(dir);
    const oauth_path = try std.fs.path.join(allocator, &.{ dir, "oauth.json" });
    defer allocator.free(oauth_path);
    return oauth_mod.Provider.init(allocator, io, owner_token, null, &.{}, oauth_path);
}

fn runRevoke(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    var mode_all = args.len == 0;
    var client_id: ?[]const u8 = null;
    var token: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--all")) {
            mode_all = true;
        } else if (std.mem.eql(u8, a, "--client") and i + 1 < args.len) {
            i += 1;
            client_id = args[i];
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < args.len) {
            i += 1;
            token = args[i];
        } else {
            std.debug.print("Usage: extra-hands revoke [--all | --client <client_id> | --token <token>]\n", .{});
            std.process.exit(2);
        }
    }
    var provider = try loadOauthProvider(allocator, io, env, "");
    defer provider.deinit();
    var removed: usize = 0;
    if (token) |t| {
        removed = if (provider.revokeToken(t)) 1 else 0;
    } else if (client_id) |cid| {
        removed = provider.revokeClientTokens(cid);
    } else if (mode_all) {
        removed = provider.revokeAllTokens();
    }
    const msg = try std.fmt.allocPrint(allocator, "Revoked {d} token(s).\n", .{removed});
    try writeStdout(io, msg);
}

fn runDoctor(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !void {
    const cfg = try config.load(allocator, io, env);
    const cfg_path = try config.configPath(allocator, io, env);
    const mcp_url = try cfg.mcpUrl(allocator);
    const live = try instance.findLive(allocator, io, env);
    const code = codemode_mod.Manager.init(allocator, io, env);

    const status_line = if (live) |rec|
        try std.fmt.allocPrint(allocator, "running (pid={d}, {s}:{d}, url={s})", .{ rec.pid, rec.host, rec.port, rec.url })
    else
        try allocator.dupe(u8, "stopped");

    const report = try std.fmt.allocPrint(
        allocator,
        "extra-hands v{s}\nauthor:     {s} ({s})\nconfig:     {s}\nworkspace:  {s}\npublic url: {s}\nmcp url:    {s}\noutside rd: {s}\ncodemode:   {}\nserver:     {s}\n",
        .{
            version.version,
            version.author,
            version.repo,
            cfg_path,
            cfg.workspace,
            cfg.public_base_url orelse "",
            mcp_url,
            if (cfg.allow_outside_read) "on" else "off",
            code.available(),
            status_line,
        },
    );
    try writeStdout(io, report);
}

fn runConfig(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "show")) {
        const cfg = try config.load(allocator, io, env);
        const text = try config.toEnvAlloc(allocator, cfg);
        try writeStdout(io, text);
        return;
    }
    if (std.mem.eql(u8, args[0], "path")) {
        const p = try config.configPath(allocator, io, env);
        const line = try std.fmt.allocPrint(allocator, "{s}\n", .{p});
        try writeStdout(io, line);
        return;
    }
    if (std.mem.eql(u8, args[0], "set")) {
        var cfg = try config.load(allocator, io, env);
        if (args.len < 2) {
            std.debug.print("Usage: extra-hands config set <key=value ...>\n", .{});
            std.process.exit(2);
        }
        for (args[1..]) |pair| {
            try config.applySetPair(allocator, env, &cfg, pair);
        }
        const path = try config.write(allocator, io, env, cfg);
        const msg = try std.fmt.allocPrint(allocator, "Updated {s}\n", .{path});
        try writeStdout(io, msg);
        return;
    }
    std.debug.print("Usage: extra-hands config [show|path|set <key=value ...>]\n", .{});
    std.process.exit(2);
}

fn runInit(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    var cfg = try config.defaults(allocator, env);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            cfg.listen_port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--workspace") and i + 1 < args.len) {
            i += 1;
            cfg.workspace = try config.expandWorkspace(allocator, env, args[i]);
        } else if (std.mem.eql(u8, a, "--public-url") and i + 1 < args.len) {
            i += 1;
            cfg.public_base_url = try allocator.dupe(u8, std.mem.trimEnd(u8, args[i], "/"));
        } else if (std.mem.eql(u8, a, "--hold-ms") and i + 1 < args.len) {
            i += 1;
            cfg.hold_ms = config.clampHoldMs(try std.fmt.parseInt(u32, args[i], 10));
        } else if (std.mem.eql(u8, a, "--outside-read")) {
            cfg.allow_outside_read = true;
        } else {
            std.debug.print("Unknown or incomplete flag: {s}\n", .{a});
            std.process.exit(2);
        }
    }
    const path = try config.write(allocator, io, env, cfg);
    const msg = try std.fmt.allocPrint(allocator, "Wrote {s}\n", .{path});
    try writeStdout(io, msg);
}

fn isTruthy(val: ?[]const u8) bool {
    const v = val orelse return false;
    return std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes");
}

fn resolveAuditPath(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, override: ?[]const u8, no_audit: bool) !?[]const u8 {
    if (no_audit) return null;
    if (override) |ao| {
        if (std.ascii.eqlIgnoreCase(ao, "off") or std.ascii.eqlIgnoreCase(ao, "none")) return null;
        return ao;
    }
    const dir = try config.configDir(allocator, io, env);
    return try std.fs.path.join(allocator, &.{ dir, "audit.jsonl" });
}

fn runStdio(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    var cfg = try config.load(allocator, io, env);
    var audit_override: ?[]const u8 = config.getEnvAny(env, &.{ "EXTRA_HANDS_AUDIT_LOG", "GEMINI_HANDS_AUDIT_LOG" });
    var no_audit = false;
    var no_sandbox = isTruthy(config.getEnvAny(env, &.{ "EXTRA_HANDS_NO_SANDBOX", "GEMINI_HANDS_NO_SANDBOX" }));
    var yolo = isTruthy(config.getEnvAny(env, &.{ "EXTRA_HANDS_YOLO", "GEMINI_HANDS_YOLO" }));

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--stdio")) {
            continue;
        } else if (std.mem.eql(u8, a, "--workspace") and i + 1 < args.len) {
            i += 1;
            cfg.workspace = try config.expandWorkspace(allocator, env, args[i]);
        } else if (std.mem.eql(u8, a, "--hold-ms") and i + 1 < args.len) {
            i += 1;
            cfg.hold_ms = config.clampHoldMs(try std.fmt.parseInt(u32, args[i], 10));
        } else if (std.mem.eql(u8, a, "--audit-log") and i + 1 < args.len) {
            i += 1;
            audit_override = args[i];
        } else if (std.mem.eql(u8, a, "--no-audit-log")) {
            no_audit = true;
        } else if (std.mem.eql(u8, a, "--no-sandbox")) {
            no_sandbox = true;
        } else if (std.mem.eql(u8, a, "--outside-read")) {
            cfg.allow_outside_read = true;
        } else if (std.mem.eql(u8, a, "--yolo")) {
            yolo = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}", .{help_text});
            return;
        } else {
            std.debug.print("Unknown stdio flag: {s}\n", .{a});
            std.process.exit(2);
        }
    }

    const audit_path = try resolveAuditPath(allocator, io, env, audit_override, no_audit);
    var rt = try runtime_mod.Runtime.init(allocator, io, env, cfg, audit_path, yolo, no_sandbox);
    defer rt.deinit();
    var tasks = shell_mod.TaskManager.init(allocator, io);
    defer tasks.deinit();
    var code = codemode_mod.Manager.init(allocator, io, env);
    defer code.deinit();
    const mcp_cfg = downstream_config.load(allocator, io, env) catch |err| blk: {
        std.debug.print("extra-hands mcp config error: {s}\n", .{@errorName(err)});
        break :blk downstream_config.Config.empty();
    };
    var gw = try gateway_mod.Gateway.init(allocator, io, env, mcp_cfg);
    defer gw.deinit();
    gw.startAll();

    if (rt.yolo) {
        std.debug.print("WARNING: YOLO mode is ON — destructive command guards, remote approvals, and workspace read/write boundaries are DISABLED. Use only in trusted environments.\n", .{});
    }
    std.debug.print(
        \\
        \\  extra-hands v{s}  (stdio)
        \\  author     : {s} ({s})
        \\  workspace  : {s}
        \\  sandbox    : {s}
        \\  codemode   : {}
        \\  ext mcp    : {d}
        \\  audit      : {s}
        \\  yolo       : {}
        \\  outside rd : {}
        \\
        \\
    , .{
        version.version,
        version.author,
        version.repo,
        rt.workspace,
        rt.sandbox_mode.str(),
        code.available(),
        gw.count(),
        audit_path orelse "off",
        rt.yolo,
        rt.allowOutsideRead(),
    });

    try stdio_mod.serve(allocator, io, &rt, .{ .tasks = &tasks, .code = &code, .gateway = &gw });
}

fn runServe(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    var cfg = try config.load(allocator, io, env);
    var audit_override: ?[]const u8 = config.getEnvAny(env, &.{ "EXTRA_HANDS_AUDIT_LOG", "GEMINI_HANDS_AUDIT_LOG" });
    var no_audit = false;
    var no_sandbox = isTruthy(config.getEnvAny(env, &.{ "EXTRA_HANDS_NO_SANDBOX", "GEMINI_HANDS_NO_SANDBOX" }));
    var yolo = isTruthy(config.getEnvAny(env, &.{ "EXTRA_HANDS_YOLO", "GEMINI_HANDS_YOLO" }));
    var bearer_token: ?[]const u8 = config.getEnvAny(env, &.{ "EXTRA_HANDS_BEARER_TOKEN", "GEMINI_HANDS_BEARER_TOKEN" });
    var port_override: ?u16 = null;
    var host_override: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--workspace") and i + 1 < args.len) {
            i += 1;
            cfg.workspace = try config.expandWorkspace(allocator, env, args[i]);
        } else if (std.mem.eql(u8, a, "--hold-ms") and i + 1 < args.len) {
            i += 1;
            cfg.hold_ms = config.clampHoldMs(try std.fmt.parseInt(u32, args[i], 10));
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port_override = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--listen-host") and i + 1 < args.len) {
            i += 1;
            host_override = args[i];
        } else if (std.mem.eql(u8, a, "--bearer-token") and i + 1 < args.len) {
            i += 1;
            bearer_token = args[i];
        } else if (std.mem.eql(u8, a, "--audit-log") and i + 1 < args.len) {
            i += 1;
            audit_override = args[i];
        } else if (std.mem.eql(u8, a, "--no-audit-log")) {
            no_audit = true;
        } else if (std.mem.eql(u8, a, "--no-sandbox")) {
            no_sandbox = true;
        } else if (std.mem.eql(u8, a, "--outside-read")) {
            cfg.allow_outside_read = true;
        } else if (std.mem.eql(u8, a, "--yolo")) {
            yolo = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}", .{help_text});
            return;
        } else {
            std.debug.print("Unknown serve flag: {s}\n", .{a});
            std.process.exit(2);
        }
    }

    const lock_file = try instance.tryAcquireLock(allocator, io, env);
    if (lock_file == null) {
        // Another serve holds the lock; wait briefly for it to publish http.json.
        var tries: usize = 0;
        while (tries < 20) : (tries += 1) {
            if (try instance.read(allocator, io, env)) |rec| {
                if (instance.isOurs(allocator, io, rec.pid)) {
                    const msg = try std.fmt.allocPrint(allocator, "extra-hands already running (pid={d}, url={s})\n", .{ rec.pid, rec.url });
                    try writeStdout(io, msg);
                    return;
                }
            }
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
        }
        try writeStdout(io, "extra-hands is already starting.\n");
        return;
    }
    var held_lock = lock_file.?;
    defer {
        held_lock.unlock(io);
        held_lock.close(io);
    }

    if (try instance.findLive(allocator, io, env)) |rec| {
        const msg = try std.fmt.allocPrint(allocator, "extra-hands already running (pid={d}, url={s})\n", .{ rec.pid, rec.url });
        try writeStdout(io, msg);
        return;
    }

    const serve_alloc = std.heap.smp_allocator;
    const audit_path = try resolveAuditPath(allocator, io, env, audit_override, no_audit);
    var rt = try runtime_mod.Runtime.init(serve_alloc, io, env, cfg, audit_path, yolo, no_sandbox);
    defer rt.deinit();
    var tasks = shell_mod.TaskManager.init(serve_alloc, io);
    defer tasks.deinit();
    var code = codemode_mod.Manager.init(serve_alloc, io, env);
    defer code.deinit();
    const mcp_cfg = downstream_config.load(serve_alloc, io, env) catch |err| blk: {
        std.debug.print("extra-hands mcp config error: {s}\n", .{@errorName(err)});
        break :blk downstream_config.Config.empty();
    };
    var gw = try gateway_mod.Gateway.init(serve_alloc, io, env, mcp_cfg);
    defer gw.deinit();
    gw.startAll();

    const tok = try auth.ensureOwnerToken(allocator, io, env);
    const dir = try config.configDir(allocator, io, env);
    const oauth_path = try std.fs.path.join(allocator, &.{ dir, "oauth.json" });
    var oauth = try oauth_mod.Provider.init(serve_alloc, io, tok.token, bearer_token, cfg.oauth_allowed_hosts, oauth_path);
    defer oauth.deinit();

    const listen_host = host_override orelse cfg.effectiveListenHost();
    const port = port_override orelse cfg.listen_port;

    if (rt.yolo) {
        std.debug.print("WARNING: YOLO mode is ON — destructive command guards, remote approvals, and workspace read/write boundaries are DISABLED. Use only in trusted environments.\n", .{});
    }
    try http_server.serve(allocator, io, &rt, .{ .tasks = &tasks, .code = &code, .gateway = &gw }, &oauth, listen_host, port);
}
