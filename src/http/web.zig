const std = @import("std");
const Io = std.Io;
const runtime_mod = @import("../core/runtime.zig");
const shell_mod = @import("../core/shell.zig");
const audit_mod = @import("../audit.zig");
const files_mod = @import("../core/files.zig");
const gateway_mod = @import("../mcp/gateway.zig");
const auth = @import("../auth.zig");

const max_sessions: usize = 64;
const session_ttl_seconds: i64 = 12 * 60 * 60;
const max_failures: usize = 10;
const max_global_failures: usize = 50;
const failure_window_seconds: i64 = 60;
const max_tracked_keys: usize = 256;
const max_live_streams: usize = 32;

pub const SessionInfo = struct {
    id: []const u8,
    csrf: []const u8,
};

const Session = struct {
    id: []const u8,
    csrf: []const u8,
    expires_at: i64,
};

const Failure = struct {
    key: []const u8,
    at: i64,
};

pub const LoginThrottle = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: std.Io.Mutex = .init,
    failures: std.ArrayList(Failure) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: Io) LoginThrottle {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *LoginThrottle) void {
        for (self.failures.items) |f| self.allocator.free(f.key);
        self.failures.deinit(self.allocator);
    }

    fn lock(self: *LoginThrottle) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *LoginThrottle) void {
        self.mutex.unlock(self.io);
    }

    fn nowSec(self: *LoginThrottle) i64 {
        return @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));
    }

    fn pruneLocked(self: *LoginThrottle) void {
        const cutoff = self.nowSec() - failure_window_seconds;
        var i: usize = 0;
        while (i < self.failures.items.len) {
            if (self.failures.items[i].at <= cutoff) {
                const old = self.failures.orderedRemove(i);
                self.allocator.free(old.key);
            } else {
                i += 1;
            }
        }
    }

    fn countLocked(self: *LoginThrottle, key: []const u8) usize {
        var n: usize = 0;
        for (self.failures.items) |f| {
            if (std.mem.eql(u8, f.key, key)) n += 1;
        }
        return n;
    }

    pub fn throttled(self: *LoginThrottle, key: []const u8) bool {
        self.lock();
        defer self.unlock();
        self.pruneLocked();
        return self.countLocked(key) >= max_failures or self.countLocked("") >= max_global_failures;
    }

    pub fn fail(self: *LoginThrottle, key: []const u8) void {
        self.lock();
        defer self.unlock();
        self.pruneLocked();
        // Bounded storage: count distinct keys properly and drop the oldest entry when full.
        var distinct: usize = 0;
        for (self.failures.items, 0..) |f, i| {
            var seen = false;
            for (self.failures.items[0..i]) |prev| {
                if (std.mem.eql(u8, prev.key, f.key)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) distinct += 1;
        }
        if (distinct >= max_tracked_keys) {
            if (self.failures.items.len > 0) {
                const old = self.failures.orderedRemove(0);
                self.allocator.free(old.key);
            }
        }
        const now = self.nowSec();
        for ([_][]const u8{ key, "" }) |k| {
            const key_copy = self.allocator.dupe(u8, k) catch continue;
            self.failures.append(self.allocator, .{ .key = key_copy, .at = now }) catch {
                self.allocator.free(key_copy);
            };
        }
    }

    pub fn clear(self: *LoginThrottle, key: []const u8) void {
        self.lock();
        defer self.unlock();
        var i: usize = 0;
        var dropped_global = false;
        while (i < self.failures.items.len) {
            const item_key = self.failures.items[i].key;
            const is_global = item_key.len == 0;
            if ((key.len > 0 and std.mem.eql(u8, item_key, key)) or (is_global and !dropped_global)) {
                if (is_global) dropped_global = true;
                const old = self.failures.orderedRemove(i);
                self.allocator.free(old.key);
            } else {
                i += 1;
            }
        }
    }
};

pub const SessionStore = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(Session) = .empty,
    live_streams: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator, io: Io) SessionStore {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *SessionStore) void {
        for (self.sessions.items) |s| {
            self.allocator.free(s.id);
            self.allocator.free(s.csrf);
        }
        self.sessions.deinit(self.allocator);
    }

    fn lock(self: *SessionStore) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *SessionStore) void {
        self.mutex.unlock(self.io);
    }

    fn nowSec(self: *SessionStore) i64 {
        return @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));
    }

    fn pruneLocked(self: *SessionStore) void {
        const now = self.nowSec();
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            if (self.sessions.items[i].expires_at <= now) {
                const old = self.sessions.orderedRemove(i);
                self.allocator.free(old.id);
                self.allocator.free(old.csrf);
            } else {
                i += 1;
            }
        }
    }

    fn randHex(self: *SessionStore, comptime n: usize) ![]const u8 {
        var bytes: [n]u8 = undefined;
        self.io.random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        return self.allocator.dupe(u8, &hex);
    }

    pub fn create(self: *SessionStore, allocator: std.mem.Allocator) !SessionInfo {
        const sid = try self.randHex(24);
        errdefer self.allocator.free(sid);
        const csrf = try self.randHex(24);
        errdefer self.allocator.free(csrf);
        self.lock();
        defer self.unlock();
        self.pruneLocked();
        while (self.sessions.items.len >= max_sessions) {
            const old = self.sessions.orderedRemove(0);
            self.allocator.free(old.id);
            self.allocator.free(old.csrf);
        }
        try self.sessions.append(self.allocator, .{
            .id = sid,
            .csrf = csrf,
            .expires_at = self.nowSec() + session_ttl_seconds,
        });
        return .{
            .id = try allocator.dupe(u8, sid),
            .csrf = try allocator.dupe(u8, csrf),
        };
    }

    /// Returns a copy (owned by `allocator`) of the session record for a valid, unexpired cookie.
    pub fn getSession(self: *SessionStore, allocator: std.mem.Allocator, cookie_header: ?[]const u8) !?SessionInfo {
        const sid = extractSessionCookie(cookie_header) orelse return null;
        self.lock();
        defer self.unlock();
        self.pruneLocked();
        for (self.sessions.items) |s| {
            if (auth.match(sid, s.id)) {
                return .{
                    .id = try allocator.dupe(u8, s.id),
                    .csrf = try allocator.dupe(u8, s.csrf),
                };
            }
        }
        return null;
    }

    pub fn deleteHeader(self: *SessionStore, cookie_header: ?[]const u8) void {
        const sid = extractSessionCookie(cookie_header) orelse return;
        self.lock();
        defer self.unlock();
        for (self.sessions.items, 0..) |s, i| {
            if (auth.match(sid, s.id)) {
                const old = self.sessions.orderedRemove(i);
                self.allocator.free(old.id);
                self.allocator.free(old.csrf);
                return;
            }
        }
    }

    pub fn acquireLive(self: *SessionStore) bool {
        while (true) {
            const cur = self.live_streams.load(.acquire);
            if (cur >= max_live_streams) return false;
            if (self.live_streams.cmpxchgWeak(cur, cur + 1, .acq_rel, .monotonic) == null) return true;
        }
    }

    pub fn releaseLive(self: *SessionStore) void {
        _ = self.live_streams.fetchSub(1, .acq_rel);
    }
};

pub fn extractSessionCookie(cookie_header: ?[]const u8) ?[]const u8 {
    const raw = cookie_header orelse return null;
    var it = std.mem.splitScalar(u8, raw, ';');
    while (it.next()) |part| {
        const kv = std.mem.trim(u8, part, " \t");
        if (std.mem.startsWith(u8, kv, "eh_session=")) {
            return kv["eh_session=".len..];
        }
    }
    return null;
}

pub fn appendHtmlEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            else => try out.append(allocator, c),
        }
    }
}

pub const favicon_link = "<link rel=\"icon\" type=\"image/svg+xml\" href=\"/icon.svg\">";

pub const theme_head_script =
    \\<script>(function(){var t=null;try{t=localStorage.getItem('eh_theme');}catch(e){}if(t!=='dark'&&t!=='light')t=matchMedia('(prefers-color-scheme: dark)').matches?'dark':'light';document.documentElement.dataset.theme=t;})();</script>
;

pub const theme_toggle_script =
    \\<script>(function(){var b=document.getElementById('theme-toggle');function upd(){var d=document.documentElement.dataset.theme==='dark';if(b){b.textContent=d?'Light':'Dark';b.setAttribute('aria-pressed',d?'true':'false');}}if(b){b.addEventListener('click',function(){var n=document.documentElement.dataset.theme==='dark'?'light':'dark';document.documentElement.dataset.theme=n;try{localStorage.setItem('eh_theme',n);}catch(e){}upd();});}upd();})();</script>
;

