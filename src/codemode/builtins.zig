//! Builtins and modules for the Python-subset sandbox (port of py_builtin.go).
const std = @import("std");
const vmod = @import("value.zig");
const types = @import("types.zig");
const unicode = @import("unicode.zig");
const eval = @import("eval.zig");
const regex = @import("regex");

const Value = vmod.Value;
const ValRet = vmod.ValRet;
const Exc = types.Exc;

pub var g_io: ?std.Io = null;

fn okv(v: *Value) ValRet {
    return .{ .ok = v };
}
fn errv(typ: []const u8, msg: []const u8) ValRet {
    return .{ .err = types.py(typ, msg) };
}
fn errFmt(a: std.mem.Allocator, typ: []const u8, comptime fmt: []const u8, args: anytype) ValRet {
    const msg = std.fmt.allocPrint(a, fmt, args) catch return errv("RuntimeError", "out of memory");
    return .{ .err = types.py(typ, msg) };
}
fn okB(a: std.mem.Allocator, b: bool) ValRet {
    return okv(vmod.boolVal(a, b) catch return errv("RuntimeError", "out of memory"));
}
fn okI(a: std.mem.Allocator, n: i64) ValRet {
    return okv(vmod.intVal(a, n) catch return errv("RuntimeError", "out of memory"));
}
fn okS(a: std.mem.Allocator, s: []const u8) ValRet {
    return okv(vmod.strVal(a, s) catch return errv("RuntimeError", "out of memory"));
}
fn noneV(a: std.mem.Allocator) ValRet {
    return okv(vmod.newVal(a) catch return errv("RuntimeError", "out of memory"));
}

fn need(a: std.mem.Allocator, args: []*Value, n: usize, name: []const u8) ?ValRet {
    if (args.len < n) {
        return errFmt(a, "TypeError", "{s} expected at least {d} arguments", .{ name, n });
    }
    return null;
}

fn kwGet(kw: *std.StringHashMapUnmanaged(*Value), key: []const u8) ?*Value {
    return kw.get(key);
}

// ---------------------------------------------------------------------------
// Global environment
// ---------------------------------------------------------------------------

pub fn newGlobal(a: std.mem.Allocator, e: *vmod.Env, host: eval.Host) !void {
    const hptr = try a.create(eval.Host);
    hptr.* = host;

    try e.set(a, "True", try vmod.boolVal(a, true));
    try e.set(a, "False", try vmod.boolVal(a, false));
    try e.set(a, "None", try vmod.newVal(a));

    const exc_names = [_][]const u8{
        "Exception", "ValueError", "TypeError", "KeyError", "IndexError",
        "RuntimeError", "AssertionError", "ZeroDivisionError", "StopIteration",
    };
    for (exc_names) |name| {
        const v = try a.create(Value);
        v.* = .{ .k = .exc_type, .s = name };
        try e.set(a, name, v);
    }

    try addBuiltin(a, e, "abs", bAbs, "");
    try addBuiltin(a, e, "all", bAll, "");
    try addBuiltin(a, e, "any", bAny, "");
    try addBuiltin(a, e, "bool", bBool, "bool");
    try addBuiltin(a, e, "chr", bChr, "");
    try addBuiltin(a, e, "dict", bDict, "dict");
    try addBuiltin(a, e, "divmod", bDivmod, "");
    try addBuiltin(a, e, "enumerate", bEnumerate, "");
    try addBuiltin(a, e, "filter", bFilter, "");
    try addBuiltin(a, e, "float", bFloat, "float");
    try addBuiltin(a, e, "frozenset", bFrozen, "frozenset");
    try addBuiltin(a, e, "int", bInt, "int");
    try addBuiltin(a, e, "isinstance", bIsinstance, "");
    try addBuiltin(a, e, "len", bLen, "");
    try addBuiltin(a, e, "list", bList, "list");
    try addBuiltin(a, e, "map", bMap, "");
    try addBuiltin(a, e, "max", bMax, "");
    try addBuiltin(a, e, "min", bMin, "");
    try addBuiltin(a, e, "ord", bOrd, "");
    try addBuiltin(a, e, "pow", bPow, "");
    try addBuiltin(a, e, "range", bRange, "");
    try addBuiltin(a, e, "repr", bRepr, "");
    try addBuiltin(a, e, "reversed", bReversed, "");
    try addBuiltin(a, e, "round", bRound, "");
    try addBuiltin(a, e, "set", bSet, "set");
    try addBuiltin(a, e, "slice", bSlice, "");
    try addBuiltin(a, e, "sorted", bSorted, "");
    try addBuiltin(a, e, "str", bStr, "str");
    try addBuiltin(a, e, "sum", bSum, "");
    try addBuiltin(a, e, "tuple", bTuple, "tuple");
    try addBuiltin(a, e, "zip", bZip, "");

    try addCtxBuiltin(a, e, "print", bPrint, hptr);
    try addBuiltin(a, e, "sleep", bSleep, "");
    try addBuiltin(a, e, "gather", bGather, "");

    try e.set(a, "json", try jsonModule(a));
    try e.set(a, "re", try reModule(a));
    try e.set(a, "mem", try memModule(a, hptr));
    try e.set(a, "tools", try toolsModule(a, hptr));
}

fn addBuiltin(a: std.mem.Allocator, e: *vmod.Env, name: []const u8, func: vmod.BuiltinFn, tag: []const u8) !void {
    const v = try a.create(Value);
    v.* = .{ .k = .builtin, .s = name, .builtin = func, .type_tag = tag };
    try e.set(a, name, v);
}

fn addCtxBuiltin(a: std.mem.Allocator, e: *vmod.Env, name: []const u8, func: vmod.BuiltinFn, ctx: *anyopaque) !void {
    const v = try a.create(Value);
    v.* = .{ .k = .builtin, .s = name, .builtin = func, .builtin_ctx = ctx };
    try e.set(a, name, v);
}

fn mkBuiltin(a: std.mem.Allocator, name: []const u8, func: vmod.BuiltinFn) !*Value {
    const v = try a.create(Value);
    v.* = .{ .k = .builtin, .s = name, .builtin = func };
    return v;
}

fn mkBuiltinCtx(a: std.mem.Allocator, name: []const u8, func: vmod.BuiltinFn, ctx: *anyopaque) !*Value {
    const v = try a.create(Value);
    v.* = .{ .k = .builtin, .s = name, .builtin = func, .builtin_ctx = ctx };
    return v;
}

// ---------------------------------------------------------------------------
// Plain builtins
// ---------------------------------------------------------------------------

fn bAbs(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "abs")) |e| return e;
    if (args[0].k == .float) {
        return okv(vmod.floatVal(a, @abs(args[0].f)) catch return errv("RuntimeError", "out of memory"));
    }
    const n = vmod.asInt(args[0]) orelse return errv("TypeError", "bad operand type for abs()");
    return okI(a, if (n < 0) -%n else n);
}

fn bAll(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "all")) |e| return e;
    const res = vmod.iterate(a, args[0]);
    switch (res) {
        .err => |ex| return .{ .err = ex },
        .it => |it0| {
            var it = it0;
            while (true) {
                const step = it.next();
                switch (step) {
                    .err => |ex| return .{ .err = ex },
                    .done => return okB(a, true),
                    .item => |item| if (!vmod.truth(item)) return okB(a, false),
                }
            }
        },
    }
}

fn bAny(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "any")) |e| return e;
    const res = vmod.iterate(a, args[0]);
    switch (res) {
        .err => |ex| return .{ .err = ex },
        .it => |it0| {
            var it = it0;
            while (true) {
                const step = it.next();
                switch (step) {
                    .err => |ex| return .{ .err = ex },
                    .done => return okB(a, false),
                    .item => |item| if (vmod.truth(item)) return okB(a, true),
                }
            }
        },
    }
}

fn bBool(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len == 0) return okB(a, false);
    return okB(a, vmod.truth(args[0]));
}

fn bChr(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "chr")) |e| return e;
    const n = vmod.asInt(args[0]) orelse return errv("TypeError", "an integer is required");
    if (n < 0 or n > 0x10FFFF) return errv("ValueError", "chr() arg not in range(0x110000)");
    const s = unicode.encodeRune(a, @intCast(n)) catch return errv("RuntimeError", "out of memory");
    return okS(a, s);
}

fn bDict(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    const d = vmod.newDict(a) catch return errv("RuntimeError", "out of memory");
    if (args.len > 1) return errv("TypeError", "dict expected at most 1 argument");
    if (args.len == 1) {
        if (args[0].k == .dict) {
            for (args[0].dict.?.pairs.items) |p| d.set(a, p.k, p.v) catch return errv("RuntimeError", "out of memory");
        } else {
            const itres = vmod.iterate(a, args[0]);
            switch (itres) {
                .err => |ex| return .{ .err = ex },
                .it => |it0| {
                    var it = it0;
                    while (true) {
                        const step = it.next();
                        switch (step) {
                            .err => |ex| return .{ .err = ex },
                            .done => break,
                            .item => |item| {
                                const cr = vmod.collect(a, item);
                                switch (cr) {
                                    .err => |ex| return .{ .err = ex },
                                    .items => |seq| {
                                        if (seq.len != 2) return errv("ValueError", "dictionary update sequence element has length mismatch");
                                        d.set(a, seq[0], seq[1]) catch return errv("RuntimeError", "out of memory");
                                    },
                                }
                            },
                        }
                    }
                },
            }
        }
    }
    var it = kw.iterator();
    while (it.next()) |kv| {
        d.set(a, vmod.strVal(a, kv.key_ptr.*) catch return errv("RuntimeError", "out of memory"), kv.value_ptr.*) catch return errv("RuntimeError", "out of memory");
    }
    return okv(vmod.dictVal(a, d) catch return errv("RuntimeError", "out of memory"));
}

fn bDivmod(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 2, "divmod")) |e| return e;
    const qr = eval.binOpPublic(a, "//", args[0], args[1]);
    const q = switch (qr) {
        .ok => |v| v.?,
        .err => |ex| return .{ .err = ex },
        .flow => return errv("RuntimeError", "unexpected flow"),
    };
    const rr = eval.binOp(a, "%", args[0], args[1]);
    const r = switch (rr) {
        .ok => |v| v.?,
        .err => |ex| return .{ .err = ex },
        .flow => return errv("RuntimeError", "unexpected flow"),
    };
    return okv(vmod.tupleVal(a, &.{ q, r }) catch return errv("RuntimeError", "out of memory"));
}

const EnumerateCtx = struct {
    it: vmod.Iterator,
    i: i64,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
        const self: *EnumerateCtx = @ptrCast(@alignCast(p));
        const step = self.it.next();
        switch (step) {
            .done => return .done,
            .err => |ex| return .{ .err = ex },
            .item => |item| {
                const pair = vmod.tupleVal(a, &.{ try vmod.intVal(a, self.i), item }) catch return .{ .err = types.py("RuntimeError", "out of memory") };
                self.i += 1;
                return .{ .item = pair };
            },
        }
    }
};

