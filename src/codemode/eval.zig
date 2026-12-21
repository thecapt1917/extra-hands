//! Python-subset evaluator (port of py_eval.go).
const std = @import("std");
const ast = @import("ast.zig");
const vmod = @import("value.zig");
const types = @import("types.zig");
const builtins = @import("builtins.zig");

const Value = vmod.Value;
const Exc = types.Exc;
const Flow = vmod.Flow;

pub const Res = union(enum) {
    ok: ?*Value,
    err: Exc,
    flow: struct { kind: Flow, ret: ?*Value = null },

    pub fn isOk(self: Res) bool {
        return self == .ok;
    }
};

fn ok(v: ?*Value) Res {
    return .{ .ok = v };
}
fn errE(typ: []const u8, msg: []const u8) Res {
    return .{ .err = types.py(typ, msg) };
}
fn errFmt(a: std.mem.Allocator, typ: []const u8, comptime fmt: []const u8, args: anytype) Res {
    const msg = std.fmt.allocPrint(a, fmt, args) catch return .{ .err = types.py("RuntimeError", "out of memory") };
    return .{ .err = types.py(typ, msg) };
}
fn flowRet(v: ?*Value) Res {
    return .{ .flow = .{ .kind = .return_, .ret = v } };
}

pub const Host = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, a: std.mem.Allocator, name: []const u8, args_json: []const u8) anyerror!CallResp,
    mem: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, op: []const u8, key: []const u8, value: []const u8) anyerror!MemResp = null,
    log: ?*const fn (ctx: *anyopaque, line: []const u8) void = null,
};

pub const CallResp = struct { text: []const u8, is_error: bool, err_msg: []const u8 = "" };
pub const MemResp = struct { value: []const u8, found: bool, err: []const u8 };

pub fn evalProgram(a: std.mem.Allocator, body: []*ast.Stmt, host: Host) Res {
    const e = a.create(vmod.Env) catch return errE("RuntimeError", "out of memory");
    e.* = .{};
    builtins.newGlobal(a, e, host) catch return errE("RuntimeError", "out of memory");
    const r = evalBlock(a, body, e);
    switch (r) {
        .flow => |f| {
            if (f.kind == .return_) {
                const v = f.ret orelse (return ok(null));
                if (v.k == .coro) return errE("RuntimeError", "coroutine was never awaited");
                return ok(v);
            }
            if (f.kind == .break_) return errE("SyntaxError", "'break' outside loop");
            if (f.kind == .continue_) return errE("SyntaxError", "'continue' outside loop");
            return ok(null);
        },
        .ok => |v| return ok(v),
        .err => |ex| return .{ .err = ex },
    }
}

fn evalBlock(a: std.mem.Allocator, body: []*ast.Stmt, e: *vmod.Env) Res {
    var last: ?*Value = null;
    for (body) |s| {
        const r = evalStmt(a, s, e);
        switch (r) {
            .ok => |v| {
                if (v != null) last = v;
            },
            else => return r,
        }
    }
    return ok(last);
}

fn evalBlockErr(a: std.mem.Allocator, body: []*ast.Stmt, e: *vmod.Env) Res {
    const r = evalBlock(a, body, e);
    switch (r) {
        .ok => return ok(null),
        else => return r,
    }
}

fn evalStmt(a: std.mem.Allocator, s: *ast.Stmt, e: *vmod.Env) Res {
    switch (s.*) {
        .pass => return ok(null),
        .break_ => return .{ .flow = .{ .kind = .break_ } },
        .cont => return .{ .flow = .{ .kind = .continue_ } },
        .expr => |ex| return evalExpr(a, ex, e),
        .return_ => |vopt| {
            if (vopt == null) return flowRet(vmod.newVal(a) catch null);
            const r = evalExpr(a, vopt.?, e);
            switch (r) {
                .ok => |v| return flowRet(v),
                else => return r,
            }
        },
        .raise => |vopt| {
            if (vopt == null) {
                if (e.exc == null) return errE("RuntimeError", "No active exception to reraise");
                return .{ .err = e.exc.? };
            }
            const r = evalExpr(a, vopt.?, e);
            switch (r) {
                .err => |ex| return .{ .err = ex },
                .flow => return r,
                .ok => |vopt2| {
                    const v = vopt2.?;
                    if (v.k == .exc and v.exc != null) return .{ .err = v.exc.? };
                    if (v.k == .exc_type) return .{ .err = types.py(v.s, "") };
                    return errE("TypeError", "exceptions must derive from BaseException");
                },
            }
        },
        .assert_ => |st| {
            const cr = evalExpr(a, st.test_, e);
            switch (cr) {
                .err => return cr,
                .flow => return cr,
                .ok => |cv| {
                    if (!vmod.truth(cv)) {
                        var msg: []const u8 = "";
                        if (st.msg) |m| {
                            const mr = evalExpr(a, m, e);
                            switch (mr) {
                                .err => return mr,
                                .flow => return mr,
                                .ok => |mv| msg = vmod.stringOf(a, mv) catch "",
                            }
                        }
                        return .{ .err = types.py("AssertionError", msg) };
                    }
                },
            }
            return ok(null);
        },
        .assign => |st| {
            const vr = evalExpr(a, st.value, e);
            switch (vr) {
                .err => return vr,
                .flow => return vr,
                .ok => |val| {
                    for (st.targets) |t| {
                        const ar = assign(a, t, val.?, e);
                        switch (ar) {
                            .ok => {},
                            else => return ar,
                        }
                    }
                },
            }
            return ok(null);
        },
        .aug => |st| {
            const cur_r = evalExpr(a, st.target, e);
            switch (cur_r) {
                .err => return cur_r,
                .flow => return cur_r,
                .ok => |cur| {
                    const rhs_r = evalExpr(a, st.value, e);
                    switch (rhs_r) {
                        .err => return rhs_r,
                        .flow => return rhs_r,
                        .ok => |rhs| {
                            if (std.mem.eql(u8, st.op, "+=") and cur.?.k == .list and rhs.?.k == .list) {
                                var nl: std.ArrayList(*Value) = .empty;
                                nl.appendSlice(a, cur.?.list) catch return errE("RuntimeError", "out of memory");
                                nl.appendSlice(a, rhs.?.list) catch return errE("RuntimeError", "out of memory");
                                cur.?.list = nl.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
                                return ok(null);
                            }
                            const op = st.op[0 .. st.op.len - 1];
                            const nr = binOp(a, op, cur.?, rhs.?);
                            switch (nr) {
                                .ok => |nv| {
                                    const ar = assign(a, st.target, nv.?, e);
                                    switch (ar) {
                                        .ok => return ok(null),
                                        else => return ar,
                                    }
                                },
                                else => return nr,
                            }
                        },
                    }
                },
            }
        },
        .if_ => |st| {
            for (st.clauses) |cl| {
                const cr = evalExpr(a, cl.test_, e);
                switch (cr) {
                    .err => return cr,
                    .flow => return cr,
                    .ok => |cv| {
                        if (vmod.truth(cv)) return evalBlock(a, cl.body, e);
                    },
                }
            }
            return evalBlock(a, st.orelse_, e);
        },
        .while_ => |st| {
            while (true) {
                const cr = evalExpr(a, st.test_, e);
                switch (cr) {
                    .err => return cr,
                    .flow => return cr,
                    .ok => |cv| {
                        if (!vmod.truth(cv)) break;
                    },
                }
                const br = evalBlockErr(a, st.body, e);
                switch (br) {
                    .ok => {},
                    .err => return br,
                    .flow => |f| {
                        if (f.kind == .break_) return ok(null);
                        if (f.kind == .continue_) continue;
                        return br;
                    },
                }
            }
            return evalBlock(a, st.orelse_, e);
        },
        .for_ => |st| {
            const ir = evalExpr(a, st.iter, e);
            switch (ir) {
                .err => return ir,
                .flow => return ir,
                .ok => |iv| {
                    const res = vmod.iterate(a, iv);
                    switch (res) {
                        .err => |ex| return .{ .err = ex },
                        .it => |it_val| {
                            var it = it_val;
                            var broke = false;
                            while (true) {
                                const step = it.next();
                                switch (step) {
                                    .done => break,
                                    .err => |ex| return .{ .err = ex },
                                    .item => |item| {
                                        const ar = assign(a, st.target, item, e);
                                        switch (ar) {
                                            .ok => {},
                                            else => return ar,
                                        }
                                        const br = evalBlockErr(a, st.body, e);
                                        switch (br) {
                                            .ok => {},
                                            .err => return br,
                                            .flow => |f| {
                                                if (f.kind == .break_) {
                                                    broke = true;
                                                } else if (f.kind == .continue_) {
                                                    continue;
                                                } else {
                                                    return br;
                                                }
                                            },
                                        }
                                        if (broke) break;
                                    },
                                }
                            }
                            if (!broke) return evalBlock(a, st.orelse_, e);
                            return ok(null);
                        },
                    }
                },
            }
        },
        .try_ => |st| return evalTry(a, st, e),
        .func => |uf| return defineFunc(a, uf, e),
        .seq => |items| return evalBlock(a, items, e),
    }
}

