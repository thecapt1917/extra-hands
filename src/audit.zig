const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const files_mod = @import("core/files.zig");

pub const max_audit_bytes: usize = 5 * 1024 * 1024;
pub const max_args_chars: usize = 500;
pub const max_output_chars: usize = 1500;
pub const max_ring_entries: usize = 200;

pub const Entry = struct {
    ts: i64,
    session: []const u8,
    tool: []const u8,
    args: []const u8,
    output: []const u8,
    is_error: bool,
};

pub const AuditLog = struct {
    allocator: std.mem.Allocator,
    io: Io,
    path: ?[]const u8,
    max_bytes: usize = max_audit_bytes,
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,
    total_calls: u64 = 0,
    total_errors: u64 = 0,

    pub fn lock(self: *AuditLog) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn unlock(self: *AuditLog) void {
        self.mutex.unlock(self.io);
    }

    pub fn init(allocator: std.mem.Allocator, io: Io, path: ?[]const u8) AuditLog {
        return .{
            .allocator = allocator,
            .io = io,
            .path = path,
        };
    }

    pub fn deinit(self: *AuditLog) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.session);
            self.allocator.free(e.tool);
            self.allocator.free(e.args);
            self.allocator.free(e.output);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn record(self: *AuditLog, session: []const u8, tool: []const u8, args: []const u8, output: []const u8, is_error: bool) void {
        const clipped_args = clipUtf8(args, max_args_chars);
        const clipped_out = clipUtf8(output, max_output_chars);

        const ts: i64 = @intCast(@divFloor(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));

        self.lock();
        defer self.unlock();

        self.total_calls += 1;
        if (is_error) self.total_errors += 1;

        if (self.entries.items.len >= max_ring_entries) {
            const old = self.entries.orderedRemove(0);
            self.allocator.free(old.session);
            self.allocator.free(old.tool);
            self.allocator.free(old.args);
            self.allocator.free(old.output);
        }
        const entry = Entry{
            .ts = ts,
            .session = self.allocator.dupe(u8, session) catch return,
            .tool = self.allocator.dupe(u8, tool) catch return,
            .args = self.allocator.dupe(u8, clipped_args) catch return,
            .output = self.allocator.dupe(u8, clipped_out) catch return,
            .is_error = is_error,
        };
        self.entries.append(self.allocator, entry) catch return;

        const p = self.path orelse return;
        self.appendJsonl(p, entry) catch {};
    }

    fn appendJsonl(self: *AuditLog, path: []const u8, entry: Entry) !void {
        if (std.fs.path.dirname(path)) |dir| {
            Io.Dir.createDirPath(Io.Dir.cwd(), self.io, dir) catch {};
        }

        // Serialize appends/rotation across processes (stdio + serve share audit.jsonl).
        const lock_path = try std.fmt.allocPrint(self.allocator, "{s}.lock", .{path});
        defer self.allocator.free(lock_path);
        const lock_file = Io.Dir.createFile(Io.Dir.cwd(), self.io, lock_path, .{
            .read = true,
            .truncate = false,
            .permissions = config.secretFilePermissions(),
        }) catch null;
        var locked = false;
        if (lock_file) |lf| {
            if (lf.lock(self.io, .exclusive)) |_| locked = true else |_| {}
        }
        defer if (lock_file) |lf| {
            if (locked) lf.unlock(self.io);
            lf.close(self.io);
        };

        // Rotate at max_bytes (5 MiB) -> audit.jsonl.1
        if (Io.Dir.statFile(Io.Dir.cwd(), self.io, path, .{})) |st| {
            if (st.size >= self.max_bytes) {
                const rot = try std.fmt.allocPrint(self.allocator, "{s}.1", .{path});
                defer self.allocator.free(rot);
                Io.Dir.rename(Io.Dir.cwd(), path, Io.Dir.cwd(), rot, self.io) catch {
                    Io.Dir.deleteFile(Io.Dir.cwd(), self.io, rot) catch {};
                    Io.Dir.rename(Io.Dir.cwd(), path, Io.Dir.cwd(), rot, self.io) catch {};
                };
            }
        } else |_| {}

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        const ts_iso = try formatIsoUtc(self.allocator, entry.ts);
        defer self.allocator.free(ts_iso);
        const prefix = try std.fmt.allocPrint(self.allocator, "{{\"ts\":\"{s}\",\"session\":", .{ts_iso});
        defer self.allocator.free(prefix);
        try line.appendSlice(self.allocator, prefix);
        try config.appendJsonString(self.allocator, &line, entry.session);
        try line.appendSlice(self.allocator, ",\"tool\":");
        try config.appendJsonString(self.allocator, &line, entry.tool);
        try line.appendSlice(self.allocator, ",\"args\":");
        try config.appendJsonString(self.allocator, &line, entry.args);
        try line.appendSlice(self.allocator, ",\"output\":");
        try config.appendJsonString(self.allocator, &line, entry.output);
        try line.appendSlice(self.allocator, ",\"isError\":");
        try line.appendSlice(self.allocator, if (entry.is_error) "true}\n" else "false}\n");

        const file = Io.Dir.createFile(Io.Dir.cwd(), self.io, path, .{
            .truncate = false,
            .read = true,
            .permissions = config.secretFilePermissions(),
        }) catch return;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return;
        try file.writePositionalAll(self.io, line.items, st.size);
    }
};

fn clipUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    const cut = files_mod.utf8Floor(s, max_bytes);
    return s[0..cut];
}

pub fn formatIsoUtc(allocator: std.mem.Allocator, unix_sec: i64) ![]u8 {
    const secs: u64 = if (unix_sec < 0) 0 else @intCast(unix_sec);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

test "formatIsoUtc produces ISO-8601 UTC" {
    const a = std.testing.allocator;
    const s = try formatIsoUtc(a, 1797582156);
    defer a.free(s);
    try std.testing.expectEqual(@as(usize, 20), s.len);
    try std.testing.expectEqual(@as(u8, 'T'), s[10]);
    try std.testing.expectEqual(@as(u8, 'Z'), s[19]);
}

test "audit log appends and rotates at threshold" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const log_path = try std.fs.path.join(a, &.{ dir, "audit.jsonl" });
    defer a.free(log_path);
    const rot_path = try std.fmt.allocPrint(a, "{s}.1", .{log_path});
    defer a.free(rot_path);

    var log = AuditLog.init(a, io, log_path);
    log.max_bytes = 120;
    defer log.deinit();

    log.record("s1", "read_file", "{}", "hello world output one", false);
    log.record("s1", "write_file", "{}", "hello world output two", false);
    log.record("s1", "grep_search", "{}", "hello world output three", false);

    const rot_stat = try Io.Dir.statFile(Io.Dir.cwd(), io, rot_path, .{});
    try std.testing.expect(rot_stat.size >= 120);
    const cur_bytes = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, log_path, a, .limited(4096));
    defer a.free(cur_bytes);
    try std.testing.expect(std.mem.indexOf(u8, cur_bytes, "grep_search") != null);
}

test "audit totals count past ring limit" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var log = AuditLog.init(a, io, null);
    defer log.deinit();
    for (0..max_ring_entries + 5) |i| {
        log.record("s", "t", "{}", "out", i % 2 == 0);
    }
    try std.testing.expectEqual(max_ring_entries, log.entries.items.len);
    try std.testing.expectEqual(@as(u64, max_ring_entries + 5), log.total_calls);
    try std.testing.expectEqual(@as(u64, (max_ring_entries + 5 + 1) / 2), log.total_errors);
}