fn bEnumerate(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "enumerate")) |e| return e;
    const itres = vmod.iterate(a, args[0]);
    switch (itres) {
        .err => |ex| return .{ .err = ex },
        .it => |it| {
            var i: i64 = 0;
            if (args.len > 1) {
                i = vmod.asInt(args[1]) orelse return errv("TypeError", "enumerate start must be an integer");
            }
            const ctx = a.create(EnumerateCtx) catch return errv("RuntimeError", "out of memory");
            ctx.* = .{ .it = it, .i = i };
            const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
            v.* = .{ .k = .iter, .iter = EnumerateCtx.next, .iter_ctx = ctx };
            return okv(v);
        },
    }
}

const FilterCtx = struct {
    fn_: *Value,
    it: vmod.Iterator,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
        const self: *FilterCtx = @ptrCast(@alignCast(p));
        while (true) {
            const step = self.it.next();
            switch (step) {
                .done => return .done,
                .err => |ex| return .{ .err = ex },
                .item => |item| {
                    var keep: *Value = item;
                    if (self.fn_.k != .none) {
                        var kw: std.StringHashMapUnmanaged(*Value) = .empty;
                        const r = eval.callVal(a, self.fn_, &.{item}, &kw);
                        switch (r) {
                            .ok => |v| keep = v.?,
                            .err => |ex| return .{ .err = ex },
                            .flow => return .{ .err = types.py("RuntimeError", "unexpected flow") },
                        }
                    }
                    if (vmod.truth(keep)) return .{ .item = item };
                },
            }
        }
    }
};

fn bFilter(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 2, "filter")) |e| return e;
    const itres = vmod.iterate(a, args[1]);
    switch (itres) {
        .err => |ex| return .{ .err = ex },
        .it => |it| {
            const ctx = a.create(FilterCtx) catch return errv("RuntimeError", "out of memory");
            ctx.* = .{ .fn_ = args[0], .it = it };
            const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
            v.* = .{ .k = .iter, .iter = FilterCtx.next, .iter_ctx = ctx };
            return okv(v);
        },
    }
}

fn bFloat(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len == 0) return okv(vmod.floatVal(a, 0) catch return errv("RuntimeError", "out of memory"));
    const v = args[0];
    switch (v.k) {
        .float => return okv(v),
        .int, .bool_ => return okv(vmod.floatVal(a, vmod.num(v)) catch return errv("RuntimeError", "out of memory")),
        .str => {
            const t = std.mem.trim(u8, v.s, " \t\r\n");
            const f = parseGoFloat(t) orelse return errv("ValueError", "could not convert string to float");
            return okv(vmod.floatVal(a, f) catch return errv("RuntimeError", "out of memory"));
        },
        else => return errv("TypeError", "float() argument must be a string or a real number"),
    }
}

fn parseGoFloat(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    var body = s;
    var neg = false;
    if (body[0] == '+') {
        body = body[1..];
    } else if (body[0] == '-') {
        neg = true;
        body = body[1..];
    }
    if (std.ascii.eqlIgnoreCase(body, "inf") or std.ascii.eqlIgnoreCase(body, "infinity")) {
        return if (neg) -std.math.inf(f64) else std.math.inf(f64);
    }
    if (std.ascii.eqlIgnoreCase(body, "nan")) return std.math.nan(f64);
    if (body.len == 0) return null;
    // Go accepts underscores only between digits; reject leading/trailing underscores like strconv.
    if (s[0] == '_' or s[s.len - 1] == '_') return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

fn bFrozen(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    const r = try bSet(a, self_v, args, kw);
    switch (r) {
        .ok => |v| {
            v.frozen = true;
            return r;
        },
        else => return r,
    }
}

fn bInt(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len == 0) return okI(a, 0);
    var base: i64 = 10;
    if (args.len > 1 and args[1].k != .none) {
        base = vmod.asInt(args[1]) orelse return errv("TypeError", "int() base must be an integer");
    }
    const v = args[0];
    switch (v.k) {
        .int => return okv(v),
        .bool_ => return okI(a, vmod.asInt(v).?),
        .float => {
            if (std.math.isNan(v.f) or std.math.isInf(v.f)) return errv("ValueError", "cannot convert float to int");
            return okI(a, @intFromFloat(v.f));
        },
        .str => {
            const s = std.mem.trim(u8, v.s, " \t\r\n");
            if (base < 2 or base > 36) return errv("ValueError", "int() base must be >= 2 and <= 36");
            const n = parseIntGoStr(i64, s, @intCast(base)) orelse {
                const q = vmod.reprVal(a, args[0]) catch "";
                return errFmt(a, "ValueError", "invalid literal for int() with base {d}: {s}", .{ base, q });
            };
            return okI(a, n);
        },
        else => return errv("TypeError", "int() argument must be a string or a number"),
    }
}

fn parseIntGoStr(comptime T: type, s: []const u8, base: u8) ?T {
    if (s.len == 0) return null;
    var body = s;
    var neg = false;
    var i: usize = 0;
    if (body[0] == '+') {
        body = body[1..];
    } else if (body[0] == '-') {
        neg = true;
        body = body[1..];
    }
    if (body.len == 0) return null;
    // underscores allowed only with base 0 in Go; strconv.ParseInt base!=0 rejects '_' in Go 1.13+? Actually accepts underscores only base 0.
    var val: u64 = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'z' => c - 'a' + 10,
            'A'...'Z' => c - 'A' + 10,
            else => return null,
        };
        if (d >= base) return null;
        const mul = std.math.mul(u64, val, base) catch return null;
        val = std.math.add(u64, mul, d) catch return null;
    }
    if (neg) {
        if (val == @as(u64, @intCast(std.math.maxInt(T))) + 1) return std.math.minInt(T);
        if (val > @as(u64, @intCast(std.math.maxInt(T))) + 1) return null;
        return -@as(T, @intCast(val));
    }
    if (val > std.math.maxInt(T)) return null;
    return @intCast(val);
}

fn bIsinstance(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 2, "isinstance")) |e| return e;
    const r = eval.isinstance(a, args[0], args[1]);
    switch (r) {
        .ok => |v| return okB(a, vmod.truth(v)),
        .err => |ex| return .{ .err = ex },
        .flow => return errv("RuntimeError", "unexpected flow"),
    }
}

fn bLen(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "len")) |e| return e;
    const v = args[0];
    switch (v.k) {
        .str => return okI(a, @intCast(unicode.runeCount(v.s))),
        .list, .tuple => return okI(a, @intCast(v.list.len)),
        .dict => return okI(a, @intCast(v.dict.?.pairs.items.len)),
        .set => return okI(a, @intCast(v.set.?.order.items.len)),
        .range => return okI(a, vmod.rangeLen(v.rng)),
        else => return errFmt(a, "TypeError", "object of type '{s}' has no len()", .{vmod.typeName(v)}),
    }
}

fn bList(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len == 0) return okv(vmod.listVal(a, &.{}) catch return errv("RuntimeError", "out of memory"));
    const cr = vmod.collect(a, args[0]);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |items| return okv(vmod.listVal(a, items) catch return errv("RuntimeError", "out of memory")),
    }
}

fn bTuple(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len == 0) return okv(vmod.tupleVal(a, &.{}) catch return errv("RuntimeError", "out of memory"));
    const cr = vmod.collect(a, args[0]);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |items| return okv(vmod.tupleVal(a, items) catch return errv("RuntimeError", "out of memory")),
    }
}

fn bSet(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    const s = vmod.newSet(a) catch return errv("RuntimeError", "out of memory");
    if (args.len == 0) return okv(vmod.setVal(a, s) catch return errv("RuntimeError", "out of memory"));
    const cr = vmod.collect(a, args[0]);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |items| {
            for (items) |item| s.add(a, item) catch return errv("RuntimeError", "out of memory");
            return okv(vmod.setVal(a, s) catch return errv("RuntimeError", "out of memory"));
        },
    }
}

const MapCtx = struct {
    fn_: *Value,
    its: []vmod.Iterator,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
        const self: *MapCtx = @ptrCast(@alignCast(p));
        var call_args: std.ArrayList(*Value) = .empty;
        for (self.its) |*it| {
            const step = it.next();
            switch (step) {
                .done => return .done,
                .err => |ex| return .{ .err = ex },
                .item => |item| call_args.append(a, item) catch return .{ .err = types.py("RuntimeError", "out of memory") },
            }
        }
        var kw: std.StringHashMapUnmanaged(*Value) = .empty;
        const r = eval.callVal(a, self.fn_, try call_args.toOwnedSlice(a), &kw);
        switch (r) {
            .ok => |v| return .{ .item = v.? },
            .err => |ex| return .{ .err = ex },
            .flow => return .{ .err = types.py("RuntimeError", "unexpected flow") },
        }
    }
};

fn bMap(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len < 2) return errv("TypeError", "map expected at least 2 arguments");
    var its: std.ArrayList(vmod.Iterator) = .empty;
    for (args[1..]) |arg| {
        const itres = vmod.iterate(a, arg);
        switch (itres) {
            .err => |ex| return .{ .err = ex },
            .it => |it| its.append(a, it) catch return errv("RuntimeError", "out of memory"),
        }
    }
    const ctx = a.create(MapCtx) catch return errv("RuntimeError", "out of memory");
    ctx.* = .{ .fn_ = args[0], .its = its.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory") };
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .iter, .iter = MapCtx.next, .iter_ctx = ctx };
    return okv(v);
}

fn bMax(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    return minMax(a, true, args, kw);
}

fn bMin(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    return minMax(a, false, args, kw);
}

fn minMax(a: std.mem.Allocator, want_max: bool, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    const name = if (want_max) "max" else "min";
    if (args.len == 0) return errFmt(a, "TypeError", "{s} expected at least 1 argument", .{name});
    var items: []*Value = args;
    if (args.len == 1) {
        const cr = vmod.collect(a, args[0]);
        switch (cr) {
            .err => |ex| return .{ .err = ex },
            .items => |seq| items = seq,
        }
    }
    if (items.len == 0) {
        if (kwGet(kw, "default")) |d| return okv(d);
        return errFmt(a, "ValueError", "{s}() iterable argument is empty", .{name});
    }
    var keyf: ?*Value = null;
    if (kwGet(kw, "key")) |k| {
        if (k.k != .none) keyf = k;
    }
    var best = items[0];
    var best_key = best;
    if (keyf) |kf| {
        var ekw: std.StringHashMapUnmanaged(*Value) = .empty;
        const r = eval.callVal(a, kf, &.{best}, &ekw);
        switch (r) {
            .ok => |v| best_key = v.?,
            .err => |ex| return .{ .err = ex },
            .flow => return errv("RuntimeError", "unexpected flow"),
        }
    }
    for (items[1..]) |item| {
        var cur_key = item;
        if (keyf) |kf| {
            var ekw: std.StringHashMapUnmanaged(*Value) = .empty;
            const r = eval.callVal(a, kf, &.{item}, &ekw);
            switch (r) {
                .ok => |v| cur_key = v.?,
                .err => |ex| return .{ .err = ex },
                .flow => return errv("RuntimeError", "unexpected flow"),
            }
        }
        const c = vmod.compare(cur_key, best_key);
        switch (c) {
            .err => |ex| return .{ .err = ex },
            .ord => |o| {
                if ((want_max and o > 0) or (!want_max and o < 0)) {
                    best = item;
                    best_key = cur_key;
                }
            },
        }
    }
    return okv(best);
}

