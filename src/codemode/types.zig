//! Shared error/result types for the Zig Code Mode interpreter (port of worker/internal/codemode).
const std = @import("std");

pub const Exc = struct {
    typ: []const u8,
    msg: []const u8,
};

pub const Flow = enum { normal, break_, continue_, return_ };

/// Evaluator error: a Python exception or a control-flow signal.
pub const EvalError = struct {
    exc: ?Exc = null,
    flow: Flow = .normal,
    ret: ?*anyopaque = null, // *Value owned by the caller

    pub fn isErr(self: EvalError) bool {
        return self.exc != null or self.flow != .normal;
    }
};

pub const ValErr = union(enum) {
    ok: *anyopaque,
    err: Exc,
    flow: Flow,

    pub fn isOk(self: ValErr) bool {
        return self == .ok;
    }
};

pub fn py(typ: []const u8, msg: []const u8) Exc {
    return .{ .typ = typ, .msg = msg };
}

/// Error returned by low-level helpers when only OOM is possible.
pub const MemError = error{OutOfMemory};

pub fn fmtAlloc(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]u8 {
    return std.fmt.allocPrint(allocator, fmt, args);
}
