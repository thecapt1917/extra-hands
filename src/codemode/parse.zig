//! Python-subset parser (port of py_parse.go).
const std = @import("std");
const ast = @import("ast.zig");
const lex = @import("lex.zig");
const vmod = @import("value.zig");

pub const ParseError = error{ Syntax, OutOfMemory };

const Parser = struct {
    a: std.mem.Allocator,
    toks: []const lex.Token,
    i: usize = 0,
    closed: bool = false,
    err_msg: ?[]const u8 = null,
    err_line: usize = 1,

    fn newExpr(self: *Parser, e: ast.Expr) ParseError!*ast.Expr {
        const p = try self.a.create(ast.Expr);
        p.* = e;
        return p;
    }

    fn newStmt(self: *Parser, s: ast.Stmt) ParseError!*ast.Stmt {
        const p = try self.a.create(ast.Stmt);
        p.* = s;
        return p;
    }

    fn fail(self: *Parser, msg: []const u8) void {
        if (self.err_msg != null) return;
        self.err_line = 1;
        if (self.i < self.toks.len) self.err_line = self.toks[self.i].line;
        self.err_msg = std.fmt.allocPrint(self.a, "line {d}: {s}", .{ self.err_line, msg }) catch msg;
    }

    fn cur(self: *Parser) lex.Token {
        if (self.i >= self.toks.len) return .{ .k = .eof };
        return self.toks[self.i];
    }

    fn advance(self: *Parser) lex.Token {
        const t = self.cur();
        if (self.i < self.toks.len) self.i += 1;
        return t;
    }

    fn peek(self: *Parser, k: lex.TKind) bool {
        if (self.i >= self.toks.len) return k == .eof;
        return self.toks[self.i].k == k;
    }

    fn peekOp(self: *Parser, s: []const u8) bool {
        return self.peek(.op) and std.mem.eql(u8, self.cur().lit, s);
    }

    fn accept(self: *Parser, k: lex.TKind) bool {
        if (self.peek(k)) {
            self.i += 1;
            return true;
        }
        return false;
    }

    fn acceptOp(self: *Parser, s: []const u8) bool {
        if (self.peekOp(s)) {
            self.i += 1;
            return true;
        }
        return false;
    }

    fn expectOp(self: *Parser, s: []const u8) void {
        if (!self.acceptOp(s)) {
            const msg = std.fmt.allocPrint(self.a, "expected {s}", .{s}) catch s;
            self.fail(msg);
        }
    }

    fn kw(self: *Parser, s: []const u8) bool {
        return self.peek(.ident) and std.mem.eql(u8, self.cur().lit, s);
    }

    fn acceptKw(self: *Parser, s: []const u8) bool {
        if (self.kw(s)) {
            self.i += 1;
            return true;
        }
        return false;
    }

    fn expectKw(self: *Parser, s: []const u8) void {
        if (!self.acceptKw(s)) {
            const msg = std.fmt.allocPrint(self.a, "expected {s}", .{s}) catch s;
            self.fail(msg);
        }
    }

    fn expectIdent(self: *Parser) []const u8 {
        if (!self.peek(.ident)) {
            self.fail("expected name");
            return "";
        }
        return self.advance().lit;
    }

    fn atEnd(self: *Parser) bool {
        return self.peek(.nl) or self.peek(.eof) or self.peek(.dedent) or self.peekOp(";");
    }

    fn skipNL(self: *Parser) void {
        while (self.accept(.nl)) {}
    }

    fn endStmt(self: *Parser) void {
        if (self.accept(.nl) or self.peek(.eof) or self.peek(.dedent) or self.err_msg != null) return;
        if (self.acceptOp(";")) {
            if (self.peek(.nl)) _ = self.advance();
            return;
        }
        self.fail("expected newline");
    }

    fn isAug(self: *Parser) bool {
        if (!self.peek(.op)) return false;
        const l = self.cur().lit;
        inline for (.{ "+=", "-=", "*=", "/=", "//=", "%=", "**=" }) |op| {
            if (std.mem.eql(u8, l, op)) return true;
        }
        return false;
    }

    fn looksKw(self: *Parser) bool {
        if (self.i + 1 >= self.toks.len) return false;
        return self.toks[self.i + 1].k == .op and std.mem.eql(u8, self.toks[self.i + 1].lit, "=");
    }

    fn stmt(self: *Parser) ParseError!*ast.Stmt {
        const s = try self.parseStmt();
        if (self.closed) {
            self.closed = false;
            return s;
        }
        self.endStmt();
        return s;
    }

    fn parseStmt(self: *Parser) ParseError!*ast.Stmt {
        if (self.acceptKw("if")) return self.ifRest();
        if (self.acceptKw("while")) return self.whileRest();
        if (self.acceptKw("for")) return self.forRest(false);
        if (self.acceptKw("try")) return self.tryRest();
        if (self.acceptKw("def")) return self.funcRest(false);
        if (self.acceptKw("async")) {
            if (self.acceptKw("def")) return self.funcRest(true);
            if (self.acceptKw("for")) return self.forRest(true);
            self.fail("expected def");
            return self.newStmt(.pass);
        }
        if (self.acceptKw("return")) {
            var v: ?*ast.Expr = null;
            if (!self.atEnd()) v = try self.exprList();
            return self.newStmt(.{ .return_ = v });
        }
        if (self.acceptKw("raise")) {
            var v: ?*ast.Expr = null;
            if (!self.atEnd()) v = try self.expr();
            return self.newStmt(.{ .raise = v });
        }
        if (self.acceptKw("assert")) {
            const test_ = try self.expr();
            var msg: ?*ast.Expr = null;
            if (self.acceptOp(",")) msg = try self.expr();
            return self.newStmt(.{ .assert_ = .{ .test_ = test_, .msg = msg } });
        }
        if (self.acceptKw("pass")) return self.newStmt(.pass);
        if (self.acceptKw("break")) return self.newStmt(.break_);
        if (self.acceptKw("continue")) return self.newStmt(.cont);
        if (self.kw("import") or self.kw("from")) {
            _ = self.advance();
            self.fail("imports are not allowed in execute; use tools.*, json, or re instead");
            return self.newStmt(.pass);
        }
        if (self.kw("class") or self.kw("with") or self.kw("match") or self.kw("del") or self.kw("global") or self.kw("nonlocal") or self.kw("yield")) {
            const word = self.advance().lit;
            const msg = std.fmt.allocPrint(self.a, "{s} is not supported in execute", .{word}) catch word;
            self.fail(msg);
            return self.newStmt(.pass);
        }
        if (self.peekOp("@")) {
            _ = self.advance();
            self.fail("decorators are not supported in execute");
            return self.newStmt(.pass);
        }
        return self.small();
    }

    fn small(self: *Parser) ParseError!*ast.Stmt {
        const e = try self.exprList();
        if (self.acceptOp("=")) {
            var targets: std.ArrayList(*ast.Expr) = .empty;
            try targets.append(self.a, e);
            while (true) {
                const rhs = try self.exprList();
                if (self.acceptOp("=")) {
                    try targets.append(self.a, rhs);
                    continue;
                }
                return self.newStmt(.{ .assign = .{ .targets = try targets.toOwnedSlice(self.a), .value = rhs } });
            }
        }
        if (self.isAug()) {
            const op = self.advance().lit;
            const value = try self.expr();
            return self.newStmt(.{ .aug = .{ .target = e, .op = op, .value = value } });
        }
        return self.newStmt(.{ .expr = e });
    }

    fn ifRest(self: *Parser) ParseError!*ast.Stmt {
        const test_ = try self.expr();
        self.expectOp(":");
        const body = try self.suite();
        var clauses: std.ArrayList(ast.IfClause) = .empty;
        try clauses.append(self.a, .{ .test_ = test_, .body = body });
        while (self.acceptKw("elif")) {
            const t = try self.expr();
            self.expectOp(":");
            const b = try self.suite();
            try clauses.append(self.a, .{ .test_ = t, .body = b });
        }
        var orelse_: []*ast.Stmt = &.{};
        if (self.acceptKw("else")) {
            self.expectOp(":");
            orelse_ = try self.suite();
        }
        return self.newStmt(.{ .if_ = .{ .clauses = try clauses.toOwnedSlice(self.a), .orelse_ = orelse_ } });
    }

    fn whileRest(self: *Parser) ParseError!*ast.Stmt {
        const test_ = try self.expr();
        self.expectOp(":");
        const body = try self.suite();
        var orelse_: []*ast.Stmt = &.{};
        if (self.acceptKw("else")) {
            self.expectOp(":");
            orelse_ = try self.suite();
        }
        return self.newStmt(.{ .while_ = .{ .test_ = test_, .body = body, .orelse_ = orelse_ } });
    }

    fn forRest(self: *Parser, async_: bool) ParseError!*ast.Stmt {
        _ = async_;
        const target = try self.targetList();
        self.expectKw("in");
        const iter = try self.expr();
        self.expectOp(":");
        const body = try self.suite();
        var orelse_: []*ast.Stmt = &.{};
        if (self.acceptKw("else")) {
            self.expectOp(":");
            orelse_ = try self.suite();
        }
        return self.newStmt(.{ .for_ = .{ .target = target, .iter = iter, .body = body, .orelse_ = orelse_ } });
    }

    fn tryRest(self: *Parser) ParseError!*ast.Stmt {
        self.expectOp(":");
        const body = try self.suite();
        var handlers: std.ArrayList(ast.Handler) = .empty;
        while (self.acceptKw("except")) {
            var h = ast.Handler{ .typ = null, .name = "", .body = &.{} };
            if (!self.peekOp(":")) {
                h.typ = try self.expr();
                if (self.acceptKw("as")) h.name = self.expectIdent();
            }
            self.expectOp(":");
            h.body = try self.suite();
            try handlers.append(self.a, h);
        }
        var orelse_: []*ast.Stmt = &.{};
        if (self.acceptKw("else")) {
            self.expectOp(":");
            orelse_ = try self.suite();
        }
        var final: []*ast.Stmt = &.{};
        if (self.acceptKw("finally")) {
            self.expectOp(":");
            final = try self.suite();
        }
        const hs = try handlers.toOwnedSlice(self.a);
        if (hs.len == 0 and final.len == 0 and self.err_msg == null) {
            self.fail("expected except or finally");
        }
        return self.newStmt(.{ .try_ = .{ .body = body, .handlers = hs, .orelse_ = orelse_, .final = final } });
    }

    fn funcRest(self: *Parser, async_: bool) ParseError!*ast.Stmt {
        const name = self.expectIdent();
        self.expectOp("(");
        const fn_params = try self.params(")");
        self.expectOp(")");
        self.expectOp(":");
        const body = try self.suite();
        const uf = try self.a.create(ast.FuncDef);
        uf.* = .{ .name = name, .params = fn_params, .body = body, .async_ = async_ };
        return self.newStmt(.{ .func = uf });
    }

    fn suite(self: *Parser) ParseError![]*ast.Stmt {
        if (!self.accept(.nl)) {
            const s = try self.parseStmt();
            self.closed = false;
            var one: std.ArrayList(*ast.Stmt) = .empty;
            try one.append(self.a, s);
            return one.toOwnedSlice(self.a);
        }
        if (!self.accept(.indent)) {
            self.fail("expected an indented block");
            return &.{};
        }
        self.closed = false;
        var body: std.ArrayList(*ast.Stmt) = .empty;
        while (!self.peek(.dedent) and !self.peek(.eof) and self.err_msg == null) {
            try body.append(self.a, try self.stmt());
        }
        if (!self.accept(.dedent) and !self.peek(.eof) and self.err_msg == null) {
            self.fail("expected dedent");
        }
        self.closed = true;
        return body.toOwnedSlice(self.a);
    }

    fn exprList(self: *Parser) ParseError!*ast.Expr {
        const e = try self.expr();
        if (!self.peekOp(",")) return e;
        var elts: std.ArrayList(*ast.Expr) = .empty;
        try elts.append(self.a, e);
        while (self.acceptOp(",")) {
            if (self.peekOp("=") or self.isAug() or self.atEnd() or self.peekOp(")") or self.peekOp("]") or self.peekOp("}") or self.peekOp(":") or self.peekOp(";")) break;
            try elts.append(self.a, try self.expr());
        }
        return self.newExpr(.{ .tuple = try elts.toOwnedSlice(self.a) });
    }

    fn targetList(self: *Parser) ParseError!*ast.Expr {
        const e = try self.primary();
        if (!self.peekOp(",")) return e;
        var elts: std.ArrayList(*ast.Expr) = .empty;
        try elts.append(self.a, e);
        while (self.acceptOp(",")) {
            if (self.kw("in") or self.atEnd() or self.peekOp(":")) break;
            try elts.append(self.a, try self.primary());
        }
        return self.newExpr(.{ .tuple = try elts.toOwnedSlice(self.a) });
    }

    fn expr(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptKw("lambda")) return self.lambdaRest();
        return self.ifExp();
    }

    fn lambdaRest(self: *Parser) ParseError!*ast.Expr {
        var lam_params: []ast.Param = &.{};
        if (!self.peekOp(":")) lam_params = try self.params(":");
        self.expectOp(":");
        const body = try self.expr();
        return self.newExpr(.{ .lambda = .{ .params = lam_params, .body = body } });
    }

    fn ifExp(self: *Parser) ParseError!*ast.Expr {
        const e = try self.orExpr();
        if (!self.kw("if")) return e;
        _ = self.advance();
        const test_ = try self.orExpr();
        self.expectKw("else");
        const orelse_ = try self.expr();
        return self.newExpr(.{ .if_exp = .{ .body = e, .test_ = test_, .orelse_ = orelse_ } });
    }

    fn orExpr(self: *Parser) ParseError!*ast.Expr {
        var e = try self.andExpr();
        while (self.acceptKw("or")) {
            const r = try self.andExpr();
            e = try self.newExpr(.{ .bool_ = .{ .op = "or", .l = e, .r = r } });
        }
        return e;
    }

    fn andExpr(self: *Parser) ParseError!*ast.Expr {
        var e = try self.notExpr();
        while (self.acceptKw("and")) {
            const r = try self.notExpr();
            e = try self.newExpr(.{ .bool_ = .{ .op = "and", .l = e, .r = r } });
        }
        return e;
    }

    fn notExpr(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptKw("not")) {
            const x = try self.notExpr();
            return self.newExpr(.{ .unary = .{ .op = "not", .x = x } });
        }
        return self.comparison();
    }

    fn comparison(self: *Parser) ParseError!*ast.Expr {
        const left = try self.bor();
        var ops: std.ArrayList([]const u8) = .empty;
        var rest: std.ArrayList(*ast.Expr) = .empty;
        while (true) {
            var op: []const u8 = "";
            if (self.acceptKw("not")) {
                if (!self.acceptKw("in")) {
                    self.fail("expected in");
                    return left;
                }
                op = "not in";
            } else if (self.acceptKw("in")) {
                op = "in";
            } else if (self.acceptKw("is")) {
                op = if (self.acceptKw("not")) "is not" else "is";
            } else if (self.acceptOp("<")) {
                op = "<";
            } else if (self.acceptOp(">")) {
                op = ">";
            } else if (self.acceptOp("<=")) {
                op = "<=";
            } else if (self.acceptOp(">=")) {
                op = ">=";
            } else if (self.acceptOp("==")) {
                op = "==";
            } else if (self.acceptOp("!=")) {
                op = "!=";
            } else {
                if (ops.items.len == 0) return left;
                return self.newExpr(.{ .cmp = .{ .left = left, .ops = try ops.toOwnedSlice(self.a), .rest = try rest.toOwnedSlice(self.a) } });
            }
            try ops.append(self.a, op);
            try rest.append(self.a, try self.bor());
        }
    }

    fn bor(self: *Parser) ParseError!*ast.Expr {
        return self.binRight(&Parser.bxor, &.{"|"});
    }
    fn bxor(self: *Parser) ParseError!*ast.Expr {
        return self.binRight(&Parser.band, &.{"^"});
    }
    fn band(self: *Parser) ParseError!*ast.Expr {
        return self.binRight(&Parser.shift, &.{"&"});
    }
    fn shift(self: *Parser) ParseError!*ast.Expr {
        return self.binRight(&Parser.arith, &.{ "<<", ">>" });
    }
    fn arith(self: *Parser) ParseError!*ast.Expr {
        return self.binRight(&Parser.term, &.{ "+", "-" });
    }
    fn term(self: *Parser) ParseError!*ast.Expr {
        return self.binRight(&Parser.factor, &.{ "*", "/", "//", "%" });
    }

    fn binRight(self: *Parser, next: *const fn (*Parser) ParseError!*ast.Expr, ops: []const []const u8) ParseError!*ast.Expr {
        var e = try next(self);
        while (true) {
            var matched: []const u8 = "";
            for (ops) |op| {
                if (self.acceptOp(op)) {
                    matched = op;
                    break;
                }
            }
            if (matched.len == 0) return e;
            const r = try next(self);
            e = try self.newExpr(.{ .bin = .{ .op = matched, .l = e, .r = r } });
        }
    }

    fn factor(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptOp("+")) {
            const x = try self.factor();
            return self.newExpr(.{ .unary = .{ .op = "+", .x = x } });
        }
        if (self.acceptOp("-")) {
            const x = try self.factor();
            return self.newExpr(.{ .unary = .{ .op = "-", .x = x } });
        }
        if (self.acceptOp("~")) {
            const x = try self.factor();
            return self.newExpr(.{ .unary = .{ .op = "~", .x = x } });
        }
        return self.power();
    }

    fn power(self: *Parser) ParseError!*ast.Expr {
        const left = try self.awaitExpr();
        if (self.acceptOp("**")) {
            const r = try self.factor();
            return self.newExpr(.{ .bin = .{ .op = "**", .l = left, .r = r } });
        }
        return left;
    }

    fn awaitExpr(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptKw("await")) {
            const x = try self.awaitExpr();
            return self.newExpr(.{ .await_ = x });
        }
        return self.primary();
    }

    fn primary(self: *Parser) ParseError!*ast.Expr {
        var left = try self.atom();
        while (self.err_msg == null) {
            if (self.acceptOp("(")) {
                const al = try self.argList();
                self.expectOp(")");
                left = try self.newExpr(.{ .call = .{ .fn_ = left, .args = al.args, .kwargs = al.kwargs } });
            } else if (self.acceptOp("[")) {
                const idx = try self.subscript();
                self.expectOp("]");
                left = try self.newExpr(.{ .index = .{ .x = left, .index = idx } });
            } else if (self.acceptOp(".")) {
                const name = self.expectIdent();
                left = try self.newExpr(.{ .attr = .{ .x = left, .name = name } });
            } else {
                return left;
            }
        }
        return left;
    }

    fn atom(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptKw("True")) return self.litExpr(try vmod.boolVal(self.a, true));
        if (self.acceptKw("False")) return self.litExpr(try vmod.boolVal(self.a, false));
        if (self.acceptKw("None")) {
            const nv = try self.a.create(vmod.Value);
            nv.* = .{ .k = .none };
            return self.litExpr(nv);
        }
        if (self.acceptKw("lambda")) return self.lambdaRest();
        if (self.peek(.num)) {
            const lit = self.advance().lit;
            return self.litExpr(try self.parseNum(lit));
        }
        if (self.peek(.str)) {
            var s: std.ArrayList(u8) = .empty;
            while (self.peek(.str)) {
                try s.appendSlice(self.a, self.advance().lit);
            }
            return self.litExpr(try vmod.strVal(self.a, try s.toOwnedSlice(self.a)));
        }
        if (self.peek(.fstr)) {
            const body = self.advance().lit;
            return self.fstring(body);
        }
        if (self.acceptOp("(")) return self.parens();
        if (self.acceptOp("[")) return self.brackets();
        if (self.acceptOp("{")) return self.braces();
        if (self.peek(.ident)) {
            const id = self.advance().lit;
            return self.newExpr(.{ .name = id });
        }
        if (self.peek(.eof) or self.atEnd()) {
            self.fail("unexpected end of program");
        } else {
            const msg = std.fmt.allocPrint(self.a, "invalid syntax near {s}", .{self.cur().lit}) catch "invalid syntax";
            self.fail(msg);
        }
        _ = self.advance();
        return self.newExpr(.{ .name = "" });
    }

    fn litExpr(self: *Parser, v: *vmod.Value) ParseError!*ast.Expr {
        return self.newExpr(.{ .lit = v });
    }

    fn fstring(self: *Parser, body: []const u8) ParseError!*ast.Expr {
        const pieces = lex.splitF(self.a, body) catch {
            self.fail(lex.last_fstring_error);
            return self.litExpr(try vmod.strVal(self.a, ""));
        };
        var parts: std.ArrayList(ast.FPart) = .empty;
        for (pieces) |piece| {
            var part = ast.FPart{ .lit = piece.lit, .conv = piece.conv, .spec = piece.spec };
            if (piece.expr.len > 0) {
                const ex = parseExprImpl(self.a, piece.expr) catch {
                    self.fail(g_sub_err);
                    return self.litExpr(try vmod.strVal(self.a, ""));
                };
                part.expr = ex;
            }
            try parts.append(self.a, part);
        }
        return self.newExpr(.{ .fstring = try parts.toOwnedSlice(self.a) });
    }

    fn parens(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptOp(")")) return self.newExpr(.{ .tuple = &.{} });
        const e = try self.expr();
        if (self.kw("for")) {
            const gens = try self.compFors();
            self.expectOp(")");
            return self.newExpr(.{ .comp = .{ .kind = .gen, .elt = e, .key = null, .gens = gens } });
        }
        if (self.acceptOp(",")) {
            var elts: std.ArrayList(*ast.Expr) = .empty;
            try elts.append(self.a, e);
            while (!self.peekOp(")") and self.err_msg == null) {
                try elts.append(self.a, try self.expr());
                if (!self.acceptOp(",")) break;
            }
            self.expectOp(")");
            return self.newExpr(.{ .tuple = try elts.toOwnedSlice(self.a) });
        }
        self.expectOp(")");
        return e;
    }

    fn brackets(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptOp("]")) return self.newExpr(.{ .list = &.{} });
        const e = try self.expr();
        if (self.kw("for")) {
            const gens = try self.compFors();
            self.expectOp("]");
            return self.newExpr(.{ .comp = .{ .kind = .list, .elt = e, .key = null, .gens = gens } });
        }
        var elts: std.ArrayList(*ast.Expr) = .empty;
        try elts.append(self.a, e);
        if (self.acceptOp(",")) {
            while (!self.peekOp("]") and self.err_msg == null) {
                try elts.append(self.a, try self.expr());
                if (!self.acceptOp(",")) break;
            }
        }
        self.expectOp("]");
        return self.newExpr(.{ .list = try elts.toOwnedSlice(self.a) });
    }

    fn braces(self: *Parser) ParseError!*ast.Expr {
        if (self.acceptOp("}")) return self.newExpr(.{ .dict = .{ .keys = &.{}, .vals = &.{} } });
        const first = try self.expr();
        if (self.acceptOp(":")) {
            const val = try self.expr();
            if (self.kw("for")) {
                const gens = try self.compFors();
                self.expectOp("}");
                return self.newExpr(.{ .comp = .{ .kind = .dict, .elt = val, .key = first, .gens = gens } });
            }
            var keys: std.ArrayList(*ast.Expr) = .empty;
            var vals: std.ArrayList(*ast.Expr) = .empty;
            try keys.append(self.a, first);
            try vals.append(self.a, val);
            while (self.acceptOp(",") and !self.peekOp("}")) {
                try keys.append(self.a, try self.expr());
                self.expectOp(":");
                try vals.append(self.a, try self.expr());
            }
            self.expectOp("}");
            return self.newExpr(.{ .dict = .{ .keys = try keys.toOwnedSlice(self.a), .vals = try vals.toOwnedSlice(self.a) } });
        }
        if (self.kw("for")) {
            const gens = try self.compFors();
            self.expectOp("}");
            return self.newExpr(.{ .comp = .{ .kind = .set, .elt = first, .key = null, .gens = gens } });
        }
        var elts: std.ArrayList(*ast.Expr) = .empty;
        try elts.append(self.a, first);
        if (self.acceptOp(",")) {
            while (!self.peekOp("}") and self.err_msg == null) {
                try elts.append(self.a, try self.expr());
                if (!self.acceptOp(",")) break;
            }
        }
        self.expectOp("}");
        return self.newExpr(.{ .set = try elts.toOwnedSlice(self.a) });
    }

    fn compFors(self: *Parser) ParseError![]ast.CompGen {
        var gens: std.ArrayList(ast.CompGen) = .empty;
        while (self.acceptKw("for")) {
            const target = try self.targetList();
            self.expectKw("in");
            const iter = try self.orExpr();
            var ifs: std.ArrayList(*ast.Expr) = .empty;
            while (self.acceptKw("if")) {
                try ifs.append(self.a, try self.orExpr());
            }
            try gens.append(self.a, .{ .target = target, .iter = iter, .ifs = try ifs.toOwnedSlice(self.a) });
        }
        return gens.toOwnedSlice(self.a);
    }

    fn subscript(self: *Parser) ParseError!*ast.Expr {
        var start: ?*ast.Expr = null;
        if (!self.peekOp(":") and !self.peekOp("]")) start = try self.expr();
        if (!self.acceptOp(":")) return start orelse self.newExpr(.{ .name = "" });
        var stop: ?*ast.Expr = null;
        if (!self.peekOp(":") and !self.peekOp("]")) stop = try self.expr();
        var step: ?*ast.Expr = null;
        if (self.acceptOp(":") and !self.peekOp("]")) step = try self.expr();
        return self.newExpr(.{ .slice = .{ .start = start, .stop = stop, .step = step } });
    }

    const ArgList = struct { args: []*ast.Expr, kwargs: []ast.Kwarg };

    fn argList(self: *Parser) ParseError!ArgList {
        var args: std.ArrayList(*ast.Expr) = .empty;
        var kwargs: std.ArrayList(ast.Kwarg) = .empty;
        if (self.peekOp(")")) return .{ .args = &.{}, .kwargs = &.{} };
        while (self.err_msg == null) {
            if (self.acceptOp("*") or self.acceptOp("**")) {
                self.fail("starred arguments are not supported in execute");
                return .{ .args = try args.toOwnedSlice(self.a), .kwargs = try kwargs.toOwnedSlice(self.a) };
            }
            if (self.peek(.ident) and self.looksKw()) {
                const name = self.advance().lit;
                self.expectOp("=");
                const v = try self.expr();
                try kwargs.append(self.a, .{ .name = name, .value = v });
            } else {
                if (kwargs.items.len > 0) {
                    self.fail("positional argument follows keyword argument");
                    return .{ .args = try args.toOwnedSlice(self.a), .kwargs = try kwargs.toOwnedSlice(self.a) };
                }
                const elt = try self.expr();
                if (self.kw("for")) {
                    if (args.items.len > 0) {
                        self.fail("Generator expression must be parenthesized");
                        return .{ .args = try args.toOwnedSlice(self.a), .kwargs = try kwargs.toOwnedSlice(self.a) };
                    }
                    const gens = try self.compFors();
                    try args.append(self.a, try self.newExpr(.{ .comp = .{ .kind = .gen, .elt = elt, .key = null, .gens = gens } }));
                    if (self.acceptOp(",") and !self.peekOp(")")) {
                        self.fail("Generator expression must be parenthesized");
                    }
                    break;
                }
                try args.append(self.a, elt);
            }
            if (!self.acceptOp(",")) break;
            if (self.peekOp(")")) break;
        }
        return .{ .args = try args.toOwnedSlice(self.a), .kwargs = try kwargs.toOwnedSlice(self.a) };
    }

    fn params(self: *Parser, end: []const u8) ParseError![]ast.Param {
        var ps: std.ArrayList(ast.Param) = .empty;
        if (self.peekOp(end)) return &.{};
        while (self.err_msg == null) {
            if (self.acceptOp("*") or self.acceptOp("**")) {
                self.fail("varargs are not supported in execute");
                return ps.toOwnedSlice(self.a);
            }
            const name = self.expectIdent();
            var def: ?*ast.Expr = null;
            if (self.acceptOp("=")) def = try self.ifExp();
            try ps.append(self.a, .{ .name = name, .def = def });
            if (!self.acceptOp(",")) break;
            if (self.peekOp(end)) break;
        }
        return ps.toOwnedSlice(self.a);
    }

    fn parseNum(self: *Parser, lit: []const u8) ParseError!*vmod.Value {
        return parseNumImpl(self.a, lit);
    }
};

