const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const auth = @import("../auth.zig");
const web = @import("web.zig");

const pending_ttl_seconds: i64 = 300;
const code_ttl_seconds: i64 = 300;
/// Refresh tokens (and therefore ChatGPT connector sessions) stay valid for 30 days.
const refresh_ttl_seconds: i64 = 30 * 24 * 60 * 60;

fn hasCrlf(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") != null;
}

fn appendUrlEncoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        const unreserved = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            try out.append(allocator, c);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[c >> 4], hex[c & 0x0F] });
        }
    }
}

pub const Client = struct {
    client_id: []const u8,
    client_secret: []const u8 = "",
    client_name: []const u8 = "",
    redirect_uris: []const []const u8,
    token_endpoint_auth_method: []const u8 = "none",
};

pub const PendingAuth = struct {
    txn_id: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    code_challenge: []const u8,
    state: []const u8,
    resource: []const u8,
    expires_at: i64,
};

pub const AuthCode = struct {
    code: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    code_challenge: []const u8,
    expires_at: i64,
    used: bool = false,
};

pub const Token = struct {
    access_token: []const u8,
    refresh_token: []const u8,
    client_id: []const u8,
    expires_at: i64,
    refresh_expires_at: i64,
};

pub const Provider = struct {
    allocator: std.mem.Allocator,
    io: Io,
    owner_token: []const u8,
    static_bearer: ?[]const u8,
    extra_redirects: []const []const u8,
    state_path: []const u8,
    mutex: std.Io.Mutex = .init,
    clients: std.ArrayList(Client) = .empty,
    pending: std.ArrayList(PendingAuth) = .empty,
    codes: std.ArrayList(AuthCode) = .empty,
    tokens: std.ArrayList(Token) = .empty,

    fn lock(self: *const Provider) void {
        const mut: *std.Io.Mutex = @constCast(&self.mutex);
        mut.lockUncancelable(self.io);
    }

    fn unlock(self: *const Provider) void {
        const mut: *std.Io.Mutex = @constCast(&self.mutex);
        mut.unlock(self.io);
    }

    fn pruneLocked(self: *Provider, now: i64) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].expires_at <= now) {
                const old = self.pending.orderedRemove(i);
                self.allocator.free(old.txn_id);
                self.allocator.free(old.client_id);
                self.allocator.free(old.redirect_uri);
                self.allocator.free(old.code_challenge);
                self.allocator.free(old.state);
                self.allocator.free(old.resource);
            } else {
                i += 1;
            }
        }
        i = 0;
        while (i < self.codes.items.len) {
            if (self.codes.items[i].used or self.codes.items[i].expires_at <= now) {
                const old = self.codes.orderedRemove(i);
                self.allocator.free(old.code);
                self.allocator.free(old.client_id);
                self.allocator.free(old.redirect_uri);
                self.allocator.free(old.code_challenge);
            } else {
                i += 1;
            }
        }
        i = 0;
        while (i < self.tokens.items.len) {
            if (self.tokens.items[i].refresh_expires_at <= now) {
                const old = self.tokens.orderedRemove(i);
                self.allocator.free(old.access_token);
                self.allocator.free(old.refresh_token);
                self.allocator.free(old.client_id);
            } else {
                i += 1;
            }
        }
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io: Io,
        owner_token: []const u8,
        static_bearer: ?[]const u8,
        extra_redirects: []const []const u8,
        state_path: []const u8,
    ) !Provider {
        var p = Provider{
            .allocator = allocator,
            .io = io,
            .owner_token = try allocator.dupe(u8, owner_token),
            .static_bearer = if (static_bearer) |b| (if (b.len > 0) try allocator.dupe(u8, b) else null) else null,
            .extra_redirects = extra_redirects,
            .state_path = try allocator.dupe(u8, state_path),
        };
        p.loadState() catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.debug.print("oauth: warning: failed to load state from {s}: {s}\n", .{ state_path, @errorName(err) }),
        };
        return p;
    }

    pub fn deinit(self: *Provider) void {
        self.allocator.free(self.owner_token);
        if (self.static_bearer) |b| self.allocator.free(b);
        self.allocator.free(self.state_path);
        self.clients.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.codes.deinit(self.allocator);
        self.tokens.deinit(self.allocator);
    }

    fn randHex(self: *Provider, comptime n: usize) ![]const u8 {
        var bytes: [n]u8 = undefined;
        self.io.random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        return self.allocator.dupe(u8, &hex);
    }

    fn nowSec(self: *const Provider) i64 {
        return @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));
    }

    pub fn redirectAllowed(self: *const Provider, raw: []const u8) bool {
        const parsed = std.Uri.parse(raw) catch return false;
        const scheme = parsed.scheme;
        const host_comp = parsed.host orelse return false;
        const host = switch (host_comp) {
            .raw => |r| r,
            .percent_encoded => |pe| pe,
        };
        const path = switch (parsed.path) {
            .raw => |r| r,
            .percent_encoded => |pe| pe,
        };

        // Loopback always allowed (http or https).
        if (std.ascii.eqlIgnoreCase(host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.eqlIgnoreCase(host, "[::1]") or std.ascii.eqlIgnoreCase(host, "::1")) {
            return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
        }
        // Non-loopback must be https.
        if (!std.ascii.eqlIgnoreCase(scheme, "https")) return false;

        // Gemini built-in redirects.
        if (std.ascii.startsWithIgnoreCase(host, "oauth-redirect") and std.ascii.endsWithIgnoreCase(host, ".googleusercontent.com")) {
            return true;
        }
        // ChatGPT built-in redirects.
        if (std.ascii.eqlIgnoreCase(host, "chatgpt.com")) {
            if (std.mem.eql(u8, path, "/connector_platform_oauth_redirect") or std.mem.startsWith(u8, path, "/connector/oauth/")) {
                return true;
            }
        }
        // Claude built-in redirect.
        if (std.ascii.eqlIgnoreCase(host, "claude.ai") and std.mem.eql(u8, path, "/api/mcp/auth_callback")) {
            return true;
        }
        // Muse (Meta AI) built-in redirect.
        if (std.ascii.eqlIgnoreCase(host, "agent.meta.ai") and std.mem.eql(u8, path, "/api/hatch/oauth/callback")) {
            return true;
        }
        // User-configured oauthAllowedHosts (host, host/path, host/path/).
        for (self.extra_redirects) |entry| {
            if (std.mem.indexOfScalar(u8, entry, '/')) |slash| {
                const eh = entry[0..slash];
                const ep = entry[slash..];
                if (!std.ascii.eqlIgnoreCase(host, eh)) continue;
                if (std.mem.endsWith(u8, ep, "/")) {
                    if (std.mem.startsWith(u8, path, ep)) return true;
                } else {
                    if (std.mem.eql(u8, path, ep)) return true;
                }
            } else {
                if (std.ascii.eqlIgnoreCase(host, entry)) return true;
            }
        }
        return false;
    }

    pub fn registerClientJson(self: *Provider, allocator: std.mem.Allocator, body: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidRequest;
        const obj = parsed.value.object;

        const auth_method: []const u8 = if (obj.get("token_endpoint_auth_method")) |v| (if (v == .string) v.string else "none") else "none";
        if (!std.mem.eql(u8, auth_method, "none") and !std.mem.eql(u8, auth_method, "client_secret_post") and !std.mem.eql(u8, auth_method, "client_secret_basic")) {
            return error.UnsupportedAuthMethod;
        }

        var redirects: std.ArrayList([]const u8) = .empty;
        const ruris = obj.get("redirect_uris") orelse return error.MissingRedirectUris;
        if (ruris != .array or ruris.array.items.len == 0) return error.MissingRedirectUris;
        for (ruris.array.items) |item| {
            if (item != .string) return error.InvalidRedirectUri;
            if (!self.redirectAllowed(item.string)) return error.RedirectNotAllowed;
            try redirects.append(self.allocator, try self.allocator.dupe(u8, item.string));
        }

        while (self.clients.items.len >= 64) {
            const old = self.clients.orderedRemove(0);
            self.allocator.free(old.client_id);
            self.allocator.free(old.client_secret);
            self.allocator.free(old.client_name);
            self.allocator.free(old.token_endpoint_auth_method);
            for (old.redirect_uris) |ru| self.allocator.free(ru);
            if (old.redirect_uris.len > 0) self.allocator.free(old.redirect_uris);
        }
        const client_id = try self.randHex(16);
        const client_secret = if (!std.mem.eql(u8, auth_method, "none")) try self.randHex(24) else "";
        const client_name = if (obj.get("client_name")) |v| (if (v == .string) try self.allocator.dupe(u8, v.string) else "") else "";

        try self.clients.append(self.allocator, .{
            .client_id = client_id,
            .client_secret = client_secret,
            .client_name = client_name,
            .redirect_uris = try redirects.toOwnedSlice(self.allocator),
            .token_endpoint_auth_method = try self.allocator.dupe(u8, auth_method),
        });
        self.saveState() catch |err| {
            std.debug.print("oauth: warning: failed to save state to {s}: {s}\n", .{ self.state_path, @errorName(err) });
        };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"client_id\":");
        try config.appendJsonString(allocator, &out, client_id);
        if (client_secret.len > 0) {
            try out.appendSlice(allocator, ",\"client_secret\":");
            try config.appendJsonString(allocator, &out, client_secret);
        }
        try out.appendSlice(allocator, ",\"client_name\":");
        try config.appendJsonString(allocator, &out, client_name);
        try out.appendSlice(allocator, ",\"token_endpoint_auth_method\":");
        try config.appendJsonString(allocator, &out, auth_method);
        try out.appendSlice(allocator, ",\"redirect_uris\":[");
        for (self.clients.items[self.clients.items.len - 1].redirect_uris, 0..) |ru, i| {
            if (i > 0) try out.append(allocator, ',');
            try config.appendJsonString(allocator, &out, ru);
        }
        try out.appendSlice(allocator, "]}");
        return out.toOwnedSlice(allocator);
    }

    pub fn findClient(self: *const Provider, id: []const u8) ?Client {
        for (self.clients.items) |c| {
            if (std.mem.eql(u8, c.client_id, id)) return c;
        }
        return null;
    }

    pub fn beginAuthorize(self: *Provider, client_id: []const u8, redirect_uri: []const u8, challenge: []const u8, method: []const u8, state: []const u8, resource: []const u8) ![]const u8 {
        if (hasCrlf(state)) return error.InvalidState;
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        self.pruneLocked(now);
        const client = self.findClient(client_id) orelse return error.UnknownClient;
        var matched = false;
        for (client.redirect_uris) |ru| {
            if (std.mem.eql(u8, ru, redirect_uri)) matched = true;
        }
        if (!matched or !self.redirectAllowed(redirect_uri)) return error.InvalidRedirectUri;
        if (!std.mem.eql(u8, method, "S256") or challenge.len == 0) return error.PkceS256Required;

        while (self.pending.items.len >= 64) {
            const old = self.pending.orderedRemove(0);
            self.allocator.free(old.txn_id);
            self.allocator.free(old.client_id);
            self.allocator.free(old.redirect_uri);
            self.allocator.free(old.code_challenge);
            self.allocator.free(old.state);
            self.allocator.free(old.resource);
        }
        const txn_id = try self.randHex(12);
        try self.pending.append(self.allocator, .{
            .txn_id = txn_id,
            .client_id = try self.allocator.dupe(u8, client_id),
            .redirect_uri = try self.allocator.dupe(u8, redirect_uri),
            .code_challenge = try self.allocator.dupe(u8, challenge),
            .state = try self.allocator.dupe(u8, state),
            .resource = try self.allocator.dupe(u8, resource),
            .expires_at = now + pending_ttl_seconds,
        });
        return txn_id;
    }

    pub fn approve(self: *Provider, allocator: std.mem.Allocator, txn_id: []const u8, password: []const u8) ![]u8 {
        if (!auth.match(password, self.owner_token)) return error.InvalidOwnerPassword;
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        self.pruneLocked(now);
        for (self.pending.items, 0..) |p, idx| {
            if (!std.mem.eql(u8, p.txn_id, txn_id)) continue;
            const pend = self.pending.orderedRemove(idx);
            defer {
                self.allocator.free(pend.txn_id);
                self.allocator.free(pend.state);
                self.allocator.free(pend.resource);
            }
            const code = try self.randHex(16);
            try self.codes.append(self.allocator, .{
                .code = code,
                .client_id = pend.client_id,
                .redirect_uri = pend.redirect_uri,
                .code_challenge = pend.code_challenge,
                .expires_at = now + code_ttl_seconds,
            });
            const sep = if (std.mem.indexOfScalar(u8, pend.redirect_uri, '?') != null) "&" else "?";
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, pend.redirect_uri);
            try out.appendSlice(allocator, sep);
            try out.appendSlice(allocator, "code=");
            try out.appendSlice(allocator, code);
            if (pend.state.len > 0) {
                try out.appendSlice(allocator, "&state=");
                try appendUrlEncoded(allocator, &out, pend.state);
            }
            return out.toOwnedSlice(allocator);
        }
        return error.TransactionNotFound;
    }

    fn verifyPkceS256(verifier: []const u8, challenge: []const u8) bool {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
        var b64_buf: [64]u8 = undefined;
        const encoded = std.base64.url_safe_no_pad.Encoder.encode(&b64_buf, &digest);
        return auth.match(encoded, challenge);
    }

    pub fn exchangeCode(self: *Provider, allocator: std.mem.Allocator, client_id: []const u8, client_secret: []const u8, code: []const u8, verifier: []const u8, redirect_uri: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        const client = self.findClient(client_id) orelse return error.InvalidClient;
        if (client.client_secret.len > 0 and !auth.match(client_secret, client.client_secret)) {
            return error.InvalidClient;
        }
        for (self.codes.items) |*c| {
            if (!std.mem.eql(u8, c.code, code)) continue;
            if (c.used) return error.CodeAlreadyUsed;
            if (c.expires_at <= now) return error.CodeExpired;
            if (!std.mem.eql(u8, c.client_id, client_id)) return error.InvalidGrant;
            if (redirect_uri.len > 0 and !std.mem.eql(u8, c.redirect_uri, redirect_uri)) return error.InvalidGrant;
            if (!verifyPkceS256(verifier, c.code_challenge)) return error.InvalidGrant;
            c.used = true;
            self.pruneLocked(now);
            return self.issueTokensLocked(allocator, client_id, now);
        }
        return error.InvalidGrant;
    }

    pub fn exchangeRefresh(self: *Provider, allocator: std.mem.Allocator, client_id: []const u8, client_secret: []const u8, refresh: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        self.pruneLocked(now);
        const client = self.findClient(client_id) orelse return error.InvalidClient;
        if (client.client_secret.len > 0 and !auth.match(client_secret, client.client_secret)) {
            return error.InvalidClient;
        }
        for (self.tokens.items, 0..) |t, idx| {
            if (std.mem.eql(u8, t.refresh_token, refresh) and std.mem.eql(u8, t.client_id, client_id)) {
                const old = self.tokens.orderedRemove(idx);
                self.allocator.free(old.access_token);
                self.allocator.free(old.refresh_token);
                self.allocator.free(old.client_id);
                return self.issueTokensLocked(allocator, client_id, now);
            }
        }
        return error.InvalidGrant;
    }

    fn issueTokensLocked(self: *Provider, allocator: std.mem.Allocator, client_id: []const u8, now: i64) ![]u8 {
        const access = try self.randHex(24);
        const refresh = try self.randHex(24);
        const expires_in: i64 = 3600;
        try self.tokens.append(self.allocator, .{
            .access_token = access,
            .refresh_token = refresh,
            .client_id = try self.allocator.dupe(u8, client_id),
            .expires_at = now + expires_in,
            .refresh_expires_at = now + refresh_ttl_seconds,
        });
        self.saveState() catch |err| {
            std.debug.print("oauth: warning: failed to save state to {s}: {s}\n", .{ self.state_path, @errorName(err) });
        };
        return std.fmt.allocPrint(
            allocator,
            "{{\"access_token\":\"{s}\",\"token_type\":\"Bearer\",\"expires_in\":{d},\"refresh_token\":\"{s}\"}}",
            .{ access, expires_in, refresh },
        );
    }

    /// Validates an Authorization: Bearer token against static bearer token and OAuth access tokens.
    /// Returns an allocator-owned copy of the claim scope/owner string if valid, null otherwise.
    /// The returned slice outlives the provider lock so concurrent token pruning cannot free it.
    pub fn validateBearer(self: *const Provider, allocator: std.mem.Allocator, token: []const u8) !?[]u8 {
        if (self.static_bearer) |sb| {
            if (auth.match(token, sb)) return try allocator.dupe(u8, "static-bearer");
        }
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        for (self.tokens.items) |t| {
            if (auth.match(token, t.access_token) and t.expires_at > now) {
                return try allocator.dupe(u8, t.client_id);
            }
        }
        return null;
    }

    /// Revokes a token by access_token or refresh_token (RFC 7009 style). Returns true if removed.
    pub fn revokeToken(self: *Provider, token: []const u8) bool {
        if (token.len == 0) return false;
        self.lock();
        defer self.unlock();
        var removed = false;
        var i: usize = 0;
        while (i < self.tokens.items.len) {
            const t = self.tokens.items[i];
            if (auth.match(token, t.access_token) or auth.match(token, t.refresh_token)) {
                const old = self.tokens.orderedRemove(i);
                self.allocator.free(old.access_token);
                self.allocator.free(old.refresh_token);
                self.allocator.free(old.client_id);
                removed = true;
            } else {
                i += 1;
            }
        }
        if (removed) {
            self.saveState() catch |err| {
                std.debug.print("oauth: warning: failed to save state to {s}: {s}\n", .{ self.state_path, @errorName(err) });
            };
        }
        return removed;
    }

    /// Revokes every token issued to `client_id`. Returns the number removed.
    pub fn revokeClientTokens(self: *Provider, client_id: []const u8) usize {
        if (client_id.len == 0) return 0;
        self.lock();
        defer self.unlock();
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.tokens.items.len) {
            if (std.mem.eql(u8, self.tokens.items[i].client_id, client_id)) {
                const old = self.tokens.orderedRemove(i);
                self.allocator.free(old.access_token);
                self.allocator.free(old.refresh_token);
                self.allocator.free(old.client_id);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) {
            self.saveState() catch |err| {
                std.debug.print("oauth: warning: failed to save state to {s}: {s}\n", .{ self.state_path, @errorName(err) });
            };
        }
        return removed;
    }

    /// Revokes every issued token. Returns the number removed.
    pub fn revokeAllTokens(self: *Provider) usize {
        self.lock();
        defer self.unlock();
        const removed = self.tokens.items.len;
        for (self.tokens.items) |t| {
            self.allocator.free(t.access_token);
            self.allocator.free(t.refresh_token);
            self.allocator.free(t.client_id);
        }
        self.tokens.clearRetainingCapacity();
        if (removed > 0) {
            self.saveState() catch |err| {
                std.debug.print("oauth: warning: failed to save state to {s}: {s}\n", .{ self.state_path, @errorName(err) });
            };
        }
        return removed;
    }

    pub const TokenSnapshot = struct {
        client_id: []const u8,
        client_name: []const u8,
        access_expires_at: i64,
        refresh_expires_at: i64,
    };

    pub fn tokensHash(self: *const Provider) u64 {
        self.lock();
        defer self.unlock();
        var h = std.hash.Wyhash.init(0);
        for (self.tokens.items) |t| {
            h.update(t.client_id);
            h.update(std.mem.asBytes(&t.expires_at));
            h.update(std.mem.asBytes(&t.refresh_expires_at));
        }
        return h.final();
    }

    /// Returns a snapshot of active tokens for the `/web/` dashboard (never exposes token values).
    pub fn snapshotTokens(self: *const Provider, allocator: std.mem.Allocator) ![]TokenSnapshot {
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        var out: std.ArrayList(TokenSnapshot) = .empty;
        for (self.tokens.items) |t| {
            if (t.refresh_expires_at <= now) continue;
            var cname: []const u8 = "";
            for (self.clients.items) |c| {
                if (std.mem.eql(u8, c.client_id, t.client_id)) {
                    cname = c.client_name;
                    break;
                }
            }
            try out.append(allocator, .{
                .client_id = try allocator.dupe(u8, t.client_id),
                .client_name = try allocator.dupe(u8, cname),
                .access_expires_at = t.expires_at,
                .refresh_expires_at = t.refresh_expires_at,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn metadataJson(self: *const Provider, allocator: std.mem.Allocator, issuer: []const u8) ![]u8 {
        _ = self;
        const base = std.mem.trimEnd(u8, issuer, "/");
        return std.fmt.allocPrint(
            allocator,
            "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/authorize\",\"token_endpoint\":\"{s}/token\",\"registration_endpoint\":\"{s}/register\",\"response_types_supported\":[\"code\"],\"grant_types_supported\":[\"authorization_code\",\"refresh_token\"],\"code_challenge_methods_supported\":[\"S256\"],\"token_endpoint_auth_methods_supported\":[\"none\",\"client_secret_post\",\"client_secret_basic\"]}}",
            .{ base, base, base, base },
        );
    }

    pub fn protectedResourceJson(allocator: std.mem.Allocator, issuer: []const u8) ![]u8 {
        const base = std.mem.trimEnd(u8, issuer, "/");
        return std.fmt.allocPrint(
            allocator,
            "{{\"resource\":\"{s}/mcp\",\"authorization_servers\":[\"{s}\"],\"bearer_methods_supported\":[\"header\"]}}",
            .{ base, base },
        );
    }

    pub fn approvalPageHtml(allocator: std.mem.Allocator, txn_id: []const u8, err_msg: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator,
            "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
            "<title>Authorize Extra Hands</title>",
        );
        try out.appendSlice(allocator, web.favicon_link);
        try out.appendSlice(allocator, "<style>");
        try out.appendSlice(allocator, web.base_css);
        try out.appendSlice(allocator, "</style>");
        try out.appendSlice(allocator, web.theme_head_script);
        try out.appendSlice(allocator,
            "</head><body>" ++
            "<button class=\"toggle-btn theme-toggle\" id=\"theme-toggle\" type=\"button\" aria-pressed=\"false\">Dark</button>" ++
            "<main class=\"auth-wrap\"><section class=\"auth-card\">" ++
            "<span class=\"pill-ink\">OAuth 2.1</span>" ++
            "<h1>Authorize Extra Hands</h1>" ++
            "<p>Enter the owner password printed by <span class=\"code-chip\">extra-hands password</span> to connect this MCP client.</p>",
        );
        if (err_msg.len > 0) {
            try out.appendSlice(allocator, "<div class=\"err-box\" role=\"alert\">");
            try web.appendHtmlEscaped(allocator, &out, err_msg);
            try out.appendSlice(allocator, "</div>");
        }
        try out.appendSlice(allocator, "<form method=\"POST\" action=\"/authorize\"><input type=\"hidden\" name=\"txn\" value=\"");
        try web.appendHtmlEscaped(allocator, &out, txn_id);
        try out.appendSlice(allocator,
            "\"><label class=\"field-label\" for=\"password\">Owner password</label>" ++
            "<input class=\"input\" id=\"password\" type=\"password\" name=\"password\" placeholder=\"Enter owner password\" autofocus required>" ++
            "<button class=\"btn btn-primary\" type=\"submit\" style=\"width:100%\">Approve</button>" ++
            "</form></section></main>" ++
            "<footer class=\"footer\"><div class=\"footer-inner\">" ++
            "<span class=\"label\">Extra Hands &middot; Authorization</span>" ++
            "<span>PKCE S256 required &middot; Token requests expire after 5 minutes</span>" ++
            "</div></footer>",
        );
        try out.appendSlice(allocator, web.theme_toggle_script);
        try out.appendSlice(allocator, "</body></html>");
        return out.toOwnedSlice(allocator);
    }

    fn saveState(self: *Provider) !void {
        if (std.fs.path.dirname(self.state_path)) |d| {
            Io.Dir.createDirPath(Io.Dir.cwd(), self.io, d) catch {};
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, "{\"clients\":[");
        for (self.clients.items, 0..) |c, i| {
            if (i > 0) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "{\"client_id\":");
            try config.appendJsonString(self.allocator, &out, c.client_id);
            try out.appendSlice(self.allocator, ",\"client_secret\":");
            try config.appendJsonString(self.allocator, &out, c.client_secret);
            try out.appendSlice(self.allocator, ",\"client_name\":");
            try config.appendJsonString(self.allocator, &out, c.client_name);
            try out.appendSlice(self.allocator, ",\"token_endpoint_auth_method\":");
            try config.appendJsonString(self.allocator, &out, c.token_endpoint_auth_method);
            try out.appendSlice(self.allocator, ",\"redirect_uris\":[");
            for (c.redirect_uris, 0..) |ru, j| {
                if (j > 0) try out.append(self.allocator, ',');
                try config.appendJsonString(self.allocator, &out, ru);
            }
            try out.appendSlice(self.allocator, "]}");
        }
        try out.appendSlice(self.allocator, "],\"tokens\":[");
        for (self.tokens.items, 0..) |t, i| {
            if (i > 0) try out.append(self.allocator, ',');
            try out.appendSlice(self.allocator, "{\"access_token\":");
            try config.appendJsonString(self.allocator, &out, t.access_token);
            try out.appendSlice(self.allocator, ",\"refresh_token\":");
            try config.appendJsonString(self.allocator, &out, t.refresh_token);
            try out.appendSlice(self.allocator, ",\"client_id\":");
            try config.appendJsonString(self.allocator, &out, t.client_id);
            const exp = try std.fmt.allocPrint(self.allocator, ",\"expires_at\":{d},\"refresh_expires_at\":{d}}}", .{ t.expires_at, t.refresh_expires_at });
            defer self.allocator.free(exp);
            try out.appendSlice(self.allocator, exp);
        }
        try out.appendSlice(self.allocator, "]}\n");
        try config.writeSecretFile(self.allocator, self.io, self.state_path, out.items);
    }

    fn loadState(self: *Provider) !void {
        const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), self.io, self.state_path, self.allocator, .limited(2 * 1024 * 1024));
        defer self.allocator.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        if (parsed.value.object.get("clients")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |item| {
                    if (item != .object) continue;
                    const o = item.object;
                    const cid = if (o.get("client_id")) |v| (if (v == .string) v.string else continue) else continue;
                    const sec = if (o.get("client_secret")) |v| (if (v == .string) v.string else "") else "";
                    const cname = if (o.get("client_name")) |v| (if (v == .string) v.string else "") else "";
                    const am = if (o.get("token_endpoint_auth_method")) |v| (if (v == .string) v.string else "none") else "none";
                    var rlist: std.ArrayList([]const u8) = .empty;
                    if (o.get("redirect_uris")) |rv| {
                        if (rv == .array) {
                            for (rv.array.items) |ru| {
                                if (ru == .string) try rlist.append(self.allocator, try self.allocator.dupe(u8, ru.string));
                            }
                        }
                    }
                    try self.clients.append(self.allocator, .{
                        .client_id = try self.allocator.dupe(u8, cid),
                        .client_secret = try self.allocator.dupe(u8, sec),
                        .client_name = try self.allocator.dupe(u8, cname),
                        .token_endpoint_auth_method = try self.allocator.dupe(u8, am),
                        .redirect_uris = try rlist.toOwnedSlice(self.allocator),
                    });
                }
            }
        }
        if (parsed.value.object.get("tokens")) |tv| {
            if (tv == .array) {
                for (tv.array.items) |item| {
                    if (item != .object) continue;
                    const o = item.object;
                    const at = if (o.get("access_token")) |v| (if (v == .string) v.string else continue) else continue;
                    const rt = if (o.get("refresh_token")) |v| (if (v == .string) v.string else "") else "";
                    const cid = if (o.get("client_id")) |v| (if (v == .string) v.string else "") else "";
                    const exp = if (o.get("expires_at")) |v| (if (v == .integer) v.integer else 0) else 0;
                    const rexp = if (o.get("refresh_expires_at")) |v| (if (v == .integer) v.integer else 0) else exp;
                    try self.tokens.append(self.allocator, .{
                        .access_token = try self.allocator.dupe(u8, at),
                        .refresh_token = try self.allocator.dupe(u8, rt),
                        .client_id = try self.allocator.dupe(u8, cid),
                        .expires_at = exp,
                        .refresh_expires_at = rexp,
                    });
                }
            }
        }
    }
};

