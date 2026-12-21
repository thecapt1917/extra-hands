//! Python-subset values for the execute sandbox (port of py_value.go).
const std = @import("std");
const unicode = @import("unicode.zig");
const types = @import("types.zig");

pub const Kind = enum {
    none,
    bool_,
    int,
    float,
    str,
    list,
    tuple,
    dict,
    set,
    func,
    builtin,
    exc_type,
    exc,
    range,
    slice,
    iter,
    coro,
    module,
    method,
    pat,
    match,
};

pub const Exc = types.Exc;

pub const Pair = struct { k: *Value, v: *Value };

pub const DictObj = struct {
    pairs: std.ArrayList(Pair) = .empty,

    pub fn set(self: *DictObj, a: std.mem.Allocator, k: *Value, v: *Value) !void {
        const key = try dictKey(a, k);
        for (self.pairs.items) |*p| {
            const pk = try dictKey(a, p.k);
            if (std.mem.eql(u8, pk, key)) {
                p.v = v;
                return;
            }
        }
        try self.pairs.append(a, .{ .k = k, .v = v });
    }

    pub fn get(self: *DictObj, a: std.mem.Allocator, k: *Value) !?*Value {
        const key = try dictKey(a, k);
        for (self.pairs.items) |p| {
            const pk = try dictKey(a, p.k);
            if (std.mem.eql(u8, pk, key)) return p.v;
        }
        return null;
    }

    pub fn del(self: *DictObj, a: std.mem.Allocator, k: *Value) !bool {
        const key = try dictKey(a, k);
        for (self.pairs.items, 0..) |p, i| {
            const pk = try dictKey(a, p.k);
            if (std.mem.eql(u8, pk, key)) {
                _ = self.pairs.orderedRemove(i);
                return true;
            }
        }
        return false;
    }
};

pub const SetObj = struct {
    order: std.ArrayList([]const u8) = .empty,
    vals: std.StringHashMapUnmanaged(*Value) = .empty,

    pub fn add(self: *SetObj, a: std.mem.Allocator, v: *Value) !void {
        const key = try dictKey(a, v);
        if (self.vals.contains(key)) return;
        try self.vals.put(a, key, v);
        try self.order.append(a, key);
    }

    pub fn has(self: *SetObj, a: std.mem.Allocator, v: *Value) !bool {
        const key = try dictKey(a, v);
        return self.vals.contains(key);
    }

    pub fn remove(self: *SetObj, a: std.mem.Allocator, v: *Value) !bool {
        const key = try dictKey(a, v);
        if (!self.vals.contains(key)) return false;
        _ = self.vals.remove(key);
        var w: usize = 0;
        for (self.order.items) |k| {
            if (!std.mem.eql(u8, k, key)) {
                self.order.items[w] = k;
                w += 1;
            }
        }
        self.order.items.len = w;
        return true;
    }
};

pub const RangeObj = struct { start: i64, stop: i64, step: i64 };

pub const SliceObj = struct { start: ?*Value = null, stop: ?*Value = null, step: ?*Value = null };

pub const BoundParam = struct { name: []const u8, def: ?*Value = null, has_def: bool = false };

pub const UserFunc = struct {
    name: []const u8,
    params: []BoundParam = &.{},
    body: []*ast.Stmt = &.{},
    expr_body: ?*ast.Expr = null,
    env: ?*Env = null,
    async_: bool = false,
};

pub const ast = @import("ast.zig");

pub const Env = struct {
    vars: std.StringHashMapUnmanaged(*Value) = .empty,
    parent: ?*Env = null,
    exc: ?Exc = null,

    pub fn get(self: *Env, name: []const u8) ?*Value {
        var e: ?*Env = self;
        while (e) |cur| {
            if (cur.vars.get(name)) |v| return v;
            e = cur.parent;
        }
        return null;
    }

    pub fn set(self: *Env, a: std.mem.Allocator, name: []const u8, v: *Value) !void {
        try self.vars.put(a, name, v);
    }
};

