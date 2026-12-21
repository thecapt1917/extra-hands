//! AST for the Python-subset execute sandbox (port of py_ast.go).
const std = @import("std");
const vmod = @import("value.zig");

pub const Stmt = union(enum) {
    seq: []*Stmt,
    pass,
    break_,
    cont,
    return_: ?*Expr,
    raise: ?*Expr,
    assert_: struct { test_: *Expr, msg: ?*Expr },
    expr: *Expr,
    assign: struct { targets: []*Expr, value: *Expr },
    aug: struct { target: *Expr, op: []const u8, value: *Expr },
    if_: struct { clauses: []IfClause, orelse_: []*Stmt },
    while_: struct { test_: *Expr, body: []*Stmt, orelse_: []*Stmt },
    for_: struct { target: *Expr, iter: *Expr, body: []*Stmt, orelse_: []*Stmt },
    try_: struct { body: []*Stmt, handlers: []Handler, orelse_: []*Stmt, final: []*Stmt },
    func: *FuncDef,
};

pub const IfClause = struct { test_: *Expr, body: []*Stmt };

pub const Handler = struct {
    typ: ?*Expr,
    name: []const u8,
    body: []*Stmt,
};

pub const Kwarg = struct { name: []const u8, value: *Expr };

pub const CompGen = struct { target: *Expr, iter: *Expr, ifs: []*Expr };

pub const CompKind = enum { list, set, dict, gen };

pub const FPart = struct {
    lit: []const u8 = "",
    expr: ?*Expr = null,
    conv: []const u8 = "",
    spec: []const u8 = "",
};

pub const Expr = union(enum) {
    name: []const u8,
    lit: *vmod.Value,
    unary: struct { op: []const u8, x: *Expr },
    bin: struct { op: []const u8, l: *Expr, r: *Expr },
    bool_: struct { op: []const u8, l: *Expr, r: *Expr },
    cmp: struct { left: *Expr, ops: [][]const u8, rest: []*Expr },
    call: struct { fn_: *Expr, args: []*Expr, kwargs: []Kwarg },
    attr: struct { x: *Expr, name: []const u8 },
    index: struct { x: *Expr, index: *Expr },
    slice: struct { start: ?*Expr, stop: ?*Expr, step: ?*Expr },
    list: []*Expr,
    tuple: []*Expr,
    dict: struct { keys: []*Expr, vals: []*Expr },
    set: []*Expr,
    comp: struct { kind: CompKind, elt: *Expr, key: ?*Expr, gens: []CompGen },
    if_exp: struct { body: *Expr, test_: *Expr, orelse_: *Expr },
    lambda: struct { params: []Param, body: *Expr },
    fstring: []FPart,
    await_: *Expr,
};

pub const Param = struct { name: []const u8, def: ?*Expr };

pub const FuncDef = struct {
    name: []const u8,
    params: []Param = &.{},
    body: []*Stmt = &.{},
    async_: bool = false,
};