fn bOrd(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "ord")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "ord() expected string of length 1");
    const rs = unicode.toRunes(a, args[0].s) catch return errv("RuntimeError", "out of memory");
    if (rs.len != 1) return errv("TypeError", "ord() expected a character");
    return okI(a, @intCast(rs[0]));
}

fn bPow(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len < 2 or args.len > 3) return errv("TypeError", "pow expected 2 or 3 arguments");
    const mod: ?*Value = if (args.len == 3) args[2] else null;
    const r = eval.powOpPublic(a, args[0], args[1], mod);
    switch (r) {
        .ok => |v| return okv(v.?),
        .err => |ex| return .{ .err = ex },
        .flow => return errv("RuntimeError", "unexpected flow"),
    }
}

fn bRange(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len < 1 or args.len > 3) return errv("TypeError", "range expected 1 to 3 arguments");
    var nums: [3]i64 = .{ 0, 0, 0 };
    for (args, 0..) |arg, i| {
        const n = vmod.asInt(arg) orelse return errv("TypeError", "range arguments must be integers");
        if (arg.k == .float) return errv("TypeError", "range arguments must be integers");
        nums[i] = n;
    }
    var start: i64 = 0;
    var stop: i64 = 0;
    var step: i64 = 1;
    switch (args.len) {
        1 => stop = nums[0],
        2 => {
            start = nums[0];
            stop = nums[1];
        },
        else => {
            start = nums[0];
            stop = nums[1];
            step = nums[2];
        },
    }
    if (step == 0) return errv("ValueError", "range() arg 3 must not be zero");
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .range, .rng = .{ .start = start, .stop = stop, .step = step } };
    return okv(v);
}

fn bRepr(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "repr")) |e| return e;
    const s = vmod.reprVal(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return okS(a, s);
}

const ReversedRangeCtx = struct {
    r: vmod.RangeObj,
    i: i64,
    left: i64,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
        const self: *ReversedRangeCtx = @ptrCast(@alignCast(p));
        if (self.left == 0) return .done;
        const cur = self.i;
        self.i -= self.r.step;
        self.left -= 1;
        return .{ .item = try vmod.intVal(a, cur) };
    }
};

const ReversedListCtx = struct {
    items: []*Value,
    i: isize,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
        _ = a;
        const self: *ReversedListCtx = @ptrCast(@alignCast(p));
        if (self.i < 0) return .done;
        const item = self.items[@intCast(self.i)];
        self.i -= 1;
        return .{ .item = item };
    }
};

fn bReversed(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "reversed")) |e| return e;
    const v = args[0];
    if (v.k == .range) {
        const r = v.rng;
        const n = vmod.rangeLen(r);
        const ctx = a.create(ReversedRangeCtx) catch return errv("RuntimeError", "out of memory");
        ctx.* = .{ .r = r, .i = if (n == 0) 0 else r.start + (n - 1) * r.step, .left = n };
        const out = a.create(Value) catch return errv("RuntimeError", "out of memory");
        out.* = .{ .k = .iter, .iter = ReversedRangeCtx.next, .iter_ctx = ctx };
        return okv(out);
    }
    const cr = vmod.collect(a, v);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |items| {
            const ctx = a.create(ReversedListCtx) catch return errv("RuntimeError", "out of memory");
            ctx.* = .{ .items = items, .i = @as(isize, @intCast(items.len)) - 1 };
            const out = a.create(Value) catch return errv("RuntimeError", "out of memory");
            out.* = .{ .k = .iter, .iter = ReversedListCtx.next, .iter_ctx = ctx };
            return okv(out);
        },
    }
}

fn roundHalfEven(scaled: f64) f64 {
    const fl = @floor(scaled);
    const diff = scaled - fl;
    if (diff > 0.5) return fl + 1;
    if (diff < 0.5) return fl;
    if (@mod(@as(i64, @intFromFloat(fl)), 2) == 0) return fl;
    return fl + 1;
}

fn roundIntNeg(n: i64, k_in: isize) i64 {
    if (k_in <= 0) return n;
    if (k_in > 18) return 0;
    var div: i64 = 1;
    var i: isize = 0;
    while (i < k_in) : (i += 1) div *%= 10;
    var q = @divTrunc(n, div);
    var r = @rem(n, div);
    if (r < 0) r = -r;
    if (r * 2 > div or (r * 2 == div and @mod(q, 2) != 0)) {
        if (n >= 0) q += 1 else q -= 1;
    }
    return q *% div;
}

fn bRound(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "round")) |e| return e;
    if (!vmod.isNum(args[0])) return errv("TypeError", "type does not define __round__");
    const is_float = args[0].k == .float;
    const f = vmod.num(args[0]);
    var nd: isize = 0;
    const to_int = args.len < 2 or args[1].k == .none;
    if (!to_int) {
        const n = vmod.asInt(args[1]) orelse return errv("TypeError", "round ndigits must be an integer");
        nd = @intCast(n);
    }
    if (!is_float) {
        const n: i64 = @intFromFloat(f);
        if (to_int or nd >= 0) return okI(a, n);
        return okI(a, roundIntNeg(n, -nd));
    }
    var out: f64 = 0;
    if (nd < 0) {
        const step = std.math.pow(f64, 10, @floatFromInt(-nd));
        const scaled = f / step;
        out = roundHalfEven(scaled) * step;
    } else {
        const p = std.math.pow(f64, 10, @floatFromInt(nd));
        const scaled = f * p;
        out = roundHalfEven(scaled) / p;
    }
    if (to_int) return okI(a, @intFromFloat(@round(out)));
    return okv(vmod.floatVal(a, out) catch return errv("RuntimeError", "out of memory"));
}

fn bSlice(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len < 1 or args.len > 3) return errv("TypeError", "slice expected 1 to 3 arguments");
    const sl = a.create(vmod.SliceObj) catch return errv("RuntimeError", "out of memory");
    sl.* = .{};
    switch (args.len) {
        1 => sl.stop = args[0],
        2 => {
            sl.start = args[0];
            sl.stop = args[1];
        },
        else => {
            sl.start = args[0];
            sl.stop = args[1];
            sl.step = args[2];
        },
    }
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .slice, .sl = sl };
    return okv(v);
}


fn bSorted(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    if (need(a, args, 1, "sorted")) |e| return e;
    const cr = vmod.collect(a, args[0]);
    var items: []*Value = undefined;
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |it| items = it,
    }
    var keyf: ?*Value = null;
    if (kwGet(kw, "key")) |k| {
        if (k.k != .none) keyf = k;
    }
    var reverse = false;
    if (kwGet(kw, "reverse")) |r| reverse = vmod.truth(r);
    const keys = a.alloc(*Value, items.len) catch return errv("RuntimeError", "out of memory");
    for (items, 0..) |item, i| {
        if (keyf == null) {
            keys[i] = item;
            continue;
        }
        var ekw: std.StringHashMapUnmanaged(*Value) = .empty;
        const r = eval.callVal(a, keyf, &.{item}, &ekw);
        switch (r) {
            .ok => |v| keys[i] = v.?,
            .err => |ex| return .{ .err = ex },
            .flow => return errv("RuntimeError", "unexpected flow"),
        }
    }
    const Pair = struct { idx: usize, key: *Value };
    const pairs = a.alloc(Pair, items.len) catch return errv("RuntimeError", "out of memory");
    for (items, 0..) |_, i| pairs[i] = .{ .idx = i, .key = keys[i] };
    const SortCtx2 = struct {
        reverse: bool,
        fn less(ctx: @This(), l: Pair, r: Pair) bool {
            const c = vmod.compare(l.key, r.key);
            const ord: i8 = switch (c) {
                .err => 0,
                .ord => |o| o,
            };
            if (ctx.reverse) return ord > 0;
            return ord < 0;
        }
    };
    std.mem.sort(Pair, pairs, SortCtx2{ .reverse = reverse }, SortCtx2.less);
    const out = a.alloc(*Value, items.len) catch return errv("RuntimeError", "out of memory");
    for (pairs, 0..) |p, i| out[i] = items[p.idx];
    return okv(vmod.listVal(a, out) catch return errv("RuntimeError", "out of memory"));
}

fn bStr(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (args.len == 0) return okS(a, "");
    const s = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return okS(a, s);
}

fn bSum(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "sum")) |e| return e;
    var total: *Value = vmod.intVal(a, 0) catch return errv("RuntimeError", "out of memory");
    if (args.len > 1) total = args[1];
    if (total.k == .str) return errv("TypeError", "sum() can't sum strings");
    const itres = vmod.iterate(a, args[0]);
    switch (itres) {
        .err => |ex| return .{ .err = ex },
        .it => |it0| {
            var it = it0;
            while (true) {
                const step = it.next();
                switch (step) {
                    .err => |ex| return .{ .err = ex },
                    .done => return okv(total),
                    .item => |item| {
                        if (item.k == .str) return errv("TypeError", "sum() can't sum strings");
                        const r = eval.binOpPublic(a, "+", total, item);
                        switch (r) {
                            .ok => |v| total = v.?,
                            .err => |ex| return .{ .err = ex },
                            .flow => return errv("RuntimeError", "unexpected flow"),
                        }
                    },
                }
            }
        },
    }
}

const ZipCtx = struct {
    its: []vmod.Iterator,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
        const self: *ZipCtx = @ptrCast(@alignCast(p));
        var row: std.ArrayList(*Value) = .empty;
        for (self.its) |*it| {
            const step = it.next();
            switch (step) {
                .done => return .done,
                .err => |ex| return .{ .err = ex },
                .item => |item| row.append(a, item) catch return .{ .err = types.py("RuntimeError", "out of memory") },
            }
        }
        const tup = vmod.tupleVal(a, try row.toOwnedSlice(a)) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        return .{ .item = tup };
    }
};

fn bZip(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    var its: std.ArrayList(vmod.Iterator) = .empty;
    for (args) |arg| {
        const itres = vmod.iterate(a, arg);
        switch (itres) {
            .err => |ex| return .{ .err = ex },
            .it => |it| its.append(a, it) catch return errv("RuntimeError", "out of memory"),
        }
    }
    const ctx = a.create(ZipCtx) catch return errv("RuntimeError", "out of memory");
    ctx.* = .{ .its = its.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory") };
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .iter, .iter = ZipCtx.next, .iter_ctx = ctx };
    return okv(v);
}

