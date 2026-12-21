//! NDJSON worker (port of worker.go). Reads one startup line, then speaks
//! {type:call|mem|log|done|error} with the host over stdin/stdout.
const std = @import("std");
const Io = std.Io;
const vmod = @import("value.zig");
const eval = @import("eval.zig");
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");

const Pending = struct {
    done: bool = false,
    msg: []const u8 = "",
};

const Shared = struct {
    a: std.mem.Allocator,
    io: Io,
    stdout: Io.File,
    write_mutex: Io.Mutex = .init,
    pending_mutex: Io.Mutex = .init,
    pending_cond: Io.Condition = .init,
    pending: std.StringHashMapUnmanaged(*Pending) = .empty,
    closed: bool = false,
    next_id: i64 = 0,
    tool_timeout_ms: u64 = 65_000,

    fn lockWrite(self: *Shared) void {
        self.write_mutex.lockUncancelable(self.io);
    }
    fn unlockWrite(self: *Shared) void {
        self.write_mutex.unlock(self.io);
    }
    fn lockPending(self: *Shared) void {
        self.pending_mutex.lockUncancelable(self.io);
    }
    fn unlockPending(self: *Shared) void {
        self.pending_mutex.unlock(self.io);
    }

    fn send(self: *Shared, json_text: []const u8) void {
        self.lockWrite();
        defer self.unlockWrite();
        self.stdout.writeStreamingAll(self.io, json_text) catch {};
        self.stdout.writeStreamingAll(self.io, "\n") catch {};
    }

    fn sendError(self: *Shared, msg: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.a);
        out.appendSlice(self.a, "{\"error\":") catch return;
        vmod.appendGoJsonString(self.a, &out, msg) catch return;
        out.appendSlice(self.a, ",\"type\":\"error\"}") catch return;
        self.send(out.items);
    }

    fn sendDone(self: *Shared, result_json: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.a);
        out.appendSlice(self.a, "{\"result\":") catch return;
        out.appendSlice(self.a, result_json) catch return;
        out.appendSlice(self.a, ",\"type\":\"done\"}") catch return;
        self.send(out.items);
    }

    fn sendLog(self: *Shared, line: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.a);
        out.appendSlice(self.a, "{\"line\":") catch return;
        vmod.appendGoJsonString(self.a, &out, line) catch return;
        out.appendSlice(self.a, ",\"type\":\"log\"}") catch return;
        self.send(out.items);
    }
};

const Rpc = struct {
    sh: *Shared,

    fn sendRpc(self: *Rpc, payload: []const u8, id_str: []const u8, p: *Pending) ![]const u8 {
        self.sh.send(payload);
        const deadline: Io.Timeout = .{
            .deadline = Io.Clock.Timestamp.fromNow(self.sh.io, .{
                .raw = Io.Duration.fromMilliseconds(@intCast(self.sh.tool_timeout_ms)),
                .clock = .awake,
            }),
        };
        self.sh.lockPending();
        defer self.sh.unlockPending();
        while (!p.done and !self.sh.closed) {
            self.sh.pending_cond.waitTimeout(self.sh.io, &self.sh.pending_mutex, deadline) catch |err| switch (err) {
                error.Timeout, error.Canceled => {
                    if (p.done) return p.msg;
                    if (self.sh.closed) return error.ParentClosed;
                    _ = self.sh.pending.remove(id_str);
                    return error.ToolTimeout;
                },
            };
        }
        if (p.done) return p.msg;
        return error.ParentClosed;
    }

    fn call(self: *Rpc, a: std.mem.Allocator, name: []const u8, args_json: []const u8) ![]const u8 {
        self.sh.lockPending();
        if (self.sh.closed) {
            self.sh.unlockPending();
            return error.ParentClosed;
        }
        self.sh.next_id += 1;
        const id = self.sh.next_id;
        const id_str = try std.fmt.allocPrint(a, "{d}", .{id});
        const p = try a.create(Pending);
        p.* = .{};
        try self.sh.pending.put(a, id_str, p);
        self.sh.unlockPending();

        var payload: std.ArrayList(u8) = .empty;
        try payload.appendSlice(a, "{\"args\":");
        try payload.appendSlice(a, args_json);
        try payload.appendSlice(a, ",\"id\":");
        try payload.appendSlice(a, id_str);
        try payload.appendSlice(a, ",\"name\":");
        try vmod.appendGoJsonString(a, &payload, name);
        try payload.appendSlice(a, ",\"type\":\"call\"}");
        return self.sendRpc(payload.items, id_str, p);
    }

    fn memOp(self: *Rpc, a: std.mem.Allocator, op: []const u8, key: []const u8, value_raw: []const u8) ![]const u8 {
        self.sh.lockPending();
        if (self.sh.closed) {
            self.sh.unlockPending();
            return error.ParentClosed;
        }
        self.sh.next_id += 1;
        const id = self.sh.next_id;
        const id_str = try std.fmt.allocPrint(a, "{d}", .{id});
        const p = try a.create(Pending);
        p.* = .{};
        try self.sh.pending.put(a, id_str, p);
        self.sh.unlockPending();

        var payload: std.ArrayList(u8) = .empty;
        try payload.appendSlice(a, "{\"id\":");
        try payload.appendSlice(a, id_str);
        try payload.appendSlice(a, ",\"key\":");
        try vmod.appendGoJsonString(a, &payload, key);
        try payload.appendSlice(a, ",\"op\":");
        try vmod.appendGoJsonString(a, &payload, op);
        try payload.appendSlice(a, ",\"type\":\"mem\",\"value\":");
        try vmod.appendGoJsonString(a, &payload, value_raw);
        try payload.appendSlice(a, "}");
        return self.sendRpc(payload.items, id_str, p);
    }
};

