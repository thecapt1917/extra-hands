const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const config = @import("../config.zig");
const files_mod = @import("files.zig");
const runtime_mod = @import("runtime.zig");
const winjob = @import("winjob.zig");

pub const max_calls: usize = 64;
pub const max_mem_ops: usize = 256;
pub const max_concurrent_calls: usize = 8;
pub const max_running: usize = 6;
pub const max_seconds: u32 = 120;
pub const default_tool_timeout_ms: u32 = 65_000;
pub const max_done_executions: usize = 32;
pub const max_logs: usize = 200;
pub const max_log_chars: usize = 2000;
pub const max_log_total_bytes: usize = 8 * 1024;
pub const max_result_bytes: usize = 24 * 1024;
pub const max_error_bytes: usize = 4 * 1024;
pub const max_stderr_bytes: usize = 4096;

pub const InvokeResult = struct {
    text: []const u8,
    is_error: bool,
};

pub const InvokeFn = *const fn (
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    session_id: []const u8,
    tool_name: []const u8,
    args_val: ?std.json.Value,
    raw_args_json: []const u8,
) anyerror!InvokeResult;

pub const ExecRecord = struct {
    id: []const u8,
    scope: []const u8,
    status: []const u8, // "done" | "error" | "canceled"
    result_json: []const u8,
    err_text: []const u8,
    response_json: []const u8,
};

pub const ActiveExec = struct {
    id: []const u8,
    scope: []const u8,
    child: ?std.process.Child = null,
    canceled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    timed_out: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(2),
    killed: bool = false,
    job: winjob.Job = null,

    fn release(self: *ActiveExec, a: std.mem.Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            a.free(self.id);
            a.free(self.scope);
            a.destroy(self);
        }
    }
};

const ExecJob = struct {
    mgr: *Manager,
    rt: *runtime_mod.Runtime,
    exec_id: []const u8,
    session_id: []const u8,
    code: []const u8,
    worker_path: []const u8,
    invoke: InvokeFn,
    active: *ActiveExec,

    fn run(self: *ExecJob) void {
        const mgr = self.mgr;
        const a = mgr.allocator;
        defer {
            self.active.release(a);
            a.free(self.exec_id);
            a.free(self.session_id);
            a.free(self.code);
            a.free(self.worker_path);
            a.destroy(self);
        }
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const work_alloc = arena_state.allocator();

        mgr.runJob(work_alloc, self) catch |err| {
            const err_name = @errorName(err);
            const status: []const u8 = if (self.active.canceled.load(.acquire)) "canceled" else "error";
            var out: std.ArrayList(u8) = .empty;
            out.appendSlice(work_alloc, "{\"execution_id\":") catch {};
            config.appendJsonString(work_alloc, &out, self.exec_id) catch {};
            out.appendSlice(work_alloc, ",\"status\":") catch {};
            config.appendJsonString(work_alloc, &out, status) catch {};
            out.appendSlice(work_alloc, ",\"result\":null,\"error\":") catch {};
            config.appendJsonString(work_alloc, &out, err_name) catch {};
            out.appendSlice(work_alloc, ",\"logs\":[]}") catch {};
            mgr.storeRecord(self.session_id, self.exec_id, status, "null", err_name, out.items) catch {};
        };

        mgr.lock();
        if (self.active.child) |*c| {
            winjob.terminate(self.active.job);
            if (!self.active.killed) {
                c.kill(mgr.io);
                self.active.killed = true;
            }
            self.active.child = null;
        }
        winjob.close(self.active.job);
        self.active.job = null;
        for (mgr.active.items, 0..) |act, i| {
            if (act == self.active) {
                _ = mgr.active.orderedRemove(i);
                break;
            }
        }
        self.active.done.store(true, .release);
        mgr.unlock();
    }
};

