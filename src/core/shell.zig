const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const guard = @import("guard.zig");
const files_mod = @import("files.zig");
const winjob = @import("winjob.zig");

const max_task_output_bytes: usize = 256 * 1024;
const max_done_tasks: usize = 32;

const PipeCapture = struct {
    io: Io,
    file: Io.File,
    mutex: std.Io.Mutex = .init,
    buf: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    dropped: bool = false,

    fn lock(self: *PipeCapture) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *PipeCapture) void {
        self.mutex.unlock(self.io);
    }

    fn drain(self: *PipeCapture) void {
        var rbuf: [8192]u8 = undefined;
        var reader: Io.File.Reader = .init(self.file, self.io, &rbuf);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = reader.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            self.lock();
            if (self.buf.items.len < max_task_output_bytes) {
                const remain = max_task_output_bytes - self.buf.items.len;
                const take = @min(n, remain);
                self.buf.appendSlice(self.allocator, chunk[0..take]) catch {};
                if (take < n) self.dropped = true;
            } else {
                self.dropped = true;
            }
            self.unlock();
        }
    }

    fn snapshot(self: *PipeCapture, allocator: std.mem.Allocator) ![]u8 {
        self.lock();
        defer self.unlock();
        return allocator.dupe(u8, self.buf.items);
    }

    fn deinit(self: *PipeCapture) void {
        self.buf.deinit(self.allocator);
    }
};

const WaitCtx = struct {
    io: Io,
    child: *std.process.Child,
    done: *std.atomic.Value(bool),
    exit_code: *std.atomic.Value(i32),

    fn run(self: *WaitCtx) void {
        const term = self.child.wait(self.io) catch {
            self.exit_code.store(-1, .release);
            self.done.store(true, .release);
            return;
        };
        const code: i32 = switch (term) {
            .exited => |c| @intCast(c),
            else => -1,
        };
        self.exit_code.store(code, .release);
        self.done.store(true, .release);
    }
};

pub const Task = struct {
    id: []const u8,
    session: []const u8,
    command: []const u8,
    status: []const u8, // "running" | "done" | "killed"
    child: ?std.process.Child = null,
    stdout_cap: ?*PipeCapture = null,
    stderr_cap: ?*PipeCapture = null,
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    wait_thread: ?std.Thread = null,
    wait_ctx: ?*WaitCtx = null,
    done_flag: ?*std.atomic.Value(bool) = null,
    exit_code_flag: ?*std.atomic.Value(i32) = null,
    temp_script: ?[]const u8 = null,
    job: winjob.Job = null,

    fn isDone(self: *const Task) bool {
        if (self.done_flag) |df| return df.load(.acquire);
        return !std.mem.eql(u8, self.status, "running");
    }

    fn cleanupHandles(self: *Task, allocator: std.mem.Allocator, io: Io) void {
        if (self.wait_thread) |wt| {
            wt.join();
            self.wait_thread = null;
        }
        if (self.stdout_thread) |st| {
            st.join();
            self.stdout_thread = null;
        }
        if (self.stderr_thread) |et| {
            et.join();
            self.stderr_thread = null;
        }
        if (self.stdout_cap) |sc| {
            sc.deinit();
            allocator.destroy(sc);
            self.stdout_cap = null;
        }
        if (self.stderr_cap) |ec| {
            ec.deinit();
            allocator.destroy(ec);
            self.stderr_cap = null;
        }
        if (self.wait_ctx) |wc| {
            allocator.destroy(wc);
            self.wait_ctx = null;
        }
        if (self.done_flag) |df| {
            allocator.destroy(df);
            self.done_flag = null;
        }
        if (self.exit_code_flag) |ef| {
            allocator.destroy(ef);
            self.exit_code_flag = null;
        }
        if (self.temp_script) |ts| {
            Io.Dir.deleteFile(Io.Dir.cwd(), io, ts) catch {};
            allocator.free(ts);
            self.temp_script = null;
        }
        self.child = null;
        if (self.job) |_| winjob.close(self.job);
        self.job = null;
    }
};