pub const base_css =
    \\:root{
    \\  color-scheme:light;
    \\  --color-primary:#141413;
    \\  --color-on-primary:#faf9f5;
    \\  --color-charcoal:#30302e;
    \\  --color-control-dark:#262624;
    \\  --color-canvas:#faf9f5;
    \\  --color-surface-card:#f5f4ed;
    \\  --color-surface-strong:#e8e6dc;
    \\  --color-surface-dark:#141413;
    \\  --color-hairline:#dedcd1;
    \\  --color-hairline-strong:#c2c0b6;
    \\  --color-hairline-dark:#3d3d3a;
    \\  --color-ink:#141413;
    \\  --color-ink-muted:#5e5d59;
    \\  --color-ink-subtle:#87867f;
    \\  --color-ink-faint:#b0aea5;
    \\  --font-sans:'Inter',system-ui,-apple-system,sans-serif;
    \\  --font-serif:'Source Serif 4',Georgia,serif;
    \\  --font-mono:'JetBrains Mono',ui-monospace,SFMono-Regular,monospace;
    \\}
    \\*{box-sizing:border-box}
    \\html,body{margin:0;padding:0;background:var(--color-canvas);color:var(--color-ink);font-family:var(--font-sans);-webkit-font-smoothing:antialiased;font-variant-numeric:tabular-nums}
    \\body{min-height:100vh;display:flex;flex-direction:column}
    \\a:focus-visible,button:focus-visible,input:focus-visible,summary:focus-visible{outline:1.5px solid var(--color-ink);outline-offset:2px}
    \\/* Shared buttons & pills (Anthropic Design System: 28px pills/sm, 36px primary) */
    \\.btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;height:36px;padding:0 18px;border-radius:10px;font-family:var(--font-sans);font-size:14px;font-weight:500;cursor:pointer;text-decoration:none;border:1px solid transparent;white-space:nowrap}
    \\.btn-primary{background:var(--color-primary);color:var(--color-on-primary);border-color:var(--color-primary)}
    \\.btn-primary:hover{background:var(--color-charcoal);border-color:var(--color-charcoal)}
    \\.btn-secondary{background:var(--color-surface-strong);color:var(--color-charcoal);border-color:var(--color-hairline)}
    \\.btn-secondary:hover{background:var(--color-hairline)}
    \\.btn-sm{height:28px;padding:0 10px;border-radius:8px;font-size:12px;font-weight:500;letter-spacing:.1px}
    \\.pill{display:inline-flex;align-items:center;height:28px;padding:0 10px;border-radius:9999px;background:var(--color-surface-card);border:1px solid var(--color-surface-strong);color:var(--color-charcoal);font-size:12px;line-height:18px;text-decoration:none;white-space:nowrap}
    \\.pill-ink{display:inline-flex;align-items:center;background:var(--color-primary);border:1px solid var(--color-primary);color:var(--color-on-primary);font-family:var(--font-mono);font-size:10px;font-weight:500;letter-spacing:.35px;text-transform:uppercase;height:20px;padding:0 6px;border-radius:4px;white-space:nowrap}
    \\.pill-tag{display:inline-flex;align-items:center;background:var(--color-surface-strong);border:1px solid var(--color-hairline);color:var(--color-charcoal);font-family:var(--font-mono);font-size:10px;letter-spacing:.3px;text-transform:uppercase;height:20px;padding:0 6px;border-radius:4px;white-space:nowrap}
    \\.code-chip{display:inline-block;padding:1px 5px;border-radius:4px;background:var(--color-surface-strong);border:1px solid var(--color-hairline);color:var(--color-charcoal);font-family:var(--font-mono);font-size:11.5px;line-height:17px;word-break:break-all}
    \\/* Auth pages (shared with oauth.zig) */
    \\.auth-wrap{flex:1;display:flex;align-items:center;justify-content:center;padding:40px 20px}
    \\.auth-card{width:100%;max-width:420px;background:var(--color-surface-card);border:1px solid var(--color-hairline);border-radius:16px;padding:28px}
    \\.auth-card h1{margin:14px 0 8px;font-size:24px;font-weight:700;line-height:30px;letter-spacing:-0.015em}
    \\.auth-card p{margin:0 0 22px;font-family:var(--font-serif);font-size:15.5px;line-height:23px;color:var(--color-ink-muted)}
    \\.err-box{margin:0 0 18px;padding:10px 12px;border-radius:8px;background:var(--color-surface-strong);border:1px solid var(--color-ink);font-size:13px;line-height:19px;color:var(--color-ink)}
    \\.field-label{display:block;margin-bottom:6px;font-family:var(--font-mono);font-size:11px;letter-spacing:.2px;text-transform:uppercase;color:var(--color-ink-muted)}
    \\.input{width:100%;height:36px;padding:0 12px;border-radius:8px;border:1px solid var(--color-hairline-strong);background:var(--color-canvas);color:var(--color-ink);font-family:var(--font-sans);font-size:14px;margin-bottom:14px;outline:none}
    \\.input:focus{border-color:var(--color-ink)}
    \\/* Compact monitor header */
    \\.topbar{position:sticky;top:0;z-index:30;height:52px;background:var(--color-canvas);border-bottom:1px solid var(--color-hairline)}
    \\.topbar-inner{max-width:1440px;height:100%;margin:0 auto;padding:0 20px;display:flex;align-items:center;justify-content:space-between;gap:12px}
    \\.top-left{display:flex;align-items:center;gap:10px;min-width:0}
    \\.brand{display:inline-flex;align-items:center;gap:8px;text-decoration:none;color:var(--color-ink);font-size:14px;font-weight:700;letter-spacing:-0.01em;white-space:nowrap}
    \\.brand-mark{width:22px;height:22px;border-radius:5px;display:block}
    \\.sep{width:1px;height:18px;background:var(--color-hairline)}
    \\.ws-chip{display:inline-flex;align-items:center;gap:6px;max-width:340px;min-width:0;height:28px;padding:0 4px 0 8px;border-radius:8px;background:var(--color-surface-card);border:1px solid var(--color-hairline)}
    \\.ws-path{font-family:var(--font-mono);font-size:11px;color:var(--color-charcoal);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    \\.copy-btn{height:20px;padding:0 6px;border-radius:4px;border:1px solid var(--color-hairline);background:var(--color-canvas);color:var(--color-charcoal);font-family:var(--font-mono);font-size:10px;letter-spacing:.25px;text-transform:uppercase;cursor:pointer;flex-shrink:0}
    \\.copy-btn:hover{background:var(--color-surface-strong)}
    \\.top-right{display:flex;align-items:center;gap:6px;flex-shrink:0}
    \\.toggle-btn{display:inline-flex;align-items:center;gap:6px;height:28px;padding:0 10px;border-radius:9999px;background:var(--color-surface-card);border:1px solid var(--color-hairline);color:var(--color-charcoal);font-family:var(--font-sans);font-size:12px;font-weight:500;cursor:pointer;white-space:nowrap}
    \\.toggle-btn:hover{background:var(--color-surface-strong)}
    \\.toggle-btn.active{background:var(--color-primary);border-color:var(--color-primary);color:var(--color-on-primary)}
    \\.dot{width:6px;height:6px;border-radius:9999px;background:currentColor;opacity:.75}
    \\/* Single hairline status ribbon */
    \\.shell{flex:1;width:100%;max-width:1440px;margin:0 auto;display:flex;flex-direction:column}
    \\.ribbon{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));border-bottom:1px solid var(--color-hairline);background:var(--color-canvas)}
    \\.stat{padding:12px 20px;border-right:1px solid var(--color-hairline);display:flex;align-items:baseline;justify-content:space-between;gap:8px;text-decoration:none;color:var(--color-ink)}
    \\.stat:last-child{border-right:0}
    \\.stat:hover{background:var(--color-surface-card)}
    \\.stat-left{display:flex;flex-direction:column;gap:2px;min-width:0}
    \\.stat-label{font-family:var(--font-mono);font-size:10.5px;letter-spacing:.35px;text-transform:uppercase;color:var(--color-ink-muted)}
    \\.stat-sub{font-size:12px;color:var(--color-ink-subtle);white-space:nowrap}
    \\.stat-val{font-size:24px;font-weight:700;line-height:1;letter-spacing:-0.025em;color:var(--color-ink)}
    \\/* Asymmetric compact monitor workspace */
    \\.workspace{flex:1;display:grid;grid-template-columns:minmax(0,1.72fr) minmax(320px,1fr);align-items:stretch}
    \\.pane-main{min-width:0;display:flex;flex-direction:column;border-right:1px solid var(--color-hairline)}
    \\.pane-rail{min-width:0;background:var(--color-surface-card);display:flex;flex-direction:column}
    \\.pane-head{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:10px 20px;border-bottom:1px solid var(--color-hairline);flex-wrap:wrap}
    \\.pane-title{margin:0;font-size:13px;font-weight:700;letter-spacing:-0.005em;color:var(--color-ink);display:flex;align-items:center;gap:8px}
    \\.pane-count{font-family:var(--font-mono);font-size:11px;letter-spacing:.25px;text-transform:uppercase;color:var(--color-ink-subtle);font-weight:400}
    \\.pane-count strong{color:var(--color-ink);font-weight:500}
    \\.toolbar{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap;padding:8px 20px;border-bottom:1px solid var(--color-hairline);background:var(--color-surface-card)}
    \\.filter-group{display:flex;align-items:center;gap:4px}
    \\.filter-btn{display:inline-flex;align-items:center;height:26px;padding:0 10px;border-radius:9999px;background:var(--color-canvas);border:1px solid var(--color-hairline);color:var(--color-charcoal);font-family:var(--font-sans);font-size:12px;cursor:pointer;white-space:nowrap}
    \\.filter-btn:hover{background:var(--color-surface-strong)}
    \\.filter-btn.active{background:var(--color-primary);border-color:var(--color-primary);color:var(--color-on-primary)}
    \\.search-wrap{position:relative;display:flex;align-items:center}
    \\.search-input{width:230px;max-width:100%;height:26px;padding:0 26px 0 10px;border-radius:8px;background:var(--color-canvas);border:1px solid var(--color-hairline);color:var(--color-ink);font-family:var(--font-sans);font-size:12px;outline:none}
    \\.search-input:focus{border-color:var(--color-ink)}
    \\.kbd-hint{position:absolute;right:6px;pointer-events:none;font-family:var(--font-mono);font-size:10px;color:var(--color-ink-subtle);border:1px solid var(--color-hairline);border-radius:3px;padding:0 3px;line-height:14px}
    \\/* Compact audit log rows */
    \\.log-head{display:grid;grid-template-columns:138px minmax(110px,140px) minmax(80px,120px) minmax(0,1fr);gap:10px;padding:6px 20px;border-bottom:1px solid var(--color-hairline-strong);font-family:var(--font-mono);font-size:10px;letter-spacing:.3px;text-transform:uppercase;color:var(--color-ink-muted);background:var(--color-canvas)}
    \\.log-list{display:flex;flex-direction:column;max-height:60vh;overflow-y:auto}
    \\.log-head{position:sticky;top:0;z-index:2}
    \\.log-row{border-bottom:1px solid var(--color-hairline);background:var(--color-canvas)}
    \\.log-row.err{background:var(--color-surface-card)}
    \\.log-row summary{list-style:none;cursor:pointer;display:grid;grid-template-columns:138px minmax(110px,140px) minmax(80px,120px) minmax(0,1fr);gap:10px;align-items:center;padding:7px 20px;font-size:12px;line-height:18px}
    \\.log-row summary::-webkit-details-marker{display:none}
    \\.log-row summary:hover{background:var(--color-surface-strong)}
    \\.log-row[open] summary{border-bottom:1px dashed var(--color-hairline);background:var(--color-surface-card)}
    \\.log-ts{font-family:var(--font-mono);font-size:10.5px;color:var(--color-ink-subtle);white-space:nowrap}
    \\.log-tool{display:flex;align-items:center;gap:5px;min-width:0;overflow:hidden}
    \\.log-tool .name{font-family:var(--font-mono);font-size:11.5px;font-weight:500;color:var(--color-ink);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    \\.log-sess{font-family:var(--font-mono);font-size:10.5px;color:var(--color-ink-muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    \\.log-prev{font-family:var(--font-mono);font-size:11px;color:var(--color-charcoal);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    \\.log-body{padding:10px 20px 12px;display:grid;grid-template-columns:1fr 1fr;gap:10px;background:var(--color-surface-card)}
    \\.kv-label{font-family:var(--font-mono);font-size:10px;letter-spacing:.3px;text-transform:uppercase;color:var(--color-ink-muted);margin-bottom:4px}
    \\pre{margin:0;padding:8px 10px;border-radius:6px;background:var(--color-canvas);border:1px solid var(--color-hairline);font-family:var(--font-mono);font-size:11px;line-height:16px;white-space:pre-wrap;word-break:break-word;max-height:220px;overflow:auto;color:var(--color-charcoal)}
    \\/* Right rail compact sections */
    \\.rail-sec{border-bottom:1px solid var(--color-hairline)}
    \\.rail-sec:last-child{border-bottom:0}
    \\.rail-head{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:9px 16px;border-bottom:1px solid var(--color-hairline);background:var(--color-surface-card)}
    \\.rail-body{padding:0}
    \\.empty-sm{margin:0;padding:12px 16px;font-family:var(--font-serif);font-size:13.5px;line-height:19px;color:var(--color-ink-muted)}
    \\.task-row{padding:8px 16px;border-bottom:1px solid var(--color-hairline);display:flex;flex-direction:column;gap:4px;background:var(--color-canvas)}
    \\.task-row:last-child{border-bottom:0}
    \\.task-top{display:flex;align-items:center;justify-content:space-between;gap:6px}
    \\.task-meta{display:flex;align-items:center;gap:6px;min-width:0}
    \\.task-cmd{font-family:var(--font-mono);font-size:11px;color:var(--color-charcoal);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    \\.task-sess{font-family:var(--font-mono);font-size:10px;color:var(--color-ink-subtle)}
    \\.plan-card{padding:10px 16px;border-bottom:1px solid var(--color-hairline);background:var(--color-canvas)}
    \\.plan-card:last-child{border-bottom:0}
    \\.plan-top{display:flex;align-items:baseline;justify-content:space-between;gap:8px;margin-bottom:6px}
    \\.plan-goal{margin:0;font-size:13px;font-weight:600;line-height:18px;color:var(--color-ink)}
    \\.plan-progress{height:2px;width:100%;background:var(--color-surface-strong);margin-bottom:8px;overflow:hidden}
    \\.plan-progress-fill{height:100%;background:var(--color-primary)}
    \\.plan-steps{list-style:none;margin:0;padding:0;display:grid;gap:4px}
    \\.plan-steps li{display:flex;align-items:center;gap:6px;font-size:12px;line-height:16px;color:var(--color-charcoal)}
    \\.mem-table{width:100%;border-collapse:collapse;font-size:11.5px}
    \\.mem-table th{padding:6px 16px;text-align:left;font-family:var(--font-mono);font-size:10px;font-weight:400;letter-spacing:.3px;text-transform:uppercase;color:var(--color-ink-muted);border-bottom:1px solid var(--color-hairline);background:var(--color-canvas)}
    \\.mem-table td{padding:6px 16px;border-bottom:1px solid var(--color-hairline);background:var(--color-canvas);font-family:var(--font-mono);color:var(--color-charcoal);vertical-align:middle}
    \\.mem-table tr:last-child td{border-bottom:0}
    \\.mem-table td.num,.mem-table th.num{text-align:right;white-space:nowrap}
    \\/* Footer band */
    \\.footer{background:var(--color-surface-dark);color:var(--color-ink-subtle);margin-top:auto}
    \\.footer-inner{max-width:1440px;margin:0 auto;padding:14px 20px;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;font-size:12px;line-height:18px;border-top:1px solid var(--color-hairline-dark)}
    \\.footer-inner .label{font-family:var(--font-mono);font-size:10.5px;letter-spacing:.3px;text-transform:uppercase;color:var(--color-ink-faint)}
    \\:root[data-theme="dark"]{
    \\  color-scheme:dark;
    \\  --color-primary:#faf9f5;
    \\  --color-on-primary:#141413;
    \\  --color-charcoal:#e8e6dc;
    \\  --color-control-dark:#f5f4ed;
    \\  --color-canvas:#141413;
    \\  --color-surface-card:#1d1d1b;
    \\  --color-surface-strong:#2a2a27;
    \\  --color-surface-dark:#faf9f5;
    \\  --color-hairline:#30302e;
    \\  --color-hairline-strong:#3d3d3a;
    \\  --color-hairline-dark:#dedcd1;
    \\  --color-ink:#faf9f5;
    \\  --color-ink-muted:#b0aea5;
    \\  --color-ink-subtle:#87867f;
    \\  --color-ink-faint:#5e5d59;
    \\}
    \\.theme-toggle{position:fixed;top:16px;right:20px;z-index:40}
    \\@media(max-width:1080px){
    \\  .workspace{grid-template-columns:1fr}
    \\  .pane-main{border-right:0;border-bottom:1px solid var(--color-hairline)}
    \\  .log-body{grid-template-columns:1fr}
    \\}
    \\@media(max-width:768px){
    \\  .topbar{height:auto;padding:8px 0}
    \\  .topbar-inner{flex-wrap:wrap}
    \\  .ws-chip{max-width:100%;order:3;width:100%}
    \\  .sep,.hide-sm{display:none}
    \\  .ribbon{grid-template-columns:repeat(2,minmax(0,1fr))}
    \\  .stat:nth-child(2){border-right:0}
    \\  .stat:nth-child(-n+2){border-bottom:1px solid var(--color-hairline)}
    \\  .log-head{display:none}
    \\  .log-row summary{grid-template-columns:1fr auto;gap:4px 8px}
    \\  .log-ts{grid-column:1;font-size:10px}
    \\  .log-sess{grid-column:2;text-align:right}
    \\  .log-tool{grid-column:1/-1}
    \\  .log-prev{grid-column:1/-1}
    \\  .search-input{width:100%}
    \\}
;

pub fn loginPageHtml(allocator: std.mem.Allocator, err_msg: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
        "<title>Extra Hands — Audit Login</title>");
    try out.appendSlice(allocator, favicon_link);
    try out.appendSlice(allocator, "<style>");
    try out.appendSlice(allocator, base_css);
    try out.appendSlice(allocator, "</style>");
    try out.appendSlice(allocator, theme_head_script);
    try out.appendSlice(allocator,
        "</head><body>" ++
        "<button class=\"toggle-btn theme-toggle\" id=\"theme-toggle\" type=\"button\" aria-pressed=\"false\">Dark</button>" ++
        "<main class=\"auth-wrap\"><section class=\"auth-card\">" ++
        "<span class=\"pill-ink\">Monitor Console</span>" ++
        "<h1>Extra Hands</h1>" ++
        "<p>Sign in with your owner password to monitor background tasks, session plans, memory, and live tool calls.</p>");
    if (err_msg.len > 0) {
        try out.appendSlice(allocator, "<div class=\"err-box\" role=\"alert\">");
        try appendHtmlEscaped(allocator, &out, err_msg);
        try out.appendSlice(allocator, "</div>");
    }
    try out.appendSlice(allocator,
        "<form method=\"POST\" action=\"/web/login\">" ++
        "<label class=\"field-label\" for=\"password\">Owner password</label>" ++
        "<input class=\"input\" id=\"password\" type=\"password\" name=\"password\" placeholder=\"Enter owner password\" autofocus required>" ++
        "<button class=\"btn btn-primary\" type=\"submit\" style=\"width:100%\">Sign in</button>" ++
        "</form></section></main>" ++
        "<footer class=\"footer\"><div class=\"footer-inner\">" ++
        "<span class=\"label\">Extra Hands &middot; Local MCP Server</span>" ++
        "<span>Session cookies are invalidated on sign out.</span>" ++
        "</div></footer>",
    );
    try out.appendSlice(allocator, theme_toggle_script);
    try out.appendSlice(allocator, "</body></html>");
    return out.toOwnedSlice(allocator);
}

fn appendTruncated(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, max_len: usize) !void {
    if (s.len <= max_len) {
        try appendHtmlEscaped(allocator, out, s);
    } else {
        const cut = files_mod.utf8Floor(s, max_len);
        try appendHtmlEscaped(allocator, out, s[0..cut]);
        try out.appendSlice(allocator, "…");
    }
}

pub const TokenRow = struct {
    client_id: []const u8,
    client_name: []const u8,
    access_expires_at: i64,
    refresh_expires_at: i64,
};

pub fn dashboardLiveHtml(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    tasks: *shell_mod.TaskManager,
    gateway: ?*gateway_mod.Gateway,
    csrf: []const u8,
    token_rows: []const TokenRow,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // Snapshot counts briefly without holding locks during formatting.
    var total_tasks: usize = 0;
    var running_tasks: usize = 0;
    {
        tasks.lock();
        defer tasks.unlock();
        total_tasks = tasks.tasks.items.len;
        for (tasks.tasks.items) |t| {
            if (std.mem.eql(u8, t.status, "running")) running_tasks += 1;
        }
    }
    var total_plans: usize = 0;
    var total_steps: usize = 0;
    var done_steps_all: usize = 0;
    var total_mem_keys: usize = 0;
    var total_mem_bytes: usize = 0;
    {
        rt.lock();
        defer rt.unlock();
        total_plans = rt.plans.items.len;
        for (rt.plans.items) |p| {
            total_steps += p.steps.len;
            for (p.steps) |s| {
                if (std.mem.eql(u8, s.status, "done")) done_steps_all += 1;
            }
        }
        for (rt.memories.items) |m| {
            if (std.mem.eql(u8, m.scope, runtime_mod.project_scope)) continue;
            total_mem_keys += 1;
            total_mem_bytes += m.raw_json.len;
        }
    }
    var total_calls: u64 = 0;
    var error_calls: u64 = 0;
    {
        rt.audit.lock();
        defer rt.audit.unlock();
        total_calls = rt.audit.total_calls;
        error_calls = rt.audit.total_errors;
    }

    // Compact 4-cell hairline status ribbon
    const ribbon = try std.fmt.allocPrint(
        allocator,
        "<div class=\"shell\"><nav class=\"ribbon\" aria-label=\"Live summary\">" ++
        "<a class=\"stat\" href=\"#tasks\"><span class=\"stat-left\"><span class=\"stat-label\">Tasks</span><span class=\"stat-sub\">{d} running</span></span><span class=\"stat-val\">{d}</span></a>" ++
        "<a class=\"stat\" href=\"#plans\"><span class=\"stat-left\"><span class=\"stat-label\">Plans</span><span class=\"stat-sub\">{d} / {d} steps done</span></span><span class=\"stat-val\">{d}</span></a>" ++
        "<a class=\"stat\" href=\"#memory\"><span class=\"stat-left\"><span class=\"stat-label\">Memory</span><span class=\"stat-sub\">{d} bytes</span></span><span class=\"stat-val\">{d}</span></a>" ++
        "<a class=\"stat\" href=\"#audit\"><span class=\"stat-left\"><span class=\"stat-label\">Tool Calls</span><span class=\"stat-sub\">{d} errors</span></span><span class=\"stat-val\">{d}</span></a>" ++
        "</nav><main class=\"workspace\">",
        .{ running_tasks, total_tasks, done_steps_all, total_steps, total_plans, total_mem_bytes, total_mem_keys, error_calls, total_calls },
    );
    defer allocator.free(ribbon);
    try out.appendSlice(allocator, ribbon);

    // LEFT MAIN PANE: Pending approvals (non-yolo) + Session Rules + Tool Calls live stream
    try out.appendSlice(allocator, "<div class=\"pane-main\">");
    {
        const approvals = try rt.pendingApprovals(allocator);
        if (approvals.len > 0) {
            const ah = try std.fmt.allocPrint(
                allocator,
                "<section id=\"approvals\" style=\"border-bottom:1px solid var(--color-hairline)\"><div class=\"pane-head\"><h1 class=\"pane-title\">Pending Approvals <span class=\"pane-count\"><strong>{d}</strong></span></h1>" ++
                    "<span class=\"pane-count\">Destructive commands waiting for the owner</span></div>",
                .{approvals.len},
            );
            defer allocator.free(ah);
            try out.appendSlice(allocator, ah);
            for (approvals) |item| {
                try out.appendSlice(allocator, "<div class=\"task-row\" style=\"padding:10px 20px\"><div class=\"task-top\"><span class=\"task-meta\"><span class=\"code-chip\">");
                try appendHtmlEscaped(allocator, &out, item.id);
                try out.appendSlice(allocator, "</span><span class=\"pill-tag\">");
                try appendHtmlEscaped(allocator, &out, item.created);
                try out.appendSlice(allocator, "</span></span></div><div class=\"task-sess\">");
                try appendHtmlEscaped(allocator, &out, item.session);
                try out.appendSlice(allocator, " — ");
                try appendHtmlEscaped(allocator, &out, item.reason);
                try out.appendSlice(allocator, "</div><div class=\"task-cmd\"><pre>");
                try appendHtmlEscaped(allocator, &out, item.command);
                try out.appendSlice(allocator, "</pre></div>");
                try out.appendSlice(allocator, "<form method=\"POST\" action=\"/web/approve\" style=\"margin:6px 0;display:inline\"><input type=\"hidden\" name=\"csrf\" value=\"");
                try appendHtmlEscaped(allocator, &out, csrf);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"approval_id\" value=\"");
                try appendHtmlEscaped(allocator, &out, item.id);
                try out.appendSlice(allocator, "\"><button class=\"btn btn-primary btn-sm\" type=\"submit\">Approve once</button></form> ");
                try out.appendSlice(allocator, "<form method=\"POST\" action=\"/web/approve\" style=\"margin:6px 0;display:inline\"><input type=\"hidden\" name=\"csrf\" value=\"");
                try appendHtmlEscaped(allocator, &out, csrf);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"approval_id\" value=\"");
                try appendHtmlEscaped(allocator, &out, item.id);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"scope\" value=\"session\"><button class=\"btn btn-secondary btn-sm\" type=\"submit\">Allow for session (workspace)</button></form> ");
                try out.appendSlice(allocator, "<form method=\"POST\" action=\"/web/deny\" style=\"margin:0;display:inline\"><input type=\"hidden\" name=\"csrf\" value=\"");
                try appendHtmlEscaped(allocator, &out, csrf);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"approval_id\" value=\"");
                try appendHtmlEscaped(allocator, &out, item.id);
                try out.appendSlice(allocator, "\"><button class=\"btn btn-secondary btn-sm\" type=\"submit\">Deny</button></form></div>");
            }
            try out.appendSlice(allocator, "</section>");
        }
        const session_allows = try rt.listSessionAllows(allocator);
        if (session_allows.len > 0) {
            const sa_head = try std.fmt.allocPrint(allocator, "<section id=\"session-rules\" style=\"border-bottom:1px solid var(--color-hairline)\"><div class=\"pane-head\"><h2 class=\"pane-title\">Session Rules (Workspace Only) <span class=\"pane-count\"><strong>{d}</strong></span></h2></div>", .{session_allows.len});
            defer allocator.free(sa_head);
            try out.appendSlice(allocator, sa_head);
            for (session_allows) |sa| {
                try out.appendSlice(allocator, "<div class=\"task-row\" style=\"padding:8px 20px\"><div class=\"task-top\"><span class=\"task-meta\"><span class=\"code-chip\">");
                try appendHtmlEscaped(allocator, &out, sa.session);
                try out.appendSlice(allocator, "</span><span class=\"pill-tag\">");
                try appendHtmlEscaped(allocator, &out, sa.reason);
                try out.appendSlice(allocator, "</span></span>");
                try out.appendSlice(allocator, "<form method=\"POST\" action=\"/web/session-allow/revoke\" style=\"margin:0;display:inline\"><input type=\"hidden\" name=\"csrf\" value=\"");
                try appendHtmlEscaped(allocator, &out, csrf);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"session\" value=\"");
                try appendHtmlEscaped(allocator, &out, sa.session);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"reason\" value=\"");
                try appendHtmlEscaped(allocator, &out, sa.reason);
                try out.appendSlice(allocator, "\"><button class=\"btn btn-secondary btn-sm\" type=\"submit\">Revoke</button></form></div></div>");
            }
            try out.appendSlice(allocator, "</section>");
        }
    }
    {
        rt.audit.lock();
        defer rt.audit.unlock();

        const head = try std.fmt.allocPrint(
            allocator,
            "<section id=\"audit\">" ++
            "<div class=\"pane-head\"><h1 class=\"pane-title\">Recent Tool Calls <span class=\"pane-count\"><strong id=\"audit-shown\">{d}</strong> / {d}</span></h1>" ++
            "<span class=\"pane-count\">Click a row to inspect</span></div>" ++
            "<div class=\"toolbar\">" ++
            "<div class=\"filter-group\" role=\"group\" aria-label=\"Filter tool calls\">" ++
            "<button class=\"filter-btn active\" type=\"button\" data-filter=\"all\" aria-pressed=\"true\">All</button>" ++
            "<button class=\"filter-btn\" type=\"button\" data-filter=\"err\" aria-pressed=\"false\">Errors ({d})</button>" ++
            "<button class=\"filter-btn\" type=\"button\" data-filter=\"ok\" aria-pressed=\"false\">OK</button></div>" ++
            "<div class=\"search-wrap\"><input class=\"search-input\" id=\"audit-search\" type=\"search\" placeholder=\"Filter tool, session, args...\" aria-label=\"Filter tool calls\"><span class=\"kbd-hint\">/</span></div>" ++
            "</div>",
            .{ rt.audit.entries.items.len, total_calls, error_calls },
        );
        defer allocator.free(head);
        try out.appendSlice(allocator, head);

        if (rt.audit.entries.items.len == 0) {
            try out.appendSlice(allocator, "<p class=\"empty-sm\">No tool calls recorded yet. Activity from connected MCP clients appears here automatically.</p>");
        } else {
            try out.appendSlice(allocator,
                "<div class=\"log-list\" id=\"audit-list\">" ++
                "<div class=\"log-head\"><span>Time (UTC)</span><span>Tool</span><span>Session</span><span>Args</span></div>",
            );
            var i: usize = rt.audit.entries.items.len;
            while (i > 0) {
                i -= 1;
                const e = rt.audit.entries.items[i];
                const ts_str = try audit_mod.formatIsoUtc(allocator, e.ts);
                defer allocator.free(ts_str);
                try out.appendSlice(allocator, if (e.is_error) "<details class=\"log-row err\" data-state=\"err\"><summary><span class=\"log-ts\">" else "<details class=\"log-row\" data-state=\"ok\"><summary><span class=\"log-ts\">");
                try appendHtmlEscaped(allocator, &out, ts_str);
                try out.appendSlice(allocator, if (e.is_error) "</span><span class=\"log-tool\"><span class=\"pill-ink\">ERR</span><span class=\"name\">" else "</span><span class=\"log-tool\"><span class=\"name\">");
                try appendHtmlEscaped(allocator, &out, e.tool);
                try out.appendSlice(allocator, "</span></span><span class=\"log-sess\">");
                try appendHtmlEscaped(allocator, &out, e.session);
                try out.appendSlice(allocator, "</span><span class=\"log-prev\">");
                try appendTruncated(allocator, &out, e.args, 120);
                try out.appendSlice(allocator, "</span></summary><div class=\"log-body\"><div><div class=\"kv-label\">Arguments</div><pre>");
                try appendHtmlEscaped(allocator, &out, e.args);
                const out_lbl = try std.fmt.allocPrint(allocator, "</pre></div><div><div class=\"kv-label\">Output ({d} B)</div><pre>", .{e.output.len});
                defer allocator.free(out_lbl);
                try out.appendSlice(allocator, out_lbl);
                try appendHtmlEscaped(allocator, &out, e.output);
                try out.appendSlice(allocator, "</pre></div></div></details>");
            }
            try out.appendSlice(allocator, "</div>");
        }
        try out.appendSlice(allocator, "</section>");
    }
    try out.appendSlice(allocator, "</div>");

    // RIGHT RAIL: Tasks, Plans, Session Memory
    try out.appendSlice(allocator, "<aside class=\"pane-rail\">");

    // 1. Background Tasks
    {
        tasks.lock();
        defer tasks.unlock();
        const th = try std.fmt.allocPrint(
            allocator,
            "<section class=\"rail-sec\" id=\"tasks\"><div class=\"rail-head\">" ++
            "<h2 class=\"pane-title\">Background Tasks</h2>" ++
            "<span class=\"pane-count\"><strong>{d}</strong> / {d} running</span></div><div class=\"rail-body\">",
            .{ running_tasks, tasks.tasks.items.len },
        );
        defer allocator.free(th);
        try out.appendSlice(allocator, th);
        if (tasks.tasks.items.len == 0) {
            try out.appendSlice(allocator, "<p class=\"empty-sm\">No background tasks.</p>");
        } else {
            var ti: usize = tasks.tasks.items.len;
            while (ti > 0) {
                ti -= 1;
                const t = tasks.tasks.items[ti];
                const is_run = std.mem.eql(u8, t.status, "running");
                try out.appendSlice(allocator, "<div class=\"task-row\"><div class=\"task-top\"><span class=\"task-meta\"><span class=\"code-chip\">");
                try appendHtmlEscaped(allocator, &out, t.id);
                try out.appendSlice(allocator, if (is_run) "</span><span class=\"pill-ink\">" else "</span><span class=\"pill-tag\">");
                try appendHtmlEscaped(allocator, &out, t.status);
                try out.appendSlice(allocator, "</span></span>");
                if (is_run) {
                    try out.appendSlice(allocator, "<form method=\"POST\" action=\"/web/tasks/kill\" style=\"margin:0\" onsubmit=\"return confirm('Kill this background task?')\"><input type=\"hidden\" name=\"csrf\" value=\"");
                    try appendHtmlEscaped(allocator, &out, csrf);
                    try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"id\" value=\"");
                    try appendHtmlEscaped(allocator, &out, t.id);
                    try out.appendSlice(allocator, "\"><button class=\"btn btn-primary btn-sm\" style=\"height:22px;padding:0 8px;font-size:11px\" type=\"submit\">Kill</button></form>");
                }
                try out.appendSlice(allocator, "</div><div class=\"task-cmd\" title=\"");
                try appendHtmlEscaped(allocator, &out, t.command);
                try out.appendSlice(allocator, "\">");
                try appendTruncated(allocator, &out, t.command, 96);
                try out.appendSlice(allocator, "</div><div class=\"task-sess\">");
                try appendHtmlEscaped(allocator, &out, t.session);
                try out.appendSlice(allocator, "</div></div>");
            }
        }
        try out.appendSlice(allocator, "</div></section>");
    }

    // 2. Active Plans & 3. Session Memory
    {
        rt.lock();
        defer rt.unlock();

        const ph = try std.fmt.allocPrint(
            allocator,
            "<section class=\"rail-sec\" id=\"plans\"><div class=\"rail-head\">" ++
            "<h2 class=\"pane-title\">Active Plans</h2>" ++
            "<span class=\"pane-count\"><strong>{d}</strong></span></div><div class=\"rail-body\">",
            .{rt.plans.items.len},
        );
        defer allocator.free(ph);
        try out.appendSlice(allocator, ph);
        if (rt.plans.items.len == 0) {
            try out.appendSlice(allocator, "<p class=\"empty-sm\">No active plans.</p>");
        } else {
            for (rt.plans.items) |p| {
                var done_s: usize = 0;
                for (p.steps) |s| {
                    if (std.mem.eql(u8, s.status, "done")) done_s += 1;
                }
                const pct: usize = if (p.steps.len == 0) 0 else (done_s * 100) / p.steps.len;
                try out.appendSlice(allocator, "<div class=\"plan-card\"><div class=\"plan-top\"><h3 class=\"plan-goal\">");
                try appendHtmlEscaped(allocator, &out, p.goal);
                const pt = try std.fmt.allocPrint(
                    allocator,
                    "</h3><span class=\"pane-count\">{d}/{d}</span></div>" ++
                    "<div class=\"plan-progress\" role=\"progressbar\" aria-label=\"Plan progress\" aria-valuemin=\"0\" aria-valuemax=\"{d}\" aria-valuenow=\"{d}\"><div class=\"plan-progress-fill\" style=\"width:{d}%\"></div></div>" ++
                    "<ul class=\"plan-steps\">",
                    .{ done_s, p.steps.len, done_s, p.steps.len, pct },
                );
                defer allocator.free(pt);
                try out.appendSlice(allocator, pt);
                for (p.steps) |s| {
                    const is_done = std.mem.eql(u8, s.status, "done");
                    try out.appendSlice(allocator, if (is_done) "<li><span class=\"pill-ink\">" else "<li><span class=\"pill-tag\">");
                    try appendHtmlEscaped(allocator, &out, s.status);
                    try out.appendSlice(allocator, "</span><span>");
                    try appendHtmlEscaped(allocator, &out, s.title);
                    try out.appendSlice(allocator, "</span></li>");
                }
                try out.appendSlice(allocator, "</ul></div>");
            }
        }
        try out.appendSlice(allocator, "</div></section>");

        var pnotes_count: usize = 0;
        for (rt.memories.items) |m| {
            if (std.mem.eql(u8, m.scope, runtime_mod.project_scope)) pnotes_count += 1;
        }
        if (pnotes_count > 0) {
            const pnh = try std.fmt.allocPrint(
                allocator,
                "<section class=\"rail-sec\" id=\"project-notes\"><div class=\"rail-head\">" ++
                "<h2 class=\"pane-title\">Project Notes</h2>" ++
                "<span class=\"pane-count\"><strong>{d}</strong> saved</span></div><div class=\"rail-body\">",
                .{pnotes_count},
            );
            defer allocator.free(pnh);
            try out.appendSlice(allocator, pnh);
            try out.appendSlice(allocator, "<table class=\"mem-table\"><thead><tr><th>Key</th><th class=\"num\">Bytes</th></tr></thead><tbody>");
            for (rt.memories.items) |m| {
                if (!std.mem.eql(u8, m.scope, runtime_mod.project_scope)) continue;
                try out.appendSlice(allocator, "<tr><td>");
                try appendHtmlEscaped(allocator, &out, m.key);
                const sz = try std.fmt.allocPrint(allocator, "</td><td class=\"num\">{d}</td></tr>", .{m.raw_json.len});
                defer allocator.free(sz);
                try out.appendSlice(allocator, sz);
            }
            try out.appendSlice(allocator, "</tbody></table><div style=\"padding:8px 16px\"><form method=\"POST\" action=\"/web/project-notes/clear\" style=\"margin:0\"><input type=\"hidden\" name=\"csrf\" value=\"");
            try appendHtmlEscaped(allocator, &out, csrf);
            try out.appendSlice(allocator, "\"><button class=\"btn btn-secondary btn-sm\" type=\"submit\">Clear project notes</button></form></div></div></section>");
        }

        const sess_mem_count = rt.memories.items.len - pnotes_count;
        const mh = try std.fmt.allocPrint(
            allocator,
            "<section class=\"rail-sec\" id=\"memory\"><div class=\"rail-head\">" ++
            "<h2 class=\"pane-title\">Session Memory</h2>" ++
            "<span class=\"pane-count\"><strong>{d}</strong> keys</span></div><div class=\"rail-body\">",
            .{sess_mem_count},
        );
        defer allocator.free(mh);
        try out.appendSlice(allocator, mh);
        if (sess_mem_count == 0) {
            try out.appendSlice(allocator, "<p class=\"empty-sm\">No session memory keys.</p>");
        } else {
            try out.appendSlice(allocator, "<table class=\"mem-table\"><thead><tr><th>Scope</th><th>Key</th><th class=\"num\">Bytes</th></tr></thead><tbody>");
            for (rt.memories.items) |m| {
                if (std.mem.eql(u8, m.scope, runtime_mod.project_scope)) continue;
                try out.appendSlice(allocator, "<tr><td>");
                try appendHtmlEscaped(allocator, &out, m.scope);
                try out.appendSlice(allocator, "</td><td>");
                try appendHtmlEscaped(allocator, &out, m.key);
                const sz = try std.fmt.allocPrint(allocator, "</td><td class=\"num\">{d}</td></tr>", .{m.raw_json.len});
                defer allocator.free(sz);
                try out.appendSlice(allocator, sz);
            }
            try out.appendSlice(allocator, "</tbody></table>");
        }
        try out.appendSlice(allocator, "</div></section>");
    }

    // 4. External MCP Servers (compact status list)
    {
        const snaps: []gateway_mod.StatusSnapshot = if (gateway) |gw|
            try gw.statusSnapshots(allocator)
        else
            &.{};
        defer {
            for (snaps) |s| allocator.free(s.name);
            if (snaps.len > 0) allocator.free(snaps);
        }
        const eh = try std.fmt.allocPrint(
            allocator,
            "<section class=\"rail-sec\" id=\"ext-mcp\"><div class=\"rail-head\">" ++
            "<h2 class=\"pane-title\">External MCP</h2>" ++
            "<span class=\"pane-count\"><strong>{d}</strong></span></div><div class=\"rail-body\">",
            .{snaps.len},
        );
        defer allocator.free(eh);
        try out.appendSlice(allocator, eh);
        if (snaps.len == 0) {
            try out.appendSlice(allocator, "<p class=\"empty-sm\">No external MCP servers configured.</p>");
        } else {
            try out.appendSlice(allocator, "<table class=\"mem-table\"><thead><tr><th>Server</th><th>Type</th><th>Status</th><th class=\"num\">Tools</th></tr></thead><tbody>");
            for (snaps) |s| {
                const is_up = std.mem.eql(u8, s.state, "up");
                try out.appendSlice(allocator, "<tr><td>");
                try appendHtmlEscaped(allocator, &out, s.name);
                try out.appendSlice(allocator, "</td><td>");
                try appendHtmlEscaped(allocator, &out, s.transport);
                try out.appendSlice(allocator, if (is_up) "</td><td><span class=\"pill-ink\">" else "</td><td><span class=\"pill-tag\">");
                try appendHtmlEscaped(allocator, &out, s.state);
                const tc = try std.fmt.allocPrint(allocator, "</span></td><td class=\"num\">{d}</td></tr>", .{s.tool_count});
                defer allocator.free(tc);
                try out.appendSlice(allocator, tc);
            }
            try out.appendSlice(allocator, "</tbody></table>");
        }
        try out.appendSlice(allocator, "</div></section>");
    }

    // 5. OAuth Clients & Tokens
    {
        const oth = try std.fmt.allocPrint(
            allocator,
            "<section class=\"rail-sec\" id=\"oauth-tokens\"><div class=\"rail-head\">" ++
            "<h2 class=\"pane-title\">OAuth Tokens</h2>" ++
            "<span class=\"pane-count\"><strong>{d}</strong></span></div><div class=\"rail-body\">",
            .{token_rows.len},
        );
        defer allocator.free(oth);
        try out.appendSlice(allocator, oth);
        if (token_rows.len == 0) {
            try out.appendSlice(allocator, "<p class=\"empty-sm\">No active OAuth tokens.</p>");
        } else {
            try out.appendSlice(allocator, "<table class=\"mem-table\"><thead><tr><th>Client</th><th>Access</th><th>Refresh</th><th></th></tr></thead><tbody>");
            for (token_rows) |row| {
                try out.appendSlice(allocator, "<tr><td>");
                if (row.client_name.len > 0) {
                    try appendHtmlEscaped(allocator, &out, row.client_name);
                } else {
                    try appendHtmlEscaped(allocator, &out, row.client_id);
                }
                try out.appendSlice(allocator, "</td><td>");
                const access_iso = audit_mod.formatIsoUtc(allocator, row.access_expires_at) catch try allocator.dupe(u8, "");
                defer allocator.free(access_iso);
                try appendHtmlEscaped(allocator, &out, access_iso);
                try out.appendSlice(allocator, "</td><td>");
                const refresh_iso = audit_mod.formatIsoUtc(allocator, row.refresh_expires_at) catch try allocator.dupe(u8, "");
                defer allocator.free(refresh_iso);
                try appendHtmlEscaped(allocator, &out, refresh_iso);
                try out.appendSlice(allocator, "</td><td><form method=\"POST\" action=\"/web/tokens/revoke\" style=\"margin:0\" onsubmit=\"return confirm('Revoke all tokens for this client?')\"><input type=\"hidden\" name=\"csrf\" value=\"");
                try appendHtmlEscaped(allocator, &out, csrf);
                try out.appendSlice(allocator, "\"><input type=\"hidden\" name=\"client_id\" value=\"");
                try appendHtmlEscaped(allocator, &out, row.client_id);
                try out.appendSlice(allocator, "\"><button class=\"btn btn-secondary btn-sm\" style=\"height:22px;padding:0 8px;font-size:11px\" type=\"submit\">Revoke</button></form></td></tr>");
            }
            try out.appendSlice(allocator, "</tbody></table>");
        }
        try out.appendSlice(allocator, "</div></section>");
    }

    try out.appendSlice(allocator, "</aside></main></div>");
    return out.toOwnedSlice(allocator);
}