fn evalTry(a: std.mem.Allocator, st: anytype, e: *vmod.Env) Res {
    var r = evalBlockErr(a, st.body, e);
    switch (r) {
        .err => |pe| {
            var handled = false;
            for (st.handlers) |h| {
                if (matchHandler(a, pe, h, e)) {
                    if (h.name.len > 0) {
                        const ev = a.create(Value) catch return errE("RuntimeError", "out of memory");
                        ev.* = .{ .k = .exc, .exc = pe, .s = pe.typ };
                        e.set(a, h.name, ev) catch return errE("RuntimeError", "out of memory");
                    }
                    e.exc = pe;
                    r = evalBlockErr(a, h.body, e);
                    handled = true;
                    break;
                }
            }
            if (!handled) {
                // r remains original exception
            }
        },
        .ok => {
            r = ok(null);
            if (st.orelse_.len > 0) {
                r = evalBlockErr(a, st.orelse_, e);
            }
        },
        .flow => {},
    }
    if (st.final.len > 0) {
        const f = evalBlockErr(a, st.final, e);
        switch (f) {
            .ok => {},
            else => return f,
        }
    }
    return r;
}

fn matchHandler(a: std.mem.Allocator, pe: Exc, h: ast.Handler, e: *vmod.Env) bool {
    const typ = h.typ orelse return true;
    const tr = evalExpr(a, typ, e);
    switch (tr) {
        .ok => |tv| {
            const ev = a.create(Value) catch return false;
            ev.* = .{ .k = .exc, .exc = pe, .s = pe.typ };
            const is_r = isinstance(a, ev, tv.?);
            switch (is_r) {
                .ok => |b| return b != null and b.?.b,
                else => return false,
            }
        },
        else => return false,
    }
}

fn defineFunc(a: std.mem.Allocator, uf: *ast.FuncDef, e: *vmod.Env) Res {
    const fnv = a.create(vmod.UserFunc) catch return errE("RuntimeError", "out of memory");
    fnv.* = .{ .name = uf.name, .env = e, .async_ = uf.async_ };
    var bp: std.ArrayList(vmod.BoundParam) = .empty;
    for (uf.params) |p| {
        var b = vmod.BoundParam{ .name = p.name };
        if (p.def) |d| {
            const dr = evalExpr(a, d, e);
            switch (dr) {
                .err => return dr,
                .flow => return dr,
                .ok => |dv| {
                    b.def = dv;
                    b.has_def = true;
                },
            }
        }
        bp.append(a, b) catch return errE("RuntimeError", "out of memory");
    }
    fnv.params = bp.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
    var body_list: std.ArrayList(*ast.Stmt) = .empty;
    // convert ast.FuncDef.body is already []*ast.Stmt
    body_list.appendSlice(a, uf.body) catch return errE("RuntimeError", "out of memory");
    fnv.body = body_list.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
    const v = a.create(Value) catch return errE("RuntimeError", "out of memory");
    v.* = .{ .k = .func, .fn_ = fnv, .s = uf.name };
    e.set(a, uf.name, v) catch return errE("RuntimeError", "out of memory");
    return ok(null);
}

