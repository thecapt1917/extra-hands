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
pub const max_plans: usize = 128;
pub const max_claims: usize = 512;
pub const claim_expiry_seconds: i64 = 2 * 60 * 60;
pub const max_session_allows: usize = 128;
pub const project_scope = "__project__";
pub const max_project_notes_bytes: usize = 64 * 1024;

pub const approval_ttl_seconds: i64 = 300;
pub const approval_wait_ms: u64 = 45_000;
pub const max_approvals: usize = 128;

pub const ApprovalOutcome = enum { approved, denied, timeout };

pub const SessionAllow = struct {
    session: []const u8,
    reason: []const u8,
};

pub const Approval = struct {
    id: []const u8,
    session: []const u8,
    command: []const u8,
    reason: []const u8,
    created: []const u8,
    expires_at: i64,
    approved: bool = false,
};

pub const Claim = struct {
    path: []const u8,
    owner: []const u8,
    updated_at: i64 = 0,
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
    mutex: std.Io.Mutex = .init,
    approval_cond: std.Io.Condition = .init,
    claims: std.ArrayList(Claim) = .empty,
    memories: std.ArrayList(MemEntry) = .empty,
    plans: std.ArrayList(Plan) = .empty,
    require_web_approval: bool = false,
    approval_url: []const u8 = "",
    approvals: std.ArrayList(Approval) = .empty,
    session_allows: std.ArrayList(SessionAllow) = .empty,
    services: ?@import("../tools/registry.zig").Services = null,

    pub fn lock(self: *Runtime) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn unlock(self: *Runtime) void {
        self.mutex.unlock(self.io);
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
        var rt = Runtime{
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
        rt.loadProjectNotes();
        return rt;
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
        for (self.approvals.items) |a| self.freeApproval(a);
        self.approvals.deinit(self.allocator);
        for (self.session_allows.items) |sa| {
            self.allocator.free(sa.session);
            self.allocator.free(sa.reason);
        }
        self.session_allows.deinit(self.allocator);
        if (self.approval_url.len > 0) self.allocator.free(self.approval_url);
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

    pub fn allowOutsideRead(self: *const Runtime) bool {
        return self.cfg.allow_outside_read or self.yolo;
    }

    pub fn ensureAllowedRead(self: *Runtime, allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
        return path_mod.ensureAllowedReadWithOptions(allocator, self.io, raw, self.workspace, self.home, self.allowOutsideRead());
    }

    pub fn ensureAllowedWrite(self: *Runtime, allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
        return path_mod.ensureAllowedWithOptions(allocator, self.io, raw, self.workspace, self.home, self.yolo);
    }

    pub fn ensureClaim(self: *Runtime, owner: []const u8, canon_path: []const u8) !void {
        self.lock();
        defer self.unlock();
        const now = self.nowSec();
        var ci: usize = 0;
        while (ci < self.claims.items.len) {
            if (self.claims.items[ci].updated_at > 0 and now - self.claims.items[ci].updated_at > claim_expiry_seconds) {
                const old = self.claims.orderedRemove(ci);
                self.allocator.free(old.path);
                self.allocator.free(old.owner);
            } else {
                ci += 1;
            }
        }
        for (self.claims.items, 0..) |c, idx| {
            if (try path_mod.within(self.allocator, canon_path, c.path) or try path_mod.within(self.allocator, c.path, canon_path)) {
                if (!std.mem.eql(u8, c.owner, owner)) {
                    return error.PathClaimedByOtherSession;
                }
                self.claims.items[idx].updated_at = now;
                return;
            }
        }
        while (self.claims.items.len >= max_claims) {
            const old = self.claims.orderedRemove(0);
            self.allocator.free(old.path);
            self.allocator.free(old.owner);
        }
        try self.claims.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, canon_path),
            .owner = try self.allocator.dupe(u8, owner),
            .updated_at = now,
        });
    }

    // ---- Session Memory (mem.* & session_memory) + Persistent Project Notes ----

    fn isProjectScope(scope: []const u8) bool {
        return std.mem.eql(u8, scope, project_scope);
    }

    pub fn projectNotesCount(self: *Runtime) usize {
        self.lock();
        defer self.unlock();
        var n: usize = 0;
        for (self.memories.items) |m| {
            if (isProjectScope(m.scope)) n += 1;
        }
        return n;
    }

    pub fn projectNotesPath(self: *Runtime, allocator: std.mem.Allocator) ![]u8 {
        const dir = try config.configDir(allocator, self.io, self.env);
        defer allocator.free(dir);

        const norm = try path_mod.normalizeForCompare(allocator, self.workspace);
        defer allocator.free(norm);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(norm, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
        return std.fs.path.join(allocator, &.{ dir, "projects", &hex, "notes.json" });
    }

    fn loadProjectNotes(self: *Runtime) void {
        const path = self.projectNotesPath(self.allocator) catch return;
        defer self.allocator.free(path);
        const raw = Io.Dir.readFileAlloc(Io.Dir.cwd(), self.io, path, self.allocator, .limited(max_project_notes_bytes * 2)) catch return;
        defer self.allocator.free(raw);

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch {
            std.debug.print("extra-hands: ignoring corrupt project notes file: {s}\n", .{path});
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const notes_val = parsed.value.object.get("notes") orelse return;
        if (notes_val != .object) return;

        self.lock();
        defer self.unlock();
        var total: usize = 0;
        var count: usize = 0;
        var it = notes_val.object.iterator();
        while (it.next()) |entry| {
            if (count >= max_mem_keys) break;
            const k = entry.key_ptr.*;
            if (k.len == 0 or k.len > 128) continue;
            const v_json = std.json.Stringify.valueAlloc(self.allocator, entry.value_ptr.*, .{}) catch continue;
            if (total + v_json.len > max_project_notes_bytes) {
                self.allocator.free(v_json);
                break;
            }
            const s_dup = self.allocator.dupe(u8, project_scope) catch {
                self.allocator.free(v_json);
                break;
            };
            const k_dup = self.allocator.dupe(u8, k) catch {
                self.allocator.free(s_dup);
                self.allocator.free(v_json);
                break;
            };
            self.memories.append(self.allocator, .{
                .scope = s_dup,
                .key = k_dup,
                .raw_json = v_json,
                .updated_at = self.nowSec(),
            }) catch {
                self.allocator.free(s_dup);
                self.allocator.free(k_dup);
                self.allocator.free(v_json);
                break;
            };
            count += 1;
            total += v_json.len;
        }
    }

    fn saveProjectNotesLocked(self: *Runtime) !void {
        const path = try self.projectNotesPath(self.allocator);
        defer self.allocator.free(path);
        const dir = std.fs.path.dirname(path) orelse return error.InvalidPath;
        _ = Io.Dir.createDirPathStatus(Io.Dir.cwd(), self.io, dir, .default_dir) catch {};

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, "{\"workspace\":");
        try config.appendJsonString(self.allocator, &out, self.workspace);
        const hdr = try std.fmt.allocPrint(self.allocator, ",\"updated_at\":{d},\"notes\":{{", .{self.nowSec()});
        defer self.allocator.free(hdr);
        try out.appendSlice(self.allocator, hdr);
        var first = true;
        for (self.memories.items) |m| {
            if (!isProjectScope(m.scope)) continue;
            if (!first) try out.append(self.allocator, ',');
            first = false;
            try config.appendJsonString(self.allocator, &out, m.key);
            try out.append(self.allocator, ':');
            try out.appendSlice(self.allocator, m.raw_json);
        }
        try out.appendSlice(self.allocator, "}}\n");

        const tmp = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{path});
        defer self.allocator.free(tmp);
        try Io.Dir.writeFile(Io.Dir.cwd(), self.io, .{ .sub_path = tmp, .data = out.items });
        Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), path, self.io) catch {
            try Io.Dir.writeFile(Io.Dir.cwd(), self.io, .{ .sub_path = path, .data = out.items });
            Io.Dir.deleteFile(Io.Dir.cwd(), self.io, tmp) catch {};
        };
    }

    fn pruneExpiredMemory(self: *Runtime) void {
        const now = self.nowSec();
        var i: usize = 0;
        while (i < self.memories.items.len) {
            if (!isProjectScope(self.memories.items[i].scope) and now - self.memories.items[i].updated_at > mem_expiry_seconds) {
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
        const is_proj = isProjectScope(scope);
        const total_cap = if (is_proj) max_project_notes_bytes else max_mem_total_bytes;
        if (count >= max_mem_keys) return error.MemoryKeyLimitReached;
        if (total + raw.len > total_cap) return error.MemoryTotalLimitReached;

        const now = self.nowSec();
        if (existing_idx) |idx| {
            const old_raw = self.memories.items[idx].raw_json;
            const old_ts = self.memories.items[idx].updated_at;
            self.memories.items[idx].raw_json = raw;
            self.memories.items[idx].updated_at = now;
            if (is_proj) {
                self.saveProjectNotesLocked() catch |err| {
                    self.memories.items[idx].raw_json = old_raw;
                    self.memories.items[idx].updated_at = old_ts;
                    return err;
                };
            }
            self.allocator.free(old_raw);
        } else {
            const scope_dup = try self.allocator.dupe(u8, scope);
            errdefer self.allocator.free(scope_dup);
            const key_dup = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(key_dup);
            try self.memories.append(self.allocator, .{
                .scope = scope_dup,
                .key = key_dup,
                .raw_json = raw,
                .updated_at = now,
            });
            if (is_proj) {
                self.saveProjectNotesLocked() catch |err| {
                    _ = self.memories.pop();
                    return err;
                };
            }
        }
        return raw.len;
    }

    pub fn memGet(self: *Runtime, allocator: std.mem.Allocator, scope: []const u8, key: []const u8) !?[]u8 {
        self.lock();
        defer self.unlock();
        self.pruneExpiredMemory();
        for (self.memories.items) |m| {
            if (std.mem.eql(u8, m.scope, scope) and std.mem.eql(u8, m.key, key)) {
                return try allocator.dupe(u8, m.raw_json);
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
                if (isProjectScope(scope)) self.saveProjectNotesLocked() catch {};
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
        if (removed > 0 and isProjectScope(scope)) self.saveProjectNotesLocked() catch {};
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
        while (self.plans.items.len >= max_plans) {
            const old = self.plans.orderedRemove(0);
            self.freePlan(old);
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

    // ---- Destructive command approvals ----

    pub fn setWebApproval(self: *Runtime, required: bool, approval_url: []const u8) void {
        self.lock();
        defer self.unlock();
        self.require_web_approval = required;
        if (self.approval_url.len > 0) {
            self.allocator.free(self.approval_url);
            self.approval_url = "";
        }
        if (approval_url.len > 0) {
            self.approval_url = self.allocator.dupe(u8, approval_url) catch "";
        }
    }

    pub fn webApprovalRequired(self: *Runtime) bool {
        self.lock();
        defer self.unlock();
        return self.require_web_approval;
    }

    pub fn webApprovalUrl(self: *Runtime, allocator: std.mem.Allocator) ![]u8 {
        self.lock();
        defer self.unlock();
        return allocator.dupe(u8, self.approval_url);
    }

    fn freeApproval(self: *Runtime, a: Approval) void {
        self.allocator.free(a.id);
        self.allocator.free(a.session);
        self.allocator.free(a.command);
        self.allocator.free(a.reason);
        self.allocator.free(a.created);
    }

    fn pruneApprovalsLocked(self: *Runtime) void {
        const now = self.nowSec();
        var i: usize = 0;
        while (i < self.approvals.items.len) {
            if (self.approvals.items[i].expires_at <= now) {
                const old = self.approvals.orderedRemove(i);
                self.freeApproval(old);
            } else {
                i += 1;
            }
        }
    }

    fn randomApprovalId(self: *Runtime) ![]const u8 {
        var bytes: [9]u8 = undefined;
        self.io.random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        return self.allocator.dupe(u8, &hex);
    }

    fn formatLocalTime(self: *Runtime, allocator: std.mem.Allocator, unix_sec: i64) ![]const u8 {
        _ = self;
        const secs: u64 = if (unix_sec < 0) 0 else @intCast(unix_sec);
        const es = std.time.epoch.EpochSeconds{ .secs = secs };
        const ds = es.getDaySeconds();
        return std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
        });
    }

    pub fn requestApproval(self: *Runtime, session: []const u8, command: []const u8, reason: []const u8) !Approval {
        self.lock();
        defer self.unlock();
        self.pruneApprovalsLocked();
        for (self.approvals.items) |item| {
            if (!item.approved and std.mem.eql(u8, item.session, session) and std.mem.eql(u8, item.command, command)) {
                return .{
                    .id = try self.allocator.dupe(u8, item.id),
                    .session = try self.allocator.dupe(u8, item.session),
                    .command = try self.allocator.dupe(u8, item.command),
                    .reason = try self.allocator.dupe(u8, item.reason),
                    .created = try self.allocator.dupe(u8, item.created),
                    .expires_at = item.expires_at,
                    .approved = item.approved,
                };
            }
        }
        const now = self.nowSec();
        const item_id = try self.randomApprovalId();
        errdefer self.allocator.free(item_id);
        const item_sess = try self.allocator.dupe(u8, session);
        errdefer self.allocator.free(item_sess);
        const item_cmd = try self.allocator.dupe(u8, command);
        errdefer self.allocator.free(item_cmd);
        const item_reason = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(item_reason);
        const created = try self.formatLocalTime(self.allocator, now);
        errdefer self.allocator.free(created);
        const item = Approval{
            .id = item_id,
            .session = item_sess,
            .command = item_cmd,
            .reason = item_reason,
            .created = created,
            .expires_at = now + approval_ttl_seconds,
        };
        while (self.approvals.items.len >= max_approvals) {
            var oldest_idx: usize = 0;
            var oldest_exp = self.approvals.items[0].expires_at;
            for (self.approvals.items, 0..) |existing, idx| {
                if (existing.expires_at < oldest_exp) {
                    oldest_exp = existing.expires_at;
                    oldest_idx = idx;
                }
            }
            const old = self.approvals.orderedRemove(oldest_idx);
            self.freeApproval(old);
        }
        try self.approvals.append(self.allocator, item);
        return .{
            .id = try self.allocator.dupe(u8, item.id),
            .session = try self.allocator.dupe(u8, item.session),
            .command = try self.allocator.dupe(u8, item.command),
            .reason = try self.allocator.dupe(u8, item.reason),
            .created = try self.allocator.dupe(u8, item.created),
            .expires_at = item.expires_at,
            .approved = item.approved,
        };
    }

    pub fn consumeApproval(self: *Runtime, session: []const u8, command: []const u8) bool {
        self.lock();
        defer self.unlock();
        self.pruneApprovalsLocked();
        for (self.approvals.items, 0..) |item, idx| {
            if (item.approved and std.mem.eql(u8, item.session, session) and std.mem.eql(u8, item.command, command)) {
                const old = self.approvals.orderedRemove(idx);
                self.freeApproval(old);
                return true;
            }
        }
        return false;
    }

    pub fn pendingApprovals(self: *Runtime, allocator: std.mem.Allocator) ![]Approval {
        self.lock();
        defer self.unlock();
        self.pruneApprovalsLocked();
        var out: std.ArrayList(Approval) = .empty;
        for (self.approvals.items) |item| {
            if (item.approved) continue;
            try out.append(allocator, .{
                .id = try allocator.dupe(u8, item.id),
                .session = try allocator.dupe(u8, item.session),
                .command = try allocator.dupe(u8, item.command),
                .reason = try allocator.dupe(u8, item.reason),
                .created = try allocator.dupe(u8, item.created),
                .expires_at = item.expires_at,
                .approved = item.approved,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn decideApproval(self: *Runtime, id: []const u8, approve: bool) bool {
        return self.decideApprovalInner(id, approve, false);
    }

    pub fn decideApprovalForSession(self: *Runtime, id: []const u8) bool {
        return self.decideApprovalInner(id, true, true);
    }

    fn decideApprovalInner(self: *Runtime, id: []const u8, approve: bool, remember_session: bool) bool {
        var found = false;
        {
            self.lock();
            defer self.unlock();
            self.pruneApprovalsLocked();
            for (self.approvals.items, 0..) |item, idx| {
                if (!std.mem.eql(u8, item.id, id)) continue;
                if (approve) {
                    self.approvals.items[idx].approved = true;
                    self.approvals.items[idx].expires_at = self.nowSec() + approval_ttl_seconds;
                    if (remember_session) {
                        self.addSessionAllowLocked(item.session, item.reason) catch {};
                    }
                } else {
                    const old = self.approvals.orderedRemove(idx);
                    self.freeApproval(old);
                }
                found = true;
                break;
            }
        }
        if (found) self.approval_cond.broadcast(self.io);
        return found;
    }

    fn addSessionAllowLocked(self: *Runtime, session: []const u8, reason: []const u8) !void {
        for (self.session_allows.items) |sa| {
            if (std.mem.eql(u8, sa.session, session) and std.mem.eql(u8, sa.reason, reason)) {
                return;
            }
        }
        const s_dup = try self.allocator.dupe(u8, session);
        errdefer self.allocator.free(s_dup);
        const r_dup = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(r_dup);
        while (self.session_allows.items.len >= max_session_allows) {
            const old = self.session_allows.orderedRemove(0);
            self.allocator.free(old.session);
            self.allocator.free(old.reason);
        }
        try self.session_allows.append(self.allocator, .{
            .session = s_dup,
            .reason = r_dup,
        });
    }

    pub fn isSessionAllowed(self: *Runtime, session: ?[]const u8, reason: []const u8) bool {
        const s = session orelse "default";
        self.lock();
        defer self.unlock();
        for (self.session_allows.items) |sa| {
            if (std.mem.eql(u8, sa.session, s) and std.mem.eql(u8, sa.reason, reason)) {
                return true;
            }
        }
        return false;
    }

    pub fn listSessionAllows(self: *Runtime, allocator: std.mem.Allocator) ![]SessionAllow {
        self.lock();
        defer self.unlock();
        var out: std.ArrayList(SessionAllow) = .empty;
        for (self.session_allows.items) |sa| {
            try out.append(allocator, .{
                .session = try allocator.dupe(u8, sa.session),
                .reason = try allocator.dupe(u8, sa.reason),
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn revokeSessionAllow(self: *Runtime, session: []const u8, reason: []const u8) bool {
        self.lock();
        defer self.unlock();
        for (self.session_allows.items, 0..) |sa, idx| {
            if (std.mem.eql(u8, sa.session, session) and std.mem.eql(u8, sa.reason, reason)) {
                const old = self.session_allows.orderedRemove(idx);
                self.allocator.free(old.session);
                self.allocator.free(old.reason);
                return true;
            }
        }
        return false;
    }

    pub fn waitApproval(self: *Runtime, id: []const u8, wait_ms: u64) ApprovalOutcome {
        const deadline: Io.Timeout = .{
            .deadline = Io.Clock.Timestamp.fromNow(self.io, .{
                .raw = Io.Duration.fromMilliseconds(@intCast(wait_ms)),
                .clock = .awake,
            }),
        };
        self.lock();
        defer self.unlock();
        while (true) {
            self.pruneApprovalsLocked();
            var found_idx: ?usize = null;
            for (self.approvals.items, 0..) |item, idx| {
                if (std.mem.eql(u8, item.id, id)) {
                    found_idx = idx;
                    break;
                }
            }
            const idx = found_idx orelse return .denied;
            if (self.approvals.items[idx].approved) {
                const old = self.approvals.orderedRemove(idx);
                self.freeApproval(old);
                return .approved;
            }
            self.approval_cond.waitTimeout(self.io, &self.mutex, deadline) catch |err| switch (err) {
                error.Timeout, error.Canceled => {
                    self.pruneApprovalsLocked();
                    for (self.approvals.items, 0..) |item, i| {
                        if (std.mem.eql(u8, item.id, id)) {
                            if (item.approved) {
                                const old = self.approvals.orderedRemove(i);
                                self.freeApproval(old);
                                return .approved;
                            }
                            return .timeout;
                        }
                    }
                    return .denied;
                },
            };
        }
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

test "approval store dedupes, approves, consumes once and caps" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var rt = try Runtime.init(a, io, &env, try config.defaults(a, &env), null, false, true);
    defer {
        a.free(rt.cfg.workspace);
        rt.deinit();
    }

    const first = try rt.requestApproval("s1", "rm -rf /tmp/x", "destructive recursive delete");
    defer {
        a.free(first.id);
        a.free(first.session);
        a.free(first.command);
        a.free(first.reason);
        a.free(first.created);
    }
    const second = try rt.requestApproval("s1", "rm -rf /tmp/x", "destructive recursive delete");
    defer {
        a.free(second.id);
        a.free(second.session);
        a.free(second.command);
        a.free(second.reason);
        a.free(second.created);
    }
    try std.testing.expectEqualStrings(first.id, second.id);

    try std.testing.expect(!rt.consumeApproval("s1", "rm -rf /tmp/x"));
    try std.testing.expect(rt.decideApproval(first.id, true));
    try std.testing.expect(rt.consumeApproval("s1", "rm -rf /tmp/x"));
    try std.testing.expect(!rt.consumeApproval("s1", "rm -rf /tmp/x"));

    const denied = try rt.requestApproval("s1", "git reset --hard", "destructive git operation");
    try std.testing.expect(rt.decideApproval(denied.id, false));
    a.free(denied.id);
    a.free(denied.session);
    a.free(denied.command);
    a.free(denied.reason);
    a.free(denied.created);
    try std.testing.expect(!rt.consumeApproval("s1", "git reset --hard"));

    // Cap: at most max_approvals pending entries retained.
    var ids = std.ArrayList([]const u8).empty;
    defer {
        for (ids.items) |id| a.free(id);
        ids.deinit(a);
    }
    var i: usize = 0;
    while (i < max_approvals + 20) : (i += 1) {
        const cmd = try std.fmt.allocPrint(a, "del file-{d}.tmp", .{i});
        defer a.free(cmd);
        const ap = try rt.requestApproval("s2", cmd, "Windows file delete command");
        try ids.append(a, ap.id);
        a.free(ap.session);
        a.free(ap.command);
        a.free(ap.reason);
        a.free(ap.created);
    }
    const pending = try rt.pendingApprovals(a);
    defer {
        for (pending) |ap| {
            a.free(ap.id);
            a.free(ap.session);
            a.free(ap.command);
            a.free(ap.reason);
            a.free(ap.created);
        }
        a.free(pending);
    }
    try std.testing.expect(pending.len <= max_approvals);
}

test "waitApproval handles approved, denied, and timeout outcomes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var rt = Runtime{
        .allocator = a,
        .io = io,
        .env = &env,
        .cfg = .{ .workspace = "." },
        .workspace = try a.dupe(u8, "."),
        .home = try a.dupe(u8, "."),
        .audit = audit_mod.AuditLog.init(a, io, null),
    };
    defer rt.deinit();

    // Timeout keeps pending entry alive for manual retry.
    const ap_t = try rt.requestApproval("s1", "del a.tmp", "Windows file delete command");
    defer {
        a.free(ap_t.id);
        a.free(ap_t.session);
        a.free(ap_t.command);
        a.free(ap_t.reason);
        a.free(ap_t.created);
    }
    try std.testing.expectEqual(ApprovalOutcome.timeout, rt.waitApproval(ap_t.id, 40));

    const Decider = struct {
        fn run(r: *Runtime, id: []const u8, approve: bool) void {
            r.io.sleep(Io.Duration.fromMilliseconds(20), .awake) catch {};
            _ = r.decideApproval(id, approve);
        }
    };

    // Approved from another thread wakes waitApproval and consumes entry once.
    const t_ok = try std.Thread.spawn(.{}, Decider.run, .{ &rt, ap_t.id, true });
    try std.testing.expectEqual(ApprovalOutcome.approved, rt.waitApproval(ap_t.id, 2_000));
    t_ok.join();
    try std.testing.expect(!rt.consumeApproval("s1", "del a.tmp"));

    // Denied from another thread wakes waitApproval with .denied.
    const ap_d = try rt.requestApproval("s1", "del b.tmp", "Windows file delete command");
    defer {
        a.free(ap_d.id);
        a.free(ap_d.session);
        a.free(ap_d.command);
        a.free(ap_d.reason);
        a.free(ap_d.created);
    }
    const t_no = try std.Thread.spawn(.{}, Decider.run, .{ &rt, ap_d.id, false });
    try std.testing.expectEqual(ApprovalOutcome.denied, rt.waitApproval(ap_d.id, 2_000));
    t_no.join();
}

test "decideApprovalForSession stores per-reason session rule and supports revoke" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var rt = Runtime{
        .allocator = a,
        .io = io,
        .env = &env,
        .cfg = .{ .workspace = "." },
        .workspace = try a.dupe(u8, "."),
        .home = try a.dupe(u8, "."),
        .audit = audit_mod.AuditLog.init(a, io, null),
    };
    defer rt.deinit();

    const ap = try rt.requestApproval("s1", "del a.tmp", "Windows file delete command");
    defer {
        a.free(ap.id);
        a.free(ap.session);
        a.free(ap.command);
        a.free(ap.reason);
        a.free(ap.created);
    }
    try std.testing.expect(rt.decideApprovalForSession(ap.id));
    try std.testing.expect(rt.isSessionAllowed("s1", "Windows file delete command"));
    try std.testing.expect(!rt.isSessionAllowed("s1", "Recursive directory remove"));
    try std.testing.expect(!rt.isSessionAllowed("s2", "Windows file delete command"));

    const list = try rt.listSessionAllows(a);
    defer {
        for (list) |sa| {
            a.free(sa.session);
            a.free(sa.reason);
        }
        a.free(list);
    }
    try std.testing.expectEqual(@as(usize, 1), list.len);

    try std.testing.expect(rt.revokeSessionAllow("s1", "Windows file delete command"));
    try std.testing.expect(!rt.isSessionAllowed("s1", "Windows file delete command"));
    try std.testing.expect(!rt.revokeSessionAllow("s1", "Windows file delete command"));
}

test "project_notes persists across Runtime restarts and isolates workspaces" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const home_dir = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home_dir);
    const ws1 = try std.fs.path.join(a, &.{ root, "ws1" });
    defer a.free(ws1);
    const ws2 = try std.fs.path.join(a, &.{ root, "ws2" });
    defer a.free(ws2);
    try Io.Dir.createDirPath(Io.Dir.cwd(), io, home_dir);
    try Io.Dir.createDirPath(Io.Dir.cwd(), io, ws1);
    try Io.Dir.createDirPath(Io.Dir.cwd(), io, ws2);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("EXTRA_HANDS_HOME", home_dir);

    var notes_path: []u8 = &.{};
    defer if (notes_path.len > 0) a.free(notes_path);
    {
        var rt1 = try Runtime.init(a, io, &env, .{ .workspace = ws1 }, null, false, true);
        defer rt1.deinit();
        notes_path = try rt1.projectNotesPath(a);
        _ = try rt1.memSet(project_scope, "decision", "use-zig");
        try std.testing.expectEqual(@as(usize, 1), rt1.projectNotesCount());
    }

    // Reload same workspace -> persisted note is restored.
    {
        var rt1_reload = try Runtime.init(a, io, &env, .{ .workspace = ws1 }, null, false, true);
        defer rt1_reload.deinit();
        try std.testing.expectEqual(@as(usize, 1), rt1_reload.projectNotesCount());
        const got = (try rt1_reload.memGet(a, project_scope, "decision")) orelse return error.TestUnexpectedResult;
        defer a.free(got);
        try std.testing.expectEqualStrings("\"use-zig\"", got);
    }

    // Different workspace -> isolated (empty).
    {
        var rt2 = try Runtime.init(a, io, &env, .{ .workspace = ws2 }, null, false, true);
        defer rt2.deinit();
        try std.testing.expectEqual(@as(usize, 0), rt2.projectNotesCount());
    }

    // Corrupt JSON file -> Runtime.init starts cleanly with 0 notes.
    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = notes_path, .data = "{not valid json" });
    {
        var rt_bad = try Runtime.init(a, io, &env, .{ .workspace = ws1 }, null, false, true);
        defer rt_bad.deinit();
        try std.testing.expectEqual(@as(usize, 0), rt_bad.projectNotesCount());
    }
}