pub const BuiltinFn = *const fn (a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet;
pub const MethodFn = *const fn (a: std.mem.Allocator, self_v: *Value, args: []*Value, kw: *std.StringHashMapUnmanaged(*Value)) anyerror!ValRet;
pub const AttrFn = *const fn (a: std.mem.Allocator, self_v: *Value, name: []const u8) anyerror!ValRet;
pub const IterStep = union(enum) {
    item: *Value,
    done,
    err: Exc,
};

pub const IterFn = *const fn (a: std.mem.Allocator, ctx: *anyopaque) anyerror!IterStep;
pub const CoroFn = *const fn (a: std.mem.Allocator, ctx: *anyopaque) anyerror!ValRet;

pub const Flow = enum { normal, break_, continue_, return_ };

pub const ValRet = union(enum) {
    ok: *Value,
    err: Exc,

    pub fn isErr(self: ValRet) bool {
        return self == .err;
    }
};

pub const Value = struct {
    k: Kind,
    b: bool = false,
    i: i64 = 0,
    f: f64 = 0,
    s: []const u8 = "",
    list: []*Value = &.{},
    dict: ?*DictObj = null,
    set: ?*SetObj = null,
    fn_: ?*UserFunc = null,
    builtin: ?BuiltinFn = null,
    builtin_ctx: ?*anyopaque = null,
    method: ?MethodFn = null,
    method_ctx: ?*anyopaque = null,
    rng: RangeObj = .{ .start = 0, .stop = 0, .step = 1 },
    sl: ?*SliceObj = null,
    iter: ?IterFn = null,
    iter_ctx: ?*anyopaque = null,
    coro: ?CoroFn = null,
    coro_ctx: ?*anyopaque = null,
    coro_safe: bool = false,
    attr: ?AttrFn = null,
    attr_ctx: ?*anyopaque = null,
    exc: ?Exc = null,
    groups: []const []const u8 = &.{},
    spans: []const [2]i32 = &.{},
    frozen: bool = false,
    type_tag: []const u8 = "",
};

pub const none: Value = .{ .k = .none };
pub const vtrue: Value = .{ .k = .bool_, .b = true };
pub const vfalse: Value = .{ .k = .bool_, .b = false };

pub fn newVal(a: std.mem.Allocator) !*Value {
    const p = try a.create(Value);
    p.* = .{ .k = .none };
    return p;
}

pub fn boolVal(a: std.mem.Allocator, b: bool) !*Value {
    const p = try a.create(Value);
    p.* = if (b) vtrue else vfalse;
    return p;
}

pub fn intVal(a: std.mem.Allocator, n: i64) !*Value {
    const p = try a.create(Value);
    p.* = .{ .k = .int, .i = n };
    return p;
}

pub fn floatVal(a: std.mem.Allocator, f: f64) !*Value {
    const p = try a.create(Value);
    p.* = .{ .k = .float, .f = f };
    return p;
}

pub fn strVal(a: std.mem.Allocator, s: []const u8) !*Value {
    const p = try a.create(Value);
    p.* = .{ .k = .str, .s = s };
    return p;
}

pub fn listVal(a: std.mem.Allocator, items: []const *Value) !*Value {
    const p = try a.create(Value);
    const owned: []*Value = if (items.len > 0) try a.dupe(*Value, items) else &.{};
    p.* = .{ .k = .list, .list = owned };
    return p;
}

pub fn tupleVal(a: std.mem.Allocator, items: []const *Value) !*Value {
    const p = try a.create(Value);
    const owned: []*Value = if (items.len > 0) try a.dupe(*Value, items) else &.{};
    p.* = .{ .k = .tuple, .list = owned };
    return p;
}

pub fn newDict(a: std.mem.Allocator) !*DictObj {
    const d = try a.create(DictObj);
    d.* = .{};
    return d;
}

pub fn newSet(a: std.mem.Allocator) !*SetObj {
    const s = try a.create(SetObj);
    s.* = .{};
    return s;
}

pub fn dictVal(a: std.mem.Allocator, d: *DictObj) !*Value {
    const p = try a.create(Value);
    p.* = .{ .k = .dict, .dict = d };
    return p;
}

pub fn setVal(a: std.mem.Allocator, s: *SetObj) !*Value {
    const p = try a.create(Value);
    p.* = .{ .k = .set, .set = s };
    return p;
}

pub fn mkStrBuffer(a: std.mem.Allocator, buf: *std.ArrayList(u8)) !*Value {
    return strVal(a, try buf.toOwnedSlice(a));
}

// ---------------------------------------------------------------------------
// String conversion helpers (Go-compatible)
// ---------------------------------------------------------------------------

fn appendGoExp(buf: *std.ArrayList(u8), a: std.mem.Allocator, exp: i64) !void {
    try buf.append(a, 'e');
    if (exp < 0) {
        try buf.append(a, '-');
    } else {
        try buf.append(a, '+');
    }
    const abs: u64 = @intCast(if (exp < 0) -exp else exp);
    if (abs < 10) try buf.append(a, '0');
    try buf.print(a, "{d}", .{abs});
}

/// Formats a finite float using Go's strconv.FormatFloat(f, 'g', -1, 64) rules.
/// `force_suffix` appends ".0" when the result contains no '.', 'e' or 'E'.
fn appendGoG(buf: *std.ArrayList(u8), a: std.mem.Allocator, f: f64, force_suffix: bool) !void {
    if (std.math.isNan(f)) {
        try buf.appendSlice(a, "nan");
        return;
    }
    if (std.math.isPositiveInf(f)) {
        try buf.appendSlice(a, "inf");
        return;
    }
    if (std.math.isNegativeInf(f)) {
        try buf.appendSlice(a, "-inf");
        return;
    }
    var tmp: [512]u8 = undefined;
    const sci = try std.fmt.bufPrint(&tmp, "{e}", .{f}); // shortest: d.dddde±N
    var body = sci;
    if (body.len > 0 and body[0] == '-') {
        try buf.append(a, '-');
        body = body[1..];
    }
    const epos = std.mem.indexOfScalar(u8, body, 'e') orelse unreachable;
    const mant = body[0..epos];
    const exp: i64 = std.fmt.parseInt(i64, body[epos + 1 ..], 10) catch 0;
    // collect shortest significant digits (drop the decimal point)
    var digits: [64]u8 = undefined;
    var dlen: usize = 0;
    for (mant) |c| {
        if (c == '.') continue;
        digits[dlen] = c;
        dlen += 1;
    }
    while (dlen > 1 and digits[dlen - 1] == '0') dlen -= 1;
    const starts = if (exp < -4 or exp >= 6) true else false;
    if (starts) {
        try buf.append(a, digits[0]);
        if (dlen > 1) {
            try buf.append(a, '.');
            try buf.appendSlice(a, digits[1..dlen]);
        }
        try appendGoExp(buf, a, exp);
        return;
    }
    // Fixed-point layout.
    if (exp >= 0) {
        const int_len: usize = @intCast(exp + 1);
        var written: usize = 0;
        while (written < int_len) : (written += 1) {
            if (written < dlen) {
                try buf.append(a, digits[written]);
            } else {
                try buf.append(a, '0');
            }
        }
        if (dlen > int_len) {
            try buf.append(a, '.');
            try buf.appendSlice(a, digits[int_len..dlen]);
        } else if (force_suffix) {
            try buf.appendSlice(a, ".0");
        }
        return;
    }
    try buf.appendSlice(a, "0.");
    var z: i64 = -exp - 1;
    while (z > 0) : (z -= 1) try buf.append(a, '0');
    try buf.appendSlice(a, digits[0..dlen]);
}

fn appendFixed(buf: *std.ArrayList(u8), a: std.mem.Allocator, f: f64) !void {
    try appendGoG(buf, a, f, true);
}

pub fn formatFloat(a: std.mem.Allocator, f: f64) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try appendFixed(&buf, a, f);
    return buf.toOwnedSlice(a);
}

pub fn appendFormatFloat(buf: *std.ArrayList(u8), a: std.mem.Allocator, f: f64) !void {
    try appendGoG(buf, a, f, true);
}

pub fn formatFloatBytes(a: std.mem.Allocator, f: f64) ![]u8 {
    if (std.math.isNan(f)) return a.dupe(u8, "NaN");
    if (std.math.isInf(f)) return a.dupe(u8, if (f > 0) "+Inf" else "-Inf");
    var buf: std.ArrayList(u8) = .empty;
    try appendGoG(&buf, a, f, false);
    return buf.toOwnedSlice(a);
}