fn evalExpr(a: std.mem.Allocator, ex: *ast.Expr, e: *vmod.Env) Res {
    switch (ex.*) {
        .lit => |v| return ok(v),
        .name => |id| {
            if (e.get(id)) |v| return ok(v);
            return errFmt(a, "NameError", "name '{s}' is not defined", .{id});
        },
        .unary => |u| {
            const r = evalExpr(a, u.x, e);
            switch (r) {
                .ok => |v| return unaryOp(a, u.op, v.?),
                else => return r,
            }
        },
        .bin => |b| {
            const lr = evalExpr(a, b.l, e);
            switch (lr) {
                .ok => |lv| {
                    const rr = evalExpr(a, b.r, e);
                    switch (rr) {
                        .ok => |rv| return binOp(a, b.op, lv.?, rv.?),
                        else => return rr,
                    }
                },
                else => return lr,
            }
        },
        .bool_ => |b| {
            const lr = evalExpr(a, b.l, e);
            switch (lr) {
                .ok => |lv| {
                    if (std.mem.eql(u8, b.op, "or") and vmod.truth(lv)) return lr;
                    if (std.mem.eql(u8, b.op, "and") and !vmod.truth(lv)) return lr;
                    return evalExpr(a, b.r, e);
                },
                else => return lr,
            }
        },
        .cmp => |c| {
            const lr = evalExpr(a, c.left, e);
            switch (lr) {
                .ok => |left0| {
                    var left: *Value = left0.?;
                    for (c.ops, 0..) |op, i| {
                        const rr = evalExpr(a, c.rest[i], e);
                        switch (rr) {
                            .ok => |right0| {
                                const right = right0.?;
                                const cr = cmpOp(a, op, left, right);
                                switch (cr) {
                                    .ok => |bok| {
                                        if (!vmod.truth(bok)) return ok(vmod.boolVal(a, false) catch null);
                                    },
                                    .err => |ex2| return .{ .err = ex2 },
                                    .flow => |fl| return .{ .flow = fl },
                                }
                                left = right;
                            },
                            else => return rr,
                        }
                    }
                    return ok(vmod.boolVal(a, true) catch null);
                },
                else => return lr,
            }
        },
        .call => |c| {
            const fr = evalExpr(a, c.fn_, e);
            switch (fr) {
                .ok => |fnv| {
                    var args: std.ArrayList(*Value) = .empty;
                    for (c.args) |arg| {
                        const ar = evalExpr(a, arg, e);
                        switch (ar) {
                            .ok => |av| args.append(a, av.?) catch return errE("RuntimeError", "out of memory"),
                            else => return ar,
                        }
                    }
                    var kw: std.StringHashMapUnmanaged(*Value) = .empty;
                    for (c.kwargs) |kwarg| {
                        const vr = evalExpr(a, kwarg.value, e);
                        switch (vr) {
                            .ok => |vv| kw.put(a, kwarg.name, vv.?) catch return errE("RuntimeError", "out of memory"),
                            else => return vr,
                        }
                    }
                    const slice = args.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
                    return callVal(a, fnv, slice, &kw);
                },
                else => return fr,
            }
        },
        .attr => |at| {
            const objr = evalExpr(a, at.x, e);
            switch (objr) {
                .ok => |obj| return getAttr(a, obj.?, at.name),
                else => return objr,
            }
        },
        .index => |ix| {
            const objr = evalExpr(a, ix.x, e);
            switch (objr) {
                .ok => |obj| {
                    const kr = evalExpr(a, ix.index, e);
                    switch (kr) {
                        .ok => |key| return getitem(a, obj.?, key.?),
                        else => return kr,
                    }
                },
                else => return objr,
            }
        },
        .slice => |sl| return evalSlice(a, sl, e),
        .list => |elts| {
            const items = evalList(a, elts, e);
            switch (items) {
                .items => |it| return ok(vmod.listVal(a, it) catch null),
                .err => |ex2| return .{ .err = ex2 },
            }
        },
        .tuple => |elts| {
            const items = evalList(a, elts, e);
            switch (items) {
                .items => |it| return ok(vmod.tupleVal(a, it) catch null),
                .err => |ex2| return .{ .err = ex2 },
            }
        },
        .dict => |d| {
            const dv = vmod.newDict(a) catch return errE("RuntimeError", "out of memory");
            for (d.keys, 0..) |kex, i| {
                const kr = evalExpr(a, kex, e);
                switch (kr) {
                    .ok => |kv| {
                        const vr = evalExpr(a, d.vals[i], e);
                        switch (vr) {
                            .ok => |vv| dv.set(a, kv.?, vv.?) catch return errE("RuntimeError", "out of memory"),
                            else => return vr,
                        }
                    },
                    else => return kr,
                }
            }
            return ok(vmod.dictVal(a, dv) catch null);
        },
        .set => |elts| {
            const sv = vmod.newSet(a) catch return errE("RuntimeError", "out of memory");
            for (elts) |el| {
                const r = evalExpr(a, el, e);
                switch (r) {
                    .ok => |v| sv.add(a, v.?) catch return errE("RuntimeError", "out of memory"),
                    else => return r,
                }
            }
            return ok(vmod.setVal(a, sv) catch null);
        },
        .comp => |c| return evalComp(a, c, e),
        .if_exp => |ie| {
            const cr = evalExpr(a, ie.test_, e);
            switch (cr) {
                .ok => |cv| {
                    if (vmod.truth(cv)) return evalExpr(a, ie.body, e);
                    return evalExpr(a, ie.orelse_, e);
                },
                else => return cr,
            }
        },
        .lambda => |lam| {
            const fnv = a.create(vmod.UserFunc) catch return errE("RuntimeError", "out of memory");
            fnv.* = .{ .name = "<lambda>", .env = e };
            var bp: std.ArrayList(vmod.BoundParam) = .empty;
            for (lam.params) |p| {
                var b = vmod.BoundParam{ .name = p.name };
                if (p.def) |d| {
                    const dr = evalExpr(a, d, e);
                    switch (dr) {
                        .ok => |dv| {
                            b.def = dv;
                            b.has_def = true;
                        },
                        else => return dr,
                    }
                }
                bp.append(a, b) catch return errE("RuntimeError", "out of memory");
            }
            fnv.params = bp.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
            fnv.expr_body = lam.body;
            const v = a.create(Value) catch return errE("RuntimeError", "out of memory");
            v.* = .{ .k = .func, .fn_ = fnv, .s = "<lambda>" };
            return ok(v);
        },
        .fstring => |parts| return evalF(a, parts, e),
        .await_ => |x| {
            const r = evalExpr(a, x, e);
            switch (r) {
                .ok => |v| {
                    if (v.?.k != .coro or v.?.coro == null) return errE("TypeError", "object can't be awaited");
                    const cr = v.?.coro.?(a, v.?.coro_ctx.?) catch return errE("RuntimeError", "coroutine failed");
                    switch (cr) {
                        .ok => |cv| return ok(cv),
                        .err => |ex2| return .{ .err = ex2 },
                    }
                },
                else => return r,
            }
        },
    }
}

fn evalList(a: std.mem.Allocator, elts: []*ast.Expr, e: *vmod.Env) union(enum) { items: []*Value, err: Exc } {
    var out: std.ArrayList(*Value) = .empty;
    for (elts) |el| {
        const r = evalExpr(a, el, e);
        switch (r) {
            .ok => |v| out.append(a, v.?) catch return .{ .err = types.py("RuntimeError", "out of memory") },
            .err => |ex| return .{ .err = ex },
            .flow => return .{ .err = types.py("RuntimeError", "unexpected control flow in expression") },
        }
    }
    return .{ .items = out.toOwnedSlice(a) catch return .{ .err = types.py("RuntimeError", "out of memory") } };
}

fn evalSlice(a: std.mem.Allocator, sl: anytype, e: *vmod.Env) Res {
    const sobj = a.create(vmod.SliceObj) catch return errE("RuntimeError", "out of memory");
    sobj.* = .{};
    if (sl.start) |s| {
        const r = evalExpr(a, s, e);
        switch (r) {
            .ok => |v| sobj.start = v,
            else => return r,
        }
    }
    if (sl.stop) |s| {
        const r = evalExpr(a, s, e);
        switch (r) {
            .ok => |v| sobj.stop = v,
            else => return r,
        }
    }
    if (sl.step) |s| {
        const r = evalExpr(a, s, e);
        switch (r) {
            .ok => |v| sobj.step = v,
            else => return r,
        }
    }
    const v = a.create(Value) catch return errE("RuntimeError", "out of memory");
    v.* = .{ .k = .slice, .sl = sobj };
    return ok(v);
}

