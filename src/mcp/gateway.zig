const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const version = @import("../version.zig");
const downstream_config = @import("downstream_config.zig");
const http_transport = @import("http_transport.zig");
const sse_transport = @import("sse_transport.zig");
const winjob = @import("../core/winjob.zig");
const builtin = @import("builtin");

const max_line_bytes: usize = 4 * 1024 * 1024;

pub const Namespaced = struct {
    server: []const u8,
    tool: []const u8,
};

pub const ToolMeta = struct {
    raw_name: []const u8,
    exposed_name: []const u8,
    tool_json: []const u8,

    fn deinit(self: *ToolMeta, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_name);
        allocator.free(self.exposed_name);
        allocator.free(self.tool_json);
    }
};

pub const StatusSnapshot = struct {
    name: []const u8,
    transport: []const u8, // "stdio" | "http" | "sse"
    state: []const u8, // "up" | "down" | "disabled"
    tool_count: usize,
};

pub const CallResult = struct {
    text: []const u8,
    is_error: bool,
};

const ClientState = enum {
    disabled,
    down,
    up,

    fn str(self: ClientState) []const u8 {
        return switch (self) {
            .disabled => "disabled",
            .down => "down",
            .up => "up",
        };
    }
};

const TimeoutCtx = struct {
    io: Io,
    child: *std.process.Child,
    timeout_ms: u32,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    killed: bool = false,

    fn lock(self: *TimeoutCtx) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *TimeoutCtx) void {
        self.locked.store(false, .release);
    }

    fn run(self: *TimeoutCtx) void {
        var elapsed: u32 = 0;
        while (elapsed < self.timeout_ms) {
            if (self.done.load(.acquire)) return;
            const step: u32 = @min(50, self.timeout_ms - elapsed);
            Io.sleep(self.io, Io.Duration.fromMilliseconds(step), .awake) catch return;
            elapsed += step;
        }
        if (self.done.load(.acquire)) return;
        self.lock();
        defer self.unlock();
        if (!self.done.load(.acquire) and !self.killed) {
            self.fired.store(true, .release);
            self.child.kill(self.io);
            self.killed = true;
        }
    }

    fn killIfNeeded(self: *TimeoutCtx) void {
        self.lock();
        defer self.unlock();
        if (!self.killed) {
            self.child.kill(self.io);
            self.killed = true;
        }
    }
};

const StdioChild = struct {
    child: std.process.Child,
    job: winjob.Job = null,
};

const TransportState = union(enum) {
    stdio: ?StdioChild,
    streamable_http: http_transport.StreamableHttpTransport,
    sse: sse_transport.SseTransport,
};

