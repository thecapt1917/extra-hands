const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

const config = @import("../config.zig");
const version = @import("../version.zig");
const auth = @import("../auth.zig");
const instance = @import("../instance.zig");
const runtime_mod = @import("../core/runtime.zig");
const registry = @import("../tools/registry.zig");
const oauth_mod = @import("oauth.zig");
const web_mod = @import("web.zig");

const max_req_bytes: usize = 8 * 1024 * 1024;
const max_port_retries: u16 = 30;
const max_web_form_bytes: usize = 64 * 1024;
const mcp_batch_limit: usize = 64;
const mcp_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };

fn mcp_negotiate_version(requested: ?[]const u8) []const u8 {
    const req = requested orelse return "2025-11-25";
    for (mcp_versions) |v| {
        if (std.mem.eql(u8, v, req)) return v;
    }
    return "2025-11-25";
}

const web_security_headers: [web_mod.security_headers_len]Header = blk: {
    var hdrs: [web_mod.security_headers_len]Header = undefined;
    for (web_mod.security_headers, 0..) |h, i| {
        hdrs[i] = .{ .name = h.name, .value = h.value };
    }
    break :blk hdrs;
};

// OAuth /authorize responds with 302 redirects to the validated MCP client callback;
// Chromium enforces form-action against 302 targets, so allow https and loopback here.
const authorize_security_headers = [_]Header{
    .{ .name = "X-Frame-Options", .value = "DENY" },
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "Referrer-Policy", .value = "same-origin" },
    .{ .name = "Cache-Control", .value = "no-store" },
    .{ .name = "Content-Security-Policy", .value = "default-src 'none'; img-src 'self'; connect-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; form-action 'self' https: http://127.0.0.1:* http://localhost:*; frame-ancestors 'none'; base-uri 'none'" },
};


fn webClientKey(allocator: std.mem.Allocator, req: Request, peer: net.IpAddress) []const u8 {
    _ = req;
    return formatIpOnly(allocator, peer) catch "local";
}

const Authority = struct { host: []const u8, port: u16 };

fn parseAuthority(authority: []const u8, fallback_port: u16) ?Authority {
    if (authority.len == 0) return null;
    var host = authority;
    var port: u16 = fallback_port;
    if (std.mem.startsWith(u8, authority, "[")) {
        const end = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[1..end];
        if (end + 1 < authority.len) {
            if (authority[end + 1] != ':') return null;
            port = std.fmt.parseInt(u16, authority[end + 2 ..], 10) catch return null;
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
    }
    if (host.len == 0) return null;
    return .{ .host = host, .port = port };
}

fn defaultSchemePort(scheme: []const u8) u16 {
    return if (std.ascii.eqlIgnoreCase(scheme, "https")) 443 else 80;
}

fn uriAuthority(uri: std.Uri) ?Authority {
    const host_comp = uri.host orelse return null;
    const host = switch (host_comp) {
        .raw => |r| r,
        .percent_encoded => |pe| pe,
    };
    const port = uri.port orelse defaultSchemePort(uri.scheme);
    if (host.len == 0) return null;
    return .{ .host = host, .port = port };
}

fn sameAuthority(a: Authority, b: Authority) bool {
    if (a.port != b.port) return false;
    if (std.ascii.eqlIgnoreCase(a.host, b.host)) return true;
    // Treat loopback aliases (127.0.0.1 / localhost / ::1) on the same port as equivalent.
    return isLoopbackHost(a.host) and isLoopbackHost(b.host);
}

/// True when a browser `Origin` header does not match the request `Host`,
/// `X-Forwarded-Host`, or the configured public base URL. Default ports are
/// normalized (`https` 443, `http` 80), and loopback aliases share a port.
fn foreignOrigin(req: Request, public_base_url: ?[]const u8) bool {
    const origin = req.header("origin") orelse return false;
    if (origin.len == 0 or std.mem.eql(u8, origin, "null")) return true;
    const uri = std.Uri.parse(origin) catch return true;
    const oauth = uriAuthority(uri) orelse return true;
    if (public_base_url) |base| {
        const buri = std.Uri.parse(base) catch null;
        if (buri) |b| {
            if (uriAuthority(b)) |bath| {
                if (sameAuthority(oauth, bath)) return false;
            }
        }
    }
    if (req.header("host")) |host| {
        if (parseAuthority(host, defaultSchemePort(uri.scheme))) |hath| {
            if (sameAuthority(oauth, hath)) return false;
        }
    }
    if (req.header("x-forwarded-host")) |xfh_raw| {
        const first = std.mem.trim(u8, std.mem.sliceTo(xfh_raw, ','), " \t");
        if (parseAuthority(first, defaultSchemePort(uri.scheme))) |xfh| {
            if (sameAuthority(oauth, xfh)) return false;
        }
    }
    return true;
}


fn webCsrfOk(allocator: std.mem.Allocator, sessions: *web_mod.SessionStore, req: Request) !bool {
    if (req.body.len > max_web_form_bytes) return false;
    const sess = (try sessions.getSession(allocator, req.header("cookie"))) orelse return false;
    const csrf = (try formGet(allocator, req.body, "csrf")) orelse return false;
    return auth.match(csrf, sess.csrf);
}

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Request = struct {
    method: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    headers: []const Header,
    body: []const u8,

    pub fn header(self: Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

fn urlDecode(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '+') {
            try out.append(allocator, ' ');
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            const byte = std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16) catch {
                try out.append(allocator, raw[i]);
                continue;
            };
            try out.append(allocator, byte);
            i += 2;
        } else {
            try out.append(allocator, raw[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn formGet(allocator: std.mem.Allocator, encoded: []const u8, key: []const u8) !?[]u8 {
    var it = std.mem.splitScalar(u8, encoded, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const k = pair[0..eq];
        if (std.mem.eql(u8, k, key)) {
            return try urlDecode(allocator, pair[eq + 1 ..]);
        }
    }
    return null;
}

fn isLoopbackHost(host_hdr: []const u8) bool {
    var host = host_hdr;
    if (std.mem.startsWith(u8, host, "[")) {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host = host[1..end];
    } else if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        host = host[0..colon];
    }
    return std.ascii.eqlIgnoreCase(host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.eqlIgnoreCase(host, "::1");
}

pub fn hostAllowed(host_hdr: ?[]const u8, public_base_url: ?[]const u8) bool {
    const h = host_hdr orelse return false;
    if (isLoopbackHost(h)) return true;
    const base = public_base_url orelse return false;
    const uri = std.Uri.parse(base) catch return false;
    const pub_host_comp = uri.host orelse return false;
    const pub_host = switch (pub_host_comp) {
        .raw => |r| r,
        .percent_encoded => |pe| pe,
    };
    if (std.ascii.eqlIgnoreCase(h, pub_host)) return true;
    // Allow explicit :443 suffix matching public host.
    if (std.mem.indexOfScalar(u8, h, ':')) |colon| {
        return std.ascii.eqlIgnoreCase(h[0..colon], pub_host) and std.mem.eql(u8, h[colon + 1 ..], "443");
    }
    return false;
}

fn formatIpOnly(allocator: std.mem.Allocator, addr: net.IpAddress) ![]u8 {
    return switch (addr) {
        .ip4 => |a| std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
        .ip6 => |a| try std.fmt.allocPrint(allocator, "[{f}]", .{net.Ip6Address.Unresolved{ .bytes = a.bytes, .interface_name = null }}),
    };
}

fn acceptsGzip(req: Request) bool {
    const ae = req.header("accept-encoding") orelse return false;
    var it = std.mem.splitScalar(u8, ae, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t");
        if (t.len >= 4 and std.ascii.eqlIgnoreCase(t[0..4], "gzip")) return true;
    }
    return false;
}

fn gzipBody(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = try .initCapacity(allocator, 1024);
    errdefer aw.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var c = try std.compress.flate.Compress.init(&aw.writer, &window, .gzip, .default);
    try c.writer.writeAll(body);
    try c.finish();
    return aw.toOwnedSlice();
}

fn sendResponse(
    allocator: std.mem.Allocator,
    writer: *Io.Writer,
    req: Request,
    status: u16,
    reason: []const u8,
    content_type: []const u8,
    extra_headers: []const Header,
    body: []const u8,
    allow_cors: bool,
) !void {
    var payload: []const u8 = body;
    var compressed: []u8 = &.{};
    defer if (compressed.len > 0) allocator.free(compressed);
    var use_gzip = false;
    if (body.len > 4096 and acceptsGzip(req)) {
        if (gzipBody(allocator, body)) |gz| {
            compressed = gz;
            if (compressed.len < body.len) {
                payload = compressed;
                use_gzip = true;
            }
        } else |_| {}
    }
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{ status, reason });
    try writer.print("Content-Type: {s}\r\n", .{content_type});
    try writer.print("Content-Length: {d}\r\n", .{payload.len});
    if (use_gzip) {
        try writer.writeAll("Content-Encoding: gzip\r\n");
        try writer.writeAll("Vary: Accept-Encoding\r\n");
    }
    if (allow_cors) {
        try writer.writeAll("Access-Control-Allow-Origin: *\r\n");
        try writer.writeAll("Access-Control-Allow-Headers: Authorization, Content-Type, Mcp-Session-Id\r\n");
        try writer.writeAll("Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n");
    }
    try writer.writeAll("X-Content-Type-Options: nosniff\r\n");
    try writer.writeAll("Connection: close\r\n");
    for (extra_headers) |eh| {
        try writer.print("{s}: {s}\r\n", .{ eh.name, eh.value });
    }
    try writer.writeAll("\r\n");
    if (payload.len > 0) try writer.writeAll(payload);
    try writer.flush();
}

fn readRequest(allocator: std.mem.Allocator, reader: *Io.Reader) !?Request {
    // Read complete lines so the body stays buffered for the Content-Length read.
    var head: std.ArrayList(u8) = .empty;
    // Request method/target slices point into `head`; the connection arena owns it.
    while (head.items.len < 64 * 1024) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.StreamTooLong => return error.RequestTooLarge,
            else => return err,
        };
        try head.appendSlice(allocator, line);
        if (std.mem.endsWith(u8, head.items, "\r\n\r\n")) break;
    }
    const marker = std.mem.indexOf(u8, head.items, "\r\n\r\n") orelse return null;
    const header_text = head.items[0..marker];
    var line_it = std.mem.splitSequence(u8, header_text, "\r\n");
    const req_line = line_it.next() orelse return null;
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse return null;
    const target = parts.next() orelse return null;

    const q_idx = std.mem.indexOfScalar(u8, target, '?');
    const path = if (q_idx) |qi| target[0..qi] else target;
    const query = if (q_idx) |qi| target[qi + 1 ..] else "";

    var headers: std.ArrayList(Header) = .empty;
    var content_length: usize = 0;
    while (line_it.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, val, 10) catch 0;
        }
        try headers.append(allocator, .{ .name = name, .value = val });
    }
    if (content_length > max_req_bytes) return error.RequestTooLarge;

    var body: []u8 = &.{};
    if (content_length > 0) {
        body = try allocator.alloc(u8, content_length);
        reader.readSliceAll(body) catch return error.UnexpectedEndOfStream;
    }

    return .{
        .method = method,
        .target = target,
        .path = path,
        .query = query,
        .headers = try headers.toOwnedSlice(allocator),
        .body = body,
    };
}