fn bPrint(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    var parts: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        parts.append(a, vmod.stringOf(a, arg) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
    }
    const joined = std.mem.join(a, " ", parts.items) catch return errv("RuntimeError", "out of memory");
    if (self_v.builtin_ctx) |p| {
        const h: *eval.Host = @ptrCast(@alignCast(p));
        if (h.log) |logf| logf(h.ctx, joined);
    }
    return noneV(a);
}

const SleepCtx = struct {
    sec: f64,
    fn run(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.ValRet {
        const self: *SleepCtx = @ptrCast(@alignCast(p));
        if (self.sec > 0) {
            if (g_io) |io| {
                const ms: i64 = @intFromFloat(self.sec * 1000.0);
                if (ms > 0) io.sleep(std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
            }
        }
        return .{ .ok = vmod.newVal(a) catch return .{ .err = types.py("RuntimeError", "out of memory") } };
    }
};

fn bSleep(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    var sec: f64 = 0;
    if (args.len > 0) {
        if (!vmod.isNum(args[0])) return errv("TypeError", "sleep() argument must be a number");
        sec = vmod.num(args[0]);
    }
    const ctx = a.create(SleepCtx) catch return errv("RuntimeError", "out of memory");
    ctx.* = .{ .sec = sec };
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .coro, .coro = SleepCtx.run, .coro_ctx = ctx, .coro_safe = true };
    return okv(v);
}

// ---------------------------------------------------------------------------
// gather
// ---------------------------------------------------------------------------

const GatherState = struct {
    a: std.mem.Allocator,
    items: []*Value,
    results: []?*Value,
    errs: []?Exc,
    limit: usize,
    next_idx: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

const GatherThread = struct {
    st: *GatherState,
    fn run(self: *GatherThread) void {
        const st = self.st;
        while (true) {
            const idx = st.next_idx.fetchAdd(1, .acq_rel);
            if (idx >= st.items.len) return;
            const c = st.items[idx];
            if (!c.coro_safe) continue;
            // Each coroutine allocates values with the thread-safe allocator; the worker
            // process exits after this single execution, so values stay valid for the result.
            const r = c.coro.?(std.heap.smp_allocator, c.coro_ctx.?) catch {
                st.errs[idx] = types.py("RuntimeError", "coroutine failed");
                continue;
            };
            switch (r) {
                .ok => |v| st.results[idx] = v,
                .err => |ex| st.errs[idx] = ex,
            }
        }
    }
};

const GatherCtx = struct {
    a: std.mem.Allocator,
    items: []*Value,
    limit: usize,
    return_exceptions: bool,
    fn run(a: std.mem.Allocator, p: *anyopaque) anyerror!vmod.ValRet {
        _ = a;
        const self: *GatherCtx = @ptrCast(@alignCast(p));
        const n = self.items.len;
        if (n == 0) {
            return .{ .ok = vmod.listVal(self.a, &.{}) catch return .{ .err = types.py("RuntimeError", "out of memory") } };
        }
        const results = self.a.alloc(?*Value, n) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        const errs = self.a.alloc(?Exc, n) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        @memset(results, null);
        @memset(errs, null);
        const st = self.a.create(GatherState) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        st.* = .{ .a = self.a, .items = self.items, .results = results, .errs = errs, .limit = self.limit };

        // At most `limit` worker threads pull safe coroutines from a shared queue.
        var safe_count: usize = 0;
        for (self.items) |c| {
            if (c.coro_safe) safe_count += 1;
        }
        const worker_count = @min(self.limit, safe_count);
        var threads: std.ArrayList(std.Thread) = .empty;
        const gt = self.a.create(GatherThread) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        gt.* = .{ .st = st };
        for (0..worker_count) |_| {
            const th = std.Thread.spawn(.{}, GatherThread.run, .{gt}) catch break;
            threads.append(self.a, th) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        }
        if (threads.items.len == 0) {
            // Could not spawn: run safe coroutines inline on this thread.
            for (self.items, 0..) |c, i| {
                if (!c.coro_safe) continue;
                const r = c.coro.?(self.a, c.coro_ctx.?) catch {
                    errs[i] = types.py("RuntimeError", "coroutine failed");
                    continue;
                };
                switch (r) {
                    .ok => |v| results[i] = v,
                    .err => |ex| errs[i] = ex,
                }
            }
        }
        // Non-safe coroutines run sequentially on this thread.
        for (self.items, 0..) |c, i| {
            if (c.coro_safe) continue;
            const r = c.coro.?(self.a, c.coro_ctx.?) catch {
                errs[i] = types.py("RuntimeError", "coroutine failed");
                continue;
            };
            switch (r) {
                .ok => |v| results[i] = v,
                .err => |ex| errs[i] = ex,
            }
        }
        for (threads.items) |th| th.join();

        var out: std.ArrayList(*Value) = .empty;
        for (0..n) |i| {
            if (errs[i]) |ex| {
                if (!self.return_exceptions) return .{ .err = ex };
                const ev = self.a.create(Value) catch return .{ .err = types.py("RuntimeError", "out of memory") };
                ev.* = .{ .k = .exc, .exc = ex, .s = ex.typ };
                out.append(self.a, ev) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            } else {
                const v = results[i] orelse (vmod.newVal(self.a) catch return .{ .err = types.py("RuntimeError", "out of memory") });
                out.append(self.a, v) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            }
        }
        return .{ .ok = vmod.listVal(self.a, out.toOwnedSlice(self.a) catch return .{ .err = types.py("RuntimeError", "out of memory") }) catch return .{ .err = types.py("RuntimeError", "out of memory") } };
    }
};

fn bGather(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    var return_exceptions = false;
    var limit: usize = 8;
    var it = kw.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "return_exceptions")) {
            return_exceptions = vmod.truth(kv.value_ptr.*);
        } else if (std.mem.eql(u8, kv.key_ptr.*, "max_concurrency")) {
            if (kv.value_ptr.*.k == .bool_) return errv("TypeError", "max_concurrency must be an integer");
            var n = vmod.asInt(kv.value_ptr.*) orelse return errv("TypeError", "max_concurrency must be an integer");
            if (n < 1) return errv("ValueError", "max_concurrency must be a positive integer");
            if (n > 16) n = 16;
            limit = @intCast(n);
        } else {
            return errFmt(a, "TypeError", "gather() got an unexpected keyword argument '{s}'", .{kv.key_ptr.*});
        }
    }
    var coros: []*Value = undefined;
    if (args.len == 1 and args[0].k != .coro) {
        const iteres = vmod.iterate(a, args[0]);
        switch (iteres) {
            .err => return errv("TypeError", "gather() expects coroutines or an iterable of coroutines"),
            .it => {},
        }
        const cr = vmod.collect(a, args[0]);
        switch (cr) {
            .err => |ex| return .{ .err = ex },
            .items => |items| coros = items,
        }
    } else {
        coros = args;
    }
    var all_safe = true;
    for (coros) |c| {
        if (c.k != .coro or c.coro == null) return errv("TypeError", "gather() arguments must be awaitable coroutines");
        if (!c.coro_safe) all_safe = false;
    }
    const items_copy = a.dupe(*Value, coros) catch return errv("RuntimeError", "out of memory");
    const ctx = a.create(GatherCtx) catch return errv("RuntimeError", "out of memory");
    ctx.* = .{ .a = a, .items = items_copy, .limit = limit, .return_exceptions = return_exceptions };
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .coro, .coro = GatherCtx.run, .coro_ctx = ctx, .coro_safe = all_safe };
    return okv(v);
}

// ---------------------------------------------------------------------------
// json module
// ---------------------------------------------------------------------------

fn jsonLoads(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "loads")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "the JSON object must be str");
    const v = vmod.loadJSON(a, args[0].s) catch return errv("ValueError", "Expecting value");
    return okv(v);
}

fn jsonDumps(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "dumps")) |e| return e;
    const s = vmod.dumpJSON(a, args[0]) catch return errv("ValueError", "Out of range float values are not JSON compliant");
    return okS(a, s);
}

fn jsonModule(a: std.mem.Allocator) !*Value {
    const mod = try a.create(Value);
    mod.* = .{ .k = .module, .s = "json", .attr = attrJson };
    return mod;
}

// Attribute dispatch for module values is handled by a generic helper installed via `attr`.
fn attrJson(a: std.mem.Allocator, self_v: *Value, name: []const u8) anyerror!ValRet {
    if (std.mem.eql(u8, name, "loads")) return okv(try mkBuiltin(a, "loads", jsonLoads));
    if (std.mem.eql(u8, name, "dumps")) return okv(try mkBuiltin(a, "dumps", jsonDumps));
    return errFmt(a, "AttributeError", "module '{s}' has no attribute '{s}'", .{ self_v.s, name });
}

// ---------------------------------------------------------------------------
// re module
// ---------------------------------------------------------------------------

const RegexFlags = struct { i: bool = false, m: bool = false, s: bool = false };

fn compileRe(a: std.mem.Allocator, pat: []const u8, flags: i64) !regex.Regex {
    return regex.compile(a, pat, .{
        .caseInsensitive = (flags & 2) != 0,
        .multiline = (flags & 8) != 0,
        .dotAll = (flags & 16) != 0,
        .ascii = true,
    });
}

fn runeCountPrefix(s: []const u8, byte_idx: usize) i32 {
    return @intCast(unicode.runeCount(s[0..byte_idx]));
}

fn makeMatch(a: std.mem.Allocator, s: []const u8, caps: regex.Captures) !*Value {
    const ng = caps.capture_count;
    var groups = try a.alloc([]const u8, ng + 1);
    var spans = try a.alloc([2]i32, ng + 1);
    for (0..ng + 1) |gi| {
        if (caps.getSpan(gi)) |sp| {
            groups[gi] = s[sp.start..sp.end];
            spans[gi] = .{ runeCountPrefix(s, sp.start), runeCountPrefix(s, sp.end) };
        } else {
            groups[gi] = "";
            spans[gi] = .{ -1, -1 };
        }
    }
    const v = try a.create(Value);
    v.* = .{ .k = .match, .s = s, .groups = groups, .spans = spans };
    return v;
}

fn expandRepl(a: std.mem.Allocator, out: *std.ArrayList(u8), repl: []const u8, caps: regex.Captures) !void {
    var i: usize = 0;
    while (i < repl.len) {
        if (repl[i] == '\\' and i + 1 < repl.len) {
            const n = repl[i + 1];
            if (n >= '0' and n <= '9') {
                const g: usize = n - '0';
                if (caps.get(g)) |txt| try out.appendSlice(a, txt);
                i += 2;
                continue;
            }
            if (n == '\\') {
                try out.append(a, '\\');
                i += 2;
                continue;
            }
        }
        try out.append(a, repl[i]);
        i += 1;
    }
}

