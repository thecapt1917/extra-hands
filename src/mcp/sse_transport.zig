const std = @import("std");
const Io = std.Io;
const downstream_config = @import("downstream_config.zig");

pub const max_response_bytes: usize = 8 * 1024 * 1024;
const max_pending: usize = 16;

const Pending = struct {
    id: u64,
    done: bool = false,
    body: []u8 = &.{},
    failed: bool = false,
};

/// Validates that `endpoint` (absolute or root-relative) has the same origin as `base_url`.
/// Returns the resolved absolute URL (owned by allocator) or null when cross-origin/invalid.
pub fn resolveSameOrigin(allocator: std.mem.Allocator, base_url: []const u8, endpoint: []const u8) !?[]u8 {
    if (endpoint.len == 0 or std.mem.indexOfAny(u8, endpoint, "\r\n") != null) return null;
    const base = std.Uri.parse(base_url) catch return null;
    const base_host_comp = base.host orelse return null;
    const base_host = switch (base_host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (std.mem.startsWith(u8, endpoint, "/")) {
        var url: std.ArrayList(u8) = .empty;
        try url.appendSlice(allocator, base.scheme);
        try url.appendSlice(allocator, "://");
        try url.appendSlice(allocator, base_host);
        if (base.port) |p| {
            try url.print(allocator, ":{d}", .{p});
        }
        try url.appendSlice(allocator, endpoint);
        return try url.toOwnedSlice(allocator);
    }
    const ep = std.Uri.parse(endpoint) catch return null;
    if (!std.ascii.eqlIgnoreCase(ep.scheme, base.scheme)) return null;
    const ep_host_comp = ep.host orelse return null;
    const ep_host = switch (ep_host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (!std.ascii.eqlIgnoreCase(ep_host, base_host)) return null;
    const ep_port = ep.port orelse defaultPort(ep.scheme);
    const base_port = base.port orelse defaultPort(base.scheme);
    if (ep_port != base_port) return null;
    return try allocator.dupe(u8, endpoint);
}

fn defaultPort(scheme: []const u8) u16 {
    return if (std.ascii.eqlIgnoreCase(scheme, "https")) 443 else 80;
}


pub const SseTransport = struct {
    allocator: std.mem.Allocator,
    io: Io,
    base_url: []const u8,
    headers: []const downstream_config.Header,
    mutex: std.Io.Mutex = .init,
    endpoint: ?[]u8 = null,
    endpoint_err: bool = false,
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pending: std.ArrayList(Pending) = .empty,
    list_changed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, io: Io, spec: *const downstream_config.ServerSpec) !SseTransport {
        const u = spec.url orelse return error.InvalidUrl;
        const url_copy = try allocator.dupe(u8, u);
        return .{
            .allocator = allocator,
            .io = io,
            .base_url = url_copy,
            .headers = spec.headers,
        };
    }

    fn lock(self: *SseTransport) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *SseTransport) void {
        self.mutex.unlock(self.io);
    }

    fn ensureStarted(self: *SseTransport) void {
        if (self.thread != null or self.closed.load(.acquire)) return;
        self.thread = std.Thread.spawn(.{}, readerThread, .{self}) catch null;
    }

    pub fn takeListChanged(self: *SseTransport) bool {
        return self.list_changed.swap(false, .acq_rel);
    }

    fn readerThread(self: *SseTransport) void {
        while (!self.closed.load(.acquire)) {
            self.readStreamOnce();
            if (self.closed.load(.acquire)) break;
            self.io.sleep(Io.Duration.fromMilliseconds(1_000), .awake) catch break;
        }
    }

    fn readStreamOnce(self: *SseTransport) void {
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        const uri = std.Uri.parse(self.base_url) catch return;

        var hdr_buf: std.ArrayList(std.http.Header) = .empty;
        defer hdr_buf.deinit(self.allocator);
        hdr_buf.append(self.allocator, .{ .name = "Accept", .value = "text/event-stream" }) catch return;
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "accept")) continue;
            hdr_buf.append(self.allocator, .{ .name = h.name, .value = h.value }) catch return;
        }
        var req = client.request(.GET, uri, .{ .extra_headers = hdr_buf.items }) catch return;
        defer req.deinit();
        req.sendBodiless() catch return;
        var redirect_buf: [4096]u8 = undefined;
        var resp = req.receiveHead(&redirect_buf) catch return;
        if (@intFromEnum(resp.head.status) < 200 or @intFromEnum(resp.head.status) >= 300) return;

        var transfer_buf: [16 * 1024]u8 = undefined;
        const reader = resp.reader(&transfer_buf);
        _ = &reader;

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.allocator);
        var data_buf: std.ArrayList(u8) = .empty;
        defer data_buf.deinit(self.allocator);
        var event_buf: std.ArrayList(u8) = .empty;
        defer event_buf.deinit(self.allocator);
        var event_name: []const u8 = "message";
        while (!self.closed.load(.acquire)) {
            const ch = reader.takeByte() catch break;
            if (ch != '\n') {
                line_buf.append(self.allocator, ch) catch break;
                continue;
            }
            var line = line_buf.items;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (line.len == 0) {
                if (data_buf.items.len > 0) self.handleEvent(event_name, data_buf.items);
                data_buf.clearRetainingCapacity();
                event_name = "message";
            } else if (line[0] == ':') {
                // comment
            } else if (std.mem.startsWith(u8, line, "event:")) {
                event_buf.clearRetainingCapacity();
                event_buf.appendSlice(self.allocator, std.mem.trim(u8, line[6..], " \t")) catch {};
                event_name = event_buf.items;
            } else if (std.mem.startsWith(u8, line, "data:")) {
                var v = line[5..];
                if (v.len > 0 and v[0] == ' ') v = v[1..];
                if (data_buf.items.len > 0) data_buf.append(self.allocator, '\n') catch {};
                data_buf.appendSlice(self.allocator, v) catch {};
            }
            line_buf.clearRetainingCapacity();
        }
    }

    fn handleEvent(self: *SseTransport, event_name: []const u8, data: []const u8) void {
        if (std.mem.eql(u8, event_name, "endpoint")) {
            const trimmed = std.mem.trim(u8, data, " \t\r\n");
            const resolved = resolveSameOrigin(self.allocator, self.base_url, trimmed) catch null;
            self.lock();
            if (self.endpoint) |old| self.allocator.free(old);
            if (resolved) |r| {
                self.endpoint = r;
                self.endpoint_err = false;
            } else {
                self.endpoint = null;
                self.endpoint_err = true;
            }
            self.unlock();
            return;
        }
        if (std.mem.eql(u8, event_name, "message")) {
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            if (parsed.value.object.get("method")) |mv| {
                if (mv == .string and std.mem.eql(u8, mv.string, "notifications/tools/list_changed")) {
                    self.list_changed.store(true, .release);
                }
            }
            if (parsed.value.object.get("id")) |idv| {
                if (idv != .integer or idv.integer < 0) return;
                const id: u64 = @intCast(idv.integer);
                self.lock();
                for (self.pending.items) |*p| {
                    if (p.id == id and !p.done) {
                        p.body = self.allocator.dupe(u8, data) catch &.{};
                        p.done = true;
                        break;
                    }
                }
                self.unlock();
            }
        }
    }

    fn postNotification(self: *SseTransport, payload: []const u8, timeout_ms: u32) !void {
        self.ensureStarted();
        self.lock();
        const ep = if (self.endpoint) |e| self.allocator.dupe(u8, e) catch null else null;
        self.unlock();
        defer if (ep) |e| self.allocator.free(e);
        const url = ep orelse return error.SseEndpointUnavailable;

        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;
        var hdr_buf: std.ArrayList(std.http.Header) = .empty;
        defer hdr_buf.deinit(self.allocator);
        try hdr_buf.append(self.allocator, .{ .name = "Content-Type", .value = "application/json" });
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type") or std.ascii.eqlIgnoreCase(h.name, "accept")) continue;
            try hdr_buf.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        var req = try client.request(.POST, uri, .{ .extra_headers = hdr_buf.items });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = payload.len };
        var send_buf: [4096]u8 = undefined;
        var body_writer = try req.sendBodyUnflushed(&send_buf);
        try body_writer.writer.writeAll(payload);
        try body_writer.end();
        if (req.connection) |c| try c.flush();
        var redirect_buf: [4096]u8 = undefined;
        _ = req.receiveHead(&redirect_buf) catch {};
        _ = timeout_ms;
    }

    pub fn sendNotification(self: *SseTransport, payload: []const u8, timeout_ms: u32) !void {
        self.postNotification(payload, timeout_ms) catch {};
    }

    pub fn sendRequest(
        self: *SseTransport,
        arena: std.mem.Allocator,
        expected_id: u64,
        payload: []const u8,
        timeout_ms: u32,
        is_initialize: bool,
    ) !std.json.Parsed(std.json.Value) {
        _ = is_initialize;
        self.ensureStarted();
        {
            self.lock();
            const has_ep = self.endpoint != null;
            self.unlock();
            if (!has_ep) {
                const wait_until: i64 = @as(i64, @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_ms))) + @as(i64, @min(timeout_ms, 3_000));
                while (true) {
                    self.lock();
                    const ok = self.endpoint != null or self.endpoint_err;
                    self.unlock();
                    if (ok) break;
                    const now: i64 = @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_ms));
                    if (now >= wait_until) break;
                    self.io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
                }
                self.lock();
                const still_missing = self.endpoint == null;
                self.unlock();
                if (still_missing) return error.SseEndpointUnavailable;
            }
        }

        while (true) {
            self.lock();
            const full = self.pending.items.len >= max_pending;
            if (!full) {
                self.pending.append(self.allocator, .{ .id = expected_id }) catch {
                    self.unlock();
                    return error.OutOfMemory;
                };
            }
            self.unlock();
            if (!full) break;
            self.io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
        errdefer {
            self.lock();
            for (self.pending.items, 0..) |p, i| {
                if (p.id == expected_id) {
                    if (p.body.len > 0) self.allocator.free(p.body);
                    _ = self.pending.orderedRemove(i);
                    break;
                }
            }
            self.unlock();
        }

        self.postNotification(payload, timeout_ms) catch return error.DownstreamClosed;

        const deadline: i64 = @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_ms));
        const until = deadline + @as(i64, timeout_ms);
        while (true) {
            self.lock();
            for (self.pending.items, 0..) |p, i| {
                if (p.id == expected_id and p.done) {
                    const body = p.body;
                    _ = self.pending.orderedRemove(i);
                    self.unlock();
                    defer self.allocator.free(body);
                    return std.json.parseFromSlice(std.json.Value, arena, body, .{}) catch return error.InvalidDownstreamJson;
                }
            }
            self.unlock();
            const now: i64 = @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_ms));
            if (now >= until) return error.DownstreamTimeout;
            self.io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
    }

    pub fn close(self: *SseTransport) void {
        self.closed.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.lock();
        for (self.pending.items) |p| {
            if (p.body.len > 0) self.allocator.free(p.body);
        }
        self.pending.deinit(self.allocator);
        if (self.endpoint) |e| self.allocator.free(e);
        self.endpoint = null;
        self.unlock();
        self.allocator.free(self.base_url);
    }
};

test "resolveSameOrigin allows relative and same-origin endpoints, rejects cross-origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rel = (try resolveSameOrigin(a, "http://127.0.0.1:9000/sse", "/messages?sid=1")).?;
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/messages?sid=1", rel);
    try std.testing.expect((try resolveSameOrigin(a, "http://127.0.0.1:9000/sse", "http://127.0.0.1:9000/messages")) != null);
    try std.testing.expect((try resolveSameOrigin(a, "http://127.0.0.1:9000/sse", "http://127.0.0.1:9999/messages")) == null);
    try std.testing.expect((try resolveSameOrigin(a, "https://example.com/sse", "http://example.com/messages")) == null);
    try std.testing.expect((try resolveSameOrigin(a, "https://example.com/sse", "https://evil.example/messages")) == null);
    try std.testing.expect((try resolveSameOrigin(a, "http://127.0.0.1:9000/sse", "/bad\r\nX: y")) == null);
}