fn parseBasicClientCreds(allocator: std.mem.Allocator, auth_hdr: []const u8) !?struct { id: []const u8, secret: []const u8 } {
    if (!std.ascii.startsWithIgnoreCase(auth_hdr, "Basic ")) return null;
    const b64 = std.mem.trim(u8, auth_hdr[6..], " \t");
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return null;
    const dec = try allocator.alloc(u8, dec_len);
    std.base64.standard.Decoder.decode(dec, b64) catch return null;
    const colon = std.mem.indexOfScalar(u8, dec, ':') orelse return null;
    return .{
        .id = try urlDecode(allocator, dec[0..colon]),
        .secret = try urlDecode(allocator, dec[colon + 1 ..]),
    };
}

fn handleMcpJsonRpc(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    session_scope: []const u8,
    body: []const u8,
) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}");
    };
    if (parsed.value == .array) {
        const items = parsed.value.array.items;
        if (items.len == 0 or items.len > mcp_batch_limit) {
            return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}");
        }
        var results: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (item != .object) {
                try results.append(allocator, try allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}"));
                continue;
            }
            const one = try handleMcpObject(allocator, rt, svc, session_scope, item.object);
            if (one.len > 0) try results.append(allocator, one);
        }
        if (results.items.len == 0) return allocator.dupe(u8, "");
        var out_arr: std.ArrayList(u8) = .empty;
        try out_arr.append(allocator, '[');
        for (results.items, 0..) |r, i| {
            if (i > 0) try out_arr.append(allocator, ',');
            try out_arr.appendSlice(allocator, r);
        }
        try out_arr.append(allocator, ']');
        return out_arr.toOwnedSlice(allocator);
    }
    if (parsed.value != .object) {
        return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}");
    }
    return handleMcpObject(allocator, rt, svc, session_scope, parsed.value.object);
}