const HostCtx = struct {
    sh: *Shared,
    rpc: Rpc,

    fn hostCall(ctx: *anyopaque, a: std.mem.Allocator, name: []const u8, args_json: []const u8) anyerror!eval.CallResp {
        const self: *HostCtx = @ptrCast(@alignCast(ctx));
        const resp_json = self.rpc.call(a, name, args_json) catch |err| {
            const msg = switch (err) {
                error.ParentClosed => "parent connection closed",
                error.ToolTimeout => "tool call timed out",
                else => "tool call failed",
            };
            return .{ .text = msg, .is_error = true, .err_msg = msg };
        };
        const parsed = std.json.parseFromSlice(std.json.Value, a, resp_json, .{}) catch {
            return .{ .text = "tool call failed", .is_error = true, .err_msg = "tool call failed" };
        };
        if (parsed.value != .object) return .{ .text = "tool call failed", .is_error = true, .err_msg = "tool call failed" };
        const obj = parsed.value.object;
        var fatal = false;
        if (obj.get("fatal")) |fv| {
            if (fv == .bool) fatal = fv.bool;
        }
        var text: []const u8 = "";
        if (obj.get("text")) |tv| {
            if (tv == .string) text = tv.string;
        }
        if (fatal) {
            return .{ .text = text, .is_error = true, .err_msg = text };
        }
        var is_err = false;
        if (obj.get("isError")) |iv| {
            if (iv == .bool) is_err = iv.bool;
        }
        return .{ .text = text, .is_error = is_err };
    }

    fn hostMem(ctx: *anyopaque, a: std.mem.Allocator, op: []const u8, key: []const u8, value: []const u8) anyerror!eval.MemResp {
        const self: *HostCtx = @ptrCast(@alignCast(ctx));
        const resp_json = self.rpc.memOp(a, op, key, value) catch |err| {
            const msg = switch (err) {
                error.ParentClosed => "parent connection closed",
                error.ToolTimeout => "tool call timed out",
                else => "tool call failed",
            };
            return .{ .value = "", .found = false, .err = msg };
        };
        const parsed = std.json.parseFromSlice(std.json.Value, a, resp_json, .{}) catch return .{ .value = "", .found = false, .err = "bad mem response" };
        if (parsed.value != .object) return .{ .value = "", .found = false, .err = "bad mem response" };
        const obj = parsed.value.object;
        var err_text: []const u8 = "";
        if (obj.get("error")) |ev| {
            if (ev == .string) err_text = ev.string;
        }
        var val: []const u8 = "";
        if (obj.get("value")) |vv| {
            if (vv == .string) val = vv.string;
        }
        var found = false;
        if (obj.get("found")) |fv| {
            if (fv == .bool) found = fv.bool;
        }
        return .{ .value = val, .found = found, .err = err_text };
    }

    fn hostLog(ctx: *anyopaque, line: []const u8) void {
        const self: *HostCtx = @ptrCast(@alignCast(ctx));
        self.sh.sendLog(line);
    }
};

