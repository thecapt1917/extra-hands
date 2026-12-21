//! Port of interp.go: Validate + ExecWithHost entry points.
const std = @import("std");
const vmod = @import("value.zig");
const ast = @import("ast.zig");
const parse_mod = @import("parse.zig");
const eval = @import("eval.zig");
const validate_mod = @import("validate.zig");

pub const Result = union(enum) {
    ok: ?*vmod.Value,
    err: []const u8,
};

pub fn validate(a: std.mem.Allocator, code: []const u8) ?[]const u8 {
    return validate_mod.validate(a, code);
}

const NoHost = struct {
    fn call(_: *anyopaque, a: std.mem.Allocator, name: []const u8, args_json: []const u8) anyerror!eval.CallResp {
        _ = a;
        _ = name;
        _ = args_json;
        return .{ .text = "no tool host", .is_error = true, .err_msg = "no tool host" };
    }
    fn log(_: *anyopaque, line: []const u8) void {
        _ = line;
    }
};

/// Convenience entry mirroring Go's Exec/ExecLogged with a nil callback stub.
pub fn exec(a: std.mem.Allocator, code: []const u8) Result {
    var dummy: u8 = 0;
    return execWithHost(a, code, .{
        .ctx = &dummy,
        .call = NoHost.call,
        .mem = null,
        .log = NoHost.log,
    });
}

pub fn execWithHost(a: std.mem.Allocator, code: []const u8, host: eval.Host) Result {
    if (validate_mod.validate(a, code)) |e| return .{ .err = e };
    var perr: []const u8 = "";
    const body = parse_mod.parse(a, code, &perr) catch return .{ .err = perr };
    const r = eval.evalProgram(a, body, host);
    switch (r) {
        .ok => |v| {
            if (v == null) return .{ .ok = null };
            // Mirrors dumpJSON validation before returning from ExecWithHost.
            var dump_err: []const u8 = "";
            const dumped = vmod.dumpJSONChecked(a, v, &dump_err) catch |err| {
                if (err == error.PyExc) return .{ .err = dump_err };
                return .{ .err = "out of memory" };
            };
            _ = dumped;
            return .{ .ok = v };
        },
        .err => |ex| return .{ .err = if (ex.msg.len > 0) ex.msg else ex.typ },
        .flow => |f| {
            return .{ .err = switch (f.kind) {
                .break_ => "'break' outside loop",
                .continue_ => "'continue' outside loop",
                else => "return outside function",
            } };
        },
    }
}