fn reEscape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp = unicode.nextRune(s, &i);
        const keep = unicode.isLetter(cp) or unicode.isDigit(cp) or cp == '_';
        if (keep) {
            try unicode.appendRune(&out, a, cp);
        } else {
            try out.append(a, '\\');
            try unicode.appendRune(&out, a, cp);
        }
    }
    return out.toOwnedSlice(a);
}

fn reMatchFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    _ = self_v;
    if (need(a, args, 1, "search")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "expected a string");
    return noneV(a);
}

fn matchFromCaps(a: std.mem.Allocator, s: []const u8, caps_opt: ?regex.Captures, kind: []const u8) ValRet {
    const caps = caps_opt orelse return noneV(a);
    const b = caps.bounds();
    if (std.mem.eql(u8, kind, "match") and b.start != 0) return noneV(a);
    if (std.mem.eql(u8, kind, "fullmatch") and (b.start != 0 or b.end != s.len)) return noneV(a);
    return okv(makeMatch(a, s, caps) catch return errv("RuntimeError", "out of memory"));
}

fn reApply(a: std.mem.Allocator, kind: []const u8, re: *regex.Regex, args: []*Value) ValRet {
    if (std.mem.eql(u8, kind, "sub")) {
        if (args.len < 2 or args[1].k != .str) return errv("TypeError", "sub expected a string");
        const repl = args[0];
        const s = args[1].s;
        var count: i64 = 0;
        if (args.len > 2) {
            count = vmod.asInt(args[2]) orelse return errv("TypeError", "count must be an integer");
        }
        const all = re.capturesAll(a, s, .{}) catch return errv("RuntimeError", "out of memory");
        const limit: usize = if (count > 0 and all.len > @as(usize, @intCast(count))) @intCast(count) else all.len;
        var out: std.ArrayList(u8) = .empty;
        var prev: usize = 0;
        for (all[0..limit]) |caps| {
            const b = caps.bounds();
            out.appendSlice(a, s[prev..b.start]) catch return errv("RuntimeError", "out of memory");
            if (repl.k == .str) {
                expandRepl(a, &out, repl.s, caps) catch return errv("RuntimeError", "out of memory");
            } else {
                const mv = makeMatch(a, s, caps) catch return errv("RuntimeError", "out of memory");
                var ekw: std.StringHashMapUnmanaged(*Value) = .empty;
                const r = eval.callVal(a, repl, &.{mv}, &ekw);
                switch (r) {
                    .ok => |v| {
                        const txt = vmod.stringOf(a, v) catch "";
                        out.appendSlice(a, txt) catch return errv("RuntimeError", "out of memory");
                    },
                    else => {},
                }
            }
            prev = b.end;
        }
        out.appendSlice(a, s[prev..]) catch return errv("RuntimeError", "out of memory");
        return okS(a, out.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory"));
    }
    if (args.len < 1 or args[0].k != .str) return errFmt(a, "TypeError", "{s} expected a string", .{kind});
    const s = args[0].s;
    if (std.mem.eql(u8, kind, "search") or std.mem.eql(u8, kind, "match") or std.mem.eql(u8, kind, "fullmatch")) {
        const caps = re.captures(s, .{});
        return matchFromCaps(a, s, caps, kind);
    }
    if (std.mem.eql(u8, kind, "findall")) {
        const ng = re.captureGroupCount();
        const all = re.capturesAll(a, s, .{}) catch return errv("RuntimeError", "out of memory");
        var items: std.ArrayList(*Value) = .empty;
        for (all) |caps| {
            if (ng == 0) {
                const b = caps.bounds();
                items.append(a, vmod.strVal(a, s[b.start..b.end]) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
            } else if (ng == 1) {
                const g = caps.get(1) orelse "";
                items.append(a, vmod.strVal(a, g) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
            } else {
                const row = a.alloc(*Value, ng) catch return errv("RuntimeError", "out of memory");
                for (0..ng) |gi| {
                    const g = caps.get(gi + 1) orelse "";
                    row[gi] = vmod.strVal(a, g) catch return errv("RuntimeError", "out of memory");
                }
                items.append(a, vmod.tupleVal(a, row) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
            }
        }
        return okv(vmod.listVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
    }
    if (std.mem.eql(u8, kind, "split")) {
        var max_splits: ?usize = null;
        if (args.len > 1) {
            const n = vmod.asInt(args[1]) orelse return errv("TypeError", "maxsplit must be an integer");
            if (n > 0) max_splits = @intCast(n);
        }
        const parts = re.split(a, s, .{ .maxSplits = max_splits }) catch return errv("RuntimeError", "out of memory");
        const items = a.alloc(*Value, parts.len) catch return errv("RuntimeError", "out of memory");
        for (parts, 0..) |p, i| items[i] = vmod.strVal(a, p) catch return errv("RuntimeError", "out of memory");
        return okv(vmod.listVal(a, items) catch return errv("RuntimeError", "out of memory"));
    }
    return errv("AttributeError", kind);
}

const ReFnCtx = struct {
    kind: []const u8,
};

fn reFnHelper(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    const name = self_v.s;
    if (args.len < 1 or args[0].k != .str) return errFmt(a, "TypeError", "{s} pattern must be a string", .{name});
    if (std.mem.eql(u8, name, "compile")) {
        var flags: i64 = 0;
        if (kwGet(kw, "flags")) |fv| {
            flags = vmod.asInt(fv) orelse return errv("TypeError", "flags must be an integer");
        }
        _ = compileRe(a, args[0].s, flags) catch return errv("error", "invalid regex");
        const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
        v.* = .{ .k = .pat, .s = args[0].s, .i = flags };
        return okv(v);
    }
    var flags: i64 = 0;
    if (kwGet(kw, "flags")) |fv| {
        flags = vmod.asInt(fv) orelse return errv("TypeError", "flags must be an integer");
    }
    var re = compileRe(a, args[0].s, flags) catch return errv("error", "invalid regex");
    defer re.deinit();
    return reApply(a, name, &re, args[1..]);
}

fn reEscapeFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = self_v;
    _ = kw;
    if (need(a, args, 1, "escape")) |e| return e;
    const s = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    const esc = reEscape(a, s) catch return errv("RuntimeError", "out of memory");
    return okS(a, esc);
}

fn attrRe(a: std.mem.Allocator, self_v: *Value, name: []const u8) anyerror!ValRet {
    _ = self_v;
    if (std.mem.eql(u8, name, "IGNORECASE")) return okI(a, 2);
    if (std.mem.eql(u8, name, "MULTILINE")) return okI(a, 8);
    if (std.mem.eql(u8, name, "DOTALL")) return okI(a, 16);
    if (std.mem.eql(u8, name, "compile") or std.mem.eql(u8, name, "search") or std.mem.eql(u8, name, "match") or
        std.mem.eql(u8, name, "fullmatch") or std.mem.eql(u8, name, "findall") or std.mem.eql(u8, name, "split") or std.mem.eql(u8, name, "sub"))
    {
        return okv(try mkBuiltin(a, name, reFnHelper));
    }
    if (std.mem.eql(u8, name, "escape")) return okv(try mkBuiltin(a, "escape", reEscapeFn));
    return errFmt(a, "AttributeError", "module 're' has no attribute '{s}'", .{name});
}

fn reModule(a: std.mem.Allocator) !*Value {
    const mod = try a.create(Value);
    mod.* = .{ .k = .module, .s = "re", .attr = attrRe };
    return mod;
}

// Match methods
fn matchGroup(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (args.len == 0) return groupAt(a, self_v, 0);
    if (args.len == 1) {
        const n = vmod.asInt(args[0]) orelse return errv("TypeError", "group index must be an integer");
        return groupAt(a, self_v, n);
    }
    var items: std.ArrayList(*Value) = .empty;
    for (args) |arg| {
        const n = vmod.asInt(arg) orelse return errv("TypeError", "group index must be an integer");
        const r = groupAt(a, self_v, n);
        switch (r) {
            .ok => |v| items.append(a, v) catch return errv("RuntimeError", "out of memory"),
            else => return r,
        }
    }
    return okv(vmod.tupleVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
}

fn groupAt(a: std.mem.Allocator, self_v: *Value, n: i64) ValRet {
    if (n < 0 or n >= @as(i64, @intCast(self_v.groups.len))) return errv("IndexError", "no such group");
    const idx: usize = @intCast(n);
    if (self_v.spans[idx][0] < 0) return noneV(a);
    return okS(a, self_v.groups[idx]);
}

fn matchGroups(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    var items: std.ArrayList(*Value) = .empty;
    var i: usize = 1;
    while (i < self_v.groups.len) : (i += 1) {
        const r = groupAt(a, self_v, @intCast(i));
        switch (r) {
            .ok => |v| items.append(a, v) catch return errv("RuntimeError", "out of memory"),
            else => return r,
        }
    }
    return okv(vmod.tupleVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
}

fn matchSpan(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    var n: i64 = 0;
    if (args.len > 0) {
        n = vmod.asInt(args[0]) orelse return errv("TypeError", "span index must be an integer");
    }
    if (n < 0 or n >= @as(i64, @intCast(self_v.spans.len))) return errv("IndexError", "no such group");
    const idx: usize = @intCast(n);
    const s = vmod.tupleVal(a, &.{ vmod.intVal(a, self_v.spans[idx][0]) catch return errv("RuntimeError", "out of memory"), vmod.intVal(a, self_v.spans[idx][1]) catch return errv("RuntimeError", "out of memory") }) catch return errv("RuntimeError", "out of memory");
    return okv(s);
}

pub fn matchMethod(a: std.mem.Allocator, v: *Value, name: []const u8) eval.Res {
    if (std.mem.eql(u8, name, "group")) return methodRes(a, v, "group", matchGroup);
    if (std.mem.eql(u8, name, "groups")) return methodRes(a, v, "groups", matchGroups);
    if (std.mem.eql(u8, name, "span")) return methodRes(a, v, "span", matchSpan);
    return evalResErr(a, "AttributeError", "match object has no attribute '{s}'", .{name});
}

fn patSub(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    return runReOnPat(a, self_v, "sub", args);
}
fn patSearch(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    return runReOnPat(a, self_v, "search", args);
}
fn patMatch(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    return runReOnPat(a, self_v, "match", args);
}
fn patFullmatch(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    return runReOnPat(a, self_v, "fullmatch", args);
}
fn patFindall(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    return runReOnPat(a, self_v, "findall", args);
}
fn patSplit(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    return runReOnPat(a, self_v, "split", args);
}

fn runReOnPat(a: std.mem.Allocator, self_v: *Value, kind: []const u8, args: []*Value) ValRet {
    var re = compileRe(a, self_v.s, self_v.i) catch return errv("error", "invalid regex");
    defer re.deinit();
    return reApply(a, kind, &re, args);
}


fn evalResErr(a: std.mem.Allocator, typ: []const u8, comptime fmt: []const u8, args: anytype) eval.Res {
    const msg = std.fmt.allocPrint(a, fmt, args) catch "error";
    return .{ .err = types.py(typ, msg) };
}

fn methodRes(a: std.mem.Allocator, v: *Value, name: []const u8, f: vmod.MethodFn) eval.Res {
    const mv = a.create(Value) catch return evalResErr(a, "RuntimeError", "out of memory", .{});
    mv.* = .{ .k = .method, .s = name, .method = f, .method_ctx = v };
    return .{ .ok = mv };
}

fn builtinRes(a: std.mem.Allocator, name: []const u8, f: vmod.BuiltinFn, ctx: ?*anyopaque) eval.Res {
    const bv = a.create(Value) catch return evalResErr(a, "RuntimeError", "out of memory", .{});
    bv.* = .{ .k = .builtin, .s = name, .builtin = f, .builtin_ctx = ctx };
    return .{ .ok = bv };
}

// ---------------------------------------------------------------------------
// mem module
// ---------------------------------------------------------------------------

const MemCtx = struct {
    host: ?*eval.Host,
    local_map: std.StringHashMapUnmanaged([]const u8) = .empty,
    local_order: std.ArrayList([]const u8) = .empty,
};

fn memCall(a: std.mem.Allocator, self_v: *Value, op: []const u8, key: []const u8, value: []const u8) union(enum) { r: eval.MemResp, err: Exc } {
    const p = self_v.builtin_ctx.?;
    const mc: *MemCtx = @ptrCast(@alignCast(p));
    if (mc.host != null and mc.host.?.mem != null) {
        const resp = mc.host.?.mem.?(mc.host.?.ctx, a, op, key, value) catch return .{ .err = types.py("RuntimeError", "mem host failed") };
        return .{ .r = resp };
    }
    // Local fallback (Go memModule nil fn behavior).
    const trimmed = std.mem.trim(u8, key, " \t\r\n");
    const kbuf: []const u8 = trimmed;
    if (std.mem.eql(u8, op, "set")) {
        if (kbuf.len == 0) return .{ .err = types.py("ValueError", "Key is required") };
        mc.local_map.put(a, kbuf, value) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        return .{ .r = .{ .value = "", .found = true, .err = "" } };
    }
    if (std.mem.eql(u8, op, "get")) {
        if (kbuf.len == 0) return .{ .r = .{ .value = "", .found = false, .err = "" } };
        if (mc.local_map.get(kbuf)) |v| return .{ .r = .{ .value = v, .found = true, .err = "" } };
        return .{ .r = .{ .value = "", .found = false, .err = "" } };
    }
    if (std.mem.eql(u8, op, "has")) {
        if (kbuf.len == 0) return .{ .r = .{ .value = "", .found = false, .err = "" } };
        return .{ .r = .{ .value = "", .found = mc.local_map.contains(kbuf), .err = "" } };
    }
    if (std.mem.eql(u8, op, "delete")) {
        if (kbuf.len == 0) return .{ .r = .{ .value = "", .found = false, .err = "" } };
        const existed = mc.local_map.remove(kbuf);
        return .{ .r = .{ .value = "", .found = existed, .err = "" } };
    }
    if (std.mem.eql(u8, op, "keys")) {
        const ks = a.alloc([]const u8, mc.local_map.count()) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        var i: usize = 0;
        var it = mc.local_map.iterator();
        while (it.next()) |kv| : (i += 1) ks[i] = kv.key_ptr.*;
        const Sorter = struct {
            fn less(_: void, l: []const u8, r: []const u8) bool {
                return std.mem.order(u8, l, r) == .lt;
            }
        };
        std.mem.sort([]const u8, ks, {}, Sorter.less);
        var out: std.ArrayList(u8) = .empty;
        out.append(a, '[') catch return .{ .err = types.py("RuntimeError", "out of memory") };
        for (ks, 0..) |k, j| {
            if (j > 0) out.append(a, ',') catch return .{ .err = types.py("RuntimeError", "out of memory") };
            vmod.appendGoJsonString(a, &out, k) catch return .{ .err = types.py("RuntimeError", "out of memory") };
        }
        out.append(a, ']') catch return .{ .err = types.py("RuntimeError", "out of memory") };
        return .{ .r = .{ .value = out.toOwnedSlice(a) catch return .{ .err = types.py("RuntimeError", "out of memory") }, .found = true, .err = "" } };
    }
    if (std.mem.eql(u8, op, "clear")) {
        const n = mc.local_map.count();
        mc.local_map.clearRetainingCapacity();
        const ns = std.fmt.allocPrint(a, "{d}", .{n}) catch "";
        return .{ .r = .{ .value = ns, .found = true, .err = "" } };
    }
    return .{ .err = types.py("ValueError", "unknown mem op") };
}

fn memSetFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 2, "mem.set")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "mem.set() key must be str");
    var dump_err: []const u8 = "";
    const raw = vmod.dumpJSONChecked(a, args[1], &dump_err) catch return errv("TypeError", dump_err);
    const r = memCall(a, self_v, "set", args[0].s, raw);
    switch (r) {
        .err => |ex| return .{ .err = types.py("RuntimeError", errText(ex)) },
        .r => |resp| {
            if (resp.err.len > 0) return errv("RuntimeError", resp.err);
            return noneV(a);
        },
    }
}

fn errText(ex: Exc) []const u8 {
    return if (ex.msg.len > 0) ex.msg else ex.typ;
}

fn memGetFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "mem.get")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "mem.get() key must be str");
    var def: *Value = vmod.newVal(a) catch return errv("RuntimeError", "out of memory");
    if (args.len > 1) def = args[1];
    const r = memCall(a, self_v, "get", args[0].s, "");
    switch (r) {
        .err => |ex| return .{ .err = types.py("RuntimeError", errText(ex)) },
        .r => |resp| {
            if (resp.err.len > 0) return errv("RuntimeError", resp.err);
            if (!resp.found) return okv(def);
            const v = vmod.loadJSON(a, resp.value) catch return errv("ValueError", "Expecting value");
            return okv(v);
        },
    }
}