pub fn formatFloatBytesNoSuffix(a: std.mem.Allocator, f: f64) ![]u8 {
    return formatFloatBytes(a, f);
}

// ---------------------------------------------------------------------------
// dictKey / truth / String / Repr
// ---------------------------------------------------------------------------

pub fn truth(v: ?*Value) bool {
    const val = v orelse return false;
    return switch (val.k) {
        .none => false,
        .bool_ => val.b,
        .int => val.i != 0,
        .float => val.f != 0 and !std.math.isNan(val.f),
        .str => val.s.len > 0,
        .list, .tuple => val.list.len > 0,
        .dict => if (val.dict) |d| d.pairs.items.len > 0 else false,
        .set => if (val.set) |s| s.order.items.len > 0 else false,
        else => true,
    };
}

pub fn dictKey(a: std.mem.Allocator, k: *Value) ![]u8 {
    switch (k.k) {
        .bool_ => return a.dupe(u8, if (k.b) "i:1" else "i:0"),
        .int => return std.fmt.allocPrint(a, "i:{d}", .{k.i}),
        .float => {
            const inf = std.math.isInf(k.f);
            const nan = std.math.isNan(k.f);
            const trunc = @trunc(k.f) == k.f;
            if (!inf and !nan and trunc and k.f < 9e18 and k.f > -9e18) {
                const iv: i64 = @intFromFloat(k.f);
                return std.fmt.allocPrint(a, "i:{d}", .{iv});
            }
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(a, "f:");
            // Go FormatFloat 'g' -1 (no .0 suffix)
            const body = try formatFloatBytes(a, k.f);
            try buf.appendSlice(a, body);
            return buf.toOwnedSlice(a);
        },
        .str => return std.fmt.allocPrint(a, "s:{s}", .{k.s}),
        .none => return a.dupe(u8, "n"),
        .tuple => {
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(a, "t:");
            for (k.list) |el| {
                const ek = try dictKey(a, el);
                try buf.appendSlice(a, ek);
                try buf.append(a, ',');
            }
            return buf.toOwnedSlice(a);
        },
        else => {
            const r = try reprVal(a, k);
            return std.fmt.allocPrint(a, "r:{s}", .{r});
        },
    }
}

pub fn appendRepr(buf: *std.ArrayList(u8), a: std.mem.Allocator, v: ?*Value) anyerror!void {
    const val = v orelse {
        try buf.appendSlice(a, "None");
        return;
    };
    switch (val.k) {
        .none => try buf.appendSlice(a, "None"),
        .bool_ => try buf.appendSlice(a, if (val.b) "True" else "False"),
        .int => try buf.print(a, "{d}", .{val.i}),
        .float => try appendFormatFloat(buf, a, val.f),
        .str => try appendQuotePy(buf, a, val.s),
        .list => try appendSeqRepr(buf, a, "[", "]", val.list, false),
        .tuple => try appendSeqRepr(buf, a, "(", ")", val.list, true),
        .dict => {
            if (val.dict == null or val.dict.?.pairs.items.len == 0) {
                try buf.appendSlice(a, "{}");
                return;
            }
            try buf.append(a, '{');
            for (val.dict.?.pairs.items, 0..) |p, i| {
                if (i > 0) try buf.appendSlice(a, ", ");
                try appendRepr(buf, a, p.k);
                try buf.appendSlice(a, ": ");
                try appendRepr(buf, a, p.v);
            }
            try buf.append(a, '}');
        },
        .set => {
            if (val.set == null or val.set.?.order.items.len == 0) {
                try buf.appendSlice(a, if (val.frozen) "frozenset()" else "set()");
                return;
            }
            var body: std.ArrayList(u8) = .empty;
            try body.append(a, '{');
            for (val.set.?.order.items, 0..) |key, i| {
                if (i > 0) try body.appendSlice(a, ", ");
                if (val.set.?.vals.get(key)) |item| {
                    try appendRepr(&body, a, item);
                }
            }
            try body.append(a, '}');
            if (val.frozen) {
                try buf.appendSlice(a, "frozenset(");
                try buf.appendSlice(a, body.items);
                try buf.append(a, ')');
            } else {
                try buf.appendSlice(a, body.items);
            }
        },
        .range => {
            if (val.rng.step == 1) {
                try buf.print(a, "range({d}, {d})", .{ val.rng.start, val.rng.stop });
            } else {
                try buf.print(a, "range({d}, {d}, {d})", .{ val.rng.start, val.rng.stop, val.rng.step });
            }
        },
        .func => {
            var name = val.s;
            if (val.fn_) |f| {
                if (f.name.len > 0) name = f.name;
            }
            try buf.appendSlice(a, "<function ");
            try buf.appendSlice(a, name);
            try buf.append(a, '>');
        },
        .builtin, .method => {
            if (val.s.len > 0) {
                try buf.appendSlice(a, "<built-in function ");
                try buf.appendSlice(a, val.s);
                try buf.append(a, '>');
            } else {
                try buf.appendSlice(a, "<built-in function>");
            }
        },
        .exc_type => {
            try buf.appendSlice(a, "<class '");
            try buf.appendSlice(a, val.s);
            try buf.appendSlice(a, "'>");
        },
        .exc => {
            if (val.exc) |e| {
                try buf.appendSlice(a, e.typ);
                try buf.append(a, '(');
                try appendQuotePy(buf, a, e.msg);
                try buf.append(a, ')');
            } else {
                try buf.appendSlice(a, "Exception()");
            }
        },
        .module => {
            try buf.appendSlice(a, "<module '");
            try buf.appendSlice(a, val.s);
            try buf.appendSlice(a, "'>");
        },
        .coro => try buf.appendSlice(a, "<coroutine>"),
        .iter => try buf.appendSlice(a, "<iterator>"),
        .match => try buf.appendSlice(a, "<re.Match object>"),
        .pat => {
            try buf.appendSlice(a, "re.compile(");
            try appendQuotePy(buf, a, val.s);
            try buf.append(a, ')');
        },
        else => try buf.appendSlice(a, "<object>"),
    }
}

pub fn reprVal(a: std.mem.Allocator, v: ?*Value) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try appendRepr(&buf, a, v);
    return buf.toOwnedSlice(a);
}