fn handleMcpObject(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    session_scope: []const u8,
    obj: std.json.ObjectMap,
) ![]u8 {
    const id_val = obj.get("id");
    const method_v = obj.get("method") orelse {
        return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Missing method\"}}");
    };
    if (method_v != .string) {
        return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid method\"}}");
    }
    const method = method_v.string;

    var id_buf: std.ArrayList(u8) = .empty;
    if (id_val) |id| {
        switch (id) {
            .integer => |n| {
                const s = try std.fmt.allocPrint(allocator, "{d}", .{n});
                defer allocator.free(s);
                try id_buf.appendSlice(allocator, s);
            },
            .string => |s| try config.appendJsonString(allocator, &id_buf, s),
            else => try id_buf.appendSlice(allocator, "null"),
        }
    } else {
        try id_buf.appendSlice(allocator, "null");
    }

    if (std.mem.startsWith(u8, method, "notifications/") and id_val == null) {
        return allocator.dupe(u8, "");
    }
    if (std.mem.eql(u8, method, "initialize")) {
        const instr = try registry.instructions(allocator, rt);
        var req_ver: ?[]const u8 = null;
        if (obj.get("params")) |pv| {
            if (pv == .object) {
                if (pv.object.get("protocolVersion")) |vv| {
                    if (vv == .string) req_ver = vv.string;
                }
            }
        }
        const proto = mcp_negotiate_version(req_ver);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try out.appendSlice(allocator, id_buf.items);
        try out.appendSlice(allocator, ",\"result\":{\"protocolVersion\":");
        try config.appendJsonString(allocator, &out, proto);
        try out.appendSlice(allocator, ",\"capabilities\":{\"tools\":{\"listChanged\":false}},\"serverInfo\":{\"name\":");
        try config.appendJsonString(allocator, &out, version.app_name);
        try out.appendSlice(allocator, ",\"title\":\"Extra Hands\",\"version\":");
        try config.appendJsonString(allocator, &out, version.version);
        try out.appendSlice(allocator, "},\"instructions\":");
        try config.appendJsonString(allocator, &out, instr);
        try out.appendSlice(allocator, "}}");
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.eql(u8, method, "ping")) {
        return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_buf.items});
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        const list_json = try registry.toolsListJson(allocator, rt.yolo, svc.code.available(), svc.gateway);
        return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_buf.items, list_json });
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32602,\"message\":\"Missing params\"}}}}", .{id_buf.items});
        if (params != .object) return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32602,\"message\":\"Invalid params\"}}}}", .{id_buf.items});
        const name_v = params.object.get("name") orelse return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32602,\"message\":\"Missing tool name\"}}}}", .{id_buf.items});
        if (name_v != .string) return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32602,\"message\":\"Invalid tool name\"}}}}", .{id_buf.items});
        const args_val = params.object.get("arguments");
        const args_json = if (args_val) |av|
            std.json.Stringify.valueAlloc(allocator, av, .{}) catch "{}"
        else
            "{}";
        const res = try registry.call(allocator, rt, svc, session_scope, name_v.string, args_val, args_json);

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try out.appendSlice(allocator, id_buf.items);
        try out.appendSlice(allocator, ",\"result\":{\"content\":[");
        if (res.image_mime) |mime| {
            const img = res.image_data orelse &.{};
            const enc_len = std.base64.standard.Encoder.calcSize(img.len);
            const b64 = try allocator.alloc(u8, enc_len);
            _ = std.base64.standard.Encoder.encode(b64, img);
            try out.appendSlice(allocator, "{\"type\":\"image\",\"mimeType\":");
            try config.appendJsonString(allocator, &out, mime);
            try out.appendSlice(allocator, ",\"data\":");
            try config.appendJsonString(allocator, &out, b64);
            try out.appendSlice(allocator, "}");
        } else {
            try out.appendSlice(allocator, "{\"type\":\"text\",\"text\":");
            try config.appendJsonString(allocator, &out, res.text);
            try out.appendSlice(allocator, "}");
        }
        try out.appendSlice(allocator, "],\"isError\":");
        try out.appendSlice(allocator, if (res.is_error) "true}}" else "false}}");
        return out.toOwnedSlice(allocator);
    }
    return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id_buf.items});
}

const max_connections: usize = 128;

const ConnCtx = struct {
    stream: net.Stream,
    io: Io,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    oauth: *oauth_mod.Provider,
    sessions: *web_mod.SessionStore,
    throttle: *web_mod.LoginThrottle,
    require_oauth: bool,
    issuer: []const u8,
    conns: *std.atomic.Value(usize),
};

fn webFingerprint(rt: *runtime_mod.Runtime, svc: registry.Services, oauth: *oauth_mod.Provider) u64 {
    var h = std.hash.Wyhash.init(0);
    {
        svc.tasks.lock();
        defer svc.tasks.unlock();
        h.update(std.mem.asBytes(&svc.tasks.tasks.items.len));
        for (svc.tasks.tasks.items) |t| {
            h.update(t.id);
            h.update(t.status);
        }
    }
    {
        rt.lock();
        defer rt.unlock();
        h.update(std.mem.asBytes(&rt.plans.items.len));
        for (rt.plans.items) |p| {
            h.update(std.mem.asBytes(&p.updated_at));
            h.update(std.mem.asBytes(&p.steps.len));
            for (p.steps) |s| h.update(s.status);
        }
        h.update(std.mem.asBytes(&rt.memories.items.len));
        for (rt.memories.items) |m| {
            h.update(m.key);
            h.update(std.mem.asBytes(&m.updated_at));
            h.update(std.mem.asBytes(&m.raw_json.len));
        }
        h.update(std.mem.asBytes(&rt.approvals.items.len));
        for (rt.approvals.items) |a| {
            h.update(a.id);
            h.update(std.mem.asBytes(&a.approved));
        }
    }
    {
        rt.audit.lock();
        defer rt.audit.unlock();
        h.update(std.mem.asBytes(&rt.audit.total_calls));
        h.update(std.mem.asBytes(&rt.audit.total_errors));
        h.update(std.mem.asBytes(&rt.audit.entries.items.len));
        if (rt.audit.entries.items.len > 0) {
            const last = rt.audit.entries.items[rt.audit.entries.items.len - 1];
            h.update(std.mem.asBytes(&last.ts));
            h.update(last.tool);
        }
    }
    if (svc.gateway) |gw| h.update(std.mem.asBytes(&gw.stateHash()));
    h.update(std.mem.asBytes(&oauth.tokensHash()));
    return h.final();
}

fn collectTokenRows(allocator: std.mem.Allocator, oauth: *oauth_mod.Provider) ![]web_mod.TokenRow {
    const snaps = try oauth.snapshotTokens(allocator);
    var rows: std.ArrayList(web_mod.TokenRow) = .empty;
    for (snaps) |snap| {
        try rows.append(allocator, .{
            .client_id = snap.client_id,
            .client_name = snap.client_name,
            .access_expires_at = snap.access_expires_at,
            .refresh_expires_at = snap.refresh_expires_at,
        });
    }
    return rows.toOwnedSlice(allocator);
}