pub fn dashboardHtml(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    tasks: *shell_mod.TaskManager,
    gateway: ?*gateway_mod.Gateway,
    csrf: []const u8,
    token_rows: []const TokenRow,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
        "<title>Extra Hands — Monitor</title>");
    try out.appendSlice(allocator, favicon_link);
    try out.appendSlice(allocator, "<style>");
    try out.appendSlice(allocator, base_css);
    try out.appendSlice(allocator, "</style>");
    try out.appendSlice(allocator, theme_head_script);
    try out.appendSlice(allocator,
        "</head><body>" ++
        "<header class=\"topbar\"><div class=\"topbar-inner\">" ++
        "<div class=\"top-left\">" ++
        "<a class=\"brand\" href=\"/web/\"><img class=\"brand-mark\" src=\"/icon.svg\" alt=\"\">Extra Hands</a>" ++
        "<span class=\"sep\"></span>" ++
        "<span class=\"ws-chip\" title=\"Active workspace\"><span class=\"ws-path\" id=\"ws-path\">",
    );
    try appendHtmlEscaped(allocator, &out, rt.workspace);
    const sandbox_pills = try std.fmt.allocPrint(
        allocator,
        "</span><button class=\"copy-btn\" id=\"copy-ws\" type=\"button\">Copy</button></span>" ++
        "<span class=\"pill-tag hide-sm\">Sandbox: {s}</span>" ++
        "<span class=\"pill-tag hide-sm\">YOLO: {}</span>" ++
        "</div><div class=\"top-right\">" ++
        "<button class=\"toggle-btn\" id=\"theme-toggle\" type=\"button\" aria-pressed=\"false\">Dark</button>" ++
        "<button class=\"toggle-btn\" id=\"alert-toggle\" type=\"button\" aria-pressed=\"false\" title=\"Sound and browser notification for approval requests\">Enable Alerts</button>" ++
        "<button class=\"toggle-btn\" id=\"live-status\" type=\"button\" title=\"Live updates via EventSource\" aria-live=\"polite\"><span class=\"dot\"></span>Live</button>" ++
        "<button class=\"btn btn-secondary btn-sm\" id=\"refresh-now\" type=\"button\" title=\"Refresh now\">Refresh</button>" ++
        "<form method=\"POST\" action=\"/web/logout\" style=\"margin:0\"><input type=\"hidden\" name=\"csrf\" value=\"",
        .{ rt.sandbox_mode.str(), rt.yolo },
    );
    defer allocator.free(sandbox_pills);
    try out.appendSlice(allocator, sandbox_pills);
    try appendHtmlEscaped(allocator, &out, csrf);
    try out.appendSlice(allocator,
        "\"><button class=\"btn btn-secondary btn-sm\" type=\"submit\">Sign out</button></form>" ++
        "</div></div></header>",
    );
    if (rt.yolo) {
        try out.appendSlice(allocator,
            "<div role=\"alert\" style=\"max-width:1280px;margin:12px auto 0;padding:10px 14px;border-radius:10px;border:1px solid #c92a2a;background:#fff5f5;color:#c92a2a;font-size:13px;font-weight:600\">" ++
            "WARNING: YOLO mode is ON — destructive command guards, remote approvals, and workspace read/write boundaries are DISABLED. Use only in trusted environments." ++
            "</div>",
        );
    }
    try out.appendSlice(allocator,
        "<div id=\"eh-toast\" role=\"status\" aria-live=\"assertive\" style=\"display:none;position:fixed;right:16px;bottom:16px;z-index:999;max-width:360px;padding:12px 14px;border-radius:10px;border:1px solid #c92a2a;background:#141413;color:#faf9f5;font-size:13px;box-shadow:0 8px 24px rgba(0,0,0,.25)\"></div>" ++
        "<div id=\"live\">",
    );
    const live = try dashboardLiveHtml(allocator, rt, tasks, gateway, csrf, token_rows);
    defer allocator.free(live);
    try out.appendSlice(allocator, live);
    try out.appendSlice(allocator,
        "</div>" ++
        "<footer class=\"footer\"><div class=\"footer-inner\">" ++
        "<span class=\"label\">Extra Hands &middot; Monitor Console</span>" ++
        "<span>Latest 200 tool calls &middot; Newest first &middot; UTC</span>" ++
        "</div></footer>" ++
        "<script>" ++
        "(function(){" ++
        "var mode='all',q=null,btns=[],rows=[],shown=null;" ++
        "function apply(){var term=(q?q.value:'').toLowerCase(),n=0;rows.forEach(function(r){var okMode=mode==='all'||r.dataset.state===mode;var okText=!term||r.textContent.toLowerCase().indexOf(term)!==-1;var vis=okMode&&okText;r.style.display=vis?'':'none';if(vis)n++;});if(shown)shown.textContent=n;}" ++
        "function saveState(){try{sessionStorage.setItem('eh_audit_q',q?q.value:'');sessionStorage.setItem('eh_audit_mode',mode);sessionStorage.setItem('eh_audit_scroll',String(window.scrollY));sessionStorage.setItem('eh_audit_log_scroll',String((document.getElementById('audit-list')||{}).scrollTop||0));}catch(e){}}" ++
        "function bind(){q=document.getElementById('audit-search');btns=document.querySelectorAll('[data-filter]');rows=document.querySelectorAll('#audit-list .log-row');shown=document.getElementById('audit-shown');" ++
        "try{q.value=sessionStorage.getItem('eh_audit_q')||'';var sm=sessionStorage.getItem('eh_audit_mode')||'all';if(sm==='all'||sm==='err'||sm==='ok')mode=sm;var al=document.getElementById('audit-list');if(al)al.scrollTop=parseInt(sessionStorage.getItem('eh_audit_log_scroll')||'0',10)||0;}catch(e){}" ++
        "btns.forEach(function(b){if(b.dataset.filter===mode)b.classList.add('active');else b.classList.remove('active');b.setAttribute('aria-pressed',b.dataset.filter===mode?'true':'false');});apply();" ++
        "if(q){q.addEventListener('input',function(){apply();saveState();});}" ++
        "btns.forEach(function(b){b.addEventListener('click',function(){btns.forEach(function(x){x.classList.remove('active');x.setAttribute('aria-pressed','false');});b.classList.add('active');b.setAttribute('aria-pressed','true');mode=b.dataset.filter;apply();saveState();});});" ++
        "var al2=document.getElementById('audit-list');if(al2)al2.addEventListener('scroll',saveState,{passive:true});" ++
        "}" ++
        "document.addEventListener('keydown',function(ev){var qq=document.getElementById('audit-search');if(!qq)return;if(ev.key==='/'&&document.activeElement!==qq&&document.activeElement.tagName!=='INPUT'){ev.preventDefault();qq.focus();}else if(ev.key==='Escape'&&document.activeElement===qq){qq.value='';apply();saveState();qq.blur();}});" ++
        "var cb=document.getElementById('copy-ws'),ws=document.getElementById('ws-path');" ++
        "if(cb&&ws&&navigator.clipboard){cb.addEventListener('click',function(){navigator.clipboard.writeText(ws.textContent).then(function(){cb.textContent='Copied';setTimeout(function(){cb.textContent='Copy';},1200);});});}" ++
        "var rf=document.getElementById('refresh-now');if(rf)rf.addEventListener('click',function(){saveState();location.reload();});" ++
        "bind();" ++
        "var live=document.getElementById('live');" ++
        "var baseTitle=document.title,seenApprovals={},alertsOn=false,audioCtx=null,toastEl=document.getElementById('eh-toast'),alertBtn=document.getElementById('alert-toggle'),toastTimer=null;" ++
        "function getApprovalIds(){var out={};if(!live)return out;live.querySelectorAll('form[action=\"/web/approve\"] input[name=\"approval_id\"]').forEach(function(inp){if(inp.value)out[inp.value]=inp.closest('.task-row');});return out;}" ++
        "function syncAlertBtn(){if(!alertBtn)return;alertBtn.textContent=alertsOn?'Alerts On':'Enable Alerts';alertBtn.classList.toggle('active',alertsOn);alertBtn.setAttribute('aria-pressed',alertsOn?'true':'false');}" ++
        "function unlockAudio(){try{var AC=window.AudioContext||window.webkitAudioContext;if(!AC)return;if(!audioCtx)audioCtx=new AC();if(audioCtx.state==='suspended')audioCtx.resume();}catch(e){}}" ++
        "function playChime(){try{if(!audioCtx)unlockAudio();if(!audioCtx)return;var t=audioCtx.currentTime;[587.33,880].forEach(function(freq,idx){var osc=audioCtx.createOscillator(),g=audioCtx.createGain();osc.type='sine';osc.frequency.setValueAtTime(freq,t+idx*0.14);g.gain.setValueAtTime(0.0001,t+idx*0.14);g.gain.exponentialRampToValueAtTime(0.18,t+idx*0.14+0.02);g.gain.exponentialRampToValueAtTime(0.0001,t+idx*0.14+0.28);osc.connect(g);g.connect(audioCtx.destination);osc.start(t+idx*0.14);osc.stop(t+idx*0.14+0.3);});}catch(e){}}" ++
        "function showToast(msg){if(!toastEl)return;toastEl.textContent=msg;toastEl.style.display='block';if(toastTimer)clearTimeout(toastTimer);toastTimer=setTimeout(function(){toastEl.style.display='none';},10000);}" ++
        "function notifyApproval(id,row){var reason='',cmd='';if(row){var rs=row.querySelector('.task-sess');if(rs)reason=rs.textContent.trim();var cm=row.querySelector('.task-cmd pre');if(cm)cmd=cm.textContent.trim().slice(0,120);}var body=(reason?reason+'\\n':'')+(cmd||('Request '+id));showToast('Approval needed: '+(cmd||id));if(alertsOn){playChime();try{if('Notification'in window&&Notification.permission==='granted'){var n=new Notification('Extra Hands — Approval Needed',{body:body,tag:'eh-'+id});n.onclick=function(){try{window.focus();}catch(e){}n.close();};}}catch(e){}}}" ++
        "try{alertsOn=localStorage.getItem('eh_alerts')==='1';}catch(e){}syncAlertBtn();" ++
        "if(alertBtn)alertBtn.addEventListener('click',function(){alertsOn=!alertsOn;try{localStorage.setItem('eh_alerts',alertsOn?'1':'0');}catch(e){}syncAlertBtn();if(alertsOn){unlockAudio();playChime();try{if('Notification'in window&&Notification.permission==='default')Notification.requestPermission();}catch(e){}}});" ++
        "seenApprovals=getApprovalIds();" ++
        "function updateTitle(){var count=Object.keys(getApprovalIds()).length;document.title=count>0?'(!) '+count+' Approval — Extra Hands':baseTitle;}updateTitle();" ++
        "function swap(html){var openKeys=[];if(live)live.querySelectorAll('#audit-list details[open]').forEach(function(d){var s=d.querySelector('summary');if(s)openKeys.push(s.textContent);});var winY=window.scrollY,al=document.getElementById('audit-list'),logY=al?al.scrollTop:0;var act=document.activeElement,actId=act&&act.id,selStart=null,selEnd=null;try{if(actId&&act.setSelectionRange){selStart=act.selectionStart;selEnd=act.selectionEnd;}}catch(e){}if(live)live.innerHTML=html;bind();var cur=getApprovalIds();Object.keys(cur).forEach(function(id){if(!seenApprovals[id])notifyApproval(id,cur[id]);});seenApprovals=cur;updateTitle();if(winY)window.scrollTo(0,winY);var al3=document.getElementById('audit-list');if(al3){al3.scrollTop=logY;al3.querySelectorAll('details').forEach(function(d){var s=d.querySelector('summary');if(s&&openKeys.indexOf(s.textContent)!==-1)d.open=true;});}if(actId){var el=document.getElementById(actId);if(el){el.focus();try{if(selStart!==null&&el.setSelectionRange)el.setSelectionRange(selStart,selEnd);}catch(e){}}}}" ++
        "var st=document.getElementById('live-status');var es=null;" ++
        "function setSt(ok){if(!st)return;st.innerHTML='<span class=\"dot\"></span>'+(ok?'Live':'Reconnecting…');st.classList.toggle('active',ok);}" ++
        "if(window.EventSource&&live){es=new EventSource('/web/events');es.addEventListener('update',function(ev){try{var d=JSON.parse(ev.data);if(typeof d.html==='string')swap(d.html);}catch(e){}});es.onopen=function(){setSt(true);};es.onerror=function(){setSt(false);};}" ++
        "window.addEventListener('beforeunload',saveState);" ++
        "})();</script>",
    );
    try out.appendSlice(allocator, theme_toggle_script);
    try out.appendSlice(allocator, "</body></html>");
    return out.toOwnedSlice(allocator);
}