fn appendSeqRepr(buf: *std.ArrayList(u8), a: std.mem.Allocator, open: []const u8, close: []const u8, items: []*Value, tuple: bool) !void {
    if (items.len == 0) {
        if (tuple) {
            try buf.appendSlice(a, "()");
        } else {
            try buf.appendSlice(a, open);
            try buf.appendSlice(a, close);
        }
        return;
    }
    if (tuple and items.len == 1) {
        try buf.appendSlice(a, "(");
        try appendRepr(buf, a, items[0]);
        try buf.appendSlice(a, ",)");
        return;
    }
    try buf.appendSlice(a, open);
    for (items, 0..) |item, i| {
        if (i > 0) try buf.appendSlice(a, ", ");
        try appendRepr(buf, a, item);
    }
    try buf.appendSlice(a, close);
}

pub fn stringOf(a: std.mem.Allocator, v: ?*Value) ![]u8 {
    const val = v orelse return a.dupe(u8, "None");
    if (val.k == .none) return a.dupe(u8, "None");
    switch (val.k) {
        .bool_ => return a.dupe(u8, if (val.b) "True" else "False"),
        .int => return std.fmt.allocPrint(a, "{d}", .{val.i}),
        .float => return formatFloat(a, val.f),
        .str => return a.dupe(u8, val.s),
        .exc => {
            if (val.exc) |e| {
                if (e.msg.len == 0) return a.dupe(u8, "");
                return a.dupe(u8, e.msg);
            }
            return a.dupe(u8, "");
        },
        else => return reprVal(a, val),
    }
}

/// Go FormatFloat(f, 'g', -1, 64) without the ".0" suffix forced for floats.
pub fn appendQuotePy(buf: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    var quote: u8 = '\'';
    if (std.mem.indexOfScalar(u8, s, '\'') != null and std.mem.indexOfScalar(u8, s, '"') == null) {
        quote = '"';
    }
    try buf.append(a, quote);
    var i: usize = 0;
    while (i < s.len) {
        const cp = unicode.nextRune(s, &i);
        switch (cp) {
            '\\' => try buf.appendSlice(a, "\\\\"),
            '\n' => try buf.appendSlice(a, "\\n"),
            '\r' => try buf.appendSlice(a, "\\r"),
            '\t' => try buf.appendSlice(a, "\\t"),
            else => {
                if (cp == quote) {
                    try buf.append(a, '\\');
                    try buf.append(a, quote);
                } else if (cp < 32 or cp == 0x7f) {
                    try buf.print(a, "\\x{x:0>2}", .{@as(u32, @intCast(cp))});
                } else {
                    try unicode.appendRune(buf, a, cp);
                }
            },
        }
    }
    try buf.append(a, quote);
}

pub fn typeName(v: ?*Value) []const u8 {
    const val = v orelse return "NoneType";
    return switch (val.k) {
        .none => "NoneType",
        .bool_ => "bool",
        .int => "int",
        .float => "float",
        .str => "str",
        .list => "list",
        .tuple => "tuple",
        .dict => "dict",
        .set => if (val.frozen) "frozenset" else "set",
        .func => "function",
        .range => "range",
        .exc => if (val.exc) |e| e.typ else "Exception",
        .module => "module",
        else => "object",
    };
}

pub fn isNum(v: ?*Value) bool {
    const val = v orelse return false;
    return val.k == .int or val.k == .float or val.k == .bool_;
}

pub fn num(v: *Value) f64 {
    return switch (v.k) {
        .bool_ => if (v.b) 1 else 0,
        .int => @floatFromInt(v.i),
        .float => v.f,
        else => 0,
    };
}

pub fn asInt(v: *Value) ?i64 {
    return switch (v.k) {
        .bool_ => if (v.b) 1 else 0,
        .int => v.i,
        .float => if (std.math.isNan(v.f) or std.math.isInf(v.f)) null else @intFromFloat(v.f),
        else => null,
    };
}