fn handleWebEvents(
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    oauth: *oauth_mod.Provider,
    sessions: *web_mod.SessionStore,
    csrf: []const u8,
    writer: *Io.Writer,
) !void {
    if (!sessions.acquireLive()) {
        try writer.writeAll("HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: 18\r\nConnection: close\r\n\r\nToo many live views");
        try writer.flush();
        return;
    }
    defer sessions.releaseLive();

    try writer.writeAll("HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/event-stream\r\n" ++
        "Cache-Control: no-cache, no-store\r\n" ++
        "X-Accel-Buffering: no\r\n" ++
        "X-Frame-Options: DENY\r\n" ++
        "X-Content-Type-Options: nosniff\r\n" ++
        "Referrer-Policy: no-referrer\r\n" ++
        "Connection: close\r\n\r\n");
    try writer.writeAll(": connected\n\n");
    try writer.flush();

    var last_fp = webFingerprint(rt, svc, oauth);
    var beat_secs: i64 = 0;
    while (true) {
        rt.io.sleep(Io.Duration.fromMilliseconds(1000), .awake) catch break;
        beat_secs += 1;
        const fp = webFingerprint(rt, svc, oauth);
        if (fp != last_fp) {
            last_fp = fp;
            var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const rows = collectTokenRows(a, oauth) catch break;
            const html = web_mod.dashboardLiveHtml(a, rt, svc.tasks, svc.gateway, csrf, rows) catch break;
            var line: std.ArrayList(u8) = .empty;
            line.appendSlice(a, "event: update\ndata: {\"html\":") catch break;
            config.appendJsonString(a, &line, html) catch break;
            line.appendSlice(a, "}\n\n") catch break;
            writer.writeAll(line.items) catch break;
            writer.flush() catch break;
            beat_secs = 0;
        } else if (beat_secs >= 15) {
            beat_secs = 0;
            writer.writeAll(": ping\n\n") catch break;
            writer.flush() catch break;
        }
    }
}

fn handleConn(ctx: *ConnCtx) void {
    defer _ = ctx.conns.fetchSub(1, .acq_rel);
    defer std.heap.smp_allocator.destroy(ctx);
    defer ctx.stream.close(ctx.io);

    var conn_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer conn_arena.deinit();
    const a = conn_arena.allocator();

    var rbuf: [64 * 1024]u8 = undefined;
    var wbuf: [16 * 1024]u8 = undefined;
    var sreader = ctx.stream.reader(ctx.io, &rbuf);
    var swriter = ctx.stream.writer(ctx.io, &wbuf);

    const req = (readRequest(a, &sreader.interface) catch return) orelse return;
    handleRequest(a, ctx.rt, ctx.svc, ctx.oauth, ctx.sessions, ctx.throttle, ctx.require_oauth, ctx.issuer, req, ctx.stream.socket.address, &swriter.interface) catch {};
}

pub fn serve(
    base_allocator: std.mem.Allocator,
    io: Io,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    oauth: *oauth_mod.Provider,
    listen_host: []const u8,
    preferred_port: u16,
) !void {
    const require_oauth = true;

    // Bind port with +30 fallback (overflow-safe).
    var port = preferred_port;
    var server: net.Server = undefined;
    var bound = false;
    var attempt: u16 = 0;
    while (attempt <= max_port_retries) : (attempt += 1) {
        if (attempt > std.math.maxInt(u16) - preferred_port) break;
        const p = preferred_port + attempt;
        const addr = net.IpAddress.parse(listen_host, p) catch net.IpAddress.parse("127.0.0.1", p) catch unreachable;
        if (addr.listen(io, .{ .reuse_address = true })) |srv| {
            server = srv;
            port = p;
            bound = true;
            break;
        } else |_| {}
    }
    if (!bound) return error.PortBindFailed;
    defer server.deinit(io);

    const issuer = if (rt.cfg.public_base_url) |base|
        try base_allocator.dupe(u8, std.mem.trimEnd(u8, base, "/"))
    else
        try std.fmt.allocPrint(base_allocator, "http://{s}:{d}", .{ listen_host, port });
    defer base_allocator.free(issuer);

    const mcp_url = try std.fmt.allocPrint(base_allocator, "{s}/mcp", .{issuer});
    defer base_allocator.free(mcp_url);
    const local_mcp_url = try std.fmt.allocPrint(base_allocator, "http://127.0.0.1:{d}/mcp", .{port});
    defer base_allocator.free(local_mcp_url);
    const public_mcp_url: ?[]u8 = if (rt.cfg.public_base_url) |base|
        try std.fmt.allocPrint(base_allocator, "{s}/mcp", .{std.mem.trimEnd(u8, base, "/")})
    else
        null;
    defer if (public_mcp_url) |u| base_allocator.free(u);

    var http_svc = svc;
    http_svc.mode = "http";
    http_svc.local_mcp = local_mcp_url;
    http_svc.public_mcp = public_mcp_url;

    const local_dashboard_url = try std.fmt.allocPrint(base_allocator, "http://localhost:{d}/web/", .{port});
    defer base_allocator.free(local_dashboard_url);

    rt.services = http_svc;
    if (!rt.yolo) {
        rt.setWebApproval(true, local_dashboard_url);
    }

    var sessions = web_mod.SessionStore.init(std.heap.smp_allocator, io);
    defer sessions.deinit();
    var throttle = web_mod.LoginThrottle.init(std.heap.smp_allocator, io);
    defer throttle.deinit();

    try instance.write(base_allocator, io, rt.env, listen_host, port, mcp_url);
    defer instance.clear(base_allocator, io, rt.env);

    std.debug.print(
        \\============================================================
        \\  Extra Hands v{s}
        \\  Author : {s} ({s})
        \\------------------------------------------------------------
        \\  Mode       : HTTP (OAuth required)
        \\  Listen     : http://{s}:{d}
        \\  MCP Local  : {s}
        \\
    , .{
        version.version,
        version.author,
        version.repo,
        listen_host,
        port,
        local_mcp_url,
    });
    if (public_mcp_url) |pub_url| {
        std.debug.print("  MCP Public : {s}\n", .{pub_url});
    }
    std.debug.print(
        \\  Dashboard  : {s}  (local only)
        \\  Workspace  : {s}
        \\  Sandbox    : {s} | Code Mode: {s} | Ext MCP: {d}
        \\  Outside Rd : {s} | YOLO: {s}
        \\  Password   : {s}
        \\============================================================
        \\
    , .{
        local_dashboard_url,
        rt.workspace,
        rt.sandbox_mode.str(),
        if (svc.code.available()) "on" else "off",
        if (svc.gateway) |gw| gw.count() else 0,
        if (rt.allowOutsideRead()) "on" else "off",
        if (rt.yolo) "ON" else "off",
        oauth.owner_token,
    });

    var conns = std.atomic.Value(usize).init(0);
    while (true) {
        const stream = server.accept(io) catch continue;
        if (conns.load(.acquire) >= max_connections) {
            stream.close(io);
            continue;
        }
        _ = conns.fetchAdd(1, .acq_rel);
        const ctx = std.heap.smp_allocator.create(ConnCtx) catch {
            _ = conns.fetchSub(1, .acq_rel);
            stream.close(io);
            continue;
        };
        ctx.* = .{
            .stream = stream,
            .io = io,
            .rt = rt,
            .svc = http_svc,
            .oauth = oauth,
            .sessions = &sessions,
            .throttle = &throttle,
            .require_oauth = require_oauth,
            .issuer = issuer,
            .conns = &conns,
        };
        const t = std.Thread.spawn(.{}, handleConn, .{ctx}) catch {
            // Fallback inline if thread spawn fails under extreme load.
            handleConn(ctx);
            continue;
        };
        t.detach();
    }
}