const StderrCapture = struct {
    io: Io,
    file: Io.File,
    allocator: std.mem.Allocator,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    buf: std.ArrayList(u8) = .empty,

    fn lock(self: *StderrCapture) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *StderrCapture) void {
        self.locked.store(false, .release);
    }

    fn drain(self: *StderrCapture) void {
        var rbuf: [4096]u8 = undefined;
        var reader: Io.File.Reader = .init(self.file, self.io, &rbuf);
        var chunk: [2048]u8 = undefined;
        while (true) {
            const n = reader.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            self.lock();
            if (self.buf.items.len < max_stderr_bytes) {
                const remain = max_stderr_bytes - self.buf.items.len;
                const take = @min(n, remain);
                self.buf.appendSlice(self.allocator, chunk[0..take]) catch {};
            }
            self.unlock();
        }
    }

    fn snapshot(self: *StderrCapture, allocator: std.mem.Allocator) ![]u8 {
        self.lock();
        defer self.unlock();
        return allocator.dupe(u8, self.buf.items);
    }

    fn deinit(self: *StderrCapture) void {
        self.buf.deinit(self.allocator);
    }
};

const WorkerWatchdog = struct {
    io: Io,
    mgr: *Manager,
    active: *ActiveExec,
    timeout_s: u32,
    stop_flag: *std.atomic.Value(bool),

    fn run(self: *WorkerWatchdog) void {
        const total_ms: u64 = @as(u64, self.timeout_s) * 1000;
        var elapsed_ms: u64 = 0;
        while (elapsed_ms < total_ms) {
            if (self.stop_flag.load(.acquire) or self.active.done.load(.acquire)) return;
            const step: u64 = @min(50, total_ms - elapsed_ms);
            Io.sleep(self.io, Io.Duration.fromMilliseconds(@intCast(step)), .awake) catch return;
            elapsed_ms += step;
        }
        if (self.stop_flag.load(.acquire) or self.active.done.load(.acquire) or self.active.canceled.load(.acquire)) return;
        self.mgr.lock();
        defer self.mgr.unlock();
        if (self.active.child) |*c| {
            if (!self.active.killed and !self.active.canceled.load(.acquire)) {
                self.active.timed_out.store(true, .release);
                winjob.terminate(self.active.job);
                c.kill(self.io);
                self.active.killed = true;
            }
        }
    }
};