var g_sub_err: []const u8 = "";

fn parseExprImpl(a: std.mem.Allocator, src: []const u8) ParseError!*ast.Expr {
    var lerr: []const u8 = "";
    const toks = lex.lexAll(a, src, &lerr) catch {
        g_sub_err = lerr;
        return error.Syntax;
    };
    var p = Parser{ .a = a, .toks = toks };
    const e = try p.expr();
    if (p.err_msg) |m| {
        g_sub_err = m;
        return error.Syntax;
    }
    return e;
}

pub fn parseNumImpl(a: std.mem.Allocator, lit: []const u8) ParseError!*vmod.Value {
    var clean: std.ArrayList(u8) = .empty;
    for (lit) |c| {
        if (c != '_') try clean.append(a, c);
    }
    const cleaned = clean.items;
    const has_dot_e = std.mem.indexOfAny(u8, cleaned, ".eE") != null;
    const has_prefix = std.mem.startsWith(u8, cleaned, "0x") or std.mem.startsWith(u8, cleaned, "0X");
    if (has_dot_e and !has_prefix) {
        const f = parseFloatGo(cleaned) catch return vmod.floatVal(a, 0);
        return vmod.floatVal(a, f);
    }
    var base: u8 = 10;
    var body: []const u8 = cleaned;
    if (std.mem.startsWith(u8, cleaned, "0x") or std.mem.startsWith(u8, cleaned, "0X")) {
        base = 16;
        body = cleaned[2..];
    } else if (std.mem.startsWith(u8, cleaned, "0o") or std.mem.startsWith(u8, cleaned, "0O")) {
        base = 8;
        body = cleaned[2..];
    } else if (std.mem.startsWith(u8, cleaned, "0b") or std.mem.startsWith(u8, cleaned, "0B")) {
        base = 2;
        body = cleaned[2..];
    }
    if (parseIntGo(i64, body, base)) |n| {
        return vmod.intVal(a, n);
    } else |_| {}
    const f = parseFloatGo(cleaned) catch return vmod.intVal(a, 0);
    return vmod.floatVal(a, f);
}