pub fn localOnlyPageHtml(allocator: std.mem.Allocator, local_url: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
        "<title>Extra Hands — Local Access Only</title>",
    );
    try out.appendSlice(allocator, favicon_link);
    try out.appendSlice(allocator, "<style>");
    try out.appendSlice(allocator, base_css);
    try out.appendSlice(allocator, "</style>");
    try out.appendSlice(allocator, theme_head_script);
    try out.appendSlice(allocator,
        "</head><body style=\"display:flex;min-height:100vh;align-items:center;justify-content:center;padding:24px\">" ++
        "<main style=\"max-width:480px;width:100%;border:1px solid var(--border,#e5e5e5);border-radius:14px;padding:28px;background:var(--surface,#fff);box-shadow:0 8px 28px rgba(0,0,0,.08)\">" ++
        "<div style=\"display:flex;align-items:center;justify-content:space-between;margin-bottom:16px\">" ++
        "<span class=\"brand\" style=\"font-weight:700;font-size:16px;display:inline-flex;align-items:center;gap:8px\"><img class=\"brand-mark\" src=\"/icon.svg\" alt=\"\" style=\"width:24px;height:24px\">Extra Hands</span>" ++
        "<button class=\"toggle-btn\" id=\"theme-toggle\" type=\"button\" aria-pressed=\"false\">Dark</button>" ++
        "</div>" ++
        "<h1 style=\"font-size:20px;margin:0 0 10px\">Dashboard is Local Only</h1>" ++
        "<p style=\"font-size:14px;line-height:1.55;margin:0 0 16px;opacity:.85\">For security, the Extra Hands audit dashboard cannot be opened over a tunnel or remote host. Open it directly on your host machine using the local URL below.</p>" ++
        "<div style=\"padding:10px 12px;border-radius:8px;background:var(--bg-muted,#f5f5f4);font-family:monospace;font-size:13px;margin-bottom:18px;word-break:break-all\" id=\"local-url\">",
    );
    try appendHtmlEscaped(allocator, &out, local_url);
    try out.appendSlice(allocator,
        "</div>" ++
        "<div style=\"display:flex;gap:10px;flex-wrap:wrap\">" ++
        "<a class=\"btn btn-primary\" href=\"",
    );
    try appendHtmlEscaped(allocator, &out, local_url);
    try out.appendSlice(allocator,
        "\" style=\"text-decoration:none\">Open Local Dashboard</a>" ++
        "<button class=\"btn btn-secondary\" id=\"copy-local\" type=\"button\">Copy URL</button>" ++
        "</div>" ++
        "<script>(function(){var b=document.getElementById('copy-local'),u=document.getElementById('local-url');if(b&&u&&navigator.clipboard){b.addEventListener('click',function(){navigator.clipboard.writeText(u.textContent).then(function(){b.textContent='Copied';setTimeout(function(){b.textContent='Copy URL';},1200);});});}})();</script>",
    );
    try out.appendSlice(allocator, theme_toggle_script);
    try out.appendSlice(allocator, "</main></body></html>");
    return out.toOwnedSlice(allocator);
}