pub fn equal(a: *Value, b: *Value) bool {
    if (a == b) return true;
    if (isNum(a) and isNum(b)) {
        return num(a) == num(b);
    }
    if (a.k != b.k) return false;
    return switch (a.k) {
        .none => true,
        .str => std.mem.eql(u8, a.s, b.s),
        .list, .tuple => blk: {
            if (a.list.len != b.list.len) break :blk false;
            for (a.list, b.list) |x, y| {
                if (!equal(x, y)) break :blk false;
            }
            break :blk true;
        },
        .dict => blk: {
            const ad = a.dict orelse break :blk false;
            const bd = b.dict orelse break :blk false;
            if (ad.pairs.items.len != bd.pairs.items.len) break :blk false;
            var tmp: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer tmp.deinit();
            const ta = tmp.allocator();
            for (ad.pairs.items) |p| {
                const got = (bd.get(ta, p.k) catch break :blk false) orelse break :blk false;
                if (!equal(got, p.v)) break :blk false;
            }
            break :blk true;
        },
        .set => blk: {
            const as = a.set orelse break :blk false;
            const bs = b.set orelse break :blk false;
            if (as.order.items.len != bs.order.items.len) break :blk false;
            var tmp: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer tmp.deinit();
            const ta = tmp.allocator();
            for (as.order.items) |key| {
                const item = as.vals.get(key) orelse break :blk false;
                if (!(bs.has(ta, item) catch break :blk false)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

pub const CompareRes = union(enum) {
    ord: i8,
    err: Exc,
};

pub fn compare(a: *Value, b: *Value) CompareRes {
    if (isNum(a) and isNum(b)) {
        const af = num(a);
        const bf = num(b);
        if (af < bf) return .{ .ord = -1 };
        if (af > bf) return .{ .ord = 1 };
        return .{ .ord = 0 };
    }
    if (a.k == .str and b.k == .str) {
        const o = std.mem.order(u8, a.s, b.s);
        return .{ .ord = switch (o) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        } };
    }
    if ((a.k == .list or a.k == .tuple) and a.k == b.k) {
        const n = @min(a.list.len, b.list.len);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const c = compare(a.list[i], b.list[i]);
            switch (c) {
                .err => return c,
                .ord => |o| if (o != 0) return .{ .ord = o },
            }
        }
        if (a.list.len < b.list.len) return .{ .ord = -1 };
        if (a.list.len > b.list.len) return .{ .ord = 1 };
        return .{ .ord = 0 };
    }
    const msg = std.fmt.allocPrint(std.heap.page_allocator, "comparison not supported between '{s}' and '{s}'", .{ typeName(a), typeName(b) }) catch "comparison not supported";
    return .{ .err = types.py("TypeError", msg) };
}

// ---------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------

pub fn dumpJSON(a: std.mem.Allocator, v: ?*Value) anyerror![]u8 {
    var err_msg: []const u8 = "";
    return dumpJSONChecked(a, v, &err_msg);
}

/// Mirrors Go's writeJSON error messages. On error, `err_out` holds the message.
pub fn dumpJSONChecked(a: std.mem.Allocator, v: ?*Value, err_out: *[]const u8) anyerror![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    writeJSONChecked(a, &buf, v, err_out) catch |err| return err;
    return buf.toOwnedSlice(a);
}

pub fn writeJSONChecked(a: std.mem.Allocator, b: *std.ArrayList(u8), v: ?*Value, err_out: *[]const u8) anyerror!void {
    const val = v orelse {
        try b.appendSlice(a, "null");
        return;
    };
    switch (val.k) {
        .none => try b.appendSlice(a, "null"),
        .bool_ => try b.appendSlice(a, if (val.b) "true" else "false"),
        .int => try b.print(a, "{d}", .{val.i}),
        .float => {
            if (std.math.isNan(val.f) or std.math.isInf(val.f)) {
                err_out.* = "Out of range float values are not JSON compliant";
                return error.PyExc;
            }
            try appendFormatFloat(b, a, val.f);
        },
        .str => try appendJsonQuote(b, a, val.s),
        .list, .tuple => {
            try b.append(a, '[');
            for (val.list, 0..) |item, i| {
                if (i > 0) try b.appendSlice(a, ", ");
                try writeJSONChecked(a, b, item, err_out);
            }
            try b.append(a, ']');
        },
        .dict => {
            try b.append(a, '{');
            for (val.dict.?.pairs.items, 0..) |p, i| {
                if (p.k.k != .str) {
                    err_out.* = try std.fmt.allocPrint(a, "keys must be str, not {s}", .{typeName(p.k)});
                    return error.PyExc;
                }
                if (i > 0) try b.appendSlice(a, ", ");
                try appendJsonQuote(b, a, p.k.s);
                try b.appendSlice(a, ": ");
                try writeJSONChecked(a, b, p.v, err_out);
            }
            try b.append(a, '}');
        },
        else => {
            err_out.* = try std.fmt.allocPrint(a, "{s} is not JSON serializable", .{typeName(val)});
            return error.PyExc;
        },
    }
}

pub fn appendJsonQuote(buf: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    try buf.append(a, '"');
    var i: usize = 0;
    while (i < s.len) {
        const cp = unicode.nextRune(s, &i);
        switch (cp) {
            '"' => try buf.appendSlice(a, "\\\""),
            '\\' => try buf.appendSlice(a, "\\\\"),
            0x08 => try buf.appendSlice(a, "\\b"),
            0x0c => try buf.appendSlice(a, "\\f"),
            '\n' => try buf.appendSlice(a, "\\n"),
            '\r' => try buf.appendSlice(a, "\\r"),
            '\t' => try buf.appendSlice(a, "\\t"),
            else => {
                if (cp < 0x20 or cp > 0x7e) {
                    // Go/Python json.dumps style \uXXXX (UTF-16 for astral chars)
                    if (cp > 0xFFFF) {
                        const v = cp - 0x10000;
                        const hi: u32 = 0xD800 + (v >> 10);
                        const lo: u32 = 0xDC00 + (v & 0x3FF);
                        try buf.print(a, "\\u{x:0>4}\\u{x:0>4}", .{ hi, lo });
                    } else {
                        try buf.print(a, "\\u{x:0>4}", .{@as(u32, @intCast(cp))});
                    }
                } else {
                    try buf.append(a, @intCast(cp));
                }
            },
        }
    }
    try buf.append(a, '"');
}

fn writeJSON(a: std.mem.Allocator, b: *std.ArrayList(u8), v: ?*Value) anyerror!void {
    const val = v orelse {
        try b.appendSlice(a, "null");
        return;
    };
    switch (val.k) {
        .none => try b.appendSlice(a, "null"),
        .bool_ => try b.appendSlice(a, if (val.b) "true" else "false"),
        .int => try b.print(a, "{d}", .{val.i}),
        .float => {
            if (std.math.isNan(val.f) or std.math.isInf(val.f)) {
                return error.PyExc;
            }
            try appendFormatFloat(b, a, val.f);
        },
        .str => try appendJsonQuote(b, a, val.s),
        .list, .tuple => {
            try b.append(a, '[');
            for (val.list, 0..) |item, i| {
                if (i > 0) try b.appendSlice(a, ", ");
                try writeJSON(a, b, item);
            }
            try b.append(a, ']');
        },
        .dict => {
            try b.append(a, '{');
            for (val.dict.?.pairs.items, 0..) |p, i| {
                if (p.k.k != .str) return error.PyExc;
                if (i > 0) try b.appendSlice(a, ", ");
                try appendJsonQuote(b, a, p.k.s);
                try b.appendSlice(a, ": ");
                try writeJSON(a, b, p.v);
            }
            try b.append(a, '}');
        },
        else => return error.PyExc,
    }
}

pub const JsonParseError = error{InvalidJson};

fn skipWs(s: []const u8, i: *usize) void {
    while (i.* < s.len and (s[i.*] == ' ' or s[i.*] == '\t' or s[i.*] == '\n' or s[i.*] == '\r')) i.* += 1;
}

fn parseJsonValue(a: std.mem.Allocator, s: []const u8, i: *usize) anyerror!*Value {
    skipWs(s, i);
    if (i.* >= s.len) return error.InvalidJson;
    const c = s[i.*];
    if (c == '{') {
        i.* += 1;
        const d = try newDict(a);
        skipWs(s, i);
        if (i.* < s.len and s[i.*] == '}') {
            i.* += 1;
            return dictVal(a, d);
        }
        while (true) {
            skipWs(s, i);
            if (i.* >= s.len or s[i.*] != '"') return error.InvalidJson;
            const key = try parseJsonString(a, s, i);
            skipWs(s, i);
            if (i.* >= s.len or s[i.*] != ':') return error.InvalidJson;
            i.* += 1;
            const val = try parseJsonValue(a, s, i);
            try d.set(a, try strVal(a, key), val);
            skipWs(s, i);
            if (i.* >= s.len) return error.InvalidJson;
            if (s[i.*] == ',') {
                i.* += 1;
                continue;
            }
            if (s[i.*] == '}') {
                i.* += 1;
                break;
            }
            return error.InvalidJson;
        }
        return dictVal(a, d);
    }
    if (c == '[') {
        i.* += 1;
        var items: std.ArrayList(*Value) = .empty;
        skipWs(s, i);
        if (i.* < s.len and s[i.*] == ']') {
            i.* += 1;
            return listVal(a, try items.toOwnedSlice(a));
        }
        while (true) {
            const item = try parseJsonValue(a, s, i);
            try items.append(a, item);
            skipWs(s, i);
            if (i.* >= s.len) return error.InvalidJson;
            if (s[i.*] == ',') {
                i.* += 1;
                continue;
            }
            if (s[i.*] == ']') {
                i.* += 1;
                break;
            }
            return error.InvalidJson;
        }
        return listVal(a, try items.toOwnedSlice(a));
    }
    if (c == '"') {
        return strVal(a, try parseJsonString(a, s, i));
    }
    if (std.mem.startsWith(u8, s[i.*..], "true")) {
        i.* += 4;
        return boolVal(a, true);
    }
    if (std.mem.startsWith(u8, s[i.*..], "false")) {
        i.* += 5;
        return boolVal(a, false);
    }
    if (std.mem.startsWith(u8, s[i.*..], "null")) {
        i.* += 4;
        const nv = try a.create(Value);
        nv.* = .{ .k = .none };
        return nv;
    }
    // number
    const start = i.*;
    if (i.* < s.len and (s[i.*] == '-' or s[i.*] == '+')) i.* += 1;
    var is_float = false;
    while (i.* < s.len) : (i.* += 1) {
        const ch = s[i.*];
        if (ch >= '0' and ch <= '9') continue;
        if (ch == '.' or ch == 'e' or ch == 'E' or ch == '+' or ch == '-') {
            is_float = true;
            continue;
        }
        break;
    }
    const tok = s[start..i.*];
    if (tok.len == 0) return error.InvalidJson;
    if (!is_float) {
        if (std.fmt.parseInt(i64, tok, 10)) |n| {
            return intVal(a, n);
        } else |_| {}
    }
    const f = std.fmt.parseFloat(f64, tok) catch return error.InvalidJson;
    return floatVal(a, f);
}

fn parseJsonString(a: std.mem.Allocator, s: []const u8, i: *usize) ![]const u8 {
    i.* += 1; // opening quote
    var buf: std.ArrayList(u8) = .empty;
    while (i.* < s.len) {
        const ch = s[i.*];
        if (ch == '"') {
            i.* += 1;
            return buf.toOwnedSlice(a);
        }
        if (ch == '\\') {
            i.* += 1;
            if (i.* >= s.len) return error.InvalidJson;
            const e = s[i.*];
            i.* += 1;
            switch (e) {
                '"' => try buf.append(a, '"'),
                '\\' => try buf.append(a, '\\'),
                '/' => try buf.append(a, '/'),
                'b' => try buf.append(a, 0x08),
                'f' => try buf.append(a, 0x0c),
                'n' => try buf.append(a, '\n'),
                'r' => try buf.append(a, '\r'),
                't' => try buf.append(a, '\t'),
                'u' => {
                    if (i.* + 4 > s.len) return error.InvalidJson;
                    const code = std.fmt.parseInt(u32, s[i.* .. i.* + 4], 16) catch return error.InvalidJson;
                    i.* += 4;
                    var cp: u21 = @intCast(code);
                    if (code >= 0xD800 and code <= 0xDBFF and i.* + 6 <= s.len and s[i.*] == '\\' and s[i.* + 1] == 'u') {
                        const low = std.fmt.parseInt(u32, s[i.* + 2 .. i.* + 6], 16) catch 0;
                        if (low >= 0xDC00 and low <= 0xDFFF) {
                            i.* += 6;
                            cp = @intCast(0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00));
                        }
                    }
                    try unicode.appendRune(&buf, a, cp);
                },
                else => try buf.append(a, e),
            }
            continue;
        }
        try buf.append(a, ch);
        i.* += 1;
    }
    return error.InvalidJson;
}

pub fn loadJSON(a: std.mem.Allocator, s: []const u8) anyerror!*Value {
    var i: usize = 0;
    const v = parseJsonValue(a, s, &i) catch return error.InvalidJson;
    skipWs(s, &i);
    if (i != s.len) return error.InvalidJson;
    return v;
}

/// Mirrors fromGo: converts a std.json.Value into a Python value.
pub fn fromJson(a: std.mem.Allocator, jv: std.json.Value) anyerror!*Value {
    switch (jv) {
        .null => {
            const nv = try a.create(Value);
            nv.* = .{ .k = .none };
            return nv;
        },
        .bool => |b| return boolVal(a, b),
        .integer => |n| return intVal(a, n),
        .float => |f| {
            if (!std.math.isInf(f) and @trunc(f) == f and f < 9223372036854775808.0 and f >= -9223372036854775808.0) {
                return intVal(a, @intFromFloat(f));
            }
            return floatVal(a, f);
        },
        .number_string => |ns| {
            if (std.fmt.parseInt(i64, ns, 10)) |n| return intVal(a, n) else |_| {}
            const f = std.fmt.parseFloat(f64, ns) catch 0;
            return floatVal(a, f);
        },
        .string => |s| return strVal(a, s),
        .array => |arr| {
            var items: std.ArrayList(*Value) = .empty;
            for (arr.items) |item| {
                try items.append(a, try fromJson(a, item));
            }
            return listVal(a, try items.toOwnedSlice(a));
        },
        .object => |obj| {
            const d = try newDict(a);
            var it = obj.iterator();
            while (it.next()) |kv| {
                try d.set(a, try strVal(a, kv.key_ptr.*), try fromJson(a, kv.value_ptr.*));
            }
            return dictVal(a, d);
        },
    }
}

/// Mirrors goValue/goMap JSON conversion used when calling host tools.
pub fn appendGoValueJSON(a: std.mem.Allocator, out: *std.ArrayList(u8), v: ?*Value) anyerror!void {
    const val = v orelse {
        try out.appendSlice(a, "null");
        return;
    };
    switch (val.k) {
        .none => try out.appendSlice(a, "null"),
        .bool_ => try out.appendSlice(a, if (val.b) "true" else "false"),
        .int => try out.print(a, "{d}", .{val.i}),
        .float => {
            // Go json.Marshal of float64 uses 'g' with shortest representation.
            const raw = try formatFloatBytes(a, val.f);
            defer a.free(raw);
            // Convert Go's +Inf style won't occur (JSON marshal errors).
            try out.appendSlice(a, raw);
        },
        .str => try appendJsonQuote(out, a, val.s),
        .list, .tuple => {
            try out.append(a, '[');
            for (val.list, 0..) |item, i| {
                if (i > 0) try out.append(a, ',');
                try appendGoValueJSON(a, out, item);
            }
            try out.append(a, ']');
        },
        .dict => {
            try out.append(a, '{');
            var first = true;
            for (val.dict.?.pairs.items) |p| {
                const key = if (p.k.k == .str) p.k.s else try stringOf(a, p.k);
                if (!first) try out.append(a, ',');
                first = false;
                try appendJsonQuote(out, a, key);
                try out.append(a, ':');
                try appendGoValueJSON(a, out, p.v);
            }
            try out.append(a, '}');
        },
        else => {
            const s = try stringOf(a, val);
            try appendJsonQuote(out, a, s);
        },
    }
}

/// JSON-escapes strings the way Go's encoding/json does (HTML-safe < > &).
pub fn appendGoJsonString(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(a, '"');
    var i: usize = 0;
    while (i < s.len) {
        const cp = unicode.nextRune(s, &i);
        switch (cp) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            '<' => try out.appendSlice(a, "\\u003c"),
            '>' => try out.appendSlice(a, "\\u003e"),
            '&' => try out.appendSlice(a, "\\u0026"),
            0x08 => try out.appendSlice(a, "\\b"),
            0x0c => try out.appendSlice(a, "\\f"),
            else => {
                if (cp < 0x20 or cp == 0x2028 or cp == 0x2029) {
                    try out.print(a, "\\u{x:0>4}", .{@as(u32, @intCast(cp))});
                } else {
                    try unicode.appendRune(out, a, cp);
                }
            },
        }
    }
    try out.append(a, '"');
}

/// Mirrors goMap() used for tools.<name>(dict): dict keys become strings.
pub fn appendGoMapJSON(a: std.mem.Allocator, out: *std.ArrayList(u8), v: *Value) anyerror!void {
    if (v.k != .dict or v.dict == null) {
        try out.appendSlice(a, "{}");
        return;
    }
    try out.append(a, '{');
    var first = true;
    for (v.dict.?.pairs.items) |p| {
        const key = if (p.k.k == .str) p.k.s else try stringOf(a, p.k);
        if (!first) try out.append(a, ',');
        first = false;
        try appendGoJsonString(a, out, key);
        try out.append(a, ':');
        try appendGoValueJSON(a, out, p.v);
    }
    try out.append(a, '}');
}

/// Mirrors fromGo map iteration order (Go map iteration is random, but tests only
/// rely on content; insertion order is used here for determinism).
pub fn parseJsonValuePublic(a: std.mem.Allocator, s: []const u8) anyerror!*Value {
    return loadJSON(a, s);
}

test "json roundtrip" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ta = arena.allocator();
    const v = try loadJSON(ta, "{\"ok\": true, \"n\": [1, 2.5, \"x\"]}");
    const r = try reprVal(ta, v);
    try std.testing.expectEqualStrings("{'ok': True, 'n': [1, 2.5, 'x']}", r);
    const dumped = try dumpJSON(ta, v);
    try std.testing.expectEqualStrings("{\"ok\": true, \"n\": [1, 2.5, \"x\"]}", dumped);
}

