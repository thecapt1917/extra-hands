//! Python-subset lexer (port of py_lex.go).
const std = @import("std");
const unicode = @import("unicode.zig");

pub const TKind = enum {
    eof,
    nl,
    indent,
    dedent,
    ident,
    num,
    str,
    fstr,
    op,
};

pub const Token = struct {
    k: TKind,
    lit: []const u8 = "",
    line: usize = 1,
};

pub const LexError = struct {
    msg: []const u8 = "",
};

pub const Lexer = struct {
    a: std.mem.Allocator,
    src: []const u8,
    i: usize = 0,
    line: usize = 1,
    line_start: bool = true,
    indents: std.ArrayList(usize) = .empty,
    queue: std.ArrayList(Token) = .empty,
    queue_head: usize = 0,
    paren: usize = 0,
    err: ?[]const u8 = null,

    fn popQueue(self: *Lexer) ?Token {
        if (self.queue_head < self.queue.items.len) {
            const t = self.queue.items[self.queue_head];
            self.queue_head += 1;
            return t;
        }
        return null;
    }

    fn queueLen(self: *Lexer) usize {
        return self.queue.items.len - self.queue_head;
    }

    pub fn next(self: *Lexer) !Token {
        if (self.popQueue()) |t| return t;
        if (self.err != null) return .{ .k = .eof, .line = self.line };
        while (true) {
            if (self.i >= self.src.len) {
                while (self.indents.items.len > 1) {
                    _ = self.indents.pop();
                    try self.queue.append(self.a, .{ .k = .dedent, .line = self.line });
                }
                if (self.popQueue()) |t| {
                    try self.queue.append(self.a, .{ .k = .eof, .line = self.line });
                    return t;
                }
                return .{ .k = .eof, .line = self.line };
            }
            if (self.line_start and self.paren == 0) {
                self.line_start = false;
                const res = self.measureIndent();
                if (res.blank) continue;
                if (self.queueIndent(res.col)) |e| {
                    self.err = e.msg;
                    return .{ .k = .eof, .line = self.line };
                }
                if (self.popQueue()) |t| return t;
            }
            self.skipSpaces();
            if (self.i >= self.src.len) continue;
            const c = self.src[self.i];
            if (c == '#') {
                while (self.i < self.src.len and self.src[self.i] != '\n') self.i += 1;
                continue;
            }
            if (c == '\\' and self.i + 1 < self.src.len and (self.src[self.i + 1] == '\n' or self.src[self.i + 1] == '\r')) {
                self.i += 1;
                if (self.src[self.i] == '\r') self.i += 1;
                if (self.i < self.src.len and self.src[self.i] == '\n') {
                    self.i += 1;
                    self.line += 1;
                }
                continue;
            }
            if (c == '\r') {
                self.i += 1;
                continue;
            }
            if (c == '\n') {
                self.i += 1;
                self.line += 1;
                if (self.paren == 0) {
                    self.line_start = true;
                    return .{ .k = .nl, .line = self.line - 1 };
                }
                continue;
            }
            return try self.readToken();
        }
    }

    const IndentRes = struct { col: usize = 0, blank: bool = false };

    fn measureIndent(self: *Lexer) IndentRes {
        var col: usize = 0;
        var j = self.i;
        while (j < self.src.len) {
            switch (self.src[j]) {
                ' ' => {
                    col += 1;
                    j += 1;
                },
                '\t' => {
                    col += 8 - (col % 8);
                    j += 1;
                },
                else => break,
            }
        }
        if (j >= self.src.len or self.src[j] == '\n' or self.src[j] == '\r' or self.src[j] == '#') {
            while (j < self.src.len and self.src[j] != '\n') j += 1;
            if (j < self.src.len and self.src[j] == '\n') {
                j += 1;
                self.line += 1;
            }
            self.i = j;
            return .{ .col = 0, .blank = true };
        }
        self.i = j;
        return .{ .col = col, .blank = false };
    }

    fn queueIndent(self: *Lexer, col: usize) ?LexError {
        const top = self.indents.items[self.indents.items.len - 1];
        if (col == top) return null;
        if (col > top) {
            self.indents.append(self.a, col) catch return .{ .msg = "out of memory" };
            self.queue.append(self.a, .{ .k = .indent, .line = self.line }) catch return .{ .msg = "out of memory" };
            return null;
        }
        while (col < self.indents.items[self.indents.items.len - 1]) {
            _ = self.indents.pop();
            self.queue.append(self.a, .{ .k = .dedent, .line = self.line }) catch return .{ .msg = "out of memory" };
        }
        if (col != self.indents.items[self.indents.items.len - 1]) {
            return .{ .msg = "inconsistent indent" };
        }
        return null;
    }

    fn skipSpaces(self: *Lexer) void {
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (c == ' ' or c == '\t' or c == 0x0c) {
                self.i += 1;
                continue;
            }
            return;
        }
    }

    fn readToken(self: *Lexer) !Token {
        const line = self.line;
        const c = self.src[self.i];
        if (isIdentStart(c)) {
            const start = self.i;
            self.i += 1;
            while (self.i < self.src.len and isIdentCont(self.src[self.i])) self.i += 1;
            const word = self.src[start..self.i];
            if (self.i < self.src.len and (self.src[self.i] == '\'' or self.src[self.i] == '"')) {
                if (stringPrefix(word)) |pfx| {
                    return self.readString(pfx.raw, pfx.fstr, line);
                }
            }
            return .{ .k = .ident, .lit = word, .line = line };
        }
        if (c == '\'' or c == '"') {
            return self.readString(false, false, line);
        }
        if (c == '.' and self.i + 1 < self.src.len and isDigit(self.src[self.i + 1])) {
            return self.readNumber(line);
        }
        if (isDigit(c)) {
            return self.readNumber(line);
        }
        const ops = [_][]const u8{
            "**=", "//=", "<<=", ">>=", "**", "//", "<<", ">>", "==", "!=", "<=", ">=",
            "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "->", ":=",
        };
        for (ops) |op| {
            if (std.mem.startsWith(u8, self.src[self.i..], op)) {
                self.i += op.len;
                return .{ .k = .op, .lit = op, .line = line };
            }
        }
        self.i += 1;
        switch (c) {
            '(', '[', '{' => self.paren += 1,
            ')', ']', '}' => if (self.paren > 0) {
                self.paren -= 1;
            },
            else => {},
        }
        const lit = self.src[self.i - 1 .. self.i];
        return .{ .k = .op, .lit = lit, .line = line };
    }

    fn readNumber(self: *Lexer, line: usize) Token {
        const start = self.i;
        if (self.src[self.i] == '.') {
            self.i += 1;
            while (self.i < self.src.len and isDigit(self.src[self.i])) self.i += 1;
            return .{ .k = .num, .lit = self.src[start..self.i], .line = line };
        }
        if (self.src[self.i] == '0' and self.i + 1 < self.src.len) {
            switch (self.src[self.i + 1]) {
                'x', 'X', 'o', 'O', 'b', 'B' => {
                    self.i += 2;
                    while (self.i < self.src.len and (isHex(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
                    return .{ .k = .num, .lit = self.src[start..self.i], .line = line };
                },
                else => {},
            }
        }
        while (self.i < self.src.len and (isDigit(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
        if (self.i < self.src.len and self.src[self.i] == '.' and (self.i + 1 >= self.src.len or self.src[self.i + 1] != '.')) {
            if (self.i + 1 >= self.src.len or !isIdentStart(self.src[self.i + 1])) {
                self.i += 1;
                while (self.i < self.src.len and (isDigit(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
            }
        }
        if (self.i < self.src.len and (self.src[self.i] == 'e' or self.src[self.i] == 'E')) {
            self.i += 1;
            if (self.i < self.src.len and (self.src[self.i] == '+' or self.src[self.i] == '-')) self.i += 1;
            while (self.i < self.src.len and (isDigit(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
        }
        return .{ .k = .num, .lit = self.src[start..self.i], .line = line };
    }

    fn readString(self: *Lexer, raw: bool, fstr: bool, line: usize) !Token {
        const q = self.src[self.i];
        var end_len: usize = 1;
        if (self.i + 3 <= self.src.len and self.src[self.i] == q and self.src[self.i + 1] == q and self.src[self.i + 2] == q) {
            end_len = 3;
        }
        self.i += end_len;
        var b: std.ArrayList(u8) = .empty;
        var depth: usize = 0;
        while (self.i < self.src.len) {
            const matches_end = depth == 0 and self.i + end_len <= self.src.len and blk: {
                for (0..end_len) |k| {
                    if (self.src[self.i + k] != q) break :blk false;
                }
                break :blk true;
            };
            if (matches_end) {
                self.i += end_len;
                if (fstr) return .{ .k = .fstr, .lit = try b.toOwnedSlice(self.a), .line = line };
                return .{ .k = .str, .lit = try b.toOwnedSlice(self.a), .line = line };
            }
            const c = self.src[self.i];
            if (fstr and depth == 0 and c == '{') {
                if (self.i + 1 < self.src.len and self.src[self.i + 1] == '{') {
                    try b.appendSlice(self.a, "{{");
                    self.i += 2;
                    continue;
                }
                try b.append(self.a, '{');
                depth = 1;
                self.i += 1;
                continue;
            }
            if (fstr and depth == 0 and c == '}') {
                if (self.i + 1 < self.src.len and self.src[self.i + 1] == '}') {
                    try b.appendSlice(self.a, "}}");
                    self.i += 2;
                    continue;
                }
                self.err = "f-string: single '}' is not allowed";
                return .{ .k = .eof, .line = line };
            }
            if (fstr and depth > 0) {
                if (c == '\'' or c == '"') {
                    try b.append(self.a, c);
                    self.i += 1;
                    self.copyInnerString(&b, c);
                    continue;
                }
                if (c == '{') {
                    depth += 1;
                } else if (c == '}') {
                    depth -= 1;
                }
                if (c == '\n') self.line += 1;
                try b.append(self.a, c);
                self.i += 1;
                continue;
            }
            if (c == '\\' and !raw) {
                self.i += 1;
                if (self.i >= self.src.len) break;
                const esc = self.src[self.i];
                self.i += 1;
                switch (esc) {
                    'n' => try b.append(self.a, '\n'),
                    't' => try b.append(self.a, '\t'),
                    'r' => try b.append(self.a, '\r'),
                    '\\', '\'', '"' => try b.append(self.a, esc),
                    'a' => try b.append(self.a, 0x07),
                    'b' => try b.append(self.a, 0x08),
                    'f' => try b.append(self.a, 0x0c),
                    'v' => try b.append(self.a, 0x0b),
                    '\n' => self.line += 1,
                    '\r' => {
                        if (self.i < self.src.len and self.src[self.i] == '\n') self.i += 1;
                        self.line += 1;
                    },
                    'x' => try b.append(self.a, @truncate(self.readHex(2))),
                    'u' => {
                        const r: u21 = @intCast(self.readHex(4));
                        try unicode.appendRune(&b, self.a, r);
                    },
                    'U' => {
                        const r: u21 = @intCast(self.readHex(8));
                        try unicode.appendRune(&b, self.a, r);
                    },
                    else => try b.append(self.a, esc),
                }
                continue;
            }
            if (c == '\n') self.line += 1;
            try b.append(self.a, c);
            self.i += 1;
        }
        self.err = "unterminated string";
        return .{ .k = .eof, .line = line };
    }

    fn copyInnerString(self: *Lexer, b: *std.ArrayList(u8), q: u8) void {
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            b.append(self.a, c) catch return;
            self.i += 1;
            if (c == '\\' and self.i < self.src.len) {
                b.append(self.a, self.src[self.i]) catch return;
                self.i += 1;
                continue;
            }
            if (c == q) return;
            if (c == '\n') self.line += 1;
        }
    }

    fn readHex(self: *Lexer, n: usize) u32 {
        var v: u32 = 0;
        var k: usize = 0;
        while (k < n and self.i < self.src.len and isHex(self.src[self.i])) : (k += 1) {
            v = (v << 4) | hexVal(self.src[self.i]);
            self.i += 1;
        }
        return v;
    }
};

pub fn lexAll(a: std.mem.Allocator, src: []const u8, err_out: *[]const u8) ![]Token {
    var l = Lexer{ .a = a, .src = src };
    try l.indents.append(a, 0);
    var out: std.ArrayList(Token) = .empty;
    while (true) {
        const t = try l.next();
        if (l.err) |e| {
            err_out.* = e;
            return error.Syntax;
        }
        try out.append(a, t);
        if (t.k == .eof) return out.toOwnedSlice(a);
        if (out.items.len > 100000) {
            err_out.* = "program is too large";
            return error.Syntax;
        }
    }
}

pub fn isIdentStart(c: u8) bool {
    return c == '_' or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c >= 0x80;
}

pub fn isIdentCont(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHex(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn hexVal(c: u8) u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return @as(u32, c - 'a') + 10;
    return @as(u32, c - 'A') + 10;
}

pub const StringPrefix = struct { raw: bool, fstr: bool };

pub fn stringPrefix(word: []const u8) ?StringPrefix {
    var lower_buf: [8]u8 = undefined;
    if (word.len > lower_buf.len) return null;
    for (word, 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const low = lower_buf[0..word.len];
    const ok = std.mem.eql(u8, low, "r") or std.mem.eql(u8, low, "u") or std.mem.eql(u8, low, "f") or
        std.mem.eql(u8, low, "fr") or std.mem.eql(u8, low, "rf") or std.mem.eql(u8, low, "b") or
        std.mem.eql(u8, low, "br") or std.mem.eql(u8, low, "rb");
    if (!ok) return null;
    return .{
        .raw = std.mem.indexOfScalar(u8, low, 'r') != null,
        .fstr = std.mem.indexOfScalar(u8, low, 'f') != null,
    };
}

pub const FPiece = struct {
    lit: []const u8 = "",
    expr: []const u8 = "",
    conv: []const u8 = "",
    spec: []const u8 = "",
};

pub fn fstringExprs(a: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    const parts = try splitF(a, body);
    var out: std.ArrayList([]const u8) = .empty;
    for (parts) |p| {
        if (p.expr.len > 0) try out.append(a, p.expr);
    }
    return out.toOwnedSlice(a);
}

pub fn splitF(a: std.mem.Allocator, body: []const u8) ![]FPiece {
    var parts: std.ArrayList(FPiece) = .empty;
    var lit: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '{' and i + 1 < body.len and body[i + 1] == '{') {
            try lit.append(a, '{');
            i += 2;
            continue;
        }
        if (body[i] == '}' and i + 1 < body.len and body[i + 1] == '}') {
            try lit.append(a, '}');
            i += 2;
            continue;
        }
        if (body[i] != '{') {
            try lit.append(a, body[i]);
            i += 1;
            continue;
        }
        if (lit.items.len > 0) {
            try parts.append(a, .{ .lit = try lit.toOwnedSlice(a) });
        }
        i += 1;
        const scan = try scanFExpr(a, body, i);
        try parts.append(a, .{ .expr = scan.expr, .conv = scan.conv, .spec = scan.spec });
        i = scan.next;
    }
    if (lit.items.len > 0) {
        try parts.append(a, .{ .lit = try lit.toOwnedSlice(a) });
    }
    return parts.toOwnedSlice(a);
}

const FScan = struct { expr: []const u8, conv: []const u8, spec: []const u8, next: usize };

/// Returns error.FString with the message stored in `err_out`.
pub var last_fstring_error: []const u8 = "";

fn scanFExpr(a: std.mem.Allocator, body: []const u8, start_i: usize) !FScan {
    _ = a;
    var i = start_i;
    const start = i;
    var depth: isize = 1;
    var quote: u8 = 0;
    var expr_end: ?usize = null;
    var conv: []const u8 = "";
    var spec: []const u8 = "";
    while (i < body.len) {
        var c = body[i];
        if (quote != 0) {
            if (c == 0x5c and i + 1 < body.len) {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == 0x27 or c == '"') {
            quote = c;
            i += 1;
            continue;
        }
        if (c == '{') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == '}') {
            depth -= 1;
            i += 1;
            if (depth == 0) {
                const end = expr_end orelse (i - 1);
                const expr = std.mem.trim(u8, body[start..end], " \t\r\n");
                if (expr.len == 0) {
                    last_fstring_error = "f-string: empty expression";
                    return error.FString;
                }
                return .{ .expr = expr, .conv = conv, .spec = spec, .next = i };
            }
            continue;
        }
        if (depth == 1 and c == '!' and expr_end == null) {
            if (i + 1 < body.len and body[i + 1] == '=') {
                i += 2;
                continue;
            }
            expr_end = i;
            i += 1;
            if (i >= body.len or (body[i] != 's' and body[i] != 'r' and body[i] != 'a')) {
                last_fstring_error = "f-string: invalid conversion character: expected 's', 'r', or 'a'";
                return error.FString;
            }
            conv = body[i .. i + 1];
            i += 1;
            if (i < body.len and body[i] == ':') {
                c = ':';
            } else if (i < body.len and body[i] == '}') {
                continue;
            } else {
                last_fstring_error = "f-string: expecting '}'";
                return error.FString;
            }
        }
        if (depth == 1 and c == ':' and (expr_end == null or spec.len == 0)) {
            if (expr_end == null) expr_end = i;
            i += 1;
            const spec_start = i;
            while (i < body.len and depth > 0) {
                if (quote != 0) {
                    i += 1;
                    continue;
                }
                if (body[i] == '{') {
                    depth += 1;
                } else if (body[i] == '}') {
                    depth -= 1;
                    if (depth == 0) break;
                }
                i += 1;
            }
            spec = body[spec_start..i];
            continue;
        }
        i += 1;
    }
    last_fstring_error = "f-string: expecting '}'";
    return error.FString;
}

test "lexer basics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var err: []const u8 = "";
    const toks = try lexAll(a, "def f(x):\n    return x + 1\n", &err);
    try std.testing.expect(toks.len > 5);
    const parts = try splitF(a, "a={1+2}y={x!r}");
    try std.testing.expectEqual(@as(usize, 4), parts.len);
    try std.testing.expectEqualStrings("1+2", parts[1].expr);
    try std.testing.expectEqualStrings("x", parts[3].expr);
    try std.testing.expectEqualStrings("r", parts[3].conv);
    try std.testing.expectError(error.FString, splitF(a, "{x:>3}"));
}