fn isLoopbackPeer(peer: net.IpAddress) bool {
    const ip6_loop = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const ip4_mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    return switch (peer) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &ip6_loop) or
            (std.mem.eql(u8, a.bytes[0..12], &ip4_mapped) and a.bytes[12] == 127),
    };
}

fn isLocalRequest(req: Request, peer: net.IpAddress) bool {
    if (!isLoopbackPeer(peer)) return false;
    const proxy_hdrs = [_][]const u8{
        "cf-connecting-ip",
        "x-forwarded-for",
        "x-forwarded-host",
        "x-real-ip",
        "true-client-ip",
        "forwarded",
    };
    for (proxy_hdrs) |name| {
        if (req.header(name)) |v| {
            if (std.mem.trim(u8, v, " \t").len > 0) return false;
        }
    }
    const host_raw = req.header("host") orelse return false;
    return isLoopbackHost(host_raw);
}

fn localDashboardUrlFromSvc(allocator: std.mem.Allocator, svc: registry.Services) ![]u8 {
    if (svc.local_mcp) |mcp| {
        if (std.mem.lastIndexOfScalar(u8, mcp, ':')) |colon| {
            const after = mcp[colon + 1 ..];
            const end = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
            const port_s = after[0..end];
            if (port_s.len > 0) {
                return std.fmt.allocPrint(allocator, "http://localhost:{s}/web/", .{port_s});
            }
        }
    }
    return allocator.dupe(u8, "http://localhost:7676/web/");
}

