const std = @import("std");
const Io = std.Io;
const downstream_config = @import("downstream_config.zig");

pub const max_response_bytes: usize = 8 * 1024 * 1024;

pub const StreamableHttpTransport = struct {
    allocator: std.mem.Allocator,
    io: Io,
    url: []const u8,
    headers: []const downstream_config.Header,
    session_id: ?[]u8 = null,
    saw_list_changed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn takeListChanged(self: *StreamableHttpTransport) bool {
        return self.saw_list_changed.swap(false, .acq_rel);
    }

    pub fn init(allocator: std.mem.Allocator, io: Io, spec: *const downstream_config.ServerSpec) !StreamableHttpTransport {
        const u = spec.url orelse return error.InvalidUrl;
        return .{
            .allocator = allocator,
            .io = io,
            .url = u,
            .headers = spec.headers,
            .session_id = null,
            .saw_list_changed = std.atomic.Value(bool).init(false),
        };
    }

    pub fn resetSession(self: *StreamableHttpTransport) void {
        if (self.session_id) |sid| {
            self.allocator.free(sid);
            self.session_id = null;
        }
    }

    pub fn close(self: *StreamableHttpTransport) void {
        if (self.session_id) |sid| {
            // Best-effort DELETE with short timeout to release server session.
            _ = self.execHttp("DELETE", "", sid, 2_000, false) catch {};
            self.allocator.free(sid);
            self.session_id = null;
        }
    }

    pub fn sendNotification(self: *StreamableHttpTransport, payload: []const u8, timeout_ms: u32) !void {
        var res = try self.execHttp("POST", payload, self.session_id, timeout_ms, false);
        res.deinit(self.allocator);
    }

    pub fn sendRequest(
        self: *StreamableHttpTransport,
        arena: std.mem.Allocator,
        expected_id: u64,
        payload: []const u8,
        timeout_ms: u32,
        is_initialize: bool,
    ) !std.json.Parsed(std.json.Value) {
        var res = try self.execHttp("POST", payload, self.session_id, timeout_ms, is_initialize);
        defer res.deinit(self.allocator);
        if (std.mem.indexOf(u8, res.body, "notifications/tools/list_changed") != null) {
            self.saw_list_changed.store(true, .release);
        }

        if (is_initialize) {
            if (res.session_id) |sid| {
                self.resetSession();
                self.session_id = try self.allocator.dupe(u8, sid);
            }
        }

        if (res.status == 404 and !is_initialize) {
            self.resetSession();
            return error.SessionExpired;
        }
        if (res.status < 200 or res.status >= 300) {
            return error.DownstreamHttpError;
        }

        if (isSseContentType(res.content_type)) {
            const matched = (try parseSseJsonRpcMatch(arena, res.body, expected_id)) orelse return error.DownstreamClosed;
            return std.json.parseFromSlice(std.json.Value, arena, matched, .{}) catch return error.InvalidDownstreamJson;
        }

        const trimmed = std.mem.trim(u8, res.body, " \t\r\n");
        if (trimmed.len == 0) return error.DownstreamClosed;
        return std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch return error.InvalidDownstreamJson;
    }

    const HttpOutcome = struct {
        status: u16 = 0,
        content_type: []u8 = &.{},
        session_id: ?[]u8 = null,
        body: []u8 = &.{},
        err: ?anyerror = null,

        fn deinit(self: *HttpOutcome, allocator: std.mem.Allocator) void {
            if (self.content_type.len > 0) allocator.free(self.content_type);
            if (self.session_id) |s| allocator.free(s);
            if (self.body.len > 0) allocator.free(self.body);
            self.* = .{};
        }
    };

    const HttpJob = struct {
        allocator: std.mem.Allocator,
        io: Io,
        method: []const u8,
        url: []u8,
        body: []u8,
        headers: []downstream_config.Header,
        session_id: ?[]u8,
        want_body: bool,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        refs: std.atomic.Value(u8) = std.atomic.Value(u8).init(2),
        outcome: HttpOutcome = .{},

        fn release(self: *HttpJob) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                const a = self.allocator;
                a.free(self.url);
                if (self.body.len > 0) a.free(self.body);
                for (self.headers) |h| {
                    a.free(h.name);
                    a.free(h.value);
                }
                if (self.headers.len > 0) a.free(self.headers);
                if (self.session_id) |s| a.free(s);
                self.outcome.deinit(a);
                a.destroy(self);
            }
        }

        fn run(self: *HttpJob) void {
            defer {
                self.done.store(true, .release);
                self.release();
            }
            self.outcome = performHttp(
                self.allocator,
                self.io,
                self.method,
                self.url,
                self.body,
                self.headers,
                self.session_id,
                self.want_body,
            ) catch |err| .{ .err = err };
        }
    };

    fn execHttp(
        self: *StreamableHttpTransport,
        method: []const u8,
        body: []const u8,
        session_id: ?[]const u8,
        timeout_ms: u32,
        want_session_check: bool,
    ) !HttpOutcome {
        _ = want_session_check;
        const a = self.allocator;
        const job = try a.create(HttpJob);
        errdefer a.destroy(job);

        const url_dup = try a.dupe(u8, self.url);
        errdefer a.free(url_dup);
        const body_dup: []u8 = if (body.len > 0) try a.dupe(u8, body) else &.{};
        errdefer if (body_dup.len > 0) a.free(body_dup);

        var hdr_list = try a.alloc(downstream_config.Header, self.headers.len);
        var hdr_init: usize = 0;
        errdefer {
            for (hdr_list[0..hdr_init]) |h| {
                a.free(h.name);
                a.free(h.value);
            }
            if (hdr_list.len > 0) a.free(hdr_list);
        }
        for (self.headers, 0..) |h, i| {
            hdr_list[i] = .{
                .name = try a.dupe(u8, h.name),
                .value = try a.dupe(u8, h.value),
            };
            hdr_init = i + 1;
        }
        const sid_dup: ?[]u8 = if (session_id) |s| try a.dupe(u8, s) else null;
        errdefer if (sid_dup) |s| a.free(s);

        job.* = .{
            .allocator = a,
            .io = self.io,
            .method = method,
            .url = url_dup,
            .body = body_dup,
            .headers = hdr_list,
            .session_id = sid_dup,
            .want_body = !std.mem.eql(u8, method, "DELETE"),
        };

        const thread = std.Thread.spawn(.{}, HttpJob.run, .{job}) catch |err| {
            job.release();
            job.release();
            return err;
        };

        var elapsed: u32 = 0;
        while (elapsed < timeout_ms) {
            if (job.done.load(.acquire)) break;
            const step: u32 = @min(25, timeout_ms - elapsed);
            Io.sleep(self.io, Io.Duration.fromMilliseconds(step), .awake) catch break;
            elapsed += step;
        }

        if (!job.done.load(.acquire)) {
            thread.detach();
            job.release();
            return error.DownstreamTimeout;
        }
        thread.join();

        defer job.release();
        if (job.outcome.err) |err| return err;
        const out = job.outcome;
        job.outcome = .{};
        return out;
    }

    fn performHttp(
        allocator: std.mem.Allocator,
        io: Io,
        method_str: []const u8,
        url: []const u8,
        body: []const u8,
        extra_cfg_headers: []const downstream_config.Header,
        session_id: ?[]const u8,
        want_body: bool,
    ) !HttpOutcome {
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();

        const uri = std.Uri.parse(url) catch return error.InvalidUrl;
        const method: std.http.Method = if (std.mem.eql(u8, method_str, "DELETE")) .DELETE else .POST;

        var hdr_buf: std.ArrayList(std.http.Header) = .empty;
        defer hdr_buf.deinit(allocator);
        try hdr_buf.append(allocator, .{ .name = "Accept", .value = "application/json, text/event-stream" });
        if (method == .POST) {
            try hdr_buf.append(allocator, .{ .name = "Content-Type", .value = "application/json" });
        }
        if (session_id) |sid| {
            try hdr_buf.append(allocator, .{ .name = "Mcp-Session-Id", .value = sid });
        }
        for (extra_cfg_headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type") or
                std.ascii.eqlIgnoreCase(h.name, "accept") or
                std.ascii.eqlIgnoreCase(h.name, "mcp-session-id"))
            {
                continue;
            }
            try hdr_buf.append(allocator, .{ .name = h.name, .value = h.value });
        }

        var req = try client.request(method, uri, .{
            .extra_headers = hdr_buf.items,
        });
        defer req.deinit();

        if (method == .POST) {
            req.transfer_encoding = .{ .content_length = body.len };
            var send_buf: [4096]u8 = undefined;
            var body_writer = try req.sendBodyUnflushed(&send_buf);
            try body_writer.writer.writeAll(body);
            try body_writer.end();
            try req.connection.?.flush();
        } else {
            try req.sendBodiless();
        }

        var redirect_buf: [4096]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);

        var out: HttpOutcome = .{
            .status = @intFromEnum(resp.head.status),
        };
        errdefer out.deinit(allocator);

        var hit = resp.head.iterateHeaders();
        while (hit.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type") and out.content_type.len == 0) {
                out.content_type = try allocator.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id") and out.session_id == null) {
                const trimmed = std.mem.trim(u8, h.value, " \t\r\n");
                if (trimmed.len > 0) out.session_id = try allocator.dupe(u8, trimmed);
            }
        }

        if (want_body) {
            var transfer_buf: [16 * 1024]u8 = undefined;
            const reader = resp.reader(&transfer_buf);
            out.body = try readBoundedBody(reader, allocator, max_response_bytes);
        }
        return out;
    }
};