const Client = struct {
    allocator: std.mem.Allocator,
    io: Io,
    parent_env: *const std.process.Environ.Map,
    spec: downstream_config.ServerSpec,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    transport: TransportState = .{ .stdio = null },
    next_id: u64 = 1,
    tools: std.ArrayList(ToolMeta) = .empty,
    state: ClientState = .down,
    tools_stale: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn lock(self: *Client) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Client) void {
        self.locked.store(false, .release);
    }

    fn clearTools(self: *Client) void {
        for (self.tools.items) |*t| t.deinit(self.allocator);
        self.tools.clearRetainingCapacity();
    }

    fn disconnectLocked(self: *Client, already_killed: bool) void {
        switch (self.transport) {
            .stdio => |*child_opt| {
                if (child_opt.*) |*c| {
                    winjob.terminate(c.job);
                    if (!already_killed) c.child.kill(self.io);
                    winjob.close(c.job);
                    child_opt.* = null;
                }
            },
            .streamable_http => |*ht| {
                ht.close();
            },
            .sse => |*st| {
                st.close();
            },
        }
        self.state = if (self.spec.enabled) .down else .disabled;
    }

    fn deinit(self: *Client) void {
        self.lock();
        self.disconnectLocked(false);
        self.clearTools();
        self.tools.deinit(self.allocator);
        self.unlock();
        self.spec.deinit(self.allocator);
    }

    fn nextReqId(self: *Client) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn writeJsonLine(self: *Client, sin: Io.File, line: []const u8) !void {
        var wbuf: [16 * 1024]u8 = undefined;
        var w: Io.File.Writer = .init(sin, self.io, &wbuf);
        try w.interface.writeAll(line);
        try w.interface.writeAll("\n");
        try w.interface.flush();
    }

    fn requestLocked(self: *Client, arena: std.mem.Allocator, expected_id: u64, payload: []const u8, is_initialize: bool) !std.json.Parsed(std.json.Value) {
        switch (self.transport) {
            .stdio => |*child_opt| {
                const c = &(child_opt.* orelse return error.DownstreamClosed);
                const sin = c.child.stdin orelse return error.DownstreamClosed;
                const sout = c.child.stdout orelse return error.DownstreamClosed;

                var tctx = TimeoutCtx{
                    .io = self.io,
                    .child = &c.child,
                    .timeout_ms = self.spec.timeout_ms,
                };
                const wt = std.Thread.spawn(.{}, TimeoutCtx.run, .{&tctx}) catch null;

                self.writeJsonLine(sin, payload) catch |err| {
                    tctx.done.store(true, .release);
                    if (wt) |t| t.join();
                    self.disconnectLocked(tctx.killed);
                    return if (tctx.fired.load(.acquire)) error.DownstreamTimeout else err;
                };

                var rbuf: [16 * 1024]u8 = undefined;
                var r: Io.File.Reader = .init(sout, self.io, &rbuf);
                var line_buf: std.ArrayList(u8) = .empty;
                defer line_buf.deinit(arena);

                while (true) {
                    line_buf.clearRetainingCapacity();
                    const got = readLine(&r.interface, arena, &line_buf, max_line_bytes) catch {
                        tctx.done.store(true, .release);
                        if (wt) |t| t.join();
                        self.disconnectLocked(tctx.killed);
                        return if (tctx.fired.load(.acquire)) error.DownstreamTimeout else error.DownstreamClosed;
                    };
                    const trimmed = std.mem.trim(u8, line_buf.items, " \t\r\n");
                    if (trimmed.len > 0) {
                        const parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch {
                            if (!got) break;
                            continue;
                        };
                        if (parsed.value == .object) {
                            if (parsed.value.object.get("method")) |mv| {
                                if (mv == .string and std.mem.eql(u8, mv.string, "notifications/tools/list_changed")) {
                                    self.tools_stale.store(true, .release);
                                }
                            }
                            if (parsed.value.object.get("id")) |idv| {
                                const match = switch (idv) {
                                    .integer => |n| n >= 0 and @as(u64, @intCast(n)) == expected_id,
                                    else => false,
                                };
                                if (match) {
                                    tctx.done.store(true, .release);
                                    if (wt) |t| t.join();
                                    return parsed;
                                }
                            }
                        }
                    }
                    if (!got) break;
                }

                tctx.done.store(true, .release);
                if (wt) |t| t.join();
                self.disconnectLocked(tctx.killed);
                return if (tctx.fired.load(.acquire)) error.DownstreamTimeout else error.DownstreamClosed;
            },
            .streamable_http => |*ht| {
                const r = ht.sendRequest(arena, expected_id, payload, self.spec.timeout_ms, is_initialize) catch |err| {
                    if (err == error.SessionExpired) {
                        self.state = if (self.spec.enabled) .down else .disabled;
                    }
                    return err;
                };
                if (ht.takeListChanged()) self.tools_stale.store(true, .release);
                return r;
            },
            .sse => |*st| {
                return st.sendRequest(arena, expected_id, payload, self.spec.timeout_ms, is_initialize) catch |err| {
                    if (err == error.SessionExpired) {
                        self.state = if (self.spec.enabled) .down else .disabled;
                    }
                    return err;
                };
            },
        }
    }

    fn sendInitializedNotificationLocked(self: *Client) void {
        const payload = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        switch (self.transport) {
            .stdio => |*child_opt| {
                if (child_opt.*) |*c| {
                    if (c.child.stdin) |sin| {
                        self.writeJsonLine(sin, payload) catch {};
                    }
                }
            },
            .streamable_http => |*ht| {
                ht.sendNotification(payload, self.spec.timeout_ms) catch {};
            },
            .sse => |*st| {
                st.sendNotification(payload, self.spec.timeout_ms) catch {};
            },
        }
    }

    fn ensureConnectedLocked(self: *Client) !void {
        if (!self.spec.enabled) return error.DownstreamDisabled;
        const already_up = switch (self.transport) {
            .stdio => |child_opt| child_opt != null and self.state == .up,
            .streamable_http => self.state == .up,
            .sse => self.state == .up,
        };
        if (already_up) return;
        self.disconnectLocked(false);

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        switch (self.spec.transport) {
            .stdio => {
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.append(arena, self.spec.command);
                for (self.spec.args) |a| try argv.append(arena, a);

                var env_map = try self.parent_env.clone(arena);
                for (self.spec.env) |e| {
                    try env_map.put(e.key, e.value);
                }

                const child = try std.process.spawn(self.io, .{
                    .argv = argv.items,
                    .environ_map = &env_map,
                    .stdin = .pipe,
                    .stdout = .pipe,
                    .stderr = .ignore,
                });
                const job = if (comptime builtin.os.tag == .windows) (if (child.id) |h| winjob.attach(&.{h}) else null) else null;
                self.transport = .{ .stdio = .{ .child = child, .job = job } };
            },
            .streamable_http => {
                self.transport = .{ .streamable_http = try http_transport.StreamableHttpTransport.init(self.allocator, self.io, &self.spec) };
            },
            .sse => {
                self.transport = .{ .sse = try sse_transport.SseTransport.init(self.allocator, self.io, &self.spec) };
            },
        }
        self.next_id = 1;

        // 1. initialize
        const init_id = self.nextReqId();
        var init_buf: std.ArrayList(u8) = .empty;
        try init_buf.appendSlice(arena, try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}}}}}}",
            .{ init_id, version.app_name, version.version },
        ));
        _ = try self.requestLocked(arena, init_id, init_buf.items, true);

        // 2. notifications/initialized
        self.sendInitializedNotificationLocked();

        // 3. tools/list
        try self.refreshToolsLocked(arena);
        self.state = .up;
    }

    fn refreshToolsLocked(self: *Client, arena: std.mem.Allocator) !void {
        const list_id = self.nextReqId();
        const list_req = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{}}}}", .{list_id});
        const list_resp = try self.requestLocked(arena, list_id, list_req, false);

        self.clearTools();
        if (list_resp.value == .object) {
            if (list_resp.value.object.get("result")) |rv| {
                if (rv == .object) {
                    if (rv.object.get("tools")) |tv| {
                        if (tv == .array) {
                            for (tv.array.items) |tool_v| {
                                if (tool_v != .object) continue;
                                const name_v = tool_v.object.get("name") orelse continue;
                                if (name_v != .string or name_v.string.len == 0) continue;
                                if (!downstream_config.toolAllowed(&self.spec, name_v.string)) continue;
                                const exposed = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ self.spec.name, name_v.string });
                                errdefer self.allocator.free(exposed);
                                const raw_name = try self.allocator.dupe(u8, name_v.string);
                                errdefer self.allocator.free(raw_name);
                                const rewritten = try rewriteToolJson(self.allocator, tool_v.object, exposed);
                                errdefer self.allocator.free(rewritten);
                                try self.tools.append(self.allocator, .{
                                    .raw_name = raw_name,
                                    .exposed_name = exposed,
                                    .tool_json = rewritten,
                                });
                            }
                        }
                    }
                }
            }
        }
    }

    fn refreshIfStaleLocked(self: *Client) void {
        if (self.state != .up) return;
        if (!self.tools_stale.swap(false, .acq_rel)) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        self.refreshToolsLocked(arena_state.allocator()) catch {};
    }
};