pub fn run(io: Io) !void {
    builtins.g_io = io;
    const a = std.heap.smp_allocator;

    const stdin_file = Io.File.stdin();
    const stdout_file = Io.File.stdout();
    var rbuf: [16 * 1024]u8 = undefined;
    var reader: Io.File.Reader = .init(stdin_file, io, &rbuf);
    const stdin = &reader.interface;

    var line1: std.ArrayList(u8) = .empty;
    defer line1.deinit(a);
    if (!readLine(stdin, a, &line1, 16 * 1024 * 1024)) return;

    var sh = Shared{ .a = a, .io = io, .stdout = stdout_file };
    const parsed_init = std.json.parseFromSlice(std.json.Value, a, line1.items, .{}) catch {
        sh.sendError("worker did not receive a run request");
        return;
    };
    defer parsed_init.deinit();
    if (parsed_init.value != .object) {
        sh.sendError("worker did not receive a run request");
        return;
    }
    const init_obj = parsed_init.value.object;
    var code: []const u8 = "";
    if (init_obj.get("code")) |cv| {
        if (cv == .string) code = cv.string;
    }
    var tool_timeout: u64 = 65_000;
    if (init_obj.get("tool_timeout_ms")) |tv| {
        switch (tv) {
            .integer => |n| if (n > 0) {
                tool_timeout = @intCast(n);
            },
            .float => |f| if (f > 0) {
                tool_timeout = @intFromFloat(f);
            },
            else => {},
        }
    }
    sh.tool_timeout_ms = tool_timeout;

    const ReaderCtx = struct {
        sh: *Shared,
        stdin: *Io.Reader,
        fn run(self: @This()) void {
            const rsh = self.sh;
            const alloc = std.heap.smp_allocator;
            while (true) {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(alloc);
                if (!readLine(self.stdin, alloc, &line, 16 * 1024 * 1024)) break;
                const parsed = std.json.parseFromSlice(std.json.Value, alloc, line.items, .{}) catch continue;
                defer parsed.deinit();
                if (parsed.value != .object) continue;
                const idv = parsed.value.object.get("id") orelse continue;
                const id: i64 = switch (idv) {
                    .integer => |n| n,
                    .float => |f| @intFromFloat(f),
                    else => continue,
                };
                const id_str = std.fmt.allocPrint(alloc, "{d}", .{id}) catch continue;
                defer alloc.free(id_str);
                rsh.lockPending();
                var woke = false;
                if (rsh.pending.get(id_str)) |p| {
                    p.msg = alloc.dupe(u8, line.items) catch "";
                    p.done = true;
                    _ = rsh.pending.remove(id_str);
                    woke = true;
                }
                rsh.unlockPending();
                if (woke) rsh.pending_cond.broadcast(rsh.io);
            }
            rsh.lockPending();
            rsh.closed = true;
            rsh.unlockPending();
            rsh.pending_cond.broadcast(rsh.io);
        }
    };

    const rctx = ReaderCtx{ .sh = &sh, .stdin = stdin };
    const reader_thread = std.Thread.spawn(.{}, ReaderCtx.run, .{rctx}) catch null;

    const hctx = try a.create(HostCtx);
    hctx.* = .{ .sh = &sh, .rpc = .{ .sh = &sh } };
    const host = eval.Host{
        .ctx = hctx,
        .call = HostCtx.hostCall,
        .mem = HostCtx.hostMem,
        .log = HostCtx.hostLog,
    };

    var arena_state = std.heap.ArenaAllocator.init(a);
    const work_a = arena_state.allocator();

    const result = interp.execWithHost(work_a, code, host);
    switch (result) {
        .err => |msg| sh.sendError(msg),
        .ok => |v| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(work_a);
            goValueJson(work_a, &out, v) catch {
                sh.sendError("result is not JSON serializable");
                if (reader_thread) |t| t.detach();
                return;
            };
            sh.sendDone(out.items);
        },
    }
    if (reader_thread) |t| t.detach();
}

const PairKey = struct { key: []const u8, val: *vmod.Value };