pub fn isSseContentType(ct: []const u8) bool {
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const base = std.mem.trim(u8, ct[0..semi], " \t\r\n");
    return std.ascii.eqlIgnoreCase(base, "text/event-stream");
}

pub fn readBoundedBody(reader: *Io.Reader, allocator: std.mem.Allocator, limit: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        if (out.items.len + n > limit) return error.ResponseTooLarge;
        try out.appendSlice(allocator, chunk[0..n]);
        if (n < chunk.len) break;
    }
    return out.toOwnedSlice(allocator);
}

fn jsonIdMatches(allocator: std.mem.Allocator, payload: []const u8, expected_id: u64) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const idv = parsed.value.object.get("id") orelse return false;
    return switch (idv) {
        .integer => |n| n >= 0 and @as(u64, @intCast(n)) == expected_id,
        else => false,
    };
}

pub fn parseSseJsonRpcMatch(allocator: std.mem.Allocator, sse_body: []const u8, expected_id: u64) !?[]u8 {
    var data_buf: std.ArrayList(u8) = .empty;
    defer data_buf.deinit(allocator);

    var lines = std.mem.splitScalar(u8, sse_body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) {
            if (data_buf.items.len > 0) {
                const candidate = std.mem.trim(u8, data_buf.items, " \t\r\n");
                if (candidate.len > 0 and jsonIdMatches(allocator, candidate, expected_id)) {
                    return try allocator.dupe(u8, candidate);
                }
                data_buf.clearRetainingCapacity();
            }
            continue;
        }
        if (line[0] == ':') continue;
        if (std.mem.startsWith(u8, line, "data:")) {
            var val = line[5..];
            if (val.len > 0 and val[0] == ' ') val = val[1..];
            if (data_buf.items.len > 0) try data_buf.append(allocator, '\n');
            try data_buf.appendSlice(allocator, val);
        }
    }

    if (data_buf.items.len > 0) {
        const candidate = std.mem.trim(u8, data_buf.items, " \t\r\n");
        if (candidate.len > 0 and jsonIdMatches(allocator, candidate, expected_id)) {
            return try allocator.dupe(u8, candidate);
        }
    }
    return null;
}