fn memHasFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "mem.has")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "mem.has() key must be str");
    const r = memCall(a, self_v, "has", args[0].s, "");
    switch (r) {
        .err => |ex| return .{ .err = types.py("RuntimeError", errText(ex)) },
        .r => |resp| {
            if (resp.err.len > 0) return errv("RuntimeError", resp.err);
            return okB(a, resp.found);
        },
    }
}

fn memDeleteFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "mem.delete")) |e| return e;
    if (args[0].k != .str) return errv("TypeError", "mem.delete() key must be str");
    const r = memCall(a, self_v, "delete", args[0].s, "");
    switch (r) {
        .err => |ex| return .{ .err = types.py("RuntimeError", errText(ex)) },
        .r => |resp| {
            if (resp.err.len > 0) return errv("RuntimeError", resp.err);
            return okB(a, resp.found);
        },
    }
}

fn memKeysFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const r = memCall(a, self_v, "keys", "", "");
    switch (r) {
        .err => |ex| return .{ .err = types.py("RuntimeError", errText(ex)) },
        .r => |resp| {
            if (resp.err.len > 0) return errv("RuntimeError", resp.err);
            var items: std.ArrayList(*Value) = .empty;
            if (resp.value.len > 0) {
                const parsed = std.json.parseFromSlice(std.json.Value, a, resp.value, .{}) catch return errv("ValueError", "bad keys");
                defer parsed.deinit();
                if (parsed.value == .array) {
                    for (parsed.value.array.items) |it| {
                        if (it == .string) items.append(a, vmod.strVal(a, it.string) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
                    }
                }
            }
            return okv(vmod.listVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
        },
    }
}

fn memClearFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const r = memCall(a, self_v, "clear", "", "");
    switch (r) {
        .err => |ex| return .{ .err = types.py("RuntimeError", errText(ex)) },
        .r => |resp| {
            if (resp.err.len > 0) return errv("RuntimeError", resp.err);
            const n = std.fmt.parseInt(i64, resp.value, 10) catch 0;
            return okI(a, n);
        },
    }
}

fn attrMem(a: std.mem.Allocator, self_v: *Value, name: []const u8) anyerror!ValRet {
    if (std.mem.startsWith(u8, name, "_")) {
        return errFmt(a, "AttributeError", "access to private attribute '{s}' is not allowed in execute", .{name});
    }
    const ctx = self_v.builtin_ctx;
    const mk = struct {
        fn go(al: std.mem.Allocator, nm: []const u8, f: vmod.BuiltinFn, c: ?*anyopaque) !*Value {
            const v = try al.create(Value);
            v.* = .{ .k = .builtin, .s = nm, .builtin = f, .builtin_ctx = c };
            return v;
        }
    };
    if (std.mem.eql(u8, name, "set")) return okv(try mk.go(a, "set", memSetFn, ctx));
    if (std.mem.eql(u8, name, "get")) return okv(try mk.go(a, "get", memGetFn, ctx));
    if (std.mem.eql(u8, name, "has")) return okv(try mk.go(a, "has", memHasFn, ctx));
    if (std.mem.eql(u8, name, "delete")) return okv(try mk.go(a, "delete", memDeleteFn, ctx));
    if (std.mem.eql(u8, name, "keys")) return okv(try mk.go(a, "keys", memKeysFn, ctx));
    if (std.mem.eql(u8, name, "clear")) return okv(try mk.go(a, "clear", memClearFn, ctx));
    return errFmt(a, "AttributeError", "module 'mem' has no attribute '{s}'", .{name});
}

fn memModule(a: std.mem.Allocator, host: *eval.Host) !*Value {
    const mc = try a.create(MemCtx);
    mc.* = .{ .host = host };
    const mod = try a.create(Value);
    mod.* = .{ .k = .module, .s = "mem", .attr = attrMem, .builtin_ctx = mc };
    return mod;
}

// ---------------------------------------------------------------------------
// tools module
// ---------------------------------------------------------------------------

const tool_names = [_][]const u8{
    "read_file", "write_file", "edit_file", "run_command", "manage_task",
    "list_dir", "grep_search", "find_by_name", "code_outline", "session_memory", "manage_plan",
};