/// JSON-encodes a Value the way Go's json.Marshal(goValue) does: compact,
/// map keys sorted, HTML-safe escaping of < > &.
pub fn goValueJson(a: std.mem.Allocator, out: *std.ArrayList(u8), v: ?*vmod.Value) anyerror!void {
    const val = v orelse {
        try out.appendSlice(a, "null");
        return;
    };
    switch (val.k) {
        .none => try out.appendSlice(a, "null"),
        .bool_ => try out.appendSlice(a, if (val.b) "true" else "false"),
        .int => try out.print(a, "{d}", .{val.i}),
        .float => {
            if (std.math.isNan(val.f) or std.math.isInf(val.f)) return error.NotSerializable;
            try appendGoJsonFloat(out, a, val.f);
        },
        .str => try vmod.appendGoJsonString(a, out, val.s),
        .list, .tuple => {
            try out.append(a, '[');
            for (val.list, 0..) |item, i| {
                if (i > 0) try out.append(a, ',');
                try goValueJson(a, out, item);
            }
            try out.append(a, ']');
        },
        .dict => {
            var pairs: std.ArrayList(PairKey) = .empty;
            defer pairs.deinit(a);
            for (val.dict.?.pairs.items) |p| {
                const key = if (p.k.k == .str) p.k.s else try vmod.stringOf(a, p.k);
                try pairs.append(a, .{ .key = key, .val = p.v });
            }
            const SortP = struct {
                fn less(_: void, l: PairKey, r: PairKey) bool {
                    return std.mem.order(u8, l.key, r.key) == .lt;
                }
            };
            std.mem.sort(PairKey, pairs.items, {}, SortP.less);
            try out.append(a, '{');
            for (pairs.items, 0..) |p, i| {
                if (i > 0) try out.append(a, ',');
                try vmod.appendGoJsonString(a, out, p.key);
                try out.append(a, ':');
                try goValueJson(a, out, p.val);
            }
            try out.append(a, '}');
        },
        else => {
            const s = try vmod.stringOf(a, val);
            try vmod.appendGoJsonString(a, out, s);
        },
    }
}

fn appendGoJsonFloat(out: *std.ArrayList(u8), a: std.mem.Allocator, f: f64) !void {
    // Go encoding/json: 'f' format when 1e-6 <= abs < 1e21, else 'e'.
    const absf = @abs(f);
    if (absf == 0) {
        try out.appendSlice(a, if (std.math.signbit(f)) "-0" else "0");
        return;
    }
    var tmp: [512]u8 = undefined;
    const sci = try std.fmt.bufPrint(&tmp, "{e}", .{f});
    if (absf < 1e-6 or absf >= 1e21) {
        // Go e format trims leading zeros in exponent? encoding/json uses strconv 'e' with -1: e+21 / e-07
        var body = sci;
        if (body.len > 0 and body[0] == '-') {
            try out.append(a, '-');
            body = body[1..];
        }
        const epos = std.mem.indexOfScalar(u8, body, 'e') orelse unreachable;
        const mant = body[0..epos];
        const exp: i64 = std.fmt.parseInt(i64, body[epos + 1 ..], 10) catch 0;
        var digits: [64]u8 = undefined;
        var dlen: usize = 0;
        for (mant) |c| {
            if (c == '.') continue;
            digits[dlen] = c;
            dlen += 1;
        }
        while (dlen > 1 and digits[dlen - 1] == '0') dlen -= 1;
        try out.append(a, digits[0]);
        if (dlen > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[1..dlen]);
        }
        try out.append(a, 'e');
        if (exp < 0) try out.append(a, '-') else try out.append(a, '+');
        const aexp: u64 = @intCast(if (exp < 0) -exp else exp);
        if (aexp < 10) try out.append(a, '0');
        try out.print(a, "{d}", .{aexp});
        return;
    }
    var body = sci;
    if (body.len > 0 and body[0] == '-') {
        try out.append(a, '-');
        body = body[1..];
    }
    const epos = std.mem.indexOfScalar(u8, body, 'e') orelse unreachable;
    const mant = body[0..epos];
    const exp: i64 = std.fmt.parseInt(i64, body[epos + 1 ..], 10) catch 0;
    var digits: [64]u8 = undefined;
    var dlen: usize = 0;
    for (mant) |c| {
        if (c == '.') continue;
        digits[dlen] = c;
        dlen += 1;
    }
    while (dlen > 1 and digits[dlen - 1] == '0') dlen -= 1;
    if (exp >= 0) {
        const int_len: usize = @intCast(exp + 1);
        var written: usize = 0;
        while (written < int_len) : (written += 1) {
            if (written < dlen) try out.append(a, digits[written]) else try out.append(a, '0');
        }
        if (dlen > int_len) {
            try out.append(a, '.');
            try out.appendSlice(a, digits[int_len..dlen]);
        }
    } else {
        try out.appendSlice(a, "0.");
        var z: i64 = -exp - 1;
        while (z > 0) : (z -= 1) try out.append(a, '0');
        try out.appendSlice(a, digits[0..dlen]);
    }
}

pub fn readLine(reader: *Io.Reader, a: std.mem.Allocator, out: *std.ArrayList(u8), limit: usize) bool {
    while (out.items.len < limit) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return out.items.len > 0,
            else => return false,
        };
        if (b == '\n') return true;
        out.append(a, b) catch return false;
    }
    return true;
}