fn handleRequest(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    oauth: *oauth_mod.Provider,
    sessions: *web_mod.SessionStore,
    throttle: *web_mod.LoginThrottle,
    require_oauth: bool,
    issuer: []const u8,
    req: Request,
    peer: net.IpAddress,
    writer: *Io.Writer,
) !void {
    if ((std.mem.startsWith(u8, req.path, "/web") or std.mem.eql(u8, req.path, "/authorize")) and
        !hostAllowed(req.header("host"), rt.cfg.public_base_url))
    {
        try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &.{}, "Forbidden host", false);
        return;
    }
    if (foreignOrigin(req, rt.cfg.public_base_url)) {
        std.debug.print("extra-hands: forbidden origin | path={s} | origin={s} | host={s} | xfh={s} | public_url={s}\n", .{
            req.path,
            req.header("origin") orelse "<none>",
            req.header("host") orelse "<none>",
            req.header("x-forwarded-host") orelse "<none>",
            rt.cfg.public_base_url orelse "<none>",
        });
        try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &.{}, "Forbidden origin", false);
        return;
    }
    if (std.mem.eql(u8, req.method, "OPTIONS")) {
        try sendResponse(allocator, writer, req, 204, "No Content", "text/plain", &.{}, "", require_oauth);
        return;
    }

    if (std.mem.eql(u8, req.path, "/healthz")) {
        const body = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"version\":\"{s}\"}}", .{version.version});
        try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{}, body, true);
        return;
    }

    if (std.mem.eql(u8, req.path, "/icon.svg")) {
        try sendResponse(allocator, writer, req, 200, "OK", "image/svg+xml", &.{}, web_mod.icon_svg, false);
        return;
    }

    // OAuth 2.1 Discovery
    if (std.mem.eql(u8, req.path, "/.well-known/oauth-authorization-server") or
        std.mem.eql(u8, req.path, "/.well-known/oauth-authorization-server/mcp") or
        std.mem.eql(u8, req.path, "/.well-known/openid-configuration"))
    {
        const meta = try oauth.metadataJson(allocator, issuer);
        try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{}, meta, require_oauth);
        return;
    }
    if (std.mem.eql(u8, req.path, "/.well-known/oauth-protected-resource") or
        std.mem.eql(u8, req.path, "/.well-known/oauth-protected-resource/mcp"))
    {
        const pr = try oauth_mod.Provider.protectedResourceJson(allocator, issuer);
        try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{}, pr, require_oauth);
        return;
    }

    // OAuth 2.1 Dynamic Client Registration
    if (std.mem.eql(u8, req.path, "/register") and std.mem.eql(u8, req.method, "POST")) {
        const resp = oauth.registerClientJson(allocator, req.body) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "{{\"error\":\"invalid_client_metadata\",\"error_description\":\"{s}\"}}", .{@errorName(err)});
            try sendResponse(allocator, writer, req, 400, "Bad Request", "application/json", &.{}, msg, false);
            return;
        };
        try sendResponse(allocator, writer, req, 201, "Created", "application/json", &.{}, resp, false);
        return;
    }

    // OAuth 2.1 Authorize
    if (std.mem.eql(u8, req.path, "/authorize")) {
        if (std.mem.eql(u8, req.method, "GET")) {
            const cid = (try formGet(allocator, req.query, "client_id")) orelse "";
            const ruri = (try formGet(allocator, req.query, "redirect_uri")) orelse "";
            const ch = (try formGet(allocator, req.query, "code_challenge")) orelse "";
            const cm = (try formGet(allocator, req.query, "code_challenge_method")) orelse "S256";
            const st = (try formGet(allocator, req.query, "state")) orelse "";
            const res = (try formGet(allocator, req.query, "resource")) orelse "";
            const txn = oauth.beginAuthorize(cid, ruri, ch, cm, st, res) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "Authorization failed: {s}", .{@errorName(err)});
                try sendResponse(allocator, writer, req, 400, "Bad Request", "text/plain", &.{}, msg, false);
                return;
            };
            const html = try oauth_mod.Provider.approvalPageHtml(allocator, txn, "");
            try sendResponse(allocator, writer, req, 200, "OK", "text/html; charset=utf-8", &authorize_security_headers, html, false);
            return;
        }
        if (std.mem.eql(u8, req.method, "POST")) {
            const client_key = webClientKey(allocator, req, peer);
            if (throttle.throttled(client_key)) {
                try sendResponse(allocator, writer, req, 429, "Too Many Requests", "text/plain", &.{}, "Too many attempts", false);
                return;
            }
            const txn_raw = (try formGet(allocator, req.body, "txn")) orelse "";
            const pw_raw = (try formGet(allocator, req.body, "password")) orelse "";
            const txn = std.mem.trim(u8, txn_raw, " \t\r\n");
            const pw = std.mem.trim(u8, pw_raw, " \t\r\n");
            const redirect = oauth.approve(allocator, txn, pw) catch |err| {
                std.debug.print("extra-hands: authorize failed | err={s} | txn_len={d} | pw_len={d}\n", .{ @errorName(err), txn.len, pw.len });
                switch (err) {
                    error.InvalidOwnerPassword => {
                        throttle.fail(client_key);
                        const html = try oauth_mod.Provider.approvalPageHtml(allocator, txn, "Invalid owner password.");
                        try sendResponse(allocator, writer, req, 403, "Forbidden", "text/html; charset=utf-8", &authorize_security_headers, html, false);
                    },
                    error.TransactionNotFound => {
                        const html = try oauth_mod.Provider.approvalPageHtml(allocator, txn, "Authorization request expired or was already used. Please restart the connection from your MCP client.");
                        try sendResponse(allocator, writer, req, 400, "Bad Request", "text/html; charset=utf-8", &authorize_security_headers, html, false);
                    },
                    else => {
                        const html = try oauth_mod.Provider.approvalPageHtml(allocator, txn, "Authorization failed. Please try again.");
                        try sendResponse(allocator, writer, req, 500, "Internal Server Error", "text/html; charset=utf-8", &authorize_security_headers, html, false);
                    },
                }
                return;
            };
            throttle.clear(client_key);
            try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{.{ .name = "Location", .value = redirect }}, "", false);
            return;
        }
    }

    // OAuth 2.1 Token
    if (std.mem.eql(u8, req.path, "/token") and std.mem.eql(u8, req.method, "POST")) {
        const grant = (try formGet(allocator, req.body, "grant_type")) orelse "";
        var cid = (try formGet(allocator, req.body, "client_id")) orelse "";
        var sec = (try formGet(allocator, req.body, "client_secret")) orelse "";
        if (req.header("authorization")) |ah| {
            if (try parseBasicClientCreds(allocator, ah)) |bc| {
                cid = bc.id;
                sec = bc.secret;
            }
        }
        if (std.mem.eql(u8, grant, "authorization_code")) {
            const code = (try formGet(allocator, req.body, "code")) orelse "";
            const ver = (try formGet(allocator, req.body, "code_verifier")) orelse "";
            const ruri = (try formGet(allocator, req.body, "redirect_uri")) orelse "";
            const tok_json = oauth.exchangeCode(allocator, cid, sec, code, ver, ruri) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "{{\"error\":\"invalid_grant\",\"error_description\":\"{s}\"}}", .{@errorName(err)});
                try sendResponse(allocator, writer, req, 400, "Bad Request", "application/json", &.{}, msg, false);
                return;
            };
            try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{.{ .name = "Cache-Control", .value = "no-store" }}, tok_json, false);
            return;
        }
        if (std.mem.eql(u8, grant, "refresh_token")) {
            const ref = (try formGet(allocator, req.body, "refresh_token")) orelse "";
            const tok_json = oauth.exchangeRefresh(allocator, cid, sec, ref) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "{{\"error\":\"invalid_grant\",\"error_description\":\"{s}\"}}", .{@errorName(err)});
                try sendResponse(allocator, writer, req, 400, "Bad Request", "application/json", &.{}, msg, false);
                return;
            };
            try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{.{ .name = "Cache-Control", .value = "no-store" }}, tok_json, false);
            return;
        }
        try sendResponse(allocator, writer, req, 400, "Bad Request", "application/json", &.{}, "{\"error\":\"unsupported_grant_type\"}", false);
        return;
    }

    // OAuth 2.1 Token revocation (RFC 7009)
    if (std.mem.eql(u8, req.path, "/revoke") and std.mem.eql(u8, req.method, "POST")) {
        if (req.body.len > max_web_form_bytes) {
            try sendResponse(allocator, writer, req, 413, "Payload Too Large", "application/json", &.{}, "{\"error\":\"request_too_large\"}", true);
            return;
        }
        const token = (try formGet(allocator, req.body, "token")) orelse "";
        var cid = (try formGet(allocator, req.body, "client_id")) orelse "";
        var sec = (try formGet(allocator, req.body, "client_secret")) orelse "";
        if (req.header("authorization")) |ah| {
            if (try parseBasicClientCreds(allocator, ah)) |bc| {
                cid = bc.id;
                sec = bc.secret;
            }
        }
        if (cid.len > 0) {
            if (oauth.findClient(cid)) |client| {
                if (client.client_secret.len > 0 and !auth.match(sec, client.client_secret)) {
                    try sendResponse(allocator, writer, req, 401, "Unauthorized", "application/json", &.{}, "{\"error\":\"invalid_client\"}", true);
                    return;
                }
            }
        }
        _ = oauth.revokeToken(token);
        try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{.{ .name = "Cache-Control", .value = "no-store" }}, "{}", true);
        return;
    }

    // /web/ Audit Console — local access only (keep /authorize reachable over tunnels).
    if (std.mem.eql(u8, req.path, "/web") or std.mem.startsWith(u8, req.path, "/web/")) {
        if (!isLocalRequest(req, peer)) {
            const local_url = try localDashboardUrlFromSvc(allocator, svc);
            const html = try web_mod.localOnlyPageHtml(allocator, local_url);
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/html; charset=utf-8", &web_security_headers, html, false);
            return;
        }
    }
    if (std.mem.eql(u8, req.path, "/web") or std.mem.eql(u8, req.path, "/web/")) {
        const sec_hdrs = web_security_headers;
        if (try sessions.getSession(allocator, req.header("cookie"))) |sess| {
            const rows = try collectTokenRows(allocator, oauth);
            const html = try web_mod.dashboardHtml(allocator, rt, svc.tasks, svc.gateway, sess.csrf, rows);
            try sendResponse(allocator, writer, req, 200, "OK", "text/html; charset=utf-8", &sec_hdrs, html, false);
        } else {
            const html = try web_mod.loginPageHtml(allocator, "");
            try sendResponse(allocator, writer, req, 200, "OK", "text/html; charset=utf-8", &sec_hdrs, html, false);
        }
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/events") and std.mem.eql(u8, req.method, "GET")) {
        const sess = (try sessions.getSession(allocator, req.header("cookie"))) orelse {
            try sendResponse(allocator, writer, req, 401, "Unauthorized", "text/plain", &web_security_headers, "Unauthorized", false);
            return;
        };
        try handleWebEvents(rt, svc, oauth, sessions, sess.csrf, writer);
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/login") and std.mem.eql(u8, req.method, "POST")) {
        if (req.body.len > max_web_form_bytes) {
            try sendResponse(allocator, writer, req, 413, "Payload Too Large", "text/html; charset=utf-8", &web_security_headers, "Payload too large", false);
            return;
        }
        const client_key = webClientKey(allocator, req, peer);
        if (throttle.throttled(client_key)) {
            const html = try web_mod.loginPageHtml(allocator, "Too many failed login attempts. Try again in a minute.");
            try sendResponse(allocator, writer, req, 429, "Too Many Requests", "text/html; charset=utf-8", &web_security_headers, html, false);
            return;
        }
        const pw = (try formGet(allocator, req.body, "password")) orelse "";
        if (!auth.match(pw, oauth.owner_token)) {
            throttle.fail(client_key);
            const html = try web_mod.loginPageHtml(allocator, "Invalid owner password.");
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/html; charset=utf-8", &web_security_headers, html, false);
            return;
        }
        throttle.clear(client_key);
        const sess = try sessions.create(allocator);
        const secure_cookie = if (req.header("x-forwarded-proto")) |proto| std.ascii.eqlIgnoreCase(std.mem.trim(u8, proto, " \t"), "https") else false;
        const cookie = try std.fmt.allocPrint(allocator, "eh_session={s}; Path=/web; HttpOnly; SameSite=Strict; Max-Age=43200{s}", .{
            sess.id,
            if (secure_cookie) "; Secure" else "",
        });
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{
            .{ .name = "Set-Cookie", .value = cookie },
            .{ .name = "Location", .value = "/web/" },
        }, "", false);
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/logout") and std.mem.eql(u8, req.method, "POST")) {
        if (!try webCsrfOk(allocator, sessions, req)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &web_security_headers, "Invalid CSRF token", false);
            return;
        }
        sessions.deleteHeader(req.header("cookie"));
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{
            .{ .name = "Set-Cookie", .value = "eh_session=; Path=/web; Max-Age=0; HttpOnly; SameSite=Strict" },
            .{ .name = "Location", .value = "/web/" },
        }, "", false);
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/tasks/kill") and std.mem.eql(u8, req.method, "POST")) {
        if (!try webCsrfOk(allocator, sessions, req)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &web_security_headers, "Invalid CSRF token", false);
            return;
        }
        const id = (try formGet(allocator, req.body, "id")) orelse "";
        _ = svc.tasks.manageTask(allocator, null, "kill", id, null) catch {};
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{.{ .name = "Location", .value = "/web/" }}, "", false);
        return;
    }
    if ((std.mem.eql(u8, req.path, "/web/approve") or std.mem.eql(u8, req.path, "/web/deny")) and std.mem.eql(u8, req.method, "POST")) {
        if (!try webCsrfOk(allocator, sessions, req)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &web_security_headers, "Invalid CSRF token", false);
            return;
        }
        const approve = std.mem.eql(u8, req.path, "/web/approve");
        const scope = (try formGet(allocator, req.body, "scope")) orelse "";
        const id = (try formGet(allocator, req.body, "approval_id")) orelse "";
        const ok = if (approve and std.mem.eql(u8, scope, "session"))
            rt.decideApprovalForSession(id)
        else
            rt.decideApproval(id, approve);
        if (!ok) {
            std.debug.print("extra-hands: approval decision ignored (not found or expired) | id={s} | approve={} | scope={s}\n", .{ id, approve, scope });
        }
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{.{ .name = "Location", .value = "/web/" }}, "", false);
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/session-allow/revoke") and std.mem.eql(u8, req.method, "POST")) {
        if (!try webCsrfOk(allocator, sessions, req)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &web_security_headers, "Invalid CSRF token", false);
            return;
        }
        const sess = (try formGet(allocator, req.body, "session")) orelse "";
        const reason = (try formGet(allocator, req.body, "reason")) orelse "";
        _ = rt.revokeSessionAllow(sess, reason);
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{.{ .name = "Location", .value = "/web/" }}, "", false);
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/project-notes/clear") and std.mem.eql(u8, req.method, "POST")) {
        if (!try webCsrfOk(allocator, sessions, req)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &web_security_headers, "Invalid CSRF token", false);
            return;
        }
        _ = rt.memClear(runtime_mod.project_scope);
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{.{ .name = "Location", .value = "/web/" }}, "", false);
        return;
    }
    if (std.mem.eql(u8, req.path, "/web/tokens/revoke") and std.mem.eql(u8, req.method, "POST")) {
        if (!try webCsrfOk(allocator, sessions, req)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "text/plain", &web_security_headers, "Invalid CSRF token", false);
            return;
        }
        const client_id = (try formGet(allocator, req.body, "client_id")) orelse "";
        _ = oauth.revokeClientTokens(client_id);
        try sendResponse(allocator, writer, req, 302, "Found", "text/plain", &.{.{ .name = "Location", .value = "/web/" }}, "", false);
        return;
    }

    // Streamable MCP endpoint (/mcp)
    if (std.mem.eql(u8, req.path, "/mcp")) {
        if (!hostAllowed(req.header("host"), rt.cfg.public_base_url)) {
            try sendResponse(allocator, writer, req, 403, "Forbidden", "application/json", &.{}, "{\"error\":\"forbidden_host\"}", true);
            return;
        }
        const mcp_sid = req.header("mcp-session-id");
        const raw_sid: []const u8 = if (mcp_sid) |s| (if (s.len > 0) s else "http-local") else "http-local";
        const header_sid: []const u8 = if (std.mem.eql(u8, raw_sid, runtime_mod.project_scope)) "http-local" else raw_sid;
        var scope: []const u8 = header_sid;
        if (require_oauth or oauth.static_bearer != null) {
            const auth_hdr = req.header("authorization") orelse "";
            const is_bearer = std.ascii.startsWithIgnoreCase(auth_hdr, "Bearer ");
            const token = if (is_bearer) std.mem.trim(u8, auth_hdr[7..], " \t") else "";
            if (try oauth.validateBearer(allocator, token)) |owner| {
                scope = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ owner, header_sid });
            } else if (require_oauth) {
                const www = try std.fmt.allocPrint(allocator, "Bearer error=\"invalid_token\", resource_metadata=\"{s}/.well-known/oauth-protected-resource\"", .{issuer});
                try sendResponse(allocator, writer, req, 401, "Unauthorized", "application/json", &.{.{ .name = "WWW-Authenticate", .value = www }}, "{\"error\":\"unauthorized\"}", true);
                return;
            }
        }
        if (std.mem.eql(u8, req.method, "GET")) {
            const accept = req.header("accept") orelse "";
            if (std.mem.indexOf(u8, accept, "text/event-stream") == null) {
                try sendResponse(allocator, writer, req, 406, "Not Acceptable", "application/json", &.{}, "{\"error\":\"text_event_stream_required\"}", require_oauth);
                return;
            }
            if (!sessions.acquireLive()) {
                try sendResponse(allocator, writer, req, 503, "Service Unavailable", "text/plain", &.{}, "Too many live streams", false);
                return;
            }
            defer sessions.releaseLive();
            try writer.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n");
            try writer.flush();
            var last_rev: u64 = if (svc.gateway) |gw| gw.revision() else 0;
            var idle_ms: u64 = 0;
            while (idle_ms < 10 * 60 * 1000) {
                rt.io.sleep(Io.Duration.fromMilliseconds(15_000), .awake) catch break;
                idle_ms += 15_000;
                const now_rev: u64 = if (svc.gateway) |gw| gw.revision() else 0;
                if (now_rev != last_rev) {
                    last_rev = now_rev;
                    writer.writeAll("event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n") catch break;
                } else {
                    writer.writeAll(": keepalive\n\n") catch break;
                }
                writer.flush() catch break;
            }
            return;
        }
        if (std.mem.eql(u8, req.method, "POST")) {
            const resp = try handleMcpJsonRpc(allocator, rt, svc, scope, req.body);
            if (resp.len == 0) {
                try sendResponse(allocator, writer, req, 202, "Accepted", "application/json", &.{}, "", require_oauth);
            } else {
                try sendResponse(allocator, writer, req, 200, "OK", "application/json", &.{.{ .name = "Mcp-Session-Id", .value = header_sid }}, resp, require_oauth);
            }
            return;
        }
        if (std.mem.eql(u8, req.method, "DELETE")) {
            try sendResponse(allocator, writer, req, 200, "OK", "text/plain", &.{}, "", require_oauth);
            return;
        }
        try sendResponse(allocator, writer, req, 405, "Method Not Allowed", "text/plain", &.{}, "Method Not Allowed", require_oauth);
        return;
    }

    try sendResponse(allocator, writer, req, 404, "Not Found", "text/plain", &.{}, "Not Found", false);
}