/// Computes the foreground wait duration for `run_command` from the
/// `WaitMsBeforeAsync` hint (default 5000, clamped 500..10000) and the configured
/// hold timeout, matching the reference Go implementation.
pub fn effectiveHoldMs(wait_ms_opt: ?u32, is_daemon: bool, cfg_hold_ms: u32) u32 {
    const raw_wait: u32 = wait_ms_opt orelse 5000;
    const clamped: u32 = @max(500, @min(10_000, raw_wait));
    var hold = clamped;
    if (!is_daemon and raw_wait > 500 and cfg_hold_ms > hold) {
        hold = cfg_hold_ms;
    }
    return hold;
}

pub const TaskManager = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: std.Io.Mutex = .init,
    seq: u64 = 0,
    tasks: std.ArrayList(*Task) = .empty,

    pub fn lock(self: *TaskManager) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn unlock(self: *TaskManager) void {
        self.mutex.unlock(self.io);
    }

    pub fn init(allocator: std.mem.Allocator, io: Io) TaskManager {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *TaskManager) void {
        for (self.tasks.items) |t| {
            if (!t.isDone()) {
                if (t.child) |*c| killProcessTree(self.allocator, self.io, c);
            }
            t.cleanupHandles(self.allocator, self.io);
            self.allocator.free(t.id);
            self.allocator.free(t.session);
            self.allocator.free(t.command);
            self.allocator.free(t.status);
            self.allocator.destroy(t);
        }
        self.tasks.deinit(self.allocator);
    }

    fn nextId(self: *TaskManager) ![]const u8 {
        self.seq += 1;
        return std.fmt.allocPrint(self.allocator, "task-{d}", .{self.seq});
    }

    fn pruneDone(self: *TaskManager) void {
        var done_count: usize = 0;
        for (self.tasks.items) |t| {
            if (t.isDone()) done_count += 1;
        }
        var i: usize = 0;
        while (done_count > max_done_tasks and i < self.tasks.items.len) {
            const t = self.tasks.items[i];
            if (t.isDone()) {
                _ = self.tasks.orderedRemove(i);
                t.cleanupHandles(self.allocator, self.io);
                self.allocator.free(t.id);
                self.allocator.free(t.session);
                self.allocator.free(t.command);
                self.allocator.free(t.status);
                self.allocator.destroy(t);
                done_count -= 1;
            } else {
                i += 1;
            }
        }
    }

    fn formatOutput(allocator: std.mem.Allocator, exit_code: i32, stdout_bytes: []const u8, stderr_bytes: []const u8, dropped: bool) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const header = try std.fmt.allocPrint(allocator, "Command exited with code {d}.\n", .{exit_code});
        defer allocator.free(header);
        try out.appendSlice(allocator, header);
        if (stdout_bytes.len > 0) {
            try out.appendSlice(allocator, stdout_bytes);
            if (stdout_bytes[stdout_bytes.len - 1] != '\n') try out.append(allocator, '\n');
        }
        if (stderr_bytes.len > 0) {
            try out.appendSlice(allocator, stderr_bytes);
            if (stderr_bytes[stderr_bytes.len - 1] != '\n') try out.append(allocator, '\n');
        }
        if (dropped) try out.appendSlice(allocator, "[Output truncated at 256 KB.]\n");
        return out.toOwnedSlice(allocator);
    }

    /// On Windows, writes a temporary `.cmd` script under `%TEMP%` (falling back to `workspace`)
    /// so arbitrary quoting (like `python -c "print('A'*80000)"`) executes verbatim without cmd.exe /C double-quoting bugs.
    fn writeTempCmdScript(self: *TaskManager, temp_dir: ?[]const u8, workspace: []const u8, id: []const u8, command: []const u8) ![]const u8 {
        const base = if (temp_dir) |td| (if (td.len > 0) td else workspace) else workspace;
        const trimmed = std.mem.trimEnd(u8, base, "\\/");
        var rnd: [8]u8 = undefined;
        self.io.random(&rnd);
        const suffix = std.fmt.bytesToHex(rnd, .lower);
        const script_path = try std.fmt.allocPrint(self.allocator, "{s}\\.eh_{s}_{s}.cmd", .{ trimmed, id, suffix });
        errdefer self.allocator.free(script_path);
        const content = try std.fmt.allocPrint(self.allocator, "@echo off\r\n{s}\r\n", .{command});
        defer self.allocator.free(content);
        const file = try Io.Dir.createFile(Io.Dir.cwd(), self.io, script_path, .{
            .truncate = true,
            .exclusive = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, content);
        return script_path;
    }

    pub fn runCommand(
        self: *TaskManager,
        allocator: std.mem.Allocator,
        session_id: []const u8,
        workspace: []const u8,
        command: []const u8,
        is_daemon: bool,
        hold_ms: u32,
        confirm: bool,
        yolo: bool,
        sandbox_active: bool,
        temp_dir: ?[]const u8,
    ) ![]const u8 {
        try guard.check(command, confirm, yolo, sandbox_active);

        self.lock();
        const id = self.nextId() catch |err| {
            self.unlock();
            return err;
        };
        self.unlock();
        errdefer self.allocator.free(id);

        var temp_script: ?[]const u8 = null;
        const argv: []const []const u8 = if (builtin.os.tag == .windows) blk: {
            temp_script = try self.writeTempCmdScript(temp_dir, workspace, id, command);
            break :blk &.{ "cmd.exe", "/C", temp_script.? };
        } else &.{ "/bin/sh", "-c", command };

        const child = try std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = workspace },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        const child_job = if (builtin.os.tag == .windows and child.id != null)
            winjob.attach(&.{child.id.?})
        else
            null;

        const task = try self.allocator.create(Task);
        task.* = .{
            .id = id,
            .session = try self.allocator.dupe(u8, session_id),
            .command = try self.allocator.dupe(u8, command),
            .status = try self.allocator.dupe(u8, "running"),
            .child = child,
            .temp_script = temp_script,
            .job = child_job,
        };
        self.lock();
        self.tasks.append(self.allocator, task) catch |err| {
            self.unlock();
            return err;
        };
        self.pruneDone();
        self.unlock();

        // Attach async stdout/stderr drainers and exit watcher for ALL tasks (including daemons)
        // so manage_task status can show captured output and automatically flip running -> done.
        if (task.child.?.stdout) |sout| {
            const sc = try self.allocator.create(PipeCapture);
            sc.* = .{ .io = self.io, .file = sout, .allocator = self.allocator };
            task.stdout_cap = sc;
            task.stdout_thread = try std.Thread.spawn(.{}, PipeCapture.drain, .{sc});
        }
        if (task.child.?.stderr) |serr| {
            const ec = try self.allocator.create(PipeCapture);
            ec.* = .{ .io = self.io, .file = serr, .allocator = self.allocator };
            task.stderr_cap = ec;
            task.stderr_thread = try std.Thread.spawn(.{}, PipeCapture.drain, .{ec});
        }

        const done_flag = try self.allocator.create(std.atomic.Value(bool));
        done_flag.* = std.atomic.Value(bool).init(false);
        const exit_flag = try self.allocator.create(std.atomic.Value(i32));
        exit_flag.* = std.atomic.Value(i32).init(-1);
        const wait_ctx = try self.allocator.create(WaitCtx);
        wait_ctx.* = .{
            .io = self.io,
            .child = &task.child.?,
            .done = done_flag,
            .exit_code = exit_flag,
        };
        task.done_flag = done_flag;
        task.exit_code_flag = exit_flag;
        task.wait_ctx = wait_ctx;
        task.wait_thread = try std.Thread.spawn(.{}, WaitCtx.run, .{wait_ctx});

        if (is_daemon) {
            return std.fmt.allocPrint(allocator, "Started background task {s} (daemon).", .{id});
        }

        // Poll up to `hold_ms` in 20ms increments.
        const max_wait_ms: u64 = @max(@as(u64, 100), @as(u64, hold_ms));
        var elapsed_ms: u64 = 0;
        const step_ms: u64 = 20;
        while (elapsed_ms < max_wait_ms) {
            if (done_flag.load(.acquire)) break;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
            elapsed_ms += step_ms;
        }

        if (!done_flag.load(.acquire)) {
            return std.fmt.allocPrint(
                allocator,
                "Command is still running as background task {s}. Call manage_task with Action=\"status\" and TaskId=\"{s}\" to check progress.",
                .{ task.id, task.id },
            );
        }

        // Completed within holdMs: join threads and return output.
        if (task.wait_thread) |wt| {
            wt.join();
            task.wait_thread = null;
        }
        if (task.stdout_thread) |st| {
            st.join();
            task.stdout_thread = null;
        }
        if (task.stderr_thread) |et| {
            et.join();
            task.stderr_thread = null;
        }

        const out_bytes = if (task.stdout_cap) |sc| try sc.snapshot(allocator) else try allocator.alloc(u8, 0);
        defer allocator.free(out_bytes);
        const err_bytes = if (task.stderr_cap) |ec| try ec.snapshot(allocator) else try allocator.alloc(u8, 0);
        defer allocator.free(err_bytes);
        const code = exit_flag.load(.acquire);
        const dropped = (if (task.stdout_cap) |sc| sc.dropped else false) or (if (task.stderr_cap) |ec| ec.dropped else false);
        const formatted = try formatOutput(allocator, code, out_bytes, err_bytes, dropped);

        // Foreground command completed within hold_ms: remove it from background tasks list.
        self.lock();
        for (self.tasks.items, 0..) |t, i| {
            if (t == task) {
                _ = self.tasks.orderedRemove(i);
                break;
            }
        }
        self.unlock();
        task.cleanupHandles(self.allocator, self.io);
        self.allocator.free(task.id);
        self.allocator.free(task.session);
        self.allocator.free(task.command);
        self.allocator.free(task.status);
        self.allocator.destroy(task);

        return formatted;
    }

    pub fn manageTask(
        self: *TaskManager,
        allocator: std.mem.Allocator,
        session_id: ?[]const u8,
        action: []const u8,
        task_id_opt: ?[]const u8,
        input_opt: ?[]const u8,
    ) ![]const u8 {
        self.lock();
        defer self.unlock();
        if (std.mem.eql(u8, action, "list")) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            var shown: usize = 0;
            for (self.tasks.items) |t| {
                if (session_id) |sid| {
                    if (!std.mem.eql(u8, t.session, sid)) continue;
                }
                if (shown > 0) try out.append(allocator, '\n');
                const st = if (t.isDone() and std.mem.eql(u8, t.status, "running")) "done" else t.status;
                const preview = if (t.command.len > 80) t.command[0..80] else t.command;
                const row = try std.fmt.allocPrint(allocator, "{s} [{s}] {s}", .{ t.id, st, preview });
                defer allocator.free(row);
                try out.appendSlice(allocator, row);
                shown += 1;
            }
            if (shown == 0) return allocator.dupe(u8, "No background tasks.");
            return out.toOwnedSlice(allocator);
        }

        const task_id = task_id_opt orelse return error.MissingTaskId;
        for (self.tasks.items) |t| {
            if (!std.mem.eql(u8, t.id, task_id)) continue;
            if (session_id) |sid| {
                if (!std.mem.eql(u8, t.session, sid)) continue;
            }

            if (std.mem.eql(u8, action, "status")) {
                const st = if (t.isDone() and std.mem.eql(u8, t.status, "running")) "done" else t.status;
                const out_snap = if (t.stdout_cap) |sc| try sc.snapshot(allocator) else try allocator.alloc(u8, 0);
                defer allocator.free(out_snap);
                const err_snap = if (t.stderr_cap) |ec| try ec.snapshot(allocator) else try allocator.alloc(u8, 0);
                defer allocator.free(err_snap);
                const out_tail = if (out_snap.len > 2000) out_snap[out_snap.len - 2000 ..] else out_snap;
                const err_tail = if (err_snap.len > 1000) err_snap[err_snap.len - 1000 ..] else err_snap;
                if (out_tail.len > 0 and err_tail.len > 0) {
                    return std.fmt.allocPrint(allocator, "{s}: status={s} command={s}\n{s}\n[stderr]\n{s}", .{ t.id, st, t.command, out_tail, err_tail });
                } else if (out_tail.len > 0) {
                    return std.fmt.allocPrint(allocator, "{s}: status={s} command={s}\n{s}", .{ t.id, st, t.command, out_tail });
                } else if (err_tail.len > 0) {
                    return std.fmt.allocPrint(allocator, "{s}: status={s} command={s}\n[stderr]\n{s}", .{ t.id, st, t.command, err_tail });
                }
                return std.fmt.allocPrint(allocator, "{s}: status={s} command={s}", .{ t.id, st, t.command });
            }
            if (std.mem.eql(u8, action, "send_input")) {
                const inp = input_opt orelse return error.MissingInput;
                if (t.child) |*c| {
                    if (c.stdin) |*sin| {
                        var wbuf: [4096]u8 = undefined;
                        var w: Io.File.Writer = .init(sin.*, self.io, &wbuf);
                        try w.interface.writeAll(inp);
                        try w.interface.flush();
                        return std.fmt.allocPrint(allocator, "Sent {d} bytes to {s}.", .{ inp.len, t.id });
                    }
                }
                return error.TaskNotRunning;
            }
            if (std.mem.eql(u8, action, "kill")) {
                if (t.child) |*c| {
                    killProcessTree(self.allocator, self.io, c);
                    self.allocator.free(t.status);
                    t.status = try self.allocator.dupe(u8, "killed");
                    // Handles/threads are joined later by pruneDone/deinit outside this call.
                    return std.fmt.allocPrint(allocator, "Killed {s}.", .{t.id});
                }
                return std.fmt.allocPrint(allocator, "{s} is already {s}.", .{ t.id, t.status });
            }
            return error.UnknownAction;
        }
        return error.TaskNotFound;
    }
};

