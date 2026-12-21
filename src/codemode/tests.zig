const std = @import("std");
const interp_mod = @import("interp.zig");
const vmod = @import("value.zig");
const eval_mod = @import("eval.zig");

test {
    _ = @import("unicode.zig");
    _ = @import("value.zig");
    _ = @import("lex.zig");
    _ = @import("parse.zig");
    _ = @import("validate.zig");
    _ = eval_mod;
}

fn reprProgram(a: std.mem.Allocator, code: []const u8) []const u8 {
    const r = interp_mod.exec(a, code);
    switch (r) {
        .err => |e| {
            const msg = std.fmt.allocPrint(a, "error: {s}", .{e}) catch "error";
            return msg;
        },
        .ok => |v| {
            if (v == null) return "None";
            return vmod.reprVal(a, v) catch "repr error";
        },
    }
}

fn expectRepr(code: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = reprProgram(a, code);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("code: {s}\nwant: {s}\ngot:  {s}\n", .{ code, want, got });
        return error.TestExpectedEqual;
    }
}

test "python parity: language semantics" {
    const cases = [_]struct { code: []const u8, want: []const u8 }{
        .{ .code = "return [i*i for i in range(5) if i % 2 == 0]", .want = "[0, 4, 16]" },
        .{ .code = "return sorted({i for i in range(4) if i})", .want = "[1, 2, 3]" },
        .{ .code = "xs = []\nfor i in range(3):\n    xs.append(i)\nreturn xs", .want = "[0, 1, 2]" },
        .{ .code = "total = 0\nfor a, b in zip([1, 2], [10, 20]):\n    total += a + b\nreturn total", .want = "33" },
        .{ .code = "try:\n    x = 1 / 0\nexcept ZeroDivisionError:\n    x = 'z'\nreturn x", .want = "'z'" },
        .{ .code = "try:\n    x = int('nope')\nexcept ValueError as err:\n    x = str(err)\nelse:\n    x = 'ok'\nreturn x", .want = "\"invalid literal for int() with base 10: 'nope'\"" },
        .{ .code = "hit = ''\ntry:\n    hit += 't'\nfinally:\n    hit += 'f'\nreturn hit", .want = "'tf'" },
        .{ .code = "return f'n={1 + 2}'", .want = "'n=3'" },
        .{ .code = "return f'{\"ab\"!r}'", .want = "\"'ab'\"" },
        .{ .code = "return f'{{ok}} {2 * 3}'", .want = "'{ok} 6'" },
        .{ .code = "return sum(i for i in range(4))", .want = "6" },
        .{ .code = "return sorted([3, 1, 2], reverse=True)", .want = "[3, 2, 1]" },
        .{ .code = "return sorted(['bb', 'a', 'ccc'], key=lambda s: len(s))", .want = "['a', 'bb', 'ccc']" },
        .{ .code = "return list(enumerate(['a', 'b']))", .want = "[(0, 'a'), (1, 'b')]" },
        .{ .code = "return [a + b for a, b in zip('ab', 'cd')]", .want = "['ac', 'bd']" },
        .{ .code = "return list(map(lambda n: n * 2, range(3)))", .want = "[0, 2, 4]" },
        .{ .code = "return list(filter(None, [0, 1, '', 'x']))", .want = "[1, 'x']" },
        .{ .code = "return [abs(n) for n in (-2, 3)]", .want = "[2, 3]" },
        .{ .code = "return (min(3, 1, 2), max([4, 9, 1]))", .want = "(1, 9)" },
        .{ .code = "return (divmod(7, 3), pow(2, 5), round(1.25, 1))", .want = "((2, 1), 32, 1.2)" },
        .{ .code = "return (round(5), round(5, 2), round(125, -1))", .want = "(5, 5, 120)" },
        .{ .code = "await sleep(0)\nreturn 1", .want = "1" },
        .{ .code = "return (chr(65), ord('B'), isinstance(True, int))", .want = "('A', 66, True)" },
        .{ .code = "return 'abcdef'[1:4] + '|' + 'abcdef'[::-1]", .want = "'bcd|fedcba'" },
        .{ .code = "return {'a': 1, 'b': 2}.get('c', 0)", .want = "0" },
        .{ .code = "found = re.search(r'(\\d+)', 'id 42')\nreturn found.group(1)", .want = "'42'" },
        .{ .code = "return re.sub(r'a+', 'b', 'caaad')", .want = "'cbd'" },
        .{ .code = "return re.escape('a.b')", .want = "'a\\\\.b'" },
        .{ .code = "def double(n):\n    return n * 2\nreturn [double(i) for i in range(3)]", .want = "[0, 2, 4]" },
        .{ .code = "async def add(n):\n    return n + 1\nreturn await add(4)", .want = "5" },
        .{ .code = "return json.loads(json.dumps({'ok': True, 'n': [1, 2]}))", .want = "{'ok': True, 'n': [1, 2]}" },
        .{ .code = "words = 'a b'.split()\nreturn ' '.join(words).upper()", .want = "'A B'" },
        .{ .code = "xs = [1, 2, 3]\nxs[0] = 9\nreturn xs", .want = "[9, 2, 3]" },
        .{ .code = "n = 0\nwhile n < 3:\n    n += 1\nreturn n", .want = "3" },
        .{ .code = "seen = []\nfor i in range(4):\n    if i == 2:\n        break\n    seen.append(i)\nreturn seen", .want = "[0, 1]" },
        .{ .code = "return (1 < 2 < 3, not 0, None is None, 'a' in 'cat')", .want = "(True, True, True, True)" },
        .{ .code = "return [(x, y) for x in range(2) for y in range(2)]", .want = "[(0, 0), (0, 1), (1, 0), (1, 1)]" },
        .{ .code = "return (lambda x: x + 1)(4)", .want = "5" },
        .{ .code = "n = 0\nfor i in range(3):\n    if i == 1:\n        continue\n    n += i\nreturn n", .want = "2" },
    };
    for (cases) |c| try expectRepr(c.code, c.want);
}

test "python parity: validation and f-string 3.10" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(reprProgram(a, "import os\nreturn os.name").len > 0);
    try std.testing.expect(std.mem.startsWith(u8, reprProgram(a, "import os\nreturn os.name"), "error: "));
    // f-string conversion rejects spaced flags like CPython 3.10
    try expectRepr("return f'{\"ab\"!r}'", "\"'ab'\"");
    try expectRepr("return f'{1!=2}'", "'True'");
    try std.testing.expect(std.mem.startsWith(u8, reprProgram(a, "return f'{x!r }'"), "error: f-string: expecting '}'"));
}