test "parseSseJsonRpcMatch skips noise and matches expected id" {
    const a = std.testing.allocator;
    const body =
        ": keepalive\r\n" ++
        "retry: 1000\r\n" ++
        "\r\n" ++
        "event: message\r\n" ++
        "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n" ++
        "\r\n" ++
        "event: message\r\n" ++
        "data: {\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"ok\":false}}\r\n" ++
        "\r\n" ++
        "event: message\r\n" ++
        "data: {\"jsonrpc\":\"2.0\",\r\n" ++
        "data: \"id\":2,\"result\":{\"val\":42}}\r\n" ++
        "\r\n";

    const got = (try parseSseJsonRpcMatch(a, body, 2)).?;
    defer a.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"val\":42") != null);

    try std.testing.expect((try parseSseJsonRpcMatch(a, body, 7)) == null);
    try std.testing.expect(isSseContentType("text/event-stream; charset=utf-8"));
    try std.testing.expect(!isSseContentType("application/json"));
}

test "readBoundedBody enforces limit" {
    const a = std.testing.allocator;
    var r: Io.Reader = .fixed("abcdefghij");
    try std.testing.expectError(error.ResponseTooLarge, readBoundedBody(&r, a, 5));

    var r2: Io.Reader = .fixed("hello");
    const ok = try readBoundedBody(&r2, a, 10);
    defer a.free(ok);
    try std.testing.expectEqualStrings("hello", ok);
}