const win_kernel32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetProcessId(hProcess: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;
} else struct {};

fn killProcessTree(allocator: std.mem.Allocator, io: Io, child: *std.process.Child) void {
    if (comptime builtin.os.tag == .windows) {
        if (child.id) |handle| {
            const pid = win_kernel32.GetProcessId(handle);
            if (pid != 0) {
                const pid_str = std.fmt.allocPrint(allocator, "{d}", .{pid}) catch {
                    child.kill(io);
                    return;
                };
                defer allocator.free(pid_str);
                const res = std.process.run(allocator, io, .{
                    .argv = &.{ "taskkill", "/PID", pid_str, "/T", "/F" },
                }) catch {
                    child.kill(io);
                    return;
                };
                allocator.free(res.stdout);
                allocator.free(res.stderr);
                return;
            }
        }
    }
    child.kill(io);
}

test "effectiveHoldMs honors WaitMsBeforeAsync and cfg hold" {
    try std.testing.expectEqual(@as(u32, 45_000), effectiveHoldMs(null, false, 45_000));
    try std.testing.expectEqual(@as(u32, 45_000), effectiveHoldMs(1000, false, 45_000));
    try std.testing.expectEqual(@as(u32, 45_000), effectiveHoldMs(10_000, false, 45_000));
    try std.testing.expectEqual(@as(u32, 500), effectiveHoldMs(100, false, 45_000));
    try std.testing.expectEqual(@as(u32, 45_000), effectiveHoldMs(99_000, false, 45_000));
    try std.testing.expectEqual(@as(u32, 2000), effectiveHoldMs(2000, true, 45_000));
    try std.testing.expectEqual(@as(u32, 500), effectiveHoldMs(500, false, 45_000));
    try std.testing.expectEqual(@as(u32, 5000), effectiveHoldMs(null, false, 2000));
    try std.testing.expectEqual(@as(u32, 2000), effectiveHoldMs(1000, false, 2000));
    try std.testing.expectEqual(@as(u32, 500), effectiveHoldMs(500, false, 2000));
    try std.testing.expectEqual(@as(u32, 3000), effectiveHoldMs(3000, false, 2000));
}