test "PKCE S256 and redirect allowlist" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
    try std.testing.expect(Provider.verifyPkceS256(verifier, challenge));
    try std.testing.expect(!Provider.verifyPkceS256("wrong", challenge));
    const p = Provider{
        .allocator = a,
        .io = undefined,
        .owner_token = "tok",
        .static_bearer = null,
        .extra_redirects = &.{ "cursor.sh/oauth/callback" },
        .state_path = "",
    };
    try std.testing.expect(p.redirectAllowed("https://claude.ai/api/mcp/auth_callback"));
    try std.testing.expect(p.redirectAllowed("https://agent.meta.ai/api/hatch/oauth/callback"));
    try std.testing.expect(!p.redirectAllowed("https://agent.meta.ai/other"));
    try std.testing.expect(p.redirectAllowed("https://chatgpt.com/connector_platform_oauth_redirect"));
    try std.testing.expect(p.redirectAllowed("https://oauth-redirect.googleusercontent.com/r/abc"));
    try std.testing.expect(p.redirectAllowed("http://127.0.0.1:9999/cb"));
    try std.testing.expect(p.redirectAllowed("https://cursor.sh/oauth/callback"));
    try std.testing.expect(!p.redirectAllowed("http://evil.example.com/cb"));
    try std.testing.expect(!p.redirectAllowed("https://evil.example.com/cb"));

    // Verify approvalPageHtml escapes txn_id and appendUrlEncoded escapes state
    const html = try Provider.approvalPageHtml(a, "\"><script>alert(1)</script>", "");
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;script&gt;alert(1)&lt;/script&gt;") != null);

    var enc: std.ArrayList(u8) = .empty;
    try appendUrlEncoded(a, &enc, "a&evil=1 x");
    try std.testing.expectEqualStrings("a%26evil%3D1%20x", enc.items);
    try std.testing.expect(hasCrlf("ok\r\nSet-Cookie: bad"));
    try std.testing.expect(!hasCrlf("normal-state_123"));
}
