//! Code Mode validation (port of interp.go validateSource).
const std = @import("std");
const lex = @import("lex.zig");

pub const ValErr = struct {
    msg: []const u8 = "",
};

pub fn validate(a: std.mem.Allocator, code: []const u8) ?[]const u8 {
    return validateSource(a, code, 0);
}

fn validateSource(a: std.mem.Allocator, code: []const u8, depth: usize) ?[]const u8 {
    if (depth > 8) return "f-string expression is too deeply nested";
    var lerr: []const u8 = "";
    const toks = lex.lexAll(a, code, &lerr) catch return lerr;
    for (toks, 0..) |tok, i| {
        if (tok.k == .fstr) {
            const exprs = lex.fstringExprs(a, tok.lit) catch return lex.last_fstring_error;
            for (exprs) |expr| {
                if (validateSource(a, expr, depth + 1)) |e| return e;
            }
        }
        if (tok.k != .ident) continue;
        if (std.mem.eql(u8, tok.lit, "import")) return "imports are not allowed in execute; use tools.*, json, or re instead";
        if (std.mem.eql(u8, tok.lit, "from")) {
            var j = i + 1;
            while (j < toks.len) : (j += 1) {
                const tj = toks[j];
                if (tj.k == .nl or tj.k == .indent or tj.k == .dedent) continue;
                if (tj.k == .ident and std.mem.eql(u8, tj.lit, "import")) return "imports are not allowed in execute; use tools.*, json, or re instead";
                break;
            }
        }
        if (std.mem.startsWith(u8, tok.lit, "_") and i > 0 and toks[i - 1].k == .op and std.mem.eql(u8, toks[i - 1].lit, ".")) {
            return std.fmt.allocPrint(a, "access to private attribute '{s}' is not allowed in execute", .{tok.lit}) catch "private attribute";
        }
        if (std.mem.startsWith(u8, tok.lit, "__")) {
            if (i > 0 and toks[i - 1].k == .ident and std.mem.eql(u8, toks[i - 1].lit, "def")) {
                return std.fmt.allocPrint(a, "dunder function name '{s}' is not allowed in execute", .{tok.lit}) catch "dunder name";
            }
            if (i > 0 and toks[i - 1].k == .ident and std.mem.eql(u8, toks[i - 1].lit, "class")) {
                return std.fmt.allocPrint(a, "dunder class name '{s}' is not allowed in execute", .{tok.lit}) catch "dunder name";
            }
            return std.fmt.allocPrint(a, "access to dunder name '{s}' is not allowed in execute", .{tok.lit}) catch "dunder name";
        }
    }
    return null;
}

test "validate blocks imports and private names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        "import os\nreturn os.name",
        "return __import__('os').name",
        "return tools.read_file.__closure__",
        "return tools._runtime",
        "return (1).__class__",
    };
    for (bad) |code| {
        try std.testing.expect(validate(a, code) != null);
    }
    try std.testing.expect(validate(a, "return json.loads(json.dumps({'ok': True}))") == null);
}