test "readRequest keeps the body buffered and parses headers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const raw =
        "POST /mcp HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:7676\r\n" ++
        "Content-Length: 4\r\n" ++
        "\r\n" ++
        "test";
    var reader = Io.Reader.fixed(raw);
    const req = (try readRequest(a, &reader)).?;
    try std.testing.expectEqualStrings("POST", req.method);
    try std.testing.expectEqualStrings("/mcp", req.path);
    try std.testing.expectEqualStrings("test", req.body);
}

test "hostAllowed accepts loopback and exact public host" {
    try std.testing.expect(hostAllowed("127.0.0.1:7676", null));
    try std.testing.expect(hostAllowed("localhost:7676", null));
    try std.testing.expect(!hostAllowed("evil.example.com", null));
    try std.testing.expect(hostAllowed("space.example.com", "https://space.example.com"));
    try std.testing.expect(hostAllowed("space.example.com:443", "https://space.example.com"));
    try std.testing.expect(!hostAllowed("other.example.com", "https://space.example.com"));
}

test "foreignOrigin normalizes default ports and matches public URL" {
    const origin_pub = [_]Header{.{ .name = "origin", .value = "https://show.example.com" }};
    const origin_pub_443 = [_]Header{.{ .name = "origin", .value = "https://show.example.com:443" }};
    const host_loop = [_]Header{.{ .name = "host", .value = "127.0.0.1:7678" }};
    const host_pub = [_]Header{.{ .name = "host", .value = "show.example.com" }};
    const host_evil = [_]Header{.{ .name = "host", .value = "evil.example.com" }};
    const origin_evil = [_]Header{.{ .name = "origin", .value = "https://evil.example.com" }};

    const r_tunnel = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &host_loop, .body = "" };
    var headers_both: [2]Header = .{ host_loop[0], origin_pub[0] };
    const r_both = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &headers_both, .body = "" };
    try std.testing.expect(!foreignOrigin(r_tunnel, "https://show.example.com"));
    try std.testing.expect(!foreignOrigin(r_both, "https://show.example.com"));
    headers_both[1] = origin_pub_443[0];
    try std.testing.expect(!foreignOrigin(r_both, "https://show.example.com"));

    const r_no_public = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &headers_both, .body = "" };
    try std.testing.expect(foreignOrigin(r_no_public, null));

    var headers_same: [2]Header = .{ host_pub[0], origin_pub[0] };
    const r_same = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &headers_same, .body = "" };
    try std.testing.expect(!foreignOrigin(r_same, null));

    var headers_evil: [2]Header = .{ host_pub[0], origin_evil[0] };
    const r_evil = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &headers_evil, .body = "" };
    try std.testing.expect(foreignOrigin(r_evil, "https://show.example.com"));
    headers_evil[0] = host_evil[0];
    headers_evil[1].value = "https://other.example.com";
    try std.testing.expect(foreignOrigin(r_evil, "https://show.example.com"));

    // Loopback aliases on the same port (127.0.0.1 vs localhost)
    var headers_loop: [2]Header = .{
        .{ .name = "host", .value = "127.0.0.1:7678" },
        .{ .name = "origin", .value = "http://localhost:7678" },
    };
    const r_loop = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &headers_loop, .body = "" };
    try std.testing.expect(!foreignOrigin(r_loop, null));

    // Loopback different port still rejected
    headers_loop[1].value = "http://localhost:9999";
    try std.testing.expect(foreignOrigin(r_loop, null));

    // Exact same local origin & host
    headers_loop[1].value = "http://127.0.0.1:7678";
    try std.testing.expect(!foreignOrigin(r_loop, null));

    // X-Forwarded-Host match when public_base_url is unset
    var headers_xfh: [3]Header = .{
        .{ .name = "host", .value = "127.0.0.1:7678" },
        .{ .name = "origin", .value = "https://show.example.com" },
        .{ .name = "x-forwarded-host", .value = "show.example.com" },
    };
    const r_xfh = Request{ .method = "POST", .target = "/web/login", .path = "/web/login", .query = "", .headers = &headers_xfh, .body = "" };
    try std.testing.expect(!foreignOrigin(r_xfh, null));
}