const CallShared = struct {
    io: Io,
    writer: *Io.File.Writer,
    write_locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    tool_errors: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn lockWrite(self: *CallShared) void {
        while (self.write_locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlockWrite(self: *CallShared) void {
        self.write_locked.store(false, .release);
    }

    fn writeLine(self: *CallShared, bytes: []const u8) void {
        self.lockWrite();
        defer self.unlockWrite();
        self.writer.interface.writeAll(bytes) catch return;
        self.writer.interface.flush() catch {};
    }
};

const CallCtx = struct {
    shared: *CallShared,
    rt: *runtime_mod.Runtime,
    session_id: []const u8,
    invoke: InvokeFn,
    id_num: i64,
    name: []const u8,
    args_val: ?std.json.Value,

    fn run(self: *CallCtx) void {
        defer std.heap.smp_allocator.destroy(self);
        var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        while (true) {
            const cur = self.shared.in_flight.load(.acquire);
            if (cur >= max_concurrent_calls) {
                self.shared.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
                continue;
            }
            if (self.shared.in_flight.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) break;
        }
        defer _ = self.shared.in_flight.fetchSub(1, .acq_rel);

        var raw_args_buf: std.ArrayList(u8) = .empty;
        if (self.args_val) |av| {
            appendValueJson(a, &raw_args_buf, av) catch {};
        } else {
            raw_args_buf.appendSlice(a, "{}") catch {};
        }
        const res = self.invoke(a, self.rt, self.session_id, self.name, self.args_val, raw_args_buf.items) catch |err| InvokeResult{
            .text = @errorName(err),
            .is_error = true,
        };
        if (res.is_error) _ = self.shared.tool_errors.fetchAdd(1, .acq_rel);
        var resp: std.ArrayList(u8) = .empty;
        const pfx = std.fmt.allocPrint(a, "{{\"id\":{d},\"text\":", .{self.id_num}) catch return;
        resp.appendSlice(a, pfx) catch return;
        config.appendJsonString(a, &resp, res.text) catch return;
        resp.appendSlice(a, if (res.is_error) ",\"isError\":true}\n" else ",\"isError\":false}\n") catch return;
        self.shared.writeLine(resp.items);
    }
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: Io,
    worker_path: ?[]const u8,
    timeout_seconds: u32 = max_seconds,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    seq: u64 = 0,
    active: std.ArrayList(*ActiveExec) = .empty,
    records: std.ArrayList(ExecRecord) = .empty,

    fn lock(self: *Manager) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Manager) void {
        self.locked.store(false, .release);
    }

    pub fn init(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) Manager {
        const found = findWorker(allocator, io, env) catch null;
        return .{
            .allocator = allocator,
            .io = io,
            .worker_path = found,
        };
    }

    pub fn deinit(self: *Manager) void {
        if (self.worker_path) |p| self.allocator.free(p);
        self.lock();
        for (self.active.items) |act| {
            if (act.child) |*c| {
                winjob.terminate(act.job);
                if (!act.killed) {
                    c.kill(self.io);
                    act.killed = true;
                }
            }
        }
        self.active.deinit(self.allocator);
        self.unlock();
        for (self.records.items) |r| {
            self.allocator.free(r.id);
            self.allocator.free(r.scope);
            self.allocator.free(r.status);
            self.allocator.free(r.result_json);
            self.allocator.free(r.err_text);
            self.allocator.free(r.response_json);
        }
        self.records.deinit(self.allocator);
    }

    pub fn available(self: *const Manager) bool {
        return self.worker_path != null;
    }

    fn findWorker(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !?[]const u8 {
        if (config.getEnvAny(env, &.{ "EXTRA_HANDS_WORKER", "GEMINI_HANDS_WORKER" })) |override| {
            const st = Io.Dir.statFile(Io.Dir.cwd(), io, override, .{}) catch return null;
            if (st.kind == .file) return try allocator.dupe(u8, override);
        }
        const exe_dir = try std.process.executableDirPathAlloc(io, allocator);
        defer allocator.free(exe_dir);
        const name = if (builtin.os.tag == .windows) "extra-hands-worker.exe" else "extra-hands-worker";
        const sibling = try std.fs.path.join(allocator, &.{ exe_dir, name });
        const st = Io.Dir.statFile(Io.Dir.cwd(), io, sibling, .{}) catch {
            allocator.free(sibling);
            return null;
        };
        if (st.kind == .file) return sibling;
        allocator.free(sibling);
        return null;
    }

    fn storeRecord(self: *Manager, scope: []const u8, id: []const u8, status: []const u8, result_json: []const u8, err_text: []const u8, response_json: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (self.records.items.len >= max_done_executions) {
            const old = self.records.orderedRemove(0);
            self.allocator.free(old.id);
            self.allocator.free(old.scope);
            self.allocator.free(old.status);
            self.allocator.free(old.result_json);
            self.allocator.free(old.err_text);
            self.allocator.free(old.response_json);
        }
        try self.records.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, id),
            .scope = try self.allocator.dupe(u8, scope),
            .status = try self.allocator.dupe(u8, status),
            .result_json = try self.allocator.dupe(u8, result_json),
            .err_text = try self.allocator.dupe(u8, err_text),
            .response_json = try self.allocator.dupe(u8, response_json),
        });
    }

    pub fn execute(
        self: *Manager,
        allocator: std.mem.Allocator,
        rt: *runtime_mod.Runtime,
        session_id: []const u8,
        code: []const u8,
        yield_ms: u32,
        invoke: InvokeFn,
    ) ![]const u8 {
        const wpath = self.worker_path orelse return error.WorkerNotAvailable;
        self.lock();
        if (self.active.items.len >= max_running) {
            self.unlock();
            return error.TooManyRunningExecutions;
        }
        self.seq += 1;
        const exec_id = try std.fmt.allocPrint(self.allocator, "exec-{d}", .{self.seq});
        self.unlock();
        errdefer self.allocator.free(exec_id);

        const active = try self.allocator.create(ActiveExec);
        active.* = .{
            .id = try self.allocator.dupe(u8, exec_id),
            .scope = try self.allocator.dupe(u8, session_id),
        };
        errdefer {
            self.allocator.free(active.id);
            self.allocator.free(active.scope);
            self.allocator.destroy(active);
        }

        const job = try self.allocator.create(ExecJob);
        job.* = .{
            .mgr = self,
            .rt = rt,
            .exec_id = exec_id,
            .session_id = try self.allocator.dupe(u8, session_id),
            .code = try self.allocator.dupe(u8, code),
            .worker_path = try self.allocator.dupe(u8, wpath),
            .invoke = invoke,
            .active = active,
        };
        errdefer {
            self.allocator.free(job.session_id);
            self.allocator.free(job.code);
            self.allocator.free(job.worker_path);
            self.allocator.destroy(job);
        }

        self.lock();
        try self.active.append(self.allocator, active);
        self.unlock();

        const thread = std.Thread.spawn(.{}, ExecJob.run, .{job}) catch |err| {
            self.lock();
            for (self.active.items, 0..) |act, i| {
                if (act == active) {
                    _ = self.active.orderedRemove(i);
                    break;
                }
            }
            self.unlock();
            return err;
        };
        thread.detach();

        defer active.release(self.allocator);

        var waited_ms: u32 = 0;
        while (waited_ms < yield_ms) {
            if (active.done.load(.acquire)) break;
            const step: u32 = @min(20, yield_ms - waited_ms);
            Io.sleep(self.io, Io.Duration.fromMilliseconds(step), .awake) catch break;
            waited_ms += step;
        }

        if (active.done.load(.acquire)) {
            self.lock();
            defer self.unlock();
            for (self.records.items) |r| {
                if (std.mem.eql(u8, r.id, active.id)) {
                    return try allocator.dupe(u8, r.response_json);
                }
            }
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"execution_id\":");
        try config.appendJsonString(allocator, &out, active.id);
        try out.appendSlice(allocator, ",\"status\":\"running\"}");
        return out.toOwnedSlice(allocator);
    }

    fn runJob(self: *Manager, allocator: std.mem.Allocator, job: *ExecJob) !void {
        const rt = job.rt;
        const exec_id = job.exec_id;
        const session_id = job.session_id;
        const code = job.code;
        const wpath = job.worker_path;
        const invoke = job.invoke;

        var child = try std.process.spawn(self.io, .{
            .argv = &.{wpath},
            .cwd = .{ .path = rt.workspace },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        const sin = child.stdin orelse {
            child.kill(self.io);
            return error.WorkerPipeFailed;
        };
        const sout = child.stdout orelse {
            child.kill(self.io);
            return error.WorkerPipeFailed;
        };
        const child_job = if (comptime builtin.os.tag == .windows) (if (child.id) |h| winjob.attach(&.{h}) else null) else null;
        var stderr_capture: ?*StderrCapture = null;
        var stderr_thread: ?std.Thread = null;
        if (child.stderr) |serr| {
            const sc = try allocator.create(StderrCapture);
            sc.* = .{ .io = self.io, .file = serr, .allocator = allocator };
            stderr_capture = sc;
            stderr_thread = std.Thread.spawn(.{}, StderrCapture.drain, .{sc}) catch null;
        }
        defer {
            if (stderr_thread) |t| t.join();
            if (stderr_capture) |sc| {
                sc.deinit();
                allocator.destroy(sc);
            }
        }

        self.lock();
        if (job.active.canceled.load(.acquire)) {
            winjob.terminate(child_job);
            child.kill(self.io);
            winjob.close(child_job);
            self.unlock();
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(allocator, "{\"execution_id\":");
            try config.appendJsonString(allocator, &out, exec_id);
            try out.appendSlice(allocator, ",\"status\":\"canceled\",\"result\":null,\"logs\":[]}");
            try self.storeRecord(session_id, exec_id, "canceled", "null", "", out.items);
            return;
        }
        job.active.child = child;
        job.active.job = child_job;
        self.unlock();

        var wd_stop = std.atomic.Value(bool).init(false);
        var wd = WorkerWatchdog{
            .io = self.io,
            .mgr = self,
            .active = job.active,
            .timeout_s = self.timeout_seconds,
            .stop_flag = &wd_stop,
        };
        const wd_thread = std.Thread.spawn(.{}, WorkerWatchdog.run, .{&wd}) catch null;
        defer {
            wd_stop.store(true, .release);
            if (wd_thread) |t| t.join();
        }

        var wbuf: [16 * 1024]u8 = undefined;
        var writer: Io.File.Writer = .init(sin, self.io, &wbuf);
        var rbuf: [16 * 1024]u8 = undefined;
        var reader: Io.File.Reader = .init(sout, self.io, &rbuf);
        var shared = CallShared{ .io = self.io, .writer = &writer };
        var call_threads: std.ArrayList(std.Thread) = .empty;
        defer {
            for (call_threads.items) |t| t.join();
            call_threads.deinit(allocator);
        }

        // 1. Send startup request: {"code": "...", "tool_timeout_ms": 65000}
        var init_msg: std.ArrayList(u8) = .empty;
        defer init_msg.deinit(allocator);
        try init_msg.appendSlice(allocator, "{\"code\":");
        try config.appendJsonString(allocator, &init_msg, code);
        const tail = try std.fmt.allocPrint(allocator, ",\"tool_timeout_ms\":{d}}}\n", .{default_tool_timeout_ms});
        defer allocator.free(tail);
        try init_msg.appendSlice(allocator, tail);
        try writer.interface.writeAll(init_msg.items);
        try writer.interface.flush();

        var logs: std.ArrayList([]const u8) = .empty;
        defer logs.deinit(allocator);
        var log_bytes: usize = 0;
        var logs_truncated = false;
        var call_count: usize = 0;
        var tool_errors: usize = 0;
        var mem_ops: usize = 0;
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);

        var final_status: []const u8 = "error";
        var final_result_json: []const u8 = "null";
        var final_err: []const u8 = "";

        while (true) {
            line_buf.clearRetainingCapacity();
            const got = readLine(&reader.interface, allocator, &line_buf, 4 * 1024 * 1024) catch break;
            if (!got and line_buf.items.len == 0) break;

            const parsed = std.json.parseFromSlice(std.json.Value, allocator, line_buf.items, .{}) catch continue;
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            const msg_type_v = obj.get("type") orelse continue;
            if (msg_type_v != .string) continue;
            const msg_type = msg_type_v.string;

            if (std.mem.eql(u8, msg_type, "log")) {
                if (obj.get("line")) |lv| {
                    if (lv == .string) {
                        const clipped = clipLog(lv.string);
                        if (logs.items.len < max_logs and log_bytes + clipped.len <= max_log_total_bytes) {
                            try logs.append(allocator, try allocator.dupe(u8, clipped));
                            log_bytes += clipped.len;
                        } else {
                            logs_truncated = true;
                        }
                    }
                }
            } else if (std.mem.eql(u8, msg_type, "call")) {
                const id_num: i64 = if (obj.get("id")) |iv| (if (iv == .integer) iv.integer else 0) else 0;
                const name: []const u8 = if (obj.get("name")) |nv| (if (nv == .string) nv.string else "") else "";
                const args_val = obj.get("args");

                call_count += 1;
                var resp: std.ArrayList(u8) = .empty;
                defer resp.deinit(allocator);

                if (call_count > max_calls) {
                    tool_errors += 1;
                    const p = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"text\":\"call limit ({d}) exceeded\",\"isError\":true,\"fatal\":true}}\n", .{ id_num, max_calls });
                    defer allocator.free(p);
                    try resp.appendSlice(allocator, p);
                    try writer.interface.writeAll(resp.items);
                    try writer.interface.flush();
                } else if (hasConfirmTrue(args_val)) {
                    tool_errors += 1;
                    const p = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"text\":\"Confirm: true is blocked inside Code Mode\",\"isError\":true,\"fatal\":true}}\n", .{id_num});
                    defer allocator.free(p);
                    try resp.appendSlice(allocator, p);
                    try writer.interface.writeAll(resp.items);
                    try writer.interface.flush();
                } else if (std.mem.eql(u8, name, "execute") or std.mem.eql(u8, name, "poll_execution") or std.mem.eql(u8, name, "cancel_execution")) {
                    tool_errors += 1;
                    const p = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"text\":\"recursive execute calls are blocked\",\"isError\":true,\"fatal\":true}}\n", .{id_num});
                    defer allocator.free(p);
                    try resp.appendSlice(allocator, p);
                    try writer.interface.writeAll(resp.items);
                    try writer.interface.flush();
                } else {
                    const ctx = std.heap.smp_allocator.create(CallCtx) catch {
                        // Fallback: run synchronously if allocation fails.
                        var raw_args_buf: std.ArrayList(u8) = .empty;
                        defer raw_args_buf.deinit(allocator);
                        if (args_val) |av| {
                            try appendValueJson(allocator, &raw_args_buf, av);
                        } else {
                            try raw_args_buf.appendSlice(allocator, "{}");
                        }
                        const res = invoke(allocator, rt, session_id, name, args_val, raw_args_buf.items) catch |err| InvokeResult{
                            .text = @errorName(err),
                            .is_error = true,
                        };
                        if (res.is_error) tool_errors += 1;
                        const p = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"text\":", .{id_num});
                        defer allocator.free(p);
                        try resp.appendSlice(allocator, p);
                        try config.appendJsonString(allocator, &resp, res.text);
                        try resp.appendSlice(allocator, if (res.is_error) ",\"isError\":true}\n" else ",\"isError\":false}\n");
                        try writer.interface.writeAll(resp.items);
                        try writer.interface.flush();
                        return;
                    };
                    ctx.* = .{
                        .shared = &shared,
                        .rt = rt,
                        .session_id = session_id,
                        .invoke = invoke,
                        .id_num = id_num,
                        .name = name,
                        .args_val = args_val,
                    };
                    const th = std.Thread.spawn(.{}, CallCtx.run, .{ctx}) catch {
                        std.heap.smp_allocator.destroy(ctx);
                        var raw_args_buf: std.ArrayList(u8) = .empty;
                        defer raw_args_buf.deinit(allocator);
                        if (args_val) |av| {
                            try appendValueJson(allocator, &raw_args_buf, av);
                        } else {
                            try raw_args_buf.appendSlice(allocator, "{}");
                        }
                        const res = invoke(allocator, rt, session_id, name, args_val, raw_args_buf.items) catch |err| InvokeResult{
                            .text = @errorName(err),
                            .is_error = true,
                        };
                        if (res.is_error) tool_errors += 1;
                        const p = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"text\":", .{id_num});
                        defer allocator.free(p);
                        try resp.appendSlice(allocator, p);
                        try config.appendJsonString(allocator, &resp, res.text);
                        try resp.appendSlice(allocator, if (res.is_error) ",\"isError\":true}\n" else ",\"isError\":false}\n");
                        try writer.interface.writeAll(resp.items);
                        try writer.interface.flush();
                        return;
                    };
                    try call_threads.append(allocator, th);
                }
            } else if (std.mem.eql(u8, msg_type, "mem")) {
                const id_num: i64 = if (obj.get("id")) |iv| (if (iv == .integer) iv.integer else 0) else 0;
                const op: []const u8 = if (obj.get("op")) |ov| (if (ov == .string) ov.string else "") else "";
                const key: []const u8 = if (obj.get("key")) |kv| (if (kv == .string) kv.string else "") else "";
                const val: []const u8 = if (obj.get("value")) |vv| (if (vv == .string) vv.string else "") else "";

                mem_ops += 1;
                var resp: std.ArrayList(u8) = .empty;
                defer resp.deinit(allocator);
                const prefix = try std.fmt.allocPrint(allocator, "{{\"id\":{d},", .{id_num});
                defer allocator.free(prefix);
                try resp.appendSlice(allocator, prefix);

                if (mem_ops > max_mem_ops) {
                    const e = try std.fmt.allocPrint(allocator, "\"value\":\"\",\"found\":false,\"error\":\"mem op limit ({d}) exceeded\"}}\n", .{max_mem_ops});
                    defer allocator.free(e);
                    try resp.appendSlice(allocator, e);
                } else if (std.mem.eql(u8, op, "set")) {
                    _ = rt.memSet(session_id, key, val) catch |err| {
                        try resp.appendSlice(allocator, "\"value\":\"\",\"found\":false,\"error\":");
                        try config.appendJsonString(allocator, &resp, @errorName(err));
                        try resp.appendSlice(allocator, "}\n");
                        try writer.interface.writeAll(resp.items);
                        try writer.interface.flush();
                        continue;
                    };
                    try resp.appendSlice(allocator, "\"value\":\"\",\"found\":true,\"error\":\"\"}\n");
                } else if (std.mem.eql(u8, op, "get")) {
                    if (rt.memGet(session_id, key)) |raw_json| {
                        try resp.appendSlice(allocator, "\"value\":");
                        try config.appendJsonString(allocator, &resp, raw_json);
                        try resp.appendSlice(allocator, ",\"found\":true,\"error\":\"\"}\n");
                    } else {
                        try resp.appendSlice(allocator, "\"value\":\"\",\"found\":false,\"error\":\"\"}\n");
                    }
                } else if (std.mem.eql(u8, op, "has")) {
                    const exists = rt.memGet(session_id, key) != null;
                    try resp.appendSlice(allocator, if (exists) "\"value\":\"\",\"found\":true,\"error\":\"\"}\n" else "\"value\":\"\",\"found\":false,\"error\":\"\"}\n");
                } else if (std.mem.eql(u8, op, "delete")) {
                    const deleted = rt.memDelete(session_id, key);
                    try resp.appendSlice(allocator, if (deleted) "\"value\":\"\",\"found\":true,\"error\":\"\"}\n" else "\"value\":\"\",\"found\":false,\"error\":\"\"}\n");
                } else if (std.mem.eql(u8, op, "clear")) {
                    const n = rt.memClear(session_id);
                    const n_str = try std.fmt.allocPrint(allocator, "{d}", .{n});
                    defer allocator.free(n_str);
                    try resp.appendSlice(allocator, "\"value\":");
                    try config.appendJsonString(allocator, &resp, n_str);
                    try resp.appendSlice(allocator, ",\"found\":true,\"error\":\"\"}\n");
                } else if (std.mem.eql(u8, op, "keys")) {
                    const list_json = try rt.memKeysJson(allocator, session_id);
                    try resp.appendSlice(allocator, "\"value\":");
                    try config.appendJsonString(allocator, &resp, list_json);
                    try resp.appendSlice(allocator, ",\"found\":true,\"error\":\"\"}\n");
                } else {
                    try resp.appendSlice(allocator, "\"value\":\"\",\"found\":false,\"error\":\"unknown mem op\"}\n");
                }
                try writer.interface.writeAll(resp.items);
                try writer.interface.flush();
            } else if (std.mem.eql(u8, msg_type, "done")) {
                final_status = "done";
                if (obj.get("result")) |rv| {
                    var rjson: std.ArrayList(u8) = .empty;
                    try appendValueJson(allocator, &rjson, rv);
                    final_result_json = try rjson.toOwnedSlice(allocator);
                }
                break;
            } else if (std.mem.eql(u8, msg_type, "error")) {
                final_status = "error";
                if (obj.get("error")) |ev| {
                    if (ev == .string) {
                        const cut = files_mod.utf8Floor(ev.string, max_error_bytes);
                        final_err = try allocator.dupe(u8, ev.string[0..cut]);
                    }
                }
                break;
            }
            if (!got) break;
        }

        if (stderr_thread) |t| {
            t.join();
            stderr_thread = null;
        }
        for (call_threads.items) |t| t.join();
        call_threads.clearRetainingCapacity();
        tool_errors += shared.tool_errors.load(.acquire);

        if (job.active.timed_out.load(.acquire)) {
            final_status = "error";
            final_err = try std.fmt.allocPrint(allocator, "execution timed out after {d}s", .{self.timeout_seconds});
        } else if (std.mem.eql(u8, final_status, "error") and final_err.len == 0) {
            if (stderr_capture) |sc| {
                const stderr_snap = try sc.snapshot(allocator);
                const trimmed = std.mem.trim(u8, stderr_snap, " \t\r\n");
                if (trimmed.len > 0) {
                    const cut = files_mod.utf8Floor(trimmed, max_error_bytes);
                    final_err = try allocator.dupe(u8, trimmed[0..cut]);
                }
            }
        }

        var truncated = false;
        if (final_result_json.len > max_result_bytes) {
            const cut = files_mod.utf8Floor(final_result_json, max_result_bytes);
            var wrapped: std.ArrayList(u8) = .empty;
            try config.appendJsonString(allocator, &wrapped, final_result_json[0..cut]);
            final_result_json = try wrapped.toOwnedSlice(allocator);
            truncated = true;
        }

        if (job.active.canceled.load(.acquire)) {
            final_status = "canceled";
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"execution_id\":");
        try config.appendJsonString(allocator, &out, exec_id);
        try out.appendSlice(allocator, ",\"status\":");
        try config.appendJsonString(allocator, &out, final_status);
        try out.appendSlice(allocator, ",\"result\":");
        try out.appendSlice(allocator, final_result_json);
        if (final_err.len > 0) {
            try out.appendSlice(allocator, ",\"error\":");
            try config.appendJsonString(allocator, &out, final_err);
        }
        try out.appendSlice(allocator, ",\"logs\":[");
        for (logs.items, 0..) |l, i| {
            if (i > 0) try out.append(allocator, ',');
            try config.appendJsonString(allocator, &out, l);
        }
        try out.appendSlice(allocator, "]");
        if (tool_errors > 0) {
            const te = try std.fmt.allocPrint(allocator, ",\"has_tool_error\":true,\"tool_errors\":{d}", .{tool_errors});
            defer allocator.free(te);
            try out.appendSlice(allocator, te);
        }
        if (logs_truncated) try out.appendSlice(allocator, ",\"logs_truncated\":true");
        if (truncated) try out.appendSlice(allocator, ",\"truncated\":true");
        try out.append(allocator, '}');
        try self.storeRecord(session_id, exec_id, final_status, final_result_json, final_err, out.items);
    }

    pub fn poll(self: *Manager, allocator: std.mem.Allocator, scope: []const u8, id: []const u8) ![]const u8 {
        self.lock();
        defer self.unlock();
        for (self.active.items) |act| {
            if (std.mem.eql(u8, act.scope, scope) and std.mem.eql(u8, act.id, id)) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(allocator, "{\"execution_id\":");
                try config.appendJsonString(allocator, &out, act.id);
                try out.appendSlice(allocator, ",\"status\":\"running\"}");
                return out.toOwnedSlice(allocator);
            }
        }
        for (self.records.items) |r| {
            if (std.mem.eql(u8, r.scope, scope) and std.mem.eql(u8, r.id, id)) {
                return try allocator.dupe(u8, r.response_json);
            }
        }
        return error.ExecutionNotFound;
    }

    pub fn cancel(self: *Manager, allocator: std.mem.Allocator, scope: []const u8, id: []const u8) ![]const u8 {
        self.lock();
        defer self.unlock();
        for (self.active.items) |act| {
            if (std.mem.eql(u8, act.scope, scope) and std.mem.eql(u8, act.id, id)) {
                act.canceled.store(true, .release);
                if (act.child) |*c| {
                    winjob.terminate(act.job);
                    if (!act.killed) {
                        c.kill(self.io);
                        act.killed = true;
                    }
                }
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(allocator, "{\"execution_id\":");
                try config.appendJsonString(allocator, &out, id);
                try out.appendSlice(allocator, ",\"status\":\"canceled\"}");
                return out.toOwnedSlice(allocator);
            }
        }
        for (self.records.items) |r| {
            if (std.mem.eql(u8, r.scope, scope) and std.mem.eql(u8, r.id, id)) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(allocator, "{\"execution_id\":");
                try config.appendJsonString(allocator, &out, r.id);
                try out.appendSlice(allocator, ",\"status\":");
                try config.appendJsonString(allocator, &out, r.status);
                try out.append(allocator, '}');
                return out.toOwnedSlice(allocator);
            }
        }
        return error.ExecutionNotFound;
    }
};

fn clipLog(s: []const u8) []const u8 {
    if (s.len <= max_log_chars) return s;
    const cut = files_mod.utf8Floor(s, max_log_chars);
    return s[0..cut];
}

fn hasConfirmTrue(args_val: ?std.json.Value) bool {
    const v = args_val orelse return false;
    if (v != .object) return false;
    const c = v.object.get("Confirm") orelse return false;
    return c == .bool and c.bool;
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