pub fn parseFloatGo(s: []const u8) !f64 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0) return error.Invalid;
    var body = t;
    var neg = false;
    if (body[0] == '+') {
        body = body[1..];
    } else if (body[0] == '-') {
        neg = true;
        body = body[1..];
    }
    if (std.ascii.eqlIgnoreCase(body, "inf") or std.ascii.eqlIgnoreCase(body, "infinity")) return if (neg) -std.math.inf(f64) else std.math.inf(f64);
    if (std.ascii.eqlIgnoreCase(body, "nan")) return std.math.nan(f64);
    if (body.len > 0 and body[0] == '_') return error.Invalid;
    const v = std.fmt.parseFloat(f64, t) catch return error.Invalid;
    return v;
}

/// Go strconv.ParseInt(base) semantics: optional sign, no empty body, full consumption.
pub fn parseIntGo(comptime T: type, s: []const u8, base: u8) !T {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0) return error.Invalid;
    var body = t;
    var neg = false;
    if (body[0] == '+') {
        body = body[1..];
    } else if (body[0] == '-') {
        neg = true;
        body = body[1..];
    }
    if (body.len == 0) return error.Invalid;
    var val: u64 = 0;
    for (body) |c| {
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'z' => c - 'a' + 10,
            'A'...'Z' => c - 'A' + 10,
            else => return error.Invalid,
        };
        if (d >= base) return error.Invalid;
        const mul = std.math.mul(u64, val, base) catch return error.Overflow;
        val = std.math.add(u64, mul, d) catch return error.Overflow;
    }
    if (neg) {
        if (val > @as(u64, @intCast(std.math.maxInt(T))) + 1) return error.Overflow;
        if (val == @as(u64, @intCast(std.math.maxInt(T))) + 1) return std.math.minInt(T);
        return -@as(T, @intCast(val));
    }
    if (val > std.math.maxInt(T)) return error.Overflow;
    return @intCast(val);
}