fn evalF(a: std.mem.Allocator, parts: []ast.FPart, e: *vmod.Env) Res {
    var b: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        if (part.expr == null) {
            b.appendSlice(a, part.lit) catch return errE("RuntimeError", "out of memory");
            continue;
        }
        const r = evalExpr(a, part.expr.?, e);
        switch (r) {
            .ok => |v| {
                var text: []const u8 = vmod.stringOf(a, v.?) catch return errE("RuntimeError", "out of memory");
                if (std.mem.eql(u8, part.conv, "r") or std.mem.eql(u8, part.conv, "a")) {
                    text = vmod.reprVal(a, v.?) catch return errE("RuntimeError", "out of memory");
                }
                if (part.spec.len > 0) {
                    text = applySpec(a, v.?, part.spec, text);
                }
                b.appendSlice(a, text) catch return errE("RuntimeError", "out of memory");
            },
            else => return r,
        }
    }
    return ok(vmod.strVal(a, b.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory")) catch null);
}

fn applySpec(a: std.mem.Allocator, v: *Value, spec: []const u8, fallback: []const u8) []const u8 {
    if (spec.len >= 2 and spec[0] == '.' and spec[spec.len - 1] == 'f' and vmod.isNum(v)) {
        const n = std.fmt.parseInt(usize, spec[1 .. spec.len - 1], 10) catch return fallback;
        const f = vmod.num(v);
        var buf: std.ArrayList(u8) = .empty;
        buf.print(a, "{d:.[1]}", .{ f, n }) catch return fallback;
        return buf.toOwnedSlice(a) catch fallback;
    }
    return fallback;
}

fn evalComp(a: std.mem.Allocator, c: anytype, e: *vmod.Env) Res {
    var list: std.ArrayList(*Value) = .empty;
    const setp = vmod.newSet(a) catch return errE("RuntimeError", "out of memory");
    const dictp = vmod.newDict(a) catch return errE("RuntimeError", "out of memory");
    const Walk = struct {
        fn run(al: std.mem.Allocator, comp: @TypeOf(c), env: *vmod.Env, idx: usize, list_out: *std.ArrayList(*Value), set_out: *vmod.SetObj, dict_out: *vmod.DictObj) Res {
            if (idx == comp.gens.len) {
                const er = evalExpr(al, comp.elt, env);
                switch (er) {
                    .ok => |ev| {
                        switch (comp.kind) {
                            .dict => {
                                const kr = evalExpr(al, comp.key.?, env);
                                switch (kr) {
                                    .ok => |kv| dict_out.set(al, kv.?, ev.?) catch return errE("RuntimeError", "out of memory"),
                                    else => return kr,
                                }
                            },
                            .set => set_out.add(al, ev.?) catch return errE("RuntimeError", "out of memory"),
                            else => list_out.append(al, ev.?) catch return errE("RuntimeError", "out of memory"),
                        }
                        return ok(null);
                    },
                    else => return er,
                }
            }
            const g = comp.gens[idx];
            const ir = evalExpr(al, g.iter, env);
            switch (ir) {
                .ok => |iv| {
                    const itres = vmod.iterate(al, iv);
                    switch (itres) {
                        .err => |ex| return .{ .err = ex },
                        .it => |it0| {
                            var it = it0;
                            while (true) {
                                const step = it.next();
                                switch (step) {
                                    .done => return ok(null),
                                    .err => |ex| return .{ .err = ex },
                                    .item => |item| {
                                        const child = al.create(vmod.Env) catch return errE("RuntimeError", "out of memory");
                                        child.* = .{ .parent = env };
                                        const ar = assign(al, g.target, item, child);
                                        switch (ar) {
                                            .ok => {},
                                            else => return ar,
                                        }
                                        var ok_if = true;
                                        for (g.ifs) |cond| {
                                            const cr = evalExpr(al, cond, child);
                                            switch (cr) {
                                                .ok => |cv| {
                                                    if (!vmod.truth(cv)) {
                                                        ok_if = false;
                                                        break;
                                                    }
                                                },
                                                else => return cr,
                                            }
                                        }
                                        if (!ok_if) continue;
                                        const wr = run(al, comp, child, idx + 1, list_out, set_out, dict_out);
                                        switch (wr) {
                                            .ok => {},
                                            else => return wr,
                                        }
                                    },
                                }
                            }
                        },
                    }
                },
                else => return ir,
            }
        }
    };
    const wr = Walk.run(a, c, e, 0, &list, setp, dictp);
    switch (wr) {
        .ok => {},
        else => return wr,
    }
    switch (c.kind) {
        .dict => return ok(vmod.dictVal(a, dictp) catch null),
        .set => return ok(vmod.setVal(a, setp) catch null),
        .gen => {
            const GenCtx = struct {
                items: []*Value,
                i: usize = 0,
            };
            const gc = a.create(GenCtx) catch return errE("RuntimeError", "out of memory");
            gc.* = .{ .items = list.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory") };
            const iter_fn = struct {
                fn next(al: std.mem.Allocator, p: *anyopaque) anyerror!vmod.IterStep {
                    _ = al;
                    const ctx: *GenCtx = @ptrCast(@alignCast(p));
                    if (ctx.i >= ctx.items.len) return .done;
                    const item = ctx.items[ctx.i];
                    ctx.i += 1;
                    return .{ .item = item };
                }
            }.next;
            const v = a.create(Value) catch return errE("RuntimeError", "out of memory");
            v.* = .{ .k = .iter, .iter = iter_fn, .iter_ctx = gc };
            return ok(v);
        },
        else => return ok(vmod.listVal(a, list.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory")) catch null),
    }
}

fn assign(a: std.mem.Allocator, target: *ast.Expr, val: *Value, e: *vmod.Env) Res {
    switch (target.*) {
        .name => |id| {
            if (std.mem.eql(u8, id, "True") or std.mem.eql(u8, id, "False") or std.mem.eql(u8, id, "None")) {
                return errFmt(a, "SyntaxError", "cannot assign to {s}", .{id});
            }
            e.set(a, id, val) catch return errE("RuntimeError", "out of memory");
            return ok(null);
        },
        .tuple => |elts| return unpack(a, elts, val, e),
        .list => |elts| return unpack(a, elts, val, e),
        .index => |ix| {
            const objr = evalExpr(a, ix.x, e);
            switch (objr) {
                .ok => |obj| {
                    const kr = evalExpr(a, ix.index, e);
                    switch (kr) {
                        .ok => |key| return setitem(a, obj.?, key.?, val),
                        else => return kr,
                    }
                },
                else => return objr,
            }
        },
        else => return errE("SyntaxError", "cannot assign to expression"),
    }
}

fn unpack(a: std.mem.Allocator, elts: []*ast.Expr, val: *Value, e: *vmod.Env) Res {
    const cr = vmod.collect(a, val);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |seq| {
            if (seq.len < elts.len) return errE("ValueError", "not enough values to unpack");
            if (seq.len > elts.len) return errE("ValueError", "too many values to unpack");
            for (elts, 0..) |el, i| {
                const ar = assign(a, el, seq[i], e);
                switch (ar) {
                    .ok => {},
                    else => return ar,
                }
            }
            return ok(null);
        },
    }
}

pub fn callVal(a: std.mem.Allocator, fn_opt: ?*Value, args: []const *Value, kw: *std.StringHashMapUnmanaged(*Value)) Res {
    const fnv = fn_opt orelse return errE("TypeError", "object is not callable");
    switch (fnv.k) {
        .builtin => {
            if (fnv.builtin == null) return errE("TypeError", "object is not callable");
            const r = fnv.builtin.?(a, fnv, @constCast(args), kw) catch return errE("RuntimeError", "builtin failed");
            switch (r) {
                .ok => |v| return ok(v),
                .err => |ex| return .{ .err = ex },
            }
        },
        .method => {
            if (fnv.method == null) return errE("TypeError", "object is not callable");
            const recv: *Value = @ptrCast(@alignCast(fnv.method_ctx.?));
            const r = fnv.method.?(a, recv, @constCast(args), kw) catch return errE("RuntimeError", "method failed");
            switch (r) {
                .ok => |v| return ok(v),
                .err => |ex| return .{ .err = ex },
            }
        },
        .func => {
            if (fnv.fn_ != null and fnv.fn_.?.async_) {
                const CoroCtxA = struct {
                    fn_v: *Value,
                    args: []*Value,
                    kw: std.StringHashMapUnmanaged(*Value),
                    alloc: std.mem.Allocator,
                    fn run(al: std.mem.Allocator, p: *anyopaque) anyerror!vmod.ValRet {
                        _ = al;
                        const self: *@This() = @ptrCast(@alignCast(p));
                        const r = callUser(self.alloc, self.fn_v, self.args, &self.kw);
                        switch (r) {
                            .ok => |v| return .{ .ok = v.? },
                            .err => |ex| return .{ .err = ex },
                            .flow => return .{ .err = types.py("RuntimeError", "return outside function") },
                        }
                    }
                };
                const ctx = a.create(CoroCtxA) catch return errE("RuntimeError", "out of memory");
                const args_copy = a.dupe(*Value, args) catch return errE("RuntimeError", "out of memory");
                var kw_copy: std.StringHashMapUnmanaged(*Value) = .empty;
                var it = kw.iterator();
                while (it.next()) |kv| {
                    kw_copy.put(a, kv.key_ptr.*, kv.value_ptr.*) catch return errE("RuntimeError", "out of memory");
                }
                ctx.* = .{ .fn_v = fnv, .args = args_copy, .kw = kw_copy, .alloc = a };
                const cv = a.create(Value) catch return errE("RuntimeError", "out of memory");
                cv.* = .{ .k = .coro, .coro = CoroCtxA.run, .coro_ctx = ctx, .coro_safe = false };
                return ok(cv);
            }
            return callUser(a, fnv, args, kw);
        },
        .exc_type => {
            var msg: []const u8 = "";
            if (args.len > 0) msg = vmod.stringOf(a, args[0]) catch "";
            const ev = a.create(Value) catch return errE("RuntimeError", "out of memory");
            ev.* = .{ .k = .exc, .exc = types.py(fnv.s, msg), .s = fnv.s };
            return ok(ev);
        },
        else => return errFmt(a, "TypeError", "'{s}' object is not callable", .{vmod.typeName(fnv)}),
    }
}

pub fn callUser(a: std.mem.Allocator, fnv: *Value, args: []const *Value, kw: *std.StringHashMapUnmanaged(*Value)) Res {
    const f = fnv.fn_.?;
    const child = a.create(vmod.Env) catch return errE("RuntimeError", "out of memory");
    child.* = .{ .parent = f.env };
    if (args.len > f.params.len) return errE("TypeError", "too many positional arguments");
    for (f.params, 0..) |p, i| {
        if (i < args.len) {
            if (kw.get(p.name) != null) return errFmt(a, "TypeError", "multiple values for argument '{s}'", .{p.name});
            child.set(a, p.name, args[i]) catch return errE("RuntimeError", "out of memory");
            continue;
        }
        if (kw.get(p.name)) |v| {
            child.set(a, p.name, v) catch return errE("RuntimeError", "out of memory");
            _ = kw.remove(p.name);
            continue;
        }
        if (p.has_def) {
            child.set(a, p.name, p.def.?) catch return errE("RuntimeError", "out of memory");
            continue;
        }
        return errFmt(a, "TypeError", "missing a required argument: '{s}'", .{p.name});
    }
    var it = kw.iterator();
    if (it.next()) |kv| {
        return errFmt(a, "TypeError", "got an unexpected keyword argument '{s}'", .{kv.key_ptr.*});
    }
    if (f.expr_body) |eb| {
        return evalExpr(a, eb, child);
    }
    const r = evalBlock(a, f.body, child);
    switch (r) {
        .flow => |fl| {
            if (fl.kind == .return_) {
                return ok(fl.ret orelse (vmod.newVal(a) catch null));
            }
            return .{ .err = types.py("RuntimeError", "unexpected control flow") };
        },
        .err => |ex| return .{ .err = ex },
        .ok => return ok(vmod.newVal(a) catch null),
    }
}

pub fn unaryOp(a: std.mem.Allocator, op: []const u8, v: *Value) Res {
    if (std.mem.eql(u8, op, "not")) return ok(vmod.boolVal(a, !vmod.truth(v)) catch null);
    if (std.mem.eql(u8, op, "+")) {
        if (!vmod.isNum(v)) return errE("TypeError", "bad operand type for unary +");
        if (v.k == .float) return ok(v);
        const n = vmod.asInt(v).?;
        return ok(vmod.intVal(a, n) catch null);
    }
    if (std.mem.eql(u8, op, "-")) {
        if (v.k == .float) return ok(vmod.floatVal(a, -v.f) catch null);
        if (v.k == .int or v.k == .bool_) {
            const n = vmod.asInt(v).?;
            return ok(vmod.intVal(a, -%n) catch null);
        }
        return errE("TypeError", "bad operand type for unary -");
    }
    if (std.mem.eql(u8, op, "~")) {
        const n = vmod.asInt(v) orelse return errE("TypeError", "bad operand type for unary ~");
        return ok(vmod.intVal(a, ~n) catch null);
    }
    return errE("TypeError", "unknown unary");
}

pub fn binOp(a: std.mem.Allocator, op: []const u8, l: *Value, r: *Value) Res {
    if (std.mem.eql(u8, op, "+")) return addValues(a, l, r);
    if (std.mem.eql(u8, op, "-")) return numOp(a, l, r, .sub, false);
    if (std.mem.eql(u8, op, "*")) return mulValues(a, l, r);
    if (std.mem.eql(u8, op, "/")) return trueDiv(a, l, r);
    if (std.mem.eql(u8, op, "//")) return floorDiv(a, l, r);
    if (std.mem.eql(u8, op, "%")) return modOp(a, l, r);
    if (std.mem.eql(u8, op, "**")) return powOp(a, l, r, null);
    if (std.mem.eql(u8, op, "&") or std.mem.eql(u8, op, "|") or std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>")) return bitOp(a, op, l, r);
    return errE("TypeError", "unsupported operator");
}

const NumKind = enum { add, sub, mul };

fn numOp(a: std.mem.Allocator, l: *Value, r: *Value, kind: NumKind, force_float: bool) Res {
    if (!vmod.isNum(l) or !vmod.isNum(r)) return errE("TypeError", "unsupported operand type(s)");
    const lf = vmod.num(l);
    const rf = vmod.num(r);
    if (force_float or l.k == .float or r.k == .float) {
        const out = switch (kind) {
            .add => lf + rf,
            .sub => lf - rf,
            .mul => lf * rf,
        };
        return ok(vmod.floatVal(a, out) catch null);
    }
    const li = vmod.asInt(l).?;
    const ri = vmod.asInt(r).?;
    const outi: i64 = switch (kind) {
        .add => li +% ri,
        .sub => li -% ri,
        .mul => li *% ri,
    };
    return ok(vmod.intVal(a, outi) catch null);
}

fn addValues(a: std.mem.Allocator, l: *Value, r: *Value) Res {
    if (l.k == .str and r.k == .str) {
        const s = std.mem.concat(a, u8, &.{ l.s, r.s }) catch return errE("RuntimeError", "out of memory");
        return ok(vmod.strVal(a, s) catch null);
    }
    if (l.k == .list and r.k == .list) {
        var out: std.ArrayList(*Value) = .empty;
        out.appendSlice(a, l.list) catch return errE("RuntimeError", "out of memory");
        out.appendSlice(a, r.list) catch return errE("RuntimeError", "out of memory");
        return ok(vmod.listVal(a, out.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory")) catch null);
    }
    if (l.k == .tuple and r.k == .tuple) {
        var out: std.ArrayList(*Value) = .empty;
        out.appendSlice(a, l.list) catch return errE("RuntimeError", "out of memory");
        out.appendSlice(a, r.list) catch return errE("RuntimeError", "out of memory");
        return ok(vmod.tupleVal(a, out.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory")) catch null);
    }
    return numOp(a, l, r, .add, false);
}

fn mulValues(a: std.mem.Allocator, l: *Value, r: *Value) Res {
    if ((l.k == .str and vmod.isNum(r)) or (r.k == .str and vmod.isNum(l))) {
        const s = if (l.k == .str) l else r;
        const n = if (l.k == .str) r else l;
        var count = vmod.asInt(n) orelse return errE("TypeError", "can't multiply sequence by non-int");
        if (count < 0) count = 0;
        if (count > 1000000) return errE("OverflowError", "result too large");
        var out: std.ArrayList(u8) = .empty;
        var i: i64 = 0;
        while (i < count) : (i += 1) out.appendSlice(a, s.s) catch return errE("RuntimeError", "out of memory");
        return ok(vmod.strVal(a, out.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory")) catch null);
    }
    if ((l.k == .list and vmod.isNum(r)) or (r.k == .list and vmod.isNum(l))) {
        const seq = if (l.k == .list) l else r;
        const n = if (l.k == .list) r else l;
        const count_o = vmod.asInt(n);
        if (count_o == null or n.k == .float) return errE("TypeError", "can't multiply sequence by non-int");
        var count = count_o.?;
        if (count < 0) count = 0;
        if (count * @as(i64, @intCast(seq.list.len)) > 1000000) return errE("OverflowError", "result too large");
        var out: std.ArrayList(*Value) = .empty;
        var i: i64 = 0;
        while (i < count) : (i += 1) out.appendSlice(a, seq.list) catch return errE("RuntimeError", "out of memory");
        return ok(vmod.listVal(a, out.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory")) catch null);
    }
    return numOp(a, l, r, .mul, false);
}

fn trueDiv(a: std.mem.Allocator, l: *Value, r: *Value) Res {
    if (!vmod.isNum(l) or !vmod.isNum(r)) return errE("TypeError", "unsupported operand type(s) for /");
    const lf = vmod.num(l);
    const rf = vmod.num(r);
    if (rf == 0) return errE("ZeroDivisionError", "division by zero");
    return ok(vmod.floatVal(a, lf / rf) catch null);
}

fn pyFloorDiv(a_: i64, b_: i64) i64 {
    var q = @divTrunc(a_, b_);
    const rr = @rem(a_, b_);
    if (rr != 0 and ((a_ < 0) != (b_ < 0))) q -= 1;
    return q;
}

fn pyMod(a_: i64, b_: i64) i64 {
    var rr = @rem(a_, b_);
    if (rr != 0 and ((a_ < 0) != (b_ < 0))) rr += b_;
    return rr;
}

fn floorDiv(a: std.mem.Allocator, l: *Value, r: *Value) Res {
    if (!vmod.isNum(l) or !vmod.isNum(r)) return errE("TypeError", "unsupported operand type(s) for //");
    if ((l.k == .float or r.k == .float) and l.k != .bool_ and r.k != .bool_) {
        const lf = vmod.num(l);
        const rf = vmod.num(r);
        if (rf == 0) return errE("ZeroDivisionError", "float division by zero");
        return ok(vmod.floatVal(a, @floor(lf / rf)) catch null);
    }
    const li = vmod.asInt(l).?;
    const ri = vmod.asInt(r).?;
    if (ri == 0) return errE("ZeroDivisionError", "integer division or modulo by zero");
    return ok(vmod.intVal(a, pyFloorDiv(li, ri)) catch null);
}

fn modOp(a: std.mem.Allocator, l: *Value, r: *Value) Res {
    if (l.k == .str) return errE("TypeError", "not all arguments converted during string formatting");
    if (!vmod.isNum(l) or !vmod.isNum(r)) return errE("TypeError", "unsupported operand type(s) for %");
    if (l.k == .float or r.k == .float) {
        const lf = vmod.num(l);
        const rf = vmod.num(r);
        if (rf == 0) return errE("ZeroDivisionError", "float modulo");
        const m = @rem(lf, rf);
        const out = @rem(m + rf, rf);
        return ok(vmod.floatVal(a, out) catch null);
    }
    const li = vmod.asInt(l).?;
    const ri = vmod.asInt(r).?;
    if (ri == 0) return errE("ZeroDivisionError", "integer division or modulo by zero");
    return ok(vmod.intVal(a, pyMod(li, ri)) catch null);
}

fn willMulOverflow(av: i64, bv: i64) bool {
    if (av == 0 or bv == 0) return false;
    if (av == std.math.minInt(i64) or bv == std.math.minInt(i64)) return true;
    var a_ = av;
    var b_ = bv;
    if (a_ < 0) a_ = -a_;
    if (b_ < 0) b_ = -b_;
    return a_ > @divTrunc(std.math.maxInt(i64), b_);
}

fn modPow(base_v: i64, exp_v: i64, mod_v: i64) i64 {
    var m = mod_v;
    if (m < 0) m = -m;
    var result: i64 = 1;
    var b = @rem(base_v, m);
    if (b < 0) b += m;
    var exp = exp_v;
    while (exp > 0) {
        if (exp & 1 == 1) result = @rem(result *% b, m);
        b = @rem(b *% b, m);
        exp >>= 1;
    }
    return result;
}

pub fn powOp(a: std.mem.Allocator, l: *Value, r: *Value, mod: ?*Value) Res {
    if (mod) |mv| {
        const li = vmod.asInt(l) orelse return errE("TypeError", "pow() 3rd argument not allowed unless all arguments are integers");
        const ei = vmod.asInt(r) orelse return errE("TypeError", "pow() 3rd argument not allowed unless all arguments are integers");
        const mi = vmod.asInt(mv) orelse return errE("TypeError", "pow() 3rd argument not allowed unless all arguments are integers");
        if (mi == 0) return errE("ValueError", "pow() 3rd argument cannot be 0");
        if (ei < 0) return errE("ValueError", "pow() negative exponent with mod");
        return ok(vmod.intVal(a, modPow(li, ei, mi)) catch null);
    }
    if (!vmod.isNum(l) or !vmod.isNum(r)) return errE("TypeError", "unsupported operand type(s) for **");
    const ri_o = vmod.asInt(r);
    if (l.k != .float and r.k != .float and ri_o != null and ri_o.? >= 0) {
        const li = vmod.asInt(l).?;
        var acc: i64 = 1;
        var base = li;
        var exp = ri_o.?;
        while (exp > 0) {
            if (exp & 1 == 1) {
                if (willMulOverflow(acc, base)) {
                    return ok(vmod.floatVal(a, std.math.pow(f64, @floatFromInt(li), @floatFromInt(ri_o.?))) catch null);
                }
                acc = acc *% base;
            }
            exp >>= 1;
            if (exp > 0) {
                if (willMulOverflow(base, base)) {
                    return ok(vmod.floatVal(a, std.math.pow(f64, @floatFromInt(li), @floatFromInt(ri_o.?))) catch null);
                }
                base = base *% base;
            }
        }
        return ok(vmod.intVal(a, acc) catch null);
    }
    const lf = vmod.num(l);
    const rf = vmod.num(r);
    return ok(vmod.floatVal(a, std.math.pow(f64, lf, rf)) catch null);
}

fn bitOp(a: std.mem.Allocator, op: []const u8, l: *Value, r: *Value) Res {
    const li = vmod.asInt(l) orelse return errFmt(a, "TypeError", "unsupported operand type(s) for {s}", .{op});
    const ri = vmod.asInt(r) orelse return errFmt(a, "TypeError", "unsupported operand type(s) for {s}", .{op});
    if (l.k == .float or r.k == .float) return errFmt(a, "TypeError", "unsupported operand type(s) for {s}", .{op});
    if (std.mem.eql(u8, op, "&")) return ok(vmod.intVal(a, li & ri) catch null);
    if (std.mem.eql(u8, op, "|")) return ok(vmod.intVal(a, li | ri) catch null);
    if (std.mem.eql(u8, op, "^")) return ok(vmod.intVal(a, li ^ ri) catch null);
    if (std.mem.eql(u8, op, "<<")) {
        if (ri < 0) return errE("ValueError", "negative shift count");
        const sh: u64 = @intCast(ri);
        if (sh >= 64) return ok(vmod.intVal(a, 0) catch null);
        return ok(vmod.intVal(a, li << @intCast(sh)) catch null);
    }
    if (std.mem.eql(u8, op, ">>")) {
        if (ri < 0) return errE("ValueError", "negative shift count");
        const sh: u64 = @intCast(ri);
        if (sh >= 64) return ok(vmod.intVal(a, if (li < 0) -1 else 0) catch null);
        return ok(vmod.intVal(a, li >> @intCast(sh)) catch null);
    }
    return errE("TypeError", op);
}

fn cmpOp(a: std.mem.Allocator, op: []const u8, l: *Value, r: *Value) Res {
    if (std.mem.eql(u8, op, "==")) return ok(vmod.boolVal(a, vmod.equal(l, r)) catch null);
    if (std.mem.eql(u8, op, "!=")) return ok(vmod.boolVal(a, !vmod.equal(l, r)) catch null);
    if (std.mem.eql(u8, op, "is")) return ok(vmod.boolVal(a, vmod.isSame(l, r)) catch null);
    if (std.mem.eql(u8, op, "is not")) return ok(vmod.boolVal(a, !vmod.isSame(l, r)) catch null);
    if (std.mem.eql(u8, op, "in")) return contains(a, r, l);
    if (std.mem.eql(u8, op, "not in")) {
        const cr = contains(a, r, l);
        switch (cr) {
            .ok => |b| return ok(vmod.boolVal(a, !b.?.b) catch null),
            else => return cr,
        }
    }
    const c = vmod.compare(l, r);
    switch (c) {
        .err => |ex| return .{ .err = ex },
        .ord => |o| {
            const res = if (std.mem.eql(u8, op, "<")) o < 0 else if (std.mem.eql(u8, op, ">")) o > 0 else if (std.mem.eql(u8, op, "<=")) o <= 0 else if (std.mem.eql(u8, op, ">=")) o >= 0 else return errE("TypeError", op);
            return ok(vmod.boolVal(a, res) catch null);
        },
    }
}

fn contains(a: std.mem.Allocator, container: *Value, item: *Value) Res {
    switch (container.k) {
        .str => {
            if (item.k != .str) return errE("TypeError", "'in <string>' requires string as left operand");
            return ok(vmod.boolVal(a, std.mem.indexOf(u8, container.s, item.s) != null) catch null);
        },
        .list, .tuple => {
            for (container.list) |el| {
                if (vmod.equal(el, item)) return ok(vmod.boolVal(a, true) catch null);
            }
            return ok(vmod.boolVal(a, false) catch null);
        },
        .dict => {
            const got = container.dict.?.get(a, item) catch return errE("RuntimeError", "out of memory");
            return ok(vmod.boolVal(a, got != null) catch null);
        },
        .set => {
            const has = container.set.?.has(a, item) catch return errE("RuntimeError", "out of memory");
            return ok(vmod.boolVal(a, has) catch null);
        },
        .range => {
            const n = vmod.asInt(item) orelse return ok(vmod.boolVal(a, false) catch null);
            const r = container.rng;
            if (r.step > 0) {
                if (n < r.start or n >= r.stop) return ok(vmod.boolVal(a, false) catch null);
                return ok(vmod.boolVal(a, @rem(n - r.start, r.step) == 0) catch null);
            }
            if (n > r.start or n <= r.stop) return ok(vmod.boolVal(a, false) catch null);
            return ok(vmod.boolVal(a, @rem(r.start - n, -r.step) == 0) catch null);
        },
        else => return errFmt(a, "TypeError", "argument of type '{s}' is not iterable", .{vmod.typeName(container)}),
    }
}

fn getitem(a: std.mem.Allocator, obj: *Value, key: *Value) Res {
    if (key.k == .slice) return getslice(a, obj, key.sl.?);
    switch (obj.k) {
        .list, .tuple => {
            const n = vmod.asInt(key) orelse return errE("TypeError", "indices must be integers");
            const i = vmod.normIndex(obj.list.len, n) orelse return errFmt(a, "IndexError", "{s} index out of range", .{vmod.typeName(obj)});
            return ok(obj.list[i]);
        },
        .str => {
            const rs = @import("unicode.zig").toRunes(a, obj.s) catch return errE("RuntimeError", "out of memory");
            const n = vmod.asInt(key) orelse return errE("TypeError", "string indices must be integers");
            const i = vmod.normIndex(rs.len, n) orelse return errE("IndexError", "string index out of range");
            const s = @import("unicode.zig").encodeRune(a, rs[i]) catch return errE("RuntimeError", "out of memory");
            return ok(vmod.strVal(a, s) catch null);
        },
        .dict => {
            const got = obj.dict.?.get(a, key) catch return errE("RuntimeError", "out of memory");
            if (got) |v| return ok(v);
            const r = vmod.reprVal(a, key) catch "";
            return errFmt(a, "KeyError", "{s}", .{r});
        },
        .range => {
            const n = vmod.asInt(key) orelse return errE("TypeError", "range indices must be integers");
            const length = vmod.rangeLen(obj.rng);
            const i = vmod.normIndex(@intCast(length), n) orelse return errE("IndexError", "range object index out of range");
            const val = obj.rng.start + @as(i64, @intCast(i)) * obj.rng.step;
            return ok(vmod.intVal(a, val) catch null);
        },
        else => return errFmt(a, "TypeError", "'{s}' object is not subscriptable", .{vmod.typeName(obj)}),
    }
}

fn setitem(a: std.mem.Allocator, obj: *Value, key: *Value, val: *Value) Res {
    if (key.k == .slice) return setslice(a, obj, key.sl.?, val);
    switch (obj.k) {
        .list => {
            const n = vmod.asInt(key) orelse return errE("TypeError", "list indices must be integers");
            const i = vmod.normIndex(obj.list.len, n) orelse return errE("IndexError", "list assignment index out of range");
            obj.list[i] = val;
            return ok(null);
        },
        .dict => {
            obj.dict.?.set(a, key, val) catch return errE("RuntimeError", "out of memory");
            return ok(null);
        },
        else => return errFmt(a, "TypeError", "'{s}' object does not support item assignment", .{vmod.typeName(obj)}),
    }
}

fn evalSliceIndexes(a: std.mem.Allocator, length: usize, sl: *vmod.SliceObj) union(enum) { idx: []usize, err: Exc } {
    var step: i64 = 1;
    if (sl.step) |sv| {
        const n = vmod.asInt(sv) orelse return .{ .err = types.py("TypeError", "slice indices must be integers") };
        step = n;
        if (step == 0) return .{ .err = types.py("ValueError", "slice step cannot be zero") };
    }
    const len_i: i64 = @intCast(length);
    var start: i64 = undefined;
    var stop: i64 = undefined;
    if (sl.start == null) {
        start = if (step > 0) 0 else len_i - 1;
    } else {
        const n = vmod.asInt(sl.start.?) orelse return .{ .err = types.py("TypeError", "slice indices must be integers") };
        start = adjustBound(n, len_i, step > 0, true);
    }
    if (sl.stop == null) {
        stop = if (step > 0) len_i else -1;
    } else {
        const n = vmod.asInt(sl.stop.?) orelse return .{ .err = types.py("TypeError", "slice indices must be integers") };
        stop = adjustBound(n, len_i, step > 0, false);
    }
    var out: std.ArrayList(usize) = .empty;
    if (step > 0) {
        var i = start;
        while (i < stop) : (i += step) out.append(a, @intCast(i)) catch return .{ .err = types.py("RuntimeError", "out of memory") };
    } else {
        var i = start;
        while (i > stop) : (i += step) out.append(a, @intCast(i)) catch return .{ .err = types.py("RuntimeError", "out of memory") };
    }
    return .{ .idx = out.toOwnedSlice(a) catch return .{ .err = types.py("RuntimeError", "out of memory") } };
}

fn adjustBound(v_: i64, length: i64, positive: bool, is_start: bool) i64 {
    var v = v_;
    if (v < 0) v += length;
    if (positive) {
        if (v < 0) return 0;
        if (v > length) return length;
        return v;
    }
    if (v < 0) return -1;
    if (v >= length) {
        if (is_start) return length - 1;
        return length;
    }
    return v;
}

fn getslice(a: std.mem.Allocator, obj: *Value, sl: *vmod.SliceObj) Res {
    switch (obj.k) {
        .list, .tuple => {
            const res = evalSliceIndexes(a, obj.list.len, sl);
            switch (res) {
                .err => |ex| return .{ .err = ex },
                .idx => |idx| {
                    var out: std.ArrayList(*Value) = .empty;
                    for (idx) |at| out.append(a, obj.list[at]) catch return errE("RuntimeError", "out of memory");
                    const items = out.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
                    if (obj.k == .tuple) return ok(vmod.tupleVal(a, items) catch null);
                    return ok(vmod.listVal(a, items) catch null);
                },
            }
        },
        .str => {
            const rs = @import("unicode.zig").toRunes(a, obj.s) catch return errE("RuntimeError", "out of memory");
            const res = evalSliceIndexes(a, rs.len, sl);
            switch (res) {
                .err => |ex| return .{ .err = ex },
                .idx => |idx| {
                    var chars: std.ArrayList(u21) = .empty;
                    for (idx) |at| chars.append(a, rs[at]) catch return errE("RuntimeError", "out of memory");
                    const s = @import("unicode.zig").fromRunes(a, chars.items) catch return errE("RuntimeError", "out of memory");
                    return ok(vmod.strVal(a, s) catch null);
                },
            }
        },
        else => return errFmt(a, "TypeError", "'{s}' object is not subscriptable", .{vmod.typeName(obj)}),
    }
}

fn emptySlicePoint(n: usize, sl: *vmod.SliceObj) usize {
    const len_i: i64 = @intCast(n);
    var start: i64 = 0;
    if (sl.start) |sv| {
        if (vmod.asInt(sv)) |v| {
            start = v;
            if (start < 0) start += len_i;
        }
    }
    if (start < 0) start = 0;
    if (start > len_i) start = len_i;
    return @intCast(start);
}

fn setslice(a: std.mem.Allocator, obj: *Value, sl: *vmod.SliceObj, val: *Value) Res {
    if (obj.k != .list) return errE("TypeError", "slice assignment requires a list");
    const cr = vmod.collect(a, val);
    switch (cr) {
        .err => |ex| return .{ .err = ex },
        .items => |rhs| {
            const res = evalSliceIndexes(a, obj.list.len, sl);
            switch (res) {
                .err => |ex| return .{ .err = ex },
                .idx => |idx| {
                    var step: i64 = 1;
                    if (sl.step) |sv| {
                        const n = vmod.asInt(sv) orelse return errE("TypeError", "slice indices must be integers");
                        step = n;
                    }
                    if (step != 1 and idx.len != rhs.len) return errE("ValueError", "attempt to assign sequence of size mismatch");
                    if (step == 1) {
                        var start: usize = 0;
                        var end: usize = 0;
                        if (idx.len > 0) {
                            start = idx[0];
                            end = idx[idx.len - 1] + 1;
                        } else {
                            start = emptySlicePoint(obj.list.len, sl);
                            end = start;
                        }
                        var out: std.ArrayList(*Value) = .empty;
                        out.appendSlice(a, obj.list[0..start]) catch return errE("RuntimeError", "out of memory");
                        out.appendSlice(a, rhs) catch return errE("RuntimeError", "out of memory");
                        out.appendSlice(a, obj.list[end..]) catch return errE("RuntimeError", "out of memory");
                        obj.list = out.toOwnedSlice(a) catch return errE("RuntimeError", "out of memory");
                        return ok(null);
                    }
                    for (idx, 0..) |at, i| obj.list[at] = rhs[i];
                    return ok(null);
                },
            }
        },
    }
}

pub fn getAttr(a: std.mem.Allocator, v: *Value, name: []const u8) Res {
    if (std.mem.startsWith(u8, name, "_")) {
        return errFmt(a, "AttributeError", "access to private attribute '{s}' is not allowed in execute", .{name});
    }
    if (v.attr != null) {
        const r = v.attr.?(a, v, name) catch return errE("RuntimeError", "attribute lookup failed");
        switch (r) {
            .ok => |out| return ok(out),
            .err => |ex| return .{ .err = ex },
        }
    }
    switch (v.k) {
        .str => return builtins.strMethod(a, v, name),
        .list => return builtins.listMethod(a, v, name),
        .dict => return builtins.dictMethod(a, v, name),
        .set => return builtins.setMethod(a, v, name),
        .match => return builtins.matchMethod(a, v, name),
        .pat => return builtins.patMethod(a, v, name),
        .exc => {
            if (std.mem.eql(u8, name, "args")) {
                const msg = if (v.exc) |e| e.msg else "";
                const sv = vmod.strVal(a, msg) catch return errE("RuntimeError", "out of memory");
                const tup = vmod.tupleVal(a, &.{sv}) catch return errE("RuntimeError", "out of memory");
                return ok(tup);
            }
        },
        else => {},
    }
    return errFmt(a, "AttributeError", "'{s}' object has no attribute '{s}'", .{ vmod.typeName(v), name });
}

pub fn isinstance(a: std.mem.Allocator, obj: ?*Value, cls: ?*Value) Res {
    const c = cls orelse return errE("TypeError", "isinstance() arg 2 must be a type");
    if (c.k == .tuple or c.k == .list) {
        for (c.list) |item| {
            const r = isinstance(a, obj, item);
            switch (r) {
                .ok => |b| if (b != null and b.?.b) return r,
                else => return r,
            }
        }
        return ok(vmod.boolVal(a, false) catch null);
    }
    if (c.k == .exc_type) {
        if (obj != null and obj.?.k == .exc and obj.?.exc != null) {
            return ok(vmod.boolVal(a, vmod.isExcSub(obj.?.exc.?.typ, c.s)) catch null);
        }
        return ok(vmod.boolVal(a, false) catch null);
    }
    if (c.type_tag.len > 0) {
        if (std.mem.eql(u8, c.type_tag, "int") and obj != null and obj.?.k == .bool_) {
            return ok(vmod.boolVal(a, true) catch null);
        }
        return ok(vmod.boolVal(a, std.mem.eql(u8, vmod.typeName(obj), c.type_tag)) catch null);
    }
    return errE("TypeError", "isinstance() arg 2 must be a type");
}

pub fn binOpPublic(a: std.mem.Allocator, op: []const u8, l: *Value, r: *Value) Res {
    return binOp(a, op, l, r);
}

pub fn powOpPublic(a: std.mem.Allocator, l: *Value, r: *Value, mod: ?*Value) Res {
    return powOp(a, l, r, mod);
}