pub const Gateway = struct {
    allocator: std.mem.Allocator,
    clients: []Client,
    tools_revision: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator, io: Io, parent_env: *const std.process.Environ.Map, cfg: downstream_config.Config) !Gateway {
        const clients = try allocator.alloc(Client, cfg.servers.len);
        for (cfg.servers, 0..) |spec, i| {
            const initial_transport: TransportState = switch (spec.transport) {
                .stdio => .{ .stdio = null },
                .streamable_http => .{ .streamable_http = try http_transport.StreamableHttpTransport.init(allocator, io, &spec) },
                .sse => .{ .sse = try sse_transport.SseTransport.init(allocator, io, &spec) },
            };
            clients[i] = .{
                .allocator = allocator,
                .io = io,
                .parent_env = parent_env,
                .spec = spec,
                .transport = initial_transport,
                .state = if (spec.enabled) .down else .disabled,
            };
        }
        // Ownership of ServerSpec slices moved into clients; free only the outer slice.
        if (cfg.servers.len > 0) allocator.free(cfg.servers);
        return .{
            .allocator = allocator,
            .clients = clients,
        };
    }

    pub fn deinit(self: *Gateway) void {
        for (self.clients) |*c| c.deinit();
        if (self.clients.len > 0) self.allocator.free(self.clients);
        self.clients = &.{};
    }

    pub fn count(self: *const Gateway) usize {
        return self.clients.len;
    }

    pub fn revision(self: *const Gateway) u64 {
        return self.tools_revision.load(.acquire);
    }

    pub fn stateHash(self: *Gateway) u64 {
        var h = std.hash.Wyhash.init(0);
        for (self.clients) |*c| {
            c.lock();
            defer c.unlock();
            h.update(c.spec.name);
            h.update(c.state.str());
            h.update(std.mem.asBytes(&c.tools.items.len));
        }
        return h.final();
    }

    pub fn startAll(self: *Gateway) void {
        for (self.clients) |*c| {
            if (!c.spec.enabled) continue;
            c.lock();
            c.ensureConnectedLocked() catch |err| {
                std.debug.print("extra-hands mcp gateway: '{s}' connect failed: {s}\n", .{ c.spec.name, @errorName(err) });
            };
            c.unlock();
        }
    }

    pub fn splitNamespaced(full_name: []const u8) ?Namespaced {
        const idx = std.mem.indexOf(u8, full_name, "__") orelse return null;
        if (idx == 0 or idx + 2 >= full_name.len) return null;
        return .{
            .server = full_name[0..idx],
            .tool = full_name[idx + 2 ..],
        };
    }

    pub fn appendToolsJson(self: *Gateway, allocator: std.mem.Allocator, out: *std.ArrayList(u8), first: *bool) !void {
        for (self.clients) |*c| {
            if (!c.spec.enabled) continue;
            c.lock();
            defer c.unlock();
            if (c.tools_stale.load(.acquire)) {
                c.refreshIfStaleLocked();
                _ = self.tools_revision.fetchAdd(1, .acq_rel);
            }
            for (c.tools.items) |t| {
                if (!first.*) try out.append(allocator, ',');
                first.* = false;
                try out.appendSlice(allocator, t.tool_json);
            }
        }
    }

    pub fn callTool(
        self: *Gateway,
        allocator: std.mem.Allocator,
        server_name: []const u8,
        raw_tool: []const u8,
        args_val: ?std.json.Value,
    ) !CallResult {
        for (self.clients) |*c| {
            if (!std.mem.eql(u8, c.spec.name, server_name)) continue;
            if (!c.spec.enabled) return error.DownstreamDisabled;
            if (!downstream_config.toolAllowed(&c.spec, raw_tool)) return error.DownstreamToolDenied;

            c.lock();
            defer c.unlock();
            if (c.tools_stale.load(.acquire)) {
                c.refreshIfStaleLocked();
                _ = self.tools_revision.fetchAdd(1, .acq_rel);
            }

            var attempt: u8 = 0;
            while (attempt < 2) : (attempt += 1) {
                try c.ensureConnectedLocked();

                var arena_state = std.heap.ArenaAllocator.init(self.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();

                const req_id = c.nextReqId();
                var req_buf: std.ArrayList(u8) = .empty;
                const prefix = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":", .{req_id});
                try req_buf.appendSlice(arena, prefix);
                try config.appendJsonString(arena, &req_buf, raw_tool);
                try req_buf.appendSlice(arena, ",\"arguments\":");
                if (args_val) |av| {
                    try appendValueJson(arena, &req_buf, av);
                } else {
                    try req_buf.appendSlice(arena, "{}");
                }
                try req_buf.appendSlice(arena, "}}");

                const parsed = c.requestLocked(arena, req_id, req_buf.items, false) catch |err| {
                    if (err == error.SessionExpired and attempt == 0) {
                        continue;
                    }
                    return err;
                };
                return extractCallResult(allocator, parsed.value);
            }
            return error.SessionExpired;
        }
        return error.DownstreamServerNotFound;
    }

    pub fn statusSnapshots(self: *Gateway, allocator: std.mem.Allocator) ![]StatusSnapshot {
        const list = try allocator.alloc(StatusSnapshot, self.clients.len);
        for (self.clients, 0..) |*c, i| {
            c.lock();
            list[i] = .{
                .name = try allocator.dupe(u8, c.spec.name),
                .transport = c.spec.transport.label(),
                .state = c.state.str(),
                .tool_count = c.tools.items.len,
            };
            c.unlock();
        }
        return list;
    }
};