pub fn parse(a: std.mem.Allocator, src: []const u8, err_out: *[]const u8) ParseError![]*ast.Stmt {
    var lerr: []const u8 = "";
    const toks = lex.lexAll(a, src, &lerr) catch {
        err_out.* = lerr;
        return error.Syntax;
    };
    var p = Parser{ .a = a, .toks = toks };
    var body: std.ArrayList(*ast.Stmt) = .empty;
    p.skipNL();
    while (!p.peek(.eof) and p.err_msg == null) {
        try body.append(a, try p.stmt());
        p.skipNL();
    }
    if (p.err_msg) |m| {
        err_out.* = m;
        return error.Syntax;
    }
    return body.toOwnedSlice(a);
}

pub fn parseExprPublic(a: std.mem.Allocator, src: []const u8) ParseError!*ast.Expr {
    return parseExprImpl(a, src);
}

test "parse basic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var err: []const u8 = "";
    const body = try parse(a, "x = 1\ny = [i*i for i in range(5) if i % 2 == 0]\nreturn y\n", &err);
    try std.testing.expectEqual(@as(usize, 3), body.len);
    try std.testing.expectError(error.Syntax, parse(a, "import os\n", &err));
    try std.testing.expect(std.mem.indexOf(u8, err, "imports are not allowed") != null);
}
