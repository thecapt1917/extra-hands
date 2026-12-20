const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const audit_mod = @import("../audit.zig");
const path_mod = @import("path.zig");
const sandbox_mod = @import("sandbox.zig");

pub const max_mem_keys: usize = 64;
pub const max_mem_value_bytes: usize = 256 * 1024;
pub const max_mem_total_bytes: usize = 2 * 1024 * 1024;
pub const mem_expiry_seconds: i64 = 2 * 60 * 60;

pub const max_plan_steps: usize = 25;
pub const max_plan_findings: usize = 25;

pub const Claim = struct {
    path: []const u8,
    owner: []const u8,
};

pub const MemEntry = struct {
    scope: []const u8,
    key: []const u8,
    raw_json: []const u8,
    updated_at: i64,
};

pub const PlanStep = struct {
    title: []const u8,
    status: []const u8,
    note: []const u8 = "",
};

pub const Plan = struct {
    scope: []const u8,
    goal: []const u8,
    steps: []const PlanStep,
    findings: []const []const u8,
    updated_at: i64,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: config.Config,
    workspace: []const u8,
    home: []const u8,
    yolo: bool = false,
    sandbox_mode: sandbox_mod.Mode = .none,
    audit: audit_mod.AuditLog,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    claims: std.ArrayList(Claim) = .empty,
    memories: std.ArrayList(MemEntry) = .empty,
    plans: std.ArrayList(Plan) = .empty,

    pub fn lock(self: *Runtime) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Runtime) void {
        self.locked.store(false, .release);
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        cfg: config.Config,
        audit_path: ?[]const u8,
        yolo: bool,
        no_sandbox: bool,
    ) !Runtime {
        const home = try config.homeDir(allocator, env);
        const ws = try path_mod.canonical(allocator, io, cfg.workspace);
        return .{
            .allocator = allocator,
            .io = io,
            .env = env,
            .cfg = cfg,
            .workspace = ws,
            .home = home,
            .yolo = yolo,
            .sandbox_mode = sandbox_mod.detect(no_sandbox),
            .audit = audit_mod.AuditLog.init(allocator, io, audit_path),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.audit.deinit();
        for (self.claims.items) |c| {
            self.allocator.free(c.path);
            self.allocator.free(c.owner);
        }
        self.claims.deinit(self.allocator);
        for (self.memories.items) |m| {
            self.allocator.free(m.scope);
            self.allocator.free(m.key);
            self.allocator.free(m.raw_json);
        }
        self.memories.deinit(self.allocator);
        for (self.plans.items) |p| self.freePlan(p);
        self.plans.deinit(self.allocator);
        self.allocator.free(self.workspace);
        self.allocator.free(self.home);
    }

    fn freePlan(self: *Runtime, p: Plan) void {
        self.allocator.free(p.scope);
        self.allocator.free(p.goal);
        for (p.steps) |s| {
            self.allocator.free(s.title);
            self.allocator.free(s.status);
            self.allocator.free(s.note);
        }
        self.allocator.free(p.steps);
        for (p.findings) |f| self.allocator.free(f);
        self.allocator.free(p.findings);
    }

    pub fn nowSec(self: *Runtime) i64 {
        return @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));
    }

    pub fn ensureAllowed(self: *Runtime, allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
        return path_mod.ensureAllowed(allocator, self.io, raw, self.workspace, self.home);
    }

    pub fn ensureClaim(self: *Runtime, owner: []const u8, canon_path: []const u8) !void {
        self.lock();
        defer self.unlock();
        for (self.claims.items) |c| {
            if (try path_mod.within(self.allocator, canon_path, c.path)) {
                if (!std.mem.eql(u8, c.owner, owner)) {
                    return error.PathClaimedByOtherSession;
                }
                return;
            }
        }
        try self.claims.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, canon_path),
            .owner = try self.allocator.dupe(u8, owner),
        });
    }

    // ---- Session Memory (mem.* & session_memory) ----

    fn pruneExpiredMemory(self: *Runtime) void {
        const now = self.nowSec();
        var i: usize = 0;
        while (i < self.memories.items.len) {
            if (now - self.memories.items[i].updated_at > mem_expiry_seconds) {
                const old = self.memories.orderedRemove(i);
                self.allocator.free(old.scope);
                self.allocator.free(old.key);
                self.allocator.free(old.raw_json);
            } else {
                i += 1;
            }
        }
    }

    fn normalizeMemJson(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) {
            if (std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{})) |p| {
                p.deinit();
                return allocator.dupe(u8, trimmed);
            } else |_| {}
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try config.appendJsonString(allocator, &out, value);
        return out.toOwnedSlice(allocator);
    }

    pub fn memSet(self: *Runtime, scope: []const u8, key: []const u8, value_str: []const u8) !usize {
        if (key.len == 0 or key.len > 128) return error.InvalidMemoryKey;
        self.lock();
        defer self.unlock();
        self.pruneExpiredMemory();
        const raw = try normalizeMemJson(self.allocator, value_str);
        errdefer self.allocator.free(raw);
        if (raw.len > max_mem_value_bytes) return error.MemoryValueTooLarge;

        var existing_idx: ?usize = null;
        var count: usize = 0;
        var total: usize = 0;
        for (self.memories.items, 0..) |m, idx| {
            if (!std.mem.eql(u8, m.scope, scope)) continue;
            if (std.mem.eql(u8, m.key, key)) {
                existing_idx = idx;
            } else {
                count += 1;
                total += m.raw_json.len;
            }
        }
        if (count >= max_mem_keys) return error.MemoryKeyLimitReached;
        if (total + raw.len > max_mem_total_bytes) return error.MemoryTotalLimitReached;

        const now = self.nowSec();
        if (existing_idx) |idx| {
            self.allocator.free(self.memories.items[idx].raw_json);
            self.memories.items[idx].raw_json = raw;
            self.memories.items[idx].updated_at = now;
        } else {
            try self.memories.append(self.allocator, .{
                .scope = try self.allocator.dupe(u8, scope),
                .key = try self.allocator.dupe(u8, key),
                .raw_json = raw,
                .updated_at = now,
            });
        }
        return raw.len;
    }

    pub fn memGet(self: *Runtime, scope: []const u8, key: []const u8) ?[]const u8 {
        self.lock();
        defer self.unlock();
        self.pruneExpiredMemory();
        for (self.memories.items) |m| {
            if (std.mem.eql(u8, m.scope, scope) and std.mem.eql(u8, m.key, key)) {
                return m.raw_json;
            }
        }
        return null;
    }

    pub fn memDelete(self: *Runtime, scope: []const u8, key: []const u8) bool {
        self.lock();
        defer self.unlock();
        self.pruneExpiredMemory();
        for (self.memories.items, 0..) |m, idx| {
            if (std.mem.eql(u8, m.scope, scope) and std.mem.eql(u8, m.key, key)) {
                const old = self.memories.orderedRemove(idx);
                self.allocator.free(old.scope);
                self.allocator.free(old.key);
                self.allocator.free(old.raw_json);
                return true;
            }
        }
        return false;
    }

    pub fn memClear(self: *Runtime, scope: []const u8) usize {
        self.lock();
        defer self.unlock();
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.memories.items.len) {
            if (std.mem.eql(u8, self.memories.items[i].scope, scope)) {
                const old = self.memories.orderedRemove(i);
                self.allocator.free(old.scope);
                self.allocator.free(old.key);
                self.allocator.free(old.raw_json);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    pub fn memKeysJson(self: *Runtime, allocator: std.mem.Allocator, scope: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        self.pruneExpiredMemory();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, '[');
        var first = true;
        for (self.memories.items) |m| {
            if (!std.mem.eql(u8, m.scope, scope)) continue;
            if (!first) try out.append(allocator, ',');
            first = false;
            try config.appendJsonString(allocator, &out, m.key);
        }
        try out.append(allocator, ']');
        return out.toOwnedSlice(allocator);
    }

    pub fn memListJson(self: *Runtime, allocator: std.mem.Allocator, scope: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        self.pruneExpiredMemory();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"keys\":[");
        var first = true;
        var count: usize = 0;
        var total: usize = 0;
        for (self.memories.items) |m| {
            if (!std.mem.eql(u8, m.scope, scope)) continue;
            if (!first) try out.append(allocator, ',');
            first = false;
            try out.appendSlice(allocator, "{\"key\":");
            try config.appendJsonString(allocator, &out, m.key);
            const meta = try std.fmt.allocPrint(allocator, ",\"bytes\":{d}}}", .{m.raw_json.len});
            defer allocator.free(meta);
            try out.appendSlice(allocator, meta);
            count += 1;
            total += m.raw_json.len;
        }
        const tail = try std.fmt.allocPrint(allocator, "],\"count\":{d},\"total_bytes\":{d}}}", .{ count, total });
        defer allocator.free(tail);
        try out.appendSlice(allocator, tail);
        return out.toOwnedSlice(allocator);
    }

    // ---- Manage Plan ----

    fn isValidStatus(s: []const u8) bool {
        return std.mem.eql(u8, s, "pending") or
            std.mem.eql(u8, s, "in_progress") or
            std.mem.eql(u8, s, "done") or
            std.mem.eql(u8, s, "skipped") or
            std.mem.eql(u8, s, "failed");
    }

    pub fn planSet(self: *Runtime, scope: []const u8, goal: []const u8, steps_in: []const PlanStep, findings_in: []const []const u8) !void {
        if (steps_in.len > max_plan_steps) return error.TooManyPlanSteps;
        if (findings_in.len > max_plan_findings) return error.TooManyPlanFindings;
        for (steps_in) |s| {
            if (!isValidStatus(s.status)) return error.InvalidPlanStatus;
        }

        var steps = try self.allocator.alloc(PlanStep, steps_in.len);
        for (steps_in, 0..) |s, i| {
            steps[i] = .{
                .title = try self.allocator.dupe(u8, s.title),
                .status = try self.allocator.dupe(u8, s.status),
                .note = try self.allocator.dupe(u8, s.note),
            };
        }
        var findings = try self.allocator.alloc([]const u8, findings_in.len);
        for (findings_in, 0..) |f, i| {
            findings[i] = try self.allocator.dupe(u8, f);
        }
        const new_plan = Plan{
            .scope = try self.allocator.dupe(u8, scope),
            .goal = try self.allocator.dupe(u8, goal),
            .steps = steps,
            .findings = findings,
            .updated_at = self.nowSec(),
        };

        self.lock();
        defer self.unlock();
        for (self.plans.items, 0..) |old, idx| {
            if (std.mem.eql(u8, old.scope, scope)) {
                self.freePlan(old);
                self.plans.items[idx] = new_plan;
                return;
            }
        }
        try self.plans.append(self.allocator, new_plan);
    }

    pub fn planGetJson(self: *Runtime, allocator: std.mem.Allocator, scope: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        for (self.plans.items) |p| {
            if (!std.mem.eql(u8, p.scope, scope)) continue;
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, "{\"goal\":");
            try config.appendJsonString(allocator, &out, p.goal);
            try out.appendSlice(allocator, ",\"steps\":[");
            for (p.steps, 0..) |s, i| {
                if (i > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"title\":");
                try config.appendJsonString(allocator, &out, s.title);
                try out.appendSlice(allocator, ",\"status\":");
                try config.appendJsonString(allocator, &out, s.status);
                if (s.note.len > 0) {
                    try out.appendSlice(allocator, ",\"note\":");
                    try config.appendJsonString(allocator, &out, s.note);
                }
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "],\"findings\":[");
            for (p.findings, 0..) |f, i| {
                if (i > 0) try out.append(allocator, ',');
                try config.appendJsonString(allocator, &out, f);
            }
            try out.appendSlice(allocator, "]}");
            return out.toOwnedSlice(allocator);
        }
        return allocator.dupe(u8, "{\"goal\":\"\",\"steps\":[],\"findings\":[]}");
    }

    pub fn planClear(self: *Runtime, scope: []const u8) bool {
        self.lock();
        defer self.unlock();
        for (self.plans.items, 0..) |p, idx| {
            if (std.mem.eql(u8, p.scope, scope)) {
                const old = self.plans.orderedRemove(idx);
                self.freePlan(old);
                return true;
            }
        }
        return false;
    }
};

