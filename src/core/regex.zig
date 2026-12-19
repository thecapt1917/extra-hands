const std = @import("std");

/// Compact pure-Zig regex matcher supporting:
/// `.`, `^`, `$`, `*`, `+`, `?`, `|`, `[abc]`, `[^abc]`, `[a-z]`,
/// `\d`, `\D`, `\w`, `\W`, `\s`, `\S`, escapes, and `(...)` groups.
/// Uses a bounded step budget to prevent catastrophic backtracking (ReDoS).
pub const Error = error{
    InvalidPattern,
    StepBudgetExceeded,
    OutOfMemory,
};

const max_steps: usize = 200_000;

pub const Regex = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    case_insensitive: bool,

    pub fn compile(allocator: std.mem.Allocator, pattern: []const u8, case_insensitive: bool) Error!Regex {
        try validateSyntax(pattern);
        return .{
            .allocator = allocator,
            .pattern = pattern,
            .case_insensitive = case_insensitive,
        };
    }

    /// Returns true if the pattern matches anywhere in `text`.
    pub fn isMatch(self: Regex, text: []const u8) Error!bool {
        var steps: usize = 0;
        // Fast path for anchored start.
        if (self.pattern.len > 0 and self.pattern[0] == '^' and !hasTopLevelPipe(self.pattern)) {
            return matchAlt(self.allocator, self.pattern, text, 0, self.case_insensitive, &steps);
        }
        var start: usize = 0;
        while (start <= text.len) : (start += 1) {
            if (try matchAlt(self.allocator, self.pattern, text, start, self.case_insensitive, &steps)) {
                return true;
            }
            if (start == text.len) break;
        }
        return false;
    }
};

fn hasTopLevelPipe(pat: []const u8) bool {
    var depth: usize = 0;
    var in_class = false;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        const c = pat[i];
        if (c == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (in_class) {
            if (c == ']') in_class = false;
            continue;
        }
        if (c == '[') in_class = true else if (c == '(') depth += 1 else if (c == ')') {
            if (depth > 0) depth -= 1;
        } else if (c == '|' and depth == 0) return true;
    }
    return false;
}

fn validateSyntax(pat: []const u8) Error!void {
    var paren_depth: usize = 0;
    var in_class = false;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        const c = pat[i];
        if (c == '\\') {
            if (i + 1 >= pat.len) return error.InvalidPattern;
            i += 1;
            continue;
        }
        if (in_class) {
            if (c == ']') in_class = false;
            continue;
        }
        switch (c) {
            '[' => in_class = true,
            ']' => {},
            '(' => paren_depth += 1,
            ')' => {
                if (paren_depth == 0) return error.InvalidPattern;
                paren_depth -= 1;
            },
            '*', '+', '?' => {
                if (i == 0 or pat[i - 1] == '|' or pat[i - 1] == '(') return error.InvalidPattern;
            },
            else => {},
        }
    }
    if (in_class or paren_depth != 0) return error.InvalidPattern;
}