fn rewriteToolJson(allocator: std.mem.Allocator, obj: std.json.ObjectMap, exposed_name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"name\":");
    try config.appendJsonString(allocator, &out, exposed_name);
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "name")) continue;
        try out.append(allocator, ',');
        try config.appendJsonString(allocator, &out, kv.key_ptr.*);
        try out.append(allocator, ':');
        try appendValueJson(allocator, &out, kv.value_ptr.*);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn extractCallResult(allocator: std.mem.Allocator, val: std.json.Value) !CallResult {
    if (val != .object) return .{ .text = try allocator.dupe(u8, "Invalid downstream response"), .is_error = true };
    if (val.object.get("error")) |ev| {
        if (ev == .object) {
            if (ev.object.get("message")) |mv| {
                if (mv == .string) return .{ .text = try allocator.dupe(u8, mv.string), .is_error = true };
            }
        }
        var eb: std.ArrayList(u8) = .empty;
        errdefer eb.deinit(allocator);
        try appendValueJson(allocator, &eb, ev);
        return .{ .text = try eb.toOwnedSlice(allocator), .is_error = true };
    }
    const res_v = val.object.get("result") orelse return .{ .text = try allocator.dupe(u8, ""), .is_error = false };
    if (res_v != .object) {
        var rb: std.ArrayList(u8) = .empty;
        errdefer rb.deinit(allocator);
        try appendValueJson(allocator, &rb, res_v);
        return .{ .text = try rb.toOwnedSlice(allocator), .is_error = false };
    }
    const is_err = if (res_v.object.get("isError")) |ie| (ie == .bool and ie.bool) else false;
    if (res_v.object.get("content")) |cv| {
        if (cv == .array) {
            var txt: std.ArrayList(u8) = .empty;
            errdefer txt.deinit(allocator);
            var wrote_any = false;
            for (cv.array.items) |item| {
                if (item != .object) continue;
                const tv = item.object.get("type") orelse continue;
                if (tv == .string and std.mem.eql(u8, tv.string, "text")) {
                    if (item.object.get("text")) |body_v| {
                        if (body_v == .string) {
                            if (wrote_any) try txt.append(allocator, '\n');
                            try txt.appendSlice(allocator, body_v.string);
                            wrote_any = true;
                        }
                    }
                }
            }
            if (wrote_any) return .{ .text = try txt.toOwnedSlice(allocator), .is_error = is_err };
        }
    }
    var raw: std.ArrayList(u8) = .empty;
    errdefer raw.deinit(allocator);
    try appendValueJson(allocator, &raw, res_v);
    return .{ .text = try raw.toOwnedSlice(allocator), .is_error = is_err };
}