pub const security_headers = [_]struct { name: []const u8, value: []const u8 }{
    .{ .name = "X-Frame-Options", .value = "DENY" },
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "Referrer-Policy", .value = "same-origin" },
    .{ .name = "Cache-Control", .value = "no-store" },
    .{ .name = "Content-Security-Policy", .value = "default-src 'none'; img-src 'self'; connect-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'" },
};

pub const security_headers_len = 5;

pub const icon_svg =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#141413"/><path d="M22 44V26a3 3 0 0 1 6 0v8m0-12a3 3 0 0 1 6 0v12m0-9a3 3 0 0 1 6 0v12m0-6a3 3 0 0 1 6 0v13c0 8-6 14-14 14h-2c-8 0-14-6-14-14v-6a3 3 0 0 1 6 0" fill="none" stroke="#faf9f5" stroke-width="3.5" stroke-linecap="round" stroke-linejoin="round"/><circle cx="48" cy="14" r="4" fill="#faf9f5"/></svg>
;

test "escape and security headers" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendHtmlEscaped(a, &out, "<script>\"'&");
    try std.testing.expectEqualStrings("&lt;script&gt;&quot;&#39;&amp;", out.items);
    var csp_has_img = false;
    for (security_headers) |h| {
        if (std.mem.eql(u8, h.name, "Content-Security-Policy") and std.mem.indexOf(u8, h.value, "img-src 'self'") != null) csp_has_img = true;
    }
    try std.testing.expect(csp_has_img);
    const login = try loginPageHtml(a, "");
    defer a.free(login);
    try std.testing.expect(std.mem.indexOf(u8, login, "/icon.svg") != null);
    try std.testing.expect(std.mem.indexOf(u8, login, "id=\"theme-toggle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, login, "eh_theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, base_css, "data-theme=\"dark\"") != null);
    var csp_connect = false;
    for (security_headers) |h| {
        if (std.mem.eql(u8, h.name, "Content-Security-Policy") and std.mem.indexOf(u8, h.value, "connect-src 'self'") != null) csp_connect = true;
    }
    try std.testing.expect(csp_connect);
    var ref_same_origin = false;
    for (security_headers) |h| {
        if (std.mem.eql(u8, h.name, "Referrer-Policy") and std.mem.eql(u8, h.value, "same-origin")) ref_same_origin = true;
    }
    try std.testing.expect(ref_same_origin);
    const local_only = try localOnlyPageHtml(a, "http://localhost:7676/web/");
    defer a.free(local_only);
    try std.testing.expect(std.mem.indexOf(u8, local_only, "http://localhost:7676/web/") != null);
    try std.testing.expect(std.mem.indexOf(u8, local_only, "Open Local Dashboard") != null);
}

