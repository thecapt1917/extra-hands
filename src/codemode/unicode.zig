//! Unicode helpers mirroring Go's unicode/unicode/utf8 usage in worker/internal/codemode.
const std = @import("std");
const tables = @import("unicode_tables.zig");

fn inRanges(cp: u21, ranges: []const [2]u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < ranges[mid][0]) {
            hi = mid;
        } else if (cp > ranges[mid][1]) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn mapLookup(cp: u21, map: []const [2]u21) u21 {
    var lo: usize = 0;
    var hi: usize = map.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const k = map[mid][0];
        if (cp < k) {
            hi = mid;
        } else if (cp > k) {
            lo = mid + 1;
        } else {
            return map[mid][1];
        }
    }
    return cp;
}

pub fn isLetter(cp: u21) bool {
    return inRanges(cp, &tables.letter_ranges);
}

pub fn isDigit(cp: u21) bool {
    return inRanges(cp, &tables.digit_ranges);
}

pub fn isSpace(cp: u21) bool {
    return inRanges(cp, &tables.space_ranges);
}

pub fn toUpper(cp: u21) u21 {
    return mapLookup(cp, &tables.to_upper_map);
}

pub fn toLower(cp: u21) u21 {
    return mapLookup(cp, &tables.to_lower_map);
}

/// Decodes the next rune like Go's utf8.DecodeRuneInString (invalid -> U+FFFD, 1 byte).
pub fn nextRune(s: []const u8, i: *usize) u21 {
    const b = s[i.*];
    if (b < 0x80) {
        i.* += 1;
        return b;
    }
    const n = std.unicode.utf8ByteSequenceLength(b) catch {
        i.* += 1;
        return 0xFFFD;
    };
    if (i.* + n > s.len) {
        i.* += 1;
        return 0xFFFD;
    }
    const cp = std.unicode.utf8Decode(s[i.* .. i.* + n]) catch {
        i.* += 1;
        return 0xFFFD;
    };
    i.* += n;
    return cp;
}

/// Number of runes like Go's utf8.RuneCountInString.
pub fn runeCount(s: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        _ = nextRune(s, &i);
        n += 1;
    }
    return n;
}

pub fn toRunes(a: std.mem.Allocator, s: []const u8) ![]u21 {
    var list: std.ArrayList(u21) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        try list.append(a, nextRune(s, &i));
    }
    return list.toOwnedSlice(a);
}

/// Encodes a codepoint like Go's string(rune(cp)): invalid/surrogate -> U+FFFD.
pub fn encodeRune(a: std.mem.Allocator, cp: u21) ![]const u8 {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch {
        const repl = [_]u8{ 0xEF, 0xBF, 0xBD };
        return a.dupe(u8, &repl);
    };
    return a.dupe(u8, buf[0..n]);
}

pub fn fromRunes(a: std.mem.Allocator, rs: []const u21) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rs) |cp| {
        try appendRune(&out, a, cp);
    }
    return out.toOwnedSlice(a);
}

pub fn appendRune(out: *std.ArrayList(u8), a: std.mem.Allocator, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch {
        const repl = [_]u8{ 0xEF, 0xBF, 0xBD };
        try out.appendSlice(a, &repl);
        return;
    };
    try out.appendSlice(a, buf[0..n]);
}

pub fn toUpperStr(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        try appendRune(&out, a, toUpper(nextRune(s, &i)));
    }
    return out.toOwnedSlice(a);
}

pub fn toLowerStr(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        try appendRune(&out, a, toLower(nextRune(s, &i)));
    }
    return out.toOwnedSlice(a);
}

fn runeInSlice(cp: u21, set: []const u21) bool {
    for (set) |c| {
        if (c == cp) return true;
    }
    return false;
}

/// Mirrors strings.Trim / TrimLeft / TrimRight with a rune cutset.
pub fn trimCut(a: std.mem.Allocator, s: []const u8, cut: []const u8, left: bool, right: bool) ![]const u8 {
    const runes = try toRunes(a, cut);
    var start: usize = 0;
    if (left) {
        while (start < s.len) {
            var j = start;
            const cp = nextRune(s, &j);
            if (!runeInSlice(cp, runes)) break;
            start = j;
        }
    }
    var end: usize = s.len;
    if (right) {
        while (end > start) {
            // find start of last rune
            var j: usize = end - 1;
            while (j > start and (s[j] & 0xC0) == 0x80) j -= 1;
            const cp = nextRune(s, &j);
            if (!runeInSlice(cp, runes)) break;
            end = j - unicodeLen(cp);
        }
    }
    return s[start..end];
}

fn unicodeLen(cp: u21) usize {
    if (cp < 0x80) return 1;
    if (cp < 0x800) return 2;
    if (cp < 0x10000) return 3;
    return 4;
}

pub fn trimSpace(s: []const u8, left: bool, right: bool) []const u8 {
    var start: usize = 0;
    if (left) {
        while (start < s.len) {
            var j = start;
            const cp = nextRune(s, &j);
            if (!isSpace(cp)) break;
            start = j;
        }
    }
    var end: usize = s.len;
    if (right) {
        while (end > start) {
            var j: usize = end - 1;
            while (j > start and (s[j] & 0xC0) == 0x80) j -= 1;
            const cp = nextRune(s, &j);
            if (!isSpace(cp)) break;
            end = j - unicodeLen(cp);
        }
    }
    return s[start..end];
}

/// Mirrors strings.Fields: splits around runs of unicode space, dropping empties.
pub fn fields(a: std.mem.Allocator, s: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len) {
            var j = i;
            const cp = nextRune(s, &j);
            if (!isSpace(cp)) break;
            i = j;
        }
        if (i >= s.len) break;
        const start = i;
        while (i < s.len) {
            var j = i;
            const cp = nextRune(s, &j);
            if (isSpace(cp)) break;
            i = j;
        }
        try out.append(a, s[start..i]);
    }
    return out.toOwnedSlice(a);
}

test "unicode basics" {
    const a = std.testing.allocator;
    try std.testing.expect(runeCount("héllo") == 5);
    const ff = try fields(a, "  a  b\tc ");
    defer a.free(ff);
    try std.testing.expectEqual(@as(usize, 3), ff.len);
    try std.testing.expectEqual(@as(u21, 'A'), toUpper('a'));
    try std.testing.expectEqual(@as(u21, 0x00C9), toUpper(0x00E9));
    try std.testing.expect(isSpace(' '));
    try std.testing.expect(isDigit('7'));
    try std.testing.expect(isLetter('Z'));
    const up = try toUpperStr(a, "café");
    defer a.free(up);
    try std.testing.expectEqualStrings("CAFÉ", up);
}