test "formatFloat matches Go g" {
    const a = std.testing.allocator;
    const cases = [_]struct { v: f64, s: []const u8 }{
        .{ .v = 1.2, .s = "1.2" },
        .{ .v = 42.0, .s = "42.0" },
        .{ .v = 0.5, .s = "0.5" },
        .{ .v = 1e21, .s = "1e+21" },
        .{ .v = 1e-7, .s = "1e-07" },
        .{ .v = 123456789.0, .s = "1.23456789e+08" },
        .{ .v = -0.0, .s = "-0.0" },
        .{ .v = 2.5, .s = "2.5" },
        .{ .v = 1.0 / 3.0, .s = "0.3333333333333333" },
        .{ .v = 100000.0, .s = "100000.0" },
        .{ .v = 1000000.0, .s = "1e+06" },
        .{ .v = 1234567.0, .s = "1.234567e+06" },
        .{ .v = 0.0001, .s = "0.0001" },
        .{ .v = 0.00001, .s = "1e-05" },
        .{ .v = 1e20, .s = "1e+20" },
    };
    for (cases) |c| {
        const got = try formatFloat(a, c.v);
        defer a.free(got);
        try std.testing.expectEqualStrings(c.s, got);
    }
}

test "repr basics" {
    const a = std.testing.allocator;
    const s = try strVal(a, "it's");
    defer a.destroy(s);
    const r = try reprVal(a, s);
    defer a.free(r);
    try std.testing.expectEqualStrings("\"it's\"", r);
}