fn eqChar(a: u8, b: u8, ci: bool) bool {
    if (!ci) return a == b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn matchClassEscape(esc: u8, ch: u8) bool {
    return switch (esc) {
        'd' => std.ascii.isDigit(ch),
        'D' => !std.ascii.isDigit(ch),
        'w' => std.ascii.isAlphanumeric(ch) or ch == '_',
        'W' => !(std.ascii.isAlphanumeric(ch) or ch == '_'),
        's' => ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == 0x0B or ch == 0x0C,
        'S' => !(ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == 0x0B or ch == 0x0C),
        else => false,
    };
}

fn isEscapeClass(esc: u8) bool {
    return switch (esc) {
        'd', 'D', 'w', 'W', 's', 'S' => true,
        else => false,
    };
}

/// Finds the end index (exclusive) of the matching `)` for `pat[open_idx] == '('`.
fn findClosingParen(pat: []const u8, open_idx: usize) usize {
    var depth: usize = 1;
    var in_class = false;
    var i = open_idx + 1;
    while (i < pat.len) : (i += 1) {
        const c = pat[i];
        if (c == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (in_class) {
            if (c == ']') in_class = false;
            continue;
        }
        if (c == '[') in_class = true else if (c == '(') depth += 1 else if (c == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return pat.len;
}

/// Finds the end index (exclusive) of the matching `]` for `pat[open_idx] == '['`.
fn findClosingBracket(pat: []const u8, open_idx: usize) usize {
    var i = open_idx + 1;
    if (i < pat.len and pat[i] == '^') i += 1;
    if (i < pat.len and pat[i] == ']') i += 1;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (pat[i] == ']') return i;
    }
    return pat.len;
}

fn matchBracket(class_body: []const u8, ch: u8, ci: bool) bool {
    var body = class_body;
    var negated = false;
    if (body.len > 0 and body[0] == '^') {
        negated = true;
        body = body[1..];
    }
    var matched = false;
    var i: usize = 0;
    while (i < body.len) {
        var c1: u8 = body[i];
        if (c1 == '\\' and i + 1 < body.len) {
            const esc = body[i + 1];
            if (isEscapeClass(esc)) {
                if (matchClassEscape(esc, ch)) matched = true;
                i += 2;
                continue;
            }
            c1 = esc;
            i += 2;
        } else {
            i += 1;
        }
        if (i + 1 < body.len and body[i] == '-') {
            var c2: u8 = body[i + 1];
            var next_i = i + 2;
            if (c2 == '\\' and i + 2 < body.len) {
                c2 = body[i + 2];
                next_i = i + 3;
            }
            const lo = if (ci) std.ascii.toLower(c1) else c1;
            const hi = if (ci) std.ascii.toLower(c2) else c2;
            const target = if (ci) std.ascii.toLower(ch) else ch;
            if (target >= lo and target <= hi) matched = true;
            i = next_i;
        } else {
            if (eqChar(c1, ch, ci)) matched = true;
        }
    }
    return if (negated) !matched else matched;
}

fn matchAtom(pat: []const u8, ch: u8, ci: bool) bool {
    if (pat.len == 0) return false;
    if (pat[0] == '.') return ch != '\n';
    if (pat[0] == '\\' and pat.len >= 2) {
        if (isEscapeClass(pat[1])) return matchClassEscape(pat[1], ch);
        return eqChar(pat[1], ch, ci);
    }
    if (pat[0] == '[') {
        const close = findClosingBracket(pat, 0);
        return matchBracket(pat[1..close], ch, ci);
    }
    return eqChar(pat[0], ch, ci);
}

fn atomLen(pat: []const u8) usize {
    if (pat.len == 0) return 0;
    if (pat[0] == '\\' and pat.len >= 2) return 2;
    if (pat[0] == '[') {
        const close = findClosingBracket(pat, 0);
        return @min(pat.len, close + 1);
    }
    if (pat[0] == '(') {
        const close = findClosingParen(pat, 0);
        return @min(pat.len, close + 1);
    }
    return 1;
}

fn matchAlt(allocator: std.mem.Allocator, pat: []const u8, text: []const u8, pos: usize, ci: bool, steps: *usize) Error!bool {
    var depth: usize = 0;
    var in_class = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        const c = pat[i];
        if (c == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (in_class) {
            if (c == ']') in_class = false;
            continue;
        }
        if (c == '[') in_class = true else if (c == '(') depth += 1 else if (c == ')') {
            if (depth > 0) depth -= 1;
        } else if (c == '|' and depth == 0) {
            if (try matchSeq(allocator, pat[start..i], text, pos, ci, steps)) return true;
            start = i + 1;
        }
    }
    return matchSeq(allocator, pat[start..], text, pos, ci, steps);
}

fn matchSeq(allocator: std.mem.Allocator, pat: []const u8, text: []const u8, pos: usize, ci: bool, steps: *usize) Error!bool {
    steps.* += 1;
    if (steps.* > max_steps) return error.StepBudgetExceeded;
    if (pat.len == 0) return true;

    if (pat[0] == '^') {
        if (pos != 0) return false;
        return matchSeq(allocator, pat[1..], text, pos, ci, steps);
    }
    if (pat[0] == '$') {
        if (pos != text.len) return false;
        return matchSeq(allocator, pat[1..], text, pos, ci, steps);
    }

    const alen = atomLen(pat);
    const atom = pat[0..alen];
    const has_quant = alen < pat.len and (pat[alen] == '*' or pat[alen] == '+' or pat[alen] == '?');
    const quant: u8 = if (has_quant) pat[alen] else 0;
    const rest = if (has_quant) pat[alen + 1 ..] else pat[alen..];

    if (atom[0] == '(') {
        const inner = atom[1 .. atom.len - 1];
        if (quant == 0) {
            return matchGroupOnce(allocator, inner, rest, text, pos, ci, steps);
        }
        if (quant == '?') {
            if (try matchGroupOnce(allocator, inner, rest, text, pos, ci, steps)) return true;
            return matchSeq(allocator, rest, text, pos, ci, steps);
        }
        // Simple greedy match for group + * or +: try matching rest at pos first for *, else consume.
        if (quant == '*') {
            if (try matchSeq(allocator, rest, text, pos, ci, steps)) return true;
            return matchGroupRepeat(allocator, inner, pat, rest, text, pos, ci, steps);
        }
        return matchGroupRepeat(allocator, inner, pat, rest, text, pos, ci, steps);
    }

    if (quant == 0) {
        if (pos >= text.len) return false;
        if (!matchAtom(atom, text[pos], ci)) return false;
        return matchSeq(allocator, rest, text, pos + 1, ci, steps);
    }
    if (quant == '?') {
        if (pos < text.len and matchAtom(atom, text[pos], ci)) {
            if (try matchSeq(allocator, rest, text, pos + 1, ci, steps)) return true;
        }
        return matchSeq(allocator, rest, text, pos, ci, steps);
    }
    const min_rep: usize = if (quant == '+') 1 else 0;
    var end = pos;
    while (end < text.len and matchAtom(atom, text[end], ci)) : (end += 1) {}
    var cur = end;
    while (true) {
        if (cur - pos >= min_rep) {
            if (try matchSeq(allocator, rest, text, cur, ci, steps)) return true;
        }
        if (cur == pos) break;
        cur -= 1;
    }
    return false;
}

fn matchGroupOnce(allocator: std.mem.Allocator, inner: []const u8, rest: []const u8, text: []const u8, pos: usize, ci: bool, steps: *usize) Error!bool {
    // Try every possible end position after `inner` matches `text[pos..end]`.
    var end = pos;
    while (end <= text.len) : (end += 1) {
        if (try matchAlt(allocator, inner, text[pos..end], 0, ci, steps)) {
            // Ensure inner consumed the full slice by anchoring end.
            if (try matchAltEnd(allocator, inner, text[pos..end], ci, steps)) {
                if (try matchSeq(allocator, rest, text, end, ci, steps)) return true;
            }
        }
        if (end == text.len) break;
    }
    return false;
}

fn matchGroupRepeat(allocator: std.mem.Allocator, inner: []const u8, full_pat: []const u8, rest: []const u8, text: []const u8, pos: usize, ci: bool, steps: *usize) Error!bool {
    var end = pos + 1;
    while (end <= text.len) : (end += 1) {
        if (try matchAltEnd(allocator, inner, text[pos..end], ci, steps)) {
            if (try matchSeq(allocator, rest, text, end, ci, steps)) return true;
            if (try matchSeq(allocator, full_pat, text, end, ci, steps)) return true;
        }
        if (end == text.len) break;
    }
    return false;
}

fn matchAltEnd(allocator: std.mem.Allocator, pat: []const u8, slice: []const u8, ci: bool, steps: *usize) Error!bool {
    var anchored_stack: [512]u8 = undefined;
    if (pat.len + 2 <= anchored_stack.len) {
        anchored_stack[0] = '^';
        @memcpy(anchored_stack[1 .. 1 + pat.len], pat);
        anchored_stack[1 + pat.len] = '$';
        return matchAlt(allocator, anchored_stack[0 .. pat.len + 2], slice, 0, ci, steps);
    }
    const anchored_heap = try allocator.alloc(u8, pat.len + 2);
    defer allocator.free(anchored_heap);
    anchored_heap[0] = '^';
    @memcpy(anchored_heap[1 .. 1 + pat.len], pat);
    anchored_heap[1 + pat.len] = '$';
    return matchAlt(allocator, anchored_heap, slice, 0, ci, steps);
}

test "regex basic features and invalid syntax" {
    const a = std.testing.allocator;
    const r1 = try Regex.compile(a, "fn\\s+[a-z_]+\\(", false);
    try std.testing.expect(try r1.isMatch("pub fn hello_world(x: u8)"));
    try std.testing.expect(!(try r1.isMatch("const x = 1;")));

    const r2 = try Regex.compile(a, "(foo|bar)\\d+", true);
    try std.testing.expect(try r2.isMatch("BAR42"));
    try std.testing.expect(!(try r2.isMatch("baz42")));

    try std.testing.expectError(error.InvalidPattern, Regex.compile(a, "[unclosed", false));
    try std.testing.expectError(error.InvalidPattern, Regex.compile(a, "(unclosed", false));
}