fn toolsCallFn(a: std.mem.Allocator, self_v: *Value, args: []*Value, kwargs: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    const tool_name = self_v.s;
    var raw_json: std.ArrayList(u8) = .empty;
    if (args.len == 1 and kwargs.count() == 0 and args[0].k == .dict) {
        vmod.appendGoMapJSON(a, &raw_json, args[0]) catch return errv("RuntimeError", "out of memory");
    } else if (args.len == 0 and kwargs.count() > 0) {
        raw_json.append(a, '{') catch return errv("RuntimeError", "out of memory");
        var it = kwargs.iterator();
        var first = true;
        while (it.next()) |kv| {
            if (!first) raw_json.append(a, ',') catch return errv("RuntimeError", "out of memory");
            first = false;
            vmod.appendGoJsonString(a, &raw_json, kv.key_ptr.*) catch return errv("RuntimeError", "out of memory");
            raw_json.append(a, ':') catch return errv("RuntimeError", "out of memory");
            vmod.appendGoValueJSON(a, &raw_json, kv.value_ptr.*) catch return errv("RuntimeError", "out of memory");
        }
        raw_json.append(a, '}') catch return errv("RuntimeError", "out of memory");
    } else if (args.len == 0 and kwargs.count() == 0) {
        raw_json.appendSlice(a, "{}") catch return errv("RuntimeError", "out of memory");
    } else {
        return errv("TypeError", "tool arguments must be a single dict or keyword arguments (e.g. tools.read_file({\"Path\": ...}) or tools.read_file(Path=...))");
    }
    const ctx = self_v.builtin_ctx.?;
    const h: *eval.Host = @ptrCast(@alignCast(ctx));

    const CoroCtx = struct {
        h: *eval.Host,
        name: []const u8,
        raw: []const u8,
        fn run(al: std.mem.Allocator, p: *anyopaque) anyerror!vmod.ValRet {
            const self: *@This() = @ptrCast(@alignCast(p));
            const resp = self.h.call(self.h.ctx, al, self.name, self.raw) catch {
                return .{ .err = types.py("RuntimeError", "tool call failed") };
            };
            if (resp.err_msg.len > 0) return .{ .err = types.py("RuntimeError", resp.err_msg) };
            const d = vmod.newDict(al) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            d.set(al, vmod.strVal(al, "text") catch return .{ .err = types.py("RuntimeError", "out of memory") }, vmod.strVal(al, resp.text) catch return .{ .err = types.py("RuntimeError", "out of memory") }) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            d.set(al, vmod.strVal(al, "isError") catch return .{ .err = types.py("RuntimeError", "out of memory") }, vmod.boolVal(al, resp.is_error) catch return .{ .err = types.py("RuntimeError", "out of memory") }) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            return .{ .ok = vmod.dictVal(al, d) catch return .{ .err = types.py("RuntimeError", "out of memory") } };
        }
    };
    const cc = a.create(CoroCtx) catch return errv("RuntimeError", "out of memory");
    cc.* = .{ .h = h, .name = tool_name, .raw = raw_json.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory") };
    const cv = a.create(Value) catch return errv("RuntimeError", "out of memory");
    cv.* = .{ .k = .coro, .coro = CoroCtx.run, .coro_ctx = cc, .coro_safe = true };
    return okv(cv);
}

fn attrTools(a: std.mem.Allocator, self_v: *Value, name: []const u8) anyerror!ValRet {
    if (std.mem.startsWith(u8, name, "_")) {
        return errFmt(a, "AttributeError", "access to private attribute '{s}' is not allowed in execute", .{name});
    }
    var allowed = false;
    for (tool_names) |tool| {
        if (std.mem.eql(u8, tool, name)) {
            allowed = true;
            break;
        }
    }
    if (!allowed) {
        if (std.mem.indexOf(u8, name, "__")) |idx| {
            if (idx > 0 and idx + 2 < name.len) allowed = true;
        }
    }
    if (!allowed) return errFmt(a, "AttributeError", "module 'tools' has no attribute '{s}'", .{name});
    const v = a.create(Value) catch return errv("RuntimeError", "out of memory");
    v.* = .{ .k = .builtin, .s = name, .builtin = toolsCallFn, .builtin_ctx = self_v.builtin_ctx };
    return okv(v);
}

fn toolsModule(a: std.mem.Allocator, host: *eval.Host) !*Value {
    const mod = try a.create(Value);
    mod.* = .{ .k = .module, .s = "tools", .attr = attrTools, .builtin_ctx = host };
    return mod;
}

// ---------------------------------------------------------------------------
// String methods
// ---------------------------------------------------------------------------

fn strUpper(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const s = unicode.toUpperStr(a, self_v.s) catch return errv("RuntimeError", "out of memory");
    return okS(a, s);
}
fn strLower(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const s = unicode.toLowerStr(a, self_v.s) catch return errv("RuntimeError", "out of memory");
    return okS(a, s);
}
fn strStrip(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (args.len == 0) return okS(a, unicode.trimSpace(self_v.s, true, true));
    const cut = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    const out = unicode.trimCut(a, self_v.s, cut, true, true) catch return errv("RuntimeError", "out of memory");
    return okS(a, out);
}
fn strLstrip(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (args.len == 0) return okS(a, unicode.trimSpace(self_v.s, true, false));
    const cut = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    const out = unicode.trimCut(a, self_v.s, cut, true, false) catch return errv("RuntimeError", "out of memory");
    return okS(a, out);
}
fn strRstrip(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (args.len == 0) return okS(a, unicode.trimSpace(self_v.s, false, true));
    const cut = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    const out = unicode.trimCut(a, self_v.s, cut, false, true) catch return errv("RuntimeError", "out of memory");
    return okS(a, out);
}
fn strSplitlines(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    var keepends = false;
    if (args.len >= 1) {
        keepends = vmod.truth(args[0]);
    } else if (kwGet(kw, "keepends")) |k| {
        keepends = vmod.truth(k);
    }
    const s = self_v.s;
    var items: std.ArrayList(*Value) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\r' or s[i] == '\n') {
            const end = i;
            var next = i + 1;
            if (s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n') next = i + 2;
            const piece = if (keepends) s[start..next] else s[start..end];
            items.append(a, vmod.strVal(a, piece) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
            start = next;
            i = next - 1;
        }
    }
    if (start < s.len) items.append(a, vmod.strVal(a, s[start..]) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
    return okv(vmod.listVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
}
fn strSplit(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    var items: std.ArrayList(*Value) = .empty;
    if (args.len == 0 or args[0].k == .none) {
        const parts = unicode.fields(a, self_v.s) catch return errv("RuntimeError", "out of memory");
        for (parts) |p| items.append(a, vmod.strVal(a, p) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
    } else {
        const sep = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
        if (sep.len == 0) {
            // Go strings.Split(s, "") splits into UTF-8 runes.
            const rs = unicode.toRunes(a, self_v.s) catch return errv("RuntimeError", "out of memory");
            for (rs) |cp| {
                const cs = unicode.encodeRune(a, cp) catch return errv("RuntimeError", "out of memory");
                items.append(a, vmod.strVal(a, cs) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
            }
        } else {
            var it = std.mem.splitSequence(u8, self_v.s, sep);
            while (it.next()) |p| items.append(a, vmod.strVal(a, p) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
        }
    }
    return okv(vmod.listVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
}
fn strJoin(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "join")) |e| return e;
    const cr = vmod.collect(a, args[0]);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |items| {
            var parts: std.ArrayList([]const u8) = .empty;
            for (items) |item| {
                if (item.k != .str) return errv("TypeError", "sequence item not a str");
                parts.append(a, item.s) catch return errv("RuntimeError", "out of memory");
            }
            const out = std.mem.join(a, self_v.s, parts.items) catch return errv("RuntimeError", "out of memory");
            return okS(a, out);
        },
    }
}
fn strReplace(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (args.len < 2) return errv("TypeError", "replace expected at least 2 arguments");
    var n: i64 = -1;
    if (args.len > 2) {
        n = vmod.asInt(args[2]) orelse return errv("TypeError", "count must be an integer");
    }
    const old = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    const new = vmod.stringOf(a, args[1]) catch return errv("RuntimeError", "out of memory");
    if (n == 0) return okS(a, self_v.s);
    var out: std.ArrayList(u8) = .empty;
    if (old.len == 0) {
        // Go strings.Replace with an empty old string: insert new at each rune boundary.
        var count: i64 = 0;
        var pos: usize = 0;
        while (n < 0 or count < n) {
            out.appendSlice(a, new) catch return errv("RuntimeError", "out of memory");
            count += 1;
            if (pos >= self_v.s.len) break;
            var j = pos;
            const cp = unicode.nextRune(self_v.s, &j);
            unicode.appendRune(&out, a, cp) catch return errv("RuntimeError", "out of memory");
            pos = j;
        }
        out.appendSlice(a, self_v.s[pos..]) catch return errv("RuntimeError", "out of memory");
        return okS(a, out.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory"));
    }
    var pos: usize = 0;
    var count: i64 = 0;
    while (n < 0 or count < n) {
        const idx = std.mem.indexOfPos(u8, self_v.s, pos, old) orelse break;
        out.appendSlice(a, self_v.s[pos..idx]) catch return errv("RuntimeError", "out of memory");
        out.appendSlice(a, new) catch return errv("RuntimeError", "out of memory");
        pos = idx + old.len;
        count += 1;
    }
    out.appendSlice(a, self_v.s[pos..]) catch return errv("RuntimeError", "out of memory");
    return okS(a, out.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory"));
}

fn strStartswith(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "startswith")) |e| return e;
    const pre = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return okB(a, std.mem.startsWith(u8, self_v.s, pre));
}
fn strEndswith(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "endswith")) |e| return e;
    const suf = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return okB(a, std.mem.endsWith(u8, self_v.s, suf));
}
fn strFind(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "find")) |e| return e;
    const needle = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    const idx = std.mem.indexOf(u8, self_v.s, needle);
    return okI(a, if (idx) |x| @intCast(x) else -1);
}
fn strCount(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "count")) |e| return e;
    const needle = vmod.stringOf(a, args[0]) catch return errv("RuntimeError", "out of memory");
    if (needle.len == 0) return okI(a, @intCast(unicode.runeCount(self_v.s) + 1));
    var count: i64 = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, self_v.s, pos, needle)) |idx| {
        count += 1;
        pos = idx + needle.len;
    }
    return okI(a, count);
}

pub fn strMethod(a: std.mem.Allocator, v: *Value, name: []const u8) eval.Res {
    if (std.mem.eql(u8, name, "upper")) return methodRes(a, v, name, strUpper);
    if (std.mem.eql(u8, name, "lower")) return methodRes(a, v, name, strLower);
    if (std.mem.eql(u8, name, "strip")) return methodRes(a, v, name, strStrip);
    if (std.mem.eql(u8, name, "lstrip")) return methodRes(a, v, name, strLstrip);
    if (std.mem.eql(u8, name, "rstrip")) return methodRes(a, v, name, strRstrip);
    if (std.mem.eql(u8, name, "splitlines")) return methodRes(a, v, name, strSplitlines);
    if (std.mem.eql(u8, name, "split")) return methodRes(a, v, name, strSplit);
    if (std.mem.eql(u8, name, "join")) return methodRes(a, v, name, strJoin);
    if (std.mem.eql(u8, name, "replace")) return methodRes(a, v, name, strReplace);
    if (std.mem.eql(u8, name, "startswith")) return methodRes(a, v, name, strStartswith);
    if (std.mem.eql(u8, name, "endswith")) return methodRes(a, v, name, strEndswith);
    if (std.mem.eql(u8, name, "find")) return methodRes(a, v, name, strFind);
    if (std.mem.eql(u8, name, "count")) return methodRes(a, v, name, strCount);
    return evalResErr(a, "AttributeError", "'str' object has no attribute '{s}'", .{name});
}