// ---------------------------------------------------------------------------
// Iteration helpers (port of iterate/collect)
// ---------------------------------------------------------------------------

pub const Iterator = struct {
    ctx: *anyopaque,
    func: IterFn,
    a: std.mem.Allocator,
    // Optional: string rune iteration uses dedicated ctx kinds instead of closures.
    kind: enum { custom, list, str, dict, set, range, iter } = .custom,
    pos: usize = 0,
    runes: []const u21 = &.{},

    pub fn next(self: *Iterator) IterStep {
        return self.func(self.a, self.ctx) catch .{ .err = types.py("RuntimeError", "iteration failed") };
    }
};

pub fn iterate(a: std.mem.Allocator, v: ?*Value) union(enum) { it: Iterator, err: Exc } {
    const val = v orelse return .{ .err = types.py("TypeError", "object is not iterable") };
    switch (val.k) {
        .list, .tuple => {
            const ctx = a.create(ListIterCtx) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            ctx.* = .{ .items = val.list, .i = 0 };
            return .{ .it = .{ .ctx = ctx, .func = ListIterCtx.next, .a = a, .kind = .list } };
        },
        .str => {
            const rs = unicode.toRunes(a, val.s) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            const ctx = a.create(StrIterCtx) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            ctx.* = .{ .runes = rs, .i = 0 };
            return .{ .it = .{ .ctx = ctx, .func = StrIterCtx.next, .a = a, .kind = .str } };
        },
        .dict => {
            const ctx = a.create(DictIterCtx) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            ctx.* = .{ .dict = val.dict, .i = 0 };
            return .{ .it = .{ .ctx = ctx, .func = DictIterCtx.next, .a = a, .kind = .dict } };
        },
        .set => {
            const ctx = a.create(SetIterCtx) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            const order = a.dupe([]const u8, val.set.?.order.items) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            ctx.* = .{ .order = order, .vals = val.set.?, .i = 0 };
            return .{ .it = .{ .ctx = ctx, .func = SetIterCtx.next, .a = a, .kind = .set } };
        },
        .range => {
            const ctx = a.create(RangeIterCtx) catch return .{ .err = types.py("RuntimeError", "out of memory") };
            ctx.* = .{ .r = val.rng, .i = val.rng.start };
            return .{ .it = .{ .ctx = ctx, .func = RangeIterCtx.next, .a = a, .kind = .range } };
        },
        .iter => {
            if (val.iter == null or val.iter_ctx == null) return .{ .err = types.py("TypeError", "object is not iterable") };
            return .{ .it = .{ .ctx = val.iter_ctx.?, .func = val.iter.?, .a = a } };
        },
        else => return .{ .err = types.py("TypeError", std.fmt.allocPrint(a, "'{s}' object is not iterable", .{typeName(val)}) catch "object is not iterable") },
    }
}