test "isLocalRequest rejects proxy headers, non-loopback hosts, and non-loopback peers" {
    const loop_peer: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 5000 } };
    const ext_peer: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 203, 0, 113, 10 }, .port = 5000 } };

    const h_local = [_]Header{.{ .name = "host", .value = "localhost:7676" }};
    const r_local = Request{ .method = "GET", .target = "/web/", .path = "/web/", .query = "", .headers = &h_local, .body = "" };
    try std.testing.expect(isLocalRequest(r_local, loop_peer));
    try std.testing.expect(!isLocalRequest(r_local, ext_peer));

    const h_pub = [_]Header{.{ .name = "host", .value = "show.example.com" }};
    const r_pub = Request{ .method = "GET", .target = "/web/", .path = "/web/", .query = "", .headers = &h_pub, .body = "" };
    try std.testing.expect(!isLocalRequest(r_pub, loop_peer));

    const h_cf = [_]Header{
        .{ .name = "host", .value = "127.0.0.1:7676" },
        .{ .name = "cf-connecting-ip", .value = "1.2.3.4" },
    };
    const r_cf = Request{ .method = "GET", .target = "/web/", .path = "/web/", .query = "", .headers = &h_cf, .body = "" };
    try std.testing.expect(!isLocalRequest(r_cf, loop_peer));

    const h_fwd = [_]Header{
        .{ .name = "host", .value = "127.0.0.1:7676" },
        .{ .name = "forwarded", .value = "for=1.2.3.4" },
    };
    const r_fwd = Request{ .method = "GET", .target = "/web/", .path = "/web/", .query = "", .headers = &h_fwd, .body = "" };
    try std.testing.expect(!isLocalRequest(r_fwd, loop_peer));
}