test "dashboardHtml keeps a single pane-main and pane-rail with approvals and session rules" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var rt = runtime_mod.Runtime{
        .allocator = a,
        .io = io,
        .env = &env,
        .cfg = .{ .workspace = "." },
        .workspace = try a.dupe(u8, "."),
        .home = try a.dupe(u8, "."),
        .audit = audit_mod.AuditLog.init(a, io, null),
    };
    defer rt.deinit();
    var tasks = shell_mod.TaskManager.init(a, io);
    defer tasks.deinit();

    const ap = try rt.requestApproval("s1", "del a.tmp", "Windows file delete command");
    defer {
        a.free(ap.id);
        a.free(ap.session);
        a.free(ap.command);
        a.free(ap.reason);
        a.free(ap.created);
    }
    const ap2 = try rt.requestApproval("s2", "del b.tmp", "Windows file delete command");
    defer {
        a.free(ap2.id);
        a.free(ap2.session);
        a.free(ap2.command);
        a.free(ap2.reason);
        a.free(ap2.created);
    }
    try std.testing.expect(rt.decideApprovalForSession(ap2.id));

    var req_arena = std.heap.ArenaAllocator.init(a);
    defer req_arena.deinit();
    const html = try dashboardHtml(req_arena.allocator(), &rt, &tasks, null, "csrf-tok", &.{});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, html, "class=\"pane-main\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, html, "class=\"pane-rail\""));
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"approvals\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"session-rules\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"audit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"card\"") == null);
}