pub const ListIterCtx = struct {
    items: []*Value,
    i: usize,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!IterStep {
        _ = a;
        const self: *ListIterCtx = @ptrCast(@alignCast(p));
        if (self.i >= self.items.len) return .done;
        const item = self.items[self.i];
        self.i += 1;
        return .{ .item = item };
    }
};

pub const StrIterCtx = struct {
    runes: []const u21,
    i: usize,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!IterStep {
        const self: *StrIterCtx = @ptrCast(@alignCast(p));
        if (self.i >= self.runes.len) return .done;
        const cp = self.runes[self.i];
        self.i += 1;
        return .{ .item = try strVal(a, try unicode.encodeRune(a, cp)) };
    }
};

pub const DictIterCtx = struct {
    dict: ?*DictObj,
    i: usize,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!IterStep {
        _ = a;
        const self: *DictIterCtx = @ptrCast(@alignCast(p));
        const d = self.dict orelse return .done;
        if (self.i >= d.pairs.items.len) return .done;
        const k = d.pairs.items[self.i].k;
        self.i += 1;
        return .{ .item = k };
    }
};

pub const SetIterCtx = struct {
    order: []const []const u8,
    vals: *SetObj,
    i: usize,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!IterStep {
        _ = a;
        const self: *SetIterCtx = @ptrCast(@alignCast(p));
        if (self.i >= self.order.len) return .done;
        const key = self.order[self.i];
        self.i += 1;
        if (self.vals.vals.get(key)) |item| return .{ .item = item };
        return .done;
    }
};

pub const RangeIterCtx = struct {
    r: RangeObj,
    i: i64,
    fn next(a: std.mem.Allocator, p: *anyopaque) anyerror!IterStep {
        const self: *RangeIterCtx = @ptrCast(@alignCast(p));
        if (self.r.step > 0 and self.i >= self.r.stop) return .done;
        if (self.r.step < 0 and self.i <= self.r.stop) return .done;
        const cur = self.i;
        self.i += self.r.step;
        return .{ .item = try intVal(a, cur) };
    }
};

pub fn collect(a: std.mem.Allocator, v: ?*Value) union(enum) { items: []*Value, err: Exc } {
    var result = iterate(a, v);
    switch (result) {
        .err => |e| return .{ .err = e },
        .it => |*it| {
            var out: std.ArrayList(*Value) = .empty;
            while (true) {
                const step = it.next();
                switch (step) {
                    .done => return .{ .items = out.toOwnedSlice(a) catch return .{ .err = types.py("RuntimeError", "out of memory") } },
                    .err => |e| return .{ .err = e },
                    .item => |item| {
                        out.append(a, item) catch return .{ .err = types.py("RuntimeError", "out of memory") };
                        if (out.items.len > 2000000) return .{ .err = types.py("OverflowError", "too many items") };
                    },
                }
            }
        },
    }
}

pub fn rangeLen(r: RangeObj) i64 {
    if (r.step > 0) {
        if (r.start >= r.stop) return 0;
        return @divTrunc(r.stop - r.start + r.step - 1, r.step);
    }
    if (r.start <= r.stop) return 0;
    const step = -r.step;
    return @divTrunc(r.start - r.stop + step - 1, step);
}

pub fn normIndex(n: usize, i: i64) ?usize {
    var idx = i;
    if (idx < 0) idx += @intCast(n);
    if (idx < 0 or idx >= @as(i64, @intCast(n))) return null;
    return @intCast(idx);
}

pub fn isSame(a: *Value, b: *Value) bool {
    if (a == b) return true;
    if (a.k == .none and b.k == .none) return true;
    if (a.k == .bool_ and b.k == .bool_) return a.b == b.b;
    return false;
}

pub fn isValueIdentical(a: *Value, b: *Value) bool {
    return a == b;
}

pub fn isExcSub(typ: []const u8, want: []const u8) bool {
    if (std.mem.eql(u8, typ, want)) return true;
    if (!std.mem.eql(u8, typ, "Exception") and std.mem.eql(u8, want, "Exception")) return true;
    return false;
}