test "runtime memSet limits and planSet validation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var rt = try Runtime.init(a, io, &env, try config.defaults(a, &env), null, false, true);
    defer {
        a.free(rt.cfg.workspace);
        rt.deinit();
    }
    try std.testing.expectError(error.InvalidMemoryKey, rt.memSet("s1", "", "x"));
    const huge = try a.alloc(u8, max_mem_value_bytes + 16);
    defer a.free(huge);
    @memset(huge, 'A');
    try std.testing.expectError(error.MemoryValueTooLarge, rt.memSet("s1", "big", huge));
    try std.testing.expectError(error.InvalidPlanStatus, rt.planSet("s1", "g", &.{.{ .title = "t", .status = "bogus" }}, &.{}));
    try rt.planSet("s1", "goal", &.{.{ .title = "step 1", .status = "done" }}, &.{"found"});
    const pj = try rt.planGetJson(a, "s1");
    defer a.free(pj);
    try std.testing.expect(std.mem.indexOf(u8, pj, "step 1") != null);
}

test "memKeysJson returns JSON array of keys" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var rt = try Runtime.init(a, io, &env, try config.defaults(a, &env), null, false, true);
    defer {
        a.free(rt.cfg.workspace);
        rt.deinit();
    }
    _ = try rt.memSet("s1", "alpha", "1");
    _ = try rt.memSet("s1", "beta", "2");
    const keys = try rt.memKeysJson(a, "s1");
    defer a.free(keys);
    try std.testing.expectEqualStrings("[\"alpha\",\"beta\"]", keys);
}