// ---------------------------------------------------------------------------
// List methods
// ---------------------------------------------------------------------------

fn listAppend(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "append")) |e| return e;
    var nl: std.ArrayList(*Value) = .empty;
    nl.appendSlice(a, self_v.list) catch return errv("RuntimeError", "out of memory");
    nl.append(a, args[0]) catch return errv("RuntimeError", "out of memory");
    self_v.list = nl.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory");
    return noneV(a);
}
fn listExtend(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "extend")) |e| return e;
    const cr = vmod.collect(a, args[0]);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |items| {
            var nl: std.ArrayList(*Value) = .empty;
            nl.appendSlice(a, self_v.list) catch return errv("RuntimeError", "out of memory");
            nl.appendSlice(a, items) catch return errv("RuntimeError", "out of memory");
            self_v.list = nl.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory");
            return noneV(a);
        },
    }
}
fn listPop(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (self_v.list.len == 0) return errv("IndexError", "pop from empty list");
    var i: usize = self_v.list.len - 1;
    if (args.len > 0) {
        const n = vmod.asInt(args[0]) orelse return errv("TypeError", "integer argument expected");
        i = vmod.normIndex(self_v.list.len, n) orelse return errv("IndexError", "pop index out of range");
    }
    const item = self_v.list[i];
    var nl: std.ArrayList(*Value) = .empty;
    nl.appendSlice(a, self_v.list[0..i]) catch return errv("RuntimeError", "out of memory");
    nl.appendSlice(a, self_v.list[i + 1 ..]) catch return errv("RuntimeError", "out of memory");
    self_v.list = nl.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory");
    return okv(item);
}
fn listInsert(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (args.len < 2) return errv("TypeError", "insert expected 2 arguments");
    const n = vmod.asInt(args[0]) orelse return errv("TypeError", "integer argument expected");
    var i: i64 = n;
    if (i < 0) i += @intCast(self_v.list.len);
    if (i < 0) i = 0;
    if (i > @as(i64, @intCast(self_v.list.len))) i = @intCast(self_v.list.len);
    const at: usize = @intCast(i);
    var nl: std.ArrayList(*Value) = .empty;
    nl.appendSlice(a, self_v.list[0..at]) catch return errv("RuntimeError", "out of memory");
    nl.append(a, args[1]) catch return errv("RuntimeError", "out of memory");
    nl.appendSlice(a, self_v.list[at..]) catch return errv("RuntimeError", "out of memory");
    self_v.list = nl.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory");
    return noneV(a);
}
fn listSort(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    const args_arr = [_]*Value{self_v};
    const r = try bSorted(a, self_v, @constCast(&args_arr), kw);
    switch (r) {
        .ok => |sv| {
            self_v.list = sv.list;
            return noneV(a);
        },
        else => return r,
    }
}
fn listReverse(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const items = a.dupe(*Value, self_v.list) catch return errv("RuntimeError", "out of memory");
    var i: usize = 0;
    while (i < items.len) : (i += 1) self_v.list[i] = items[items.len - 1 - i];
    return noneV(a);
}
fn listCount(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "count")) |e| return e;
    var n: i64 = 0;
    for (self_v.list) |item| {
        if (vmod.equal(item, args[0])) n += 1;
    }
    return okI(a, n);
}
fn listCopy(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const items = a.dupe(*Value, self_v.list) catch return errv("RuntimeError", "out of memory");
    return okv(vmod.listVal(a, items) catch return errv("RuntimeError", "out of memory"));
}

pub fn listMethod(a: std.mem.Allocator, v: *Value, name: []const u8) eval.Res {
    if (std.mem.eql(u8, name, "append")) return methodRes(a, v, name, listAppend);
    if (std.mem.eql(u8, name, "extend")) return methodRes(a, v, name, listExtend);
    if (std.mem.eql(u8, name, "pop")) return methodRes(a, v, name, listPop);
    if (std.mem.eql(u8, name, "insert")) return methodRes(a, v, name, listInsert);
    if (std.mem.eql(u8, name, "sort")) return methodRes(a, v, name, listSort);
    if (std.mem.eql(u8, name, "reverse")) return methodRes(a, v, name, listReverse);
    if (std.mem.eql(u8, name, "count")) return methodRes(a, v, name, listCount);
    if (std.mem.eql(u8, name, "copy")) return methodRes(a, v, name, listCopy);
    return evalResErr(a, "AttributeError", "'list' object has no attribute '{s}'", .{name});
}

// ---------------------------------------------------------------------------
// Dict methods
// ---------------------------------------------------------------------------

fn dictGet(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "get")) |e| return e;
    const got = self_v.dict.?.get(a, args[0]) catch return errv("RuntimeError", "out of memory");
    if (got) |x| return okv(x);
    if (args.len > 1) return okv(args[1]);
    return noneV(a);
}
fn dictKeys(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const items = a.alloc(*Value, self_v.dict.?.pairs.items.len) catch return errv("RuntimeError", "out of memory");
    for (self_v.dict.?.pairs.items, 0..) |p, i| items[i] = p.k;
    return okv(vmod.listVal(a, items) catch return errv("RuntimeError", "out of memory"));
}
fn dictValues(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    const items = a.alloc(*Value, self_v.dict.?.pairs.items.len) catch return errv("RuntimeError", "out of memory");
    for (self_v.dict.?.pairs.items, 0..) |p, i| items[i] = p.v;
    return okv(vmod.listVal(a, items) catch return errv("RuntimeError", "out of memory"));
}
fn dictItems(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = args;
    _ = kw;
    var items: std.ArrayList(*Value) = .empty;
    for (self_v.dict.?.pairs.items) |p| {
        items.append(a, vmod.tupleVal(a, &.{ p.k, p.v }) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory");
    }
    return okv(vmod.listVal(a, items.toOwnedSlice(a) catch return errv("RuntimeError", "out of memory")) catch return errv("RuntimeError", "out of memory"));
}
fn dictUpdate(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    if (args.len > 0) {
        var empty_kw: std.StringHashMapUnmanaged(*Value) = .empty;
        const r = try bDict(a, self_v, args[0..1], &empty_kw);
        switch (r) {
            .ok => |other| {
                for (other.dict.?.pairs.items) |p| self_v.dict.?.set(a, p.k, p.v) catch return errv("RuntimeError", "out of memory");
            },
            else => return r,
        }
    }
    var it = kw.iterator();
    while (it.next()) |kv| {
        self_v.dict.?.set(a, vmod.strVal(a, kv.key_ptr.*) catch return errv("RuntimeError", "out of memory"), kv.value_ptr.*) catch return errv("RuntimeError", "out of memory");
    }
    return noneV(a);
}
fn dictPop(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "pop")) |e| return e;
    const got = self_v.dict.?.get(a, args[0]) catch return errv("RuntimeError", "out of memory");
    if (got) |x| {
        _ = self_v.dict.?.del(a, args[0]) catch return errv("RuntimeError", "out of memory");
        return okv(x);
    }
    if (args.len > 1) return okv(args[1]);
    const r = vmod.reprVal(a, args[0]) catch "";
    return errFmt(a, "KeyError", "{s}", .{r});
}
fn dictSetdefault(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "setdefault")) |e| return e;
    const got = self_v.dict.?.get(a, args[0]) catch return errv("RuntimeError", "out of memory");
    if (got) |x| return okv(x);
    var val: *Value = vmod.newVal(a) catch return errv("RuntimeError", "out of memory");
    if (args.len > 1) val = args[1];
    self_v.dict.?.set(a, args[0], val) catch return errv("RuntimeError", "out of memory");
    return okv(val);
}

pub fn dictMethod(a: std.mem.Allocator, v: *Value, name: []const u8) eval.Res {
    if (std.mem.eql(u8, name, "get")) return methodRes(a, v, name, dictGet);
    if (std.mem.eql(u8, name, "keys")) return methodRes(a, v, name, dictKeys);
    if (std.mem.eql(u8, name, "values")) return methodRes(a, v, name, dictValues);
    if (std.mem.eql(u8, name, "items")) return methodRes(a, v, name, dictItems);
    if (std.mem.eql(u8, name, "update")) return methodRes(a, v, name, dictUpdate);
    if (std.mem.eql(u8, name, "pop")) return methodRes(a, v, name, dictPop);
    if (std.mem.eql(u8, name, "setdefault")) return methodRes(a, v, name, dictSetdefault);
    return evalResErr(a, "AttributeError", "'dict' object has no attribute '{s}'", .{name});
}

// ---------------------------------------------------------------------------
// Set methods
// ---------------------------------------------------------------------------

fn setAdd(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "add")) |e| return e;
    self_v.set.?.add(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return noneV(a);
}
fn setRemove(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "remove")) |e| return e;
    const has = self_v.set.?.has(a, args[0]) catch return errv("RuntimeError", "out of memory");
    if (!has) {
        const r = vmod.reprVal(a, args[0]) catch "";
        return errFmt(a, "KeyError", "{s}", .{r});
    }
    _ = self_v.set.?.remove(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return noneV(a);
}
fn setDiscard(a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet {
    _ = kw;
    if (need(a, args, 1, "discard")) |e| return e;
    const has = self_v.set.?.has(a, args[0]) catch return errv("RuntimeError", "out of memory");
    if (!has) return noneV(a);
    _ = self_v.set.?.remove(a, args[0]) catch return errv("RuntimeError", "out of memory");
    return noneV(a);
}

pub fn patMethod(a: std.mem.Allocator, v: *Value, name: []const u8) eval.Res {
    if (std.mem.eql(u8, name, "search")) return methodRes(a, v, "search", patSearch);
    if (std.mem.eql(u8, name, "match")) return methodRes(a, v, "match", patMatch);
    if (std.mem.eql(u8, name, "fullmatch")) return methodRes(a, v, "fullmatch", patFullmatch);
    if (std.mem.eql(u8, name, "findall")) return methodRes(a, v, "findall", patFindall);
    if (std.mem.eql(u8, name, "split")) return methodRes(a, v, "split", patSplit);
    if (std.mem.eql(u8, name, "sub")) return methodRes(a, v, "sub", patSub);
    return evalResErr(a, "AttributeError", "pattern has no attribute '{s}'", .{name});
}

pub fn setMethod(a: std.mem.Allocator, v: *Value, name: []const u8) eval.Res {
    if (v.frozen and (std.mem.eql(u8, name, "add") or std.mem.eql(u8, name, "remove") or std.mem.eql(u8, name, "discard"))) {
        return evalResErr(a, "AttributeError", "'frozenset' object has no attribute '{s}'", .{name});
    }
    if (std.mem.eql(u8, name, "add")) return methodRes(a, v, name, setAdd);
    if (std.mem.eql(u8, name, "remove")) return methodRes(a, v, name, setRemove);
    if (std.mem.eql(u8, name, "discard")) return methodRes(a, v, name, setDiscard);
    return evalResErr(a, "AttributeError", "'set' object has no attribute '{s}'", .{name});
}