fn readLine(reader: *Io.Reader, allocator: std.mem.Allocator, out: *std.ArrayList(u8), limit: usize) !bool {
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

fn appendValueJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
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
        .string => |s| try config.appendJsonString(allocator, out, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try appendValueJson(allocator, out, item);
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
                try config.appendJsonString(allocator, out, kv.key_ptr.*);
                try out.append(allocator, ':');
                try appendValueJson(allocator, out, kv.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}

test "splitNamespaced handles valid and invalid tool names" {
    const a = Gateway.splitNamespaced("mock__echo").?;
    try std.testing.expectEqualStrings("mock", a.server);
    try std.testing.expectEqualStrings("echo", a.tool);

    const b = Gateway.splitNamespaced("mock__nested__op").?;
    try std.testing.expectEqualStrings("mock", b.server);
    try std.testing.expectEqualStrings("nested__op", b.tool);

    try std.testing.expect(Gateway.splitNamespaced("read_file") == null);
    try std.testing.expect(Gateway.splitNamespaced("__bad") == null);
    try std.testing.expect(Gateway.splitNamespaced("bad__") == null);
}

test "rewriteToolJson replaces name with namespaced name" {
    const a = std.testing.allocator;
    const p = try std.json.parseFromSlice(std.json.Value, a, "{\"name\":\"echo\",\"description\":\"hi\",\"inputSchema\":{\"type\":\"object\"}}", .{});
    defer p.deinit();
    const out = try rewriteToolJson(a, p.value.object, "mock__echo");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"name\":\"mock__echo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"description\":\"hi\"") != null);
}
