const std = @import("std");
const Io = std.Io;

pub const max_read_lines: usize = 800;
pub const max_read_bytes: usize = 46_080;
pub const max_image_bytes: usize = 5 * 1024 * 1024;
const max_text_file_bytes: usize = 32 * 1024 * 1024;

pub const ReadResult = union(enum) {
    text: []const u8,
    image: struct {
        mime: []const u8,
        data: []const u8,
    },
};

fn detectImageMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

/// Floors `idx` down so it never splits a multi-byte UTF-8 sequence.
pub fn utf8Floor(s: []const u8, idx: usize) usize {
    if (idx >= s.len) return s.len;
    var i = idx;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub const ReadMode = enum { head, tail };

pub fn readFileMode(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    start_line_opt: ?usize,
    end_line_opt: ?usize,
    byte_offset_opt: ?usize,
    mode: ReadMode,
    lines_opt: ?usize,
) !ReadResult {
    if (mode == .tail and (start_line_opt != null or end_line_opt != null or byte_offset_opt != null)) {
        return error.ConflictingReadArgs;
    }
    const stat = try Io.Dir.statFile(Io.Dir.cwd(), io, abs_path, .{});
    if (stat.kind != .file) return error.NotARegularFile;
    if (stat.size <= max_image_bytes) {
        const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_image_bytes));
        if (detectImageMime(raw)) |mime| {
            return .{ .image = .{ .mime = mime, .data = raw } };
        }
        defer allocator.free(raw);
        return .{ .text = try formatTextWindow(allocator, abs_path, raw, start_line_opt, end_line_opt, byte_offset_opt, mode, lines_opt, null) };
    }
    if (mode == .head and start_line_opt == null and end_line_opt == null and byte_offset_opt == null and lines_opt == null) {
        // Whole-file default only needs the first max_read_lines / max_read_bytes.
        const read_cap = max_read_bytes + max_read_bytes / 2 + 4096;
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(allocator);
        const file = try Io.Dir.openFileAbsolute(io, abs_path, .{});
        defer file.close(io);
        var chunk: [16 * 1024]u8 = undefined;
        var complete_len: usize = 0;
        while (prefix.items.len < read_cap) {
            const n = file.readStreaming(io, &.{&chunk}) catch break;
            if (n == 0) break;
            const take = @min(n, read_cap - prefix.items.len);
            try prefix.appendSlice(allocator, chunk[0..take]);
            if (take < n) break;
        }
        const truncated_read = prefix.items.len < stat.size;
        complete_len = if (truncated_read) blk: {
            const nl = std.mem.lastIndexOfScalar(u8, prefix.items, '\n') orelse prefix.items.len;
            break :blk nl;
        } else prefix.items.len;
        const total_lines = if (truncated_read) countFileLines(io, abs_path) else null;
        return .{ .text = try formatTextWindow(allocator, abs_path, prefix.items[0..complete_len], null, null, null, .head, null, total_lines) };
    }
    const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_text_file_bytes));
    defer allocator.free(raw);
    if (detectImageMime(raw) != null) return error.ImageTooLarge;
    return .{ .text = try formatTextWindow(allocator, abs_path, raw, start_line_opt, end_line_opt, byte_offset_opt, mode, lines_opt, null) };
}

fn countFileLines(io: Io, abs_path: []const u8) usize {
    const file = Io.Dir.openFileAbsolute(io, abs_path, .{}) catch return 0;
    defer file.close(io);
    var total: usize = 0;
    var last: u8 = '\n';
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;
        for (chunk[0..n]) |ch| {
            if (ch == '\n') total += 1;
        }
        last = chunk[n - 1];
    }
    if (last != '\n') total += 1;
    return total;
}

fn formatTextWindow(
    allocator: std.mem.Allocator,
    abs_path: []const u8,
    raw: []const u8,
    start_line_opt: ?usize,
    end_line_opt: ?usize,
    byte_offset_opt: ?usize,
    mode: ReadMode,
    lines_opt: ?usize,
    total_override: ?usize,
) ![]const u8 {
    // Count total lines and build selected slice.
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const cleaned = std.mem.trimEnd(u8, line, "\r");
        try lines.append(allocator, cleaned);
    }
    if (lines.items.len > 0 and raw.len > 0 and raw[raw.len - 1] == '\n') {
        _ = lines.pop();
    }
    const total = total_override orelse lines.items.len;
    if (total == 0) {
        return std.fmt.allocPrint(allocator, "Empty file: {s}", .{abs_path});
    }
    if (mode == .tail) {
        const want_lines = @max(@as(usize, 1), @min(max_read_lines, lines_opt orelse max_read_lines));
        const first = if (total > want_lines) total - want_lines + 1 else 1;
        var numbered_tail: std.ArrayList(u8) = .empty;
        defer numbered_tail.deinit(allocator);
        var ln = first;
        while (ln <= total) : (ln += 1) {
            const chunk = try std.fmt.allocPrint(allocator, "{d}: {s}\n", .{ ln, lines.items[ln - 1] });
            defer allocator.free(chunk);
            try numbered_tail.appendSlice(allocator, chunk);
        }
        const header = try std.fmt.allocPrint(allocator, "Lines {d}-{d} of {d} from {s}\n", .{ first, total, total, abs_path });
        defer allocator.free(header);
        var out_tail: std.ArrayList(u8) = .empty;
        errdefer out_tail.deinit(allocator);
        try out_tail.appendSlice(allocator, header);
        const body = std.mem.trimEnd(u8, numbered_tail.items, "\n");
        if (body.len > max_read_bytes) {
            const cut = utf8Floor(body, body.len - max_read_bytes);
            try out_tail.appendSlice(allocator, "[Truncated: showing last ");
            const note = try std.fmt.allocPrint(allocator, "{d} bytes of tail.]\n", .{body.len - cut});
            defer allocator.free(note);
            try out_tail.appendSlice(allocator, note);
            try out_tail.appendSlice(allocator, std.mem.trimStart(u8, body[cut..], "\n"));
        } else {
            try out_tail.appendSlice(allocator, body);
        }
        return out_tail.toOwnedSlice(allocator);
    }
    const start_line = @max(@as(usize, 1), start_line_opt orelse 1);
    if (start_line > total) {
        return std.fmt.allocPrint(allocator, "StartLine {d} exceeds file length ({d} lines) for {s}", .{ start_line, total, abs_path });
    }
    const max_lines_window = @max(@as(usize, 1), @min(max_read_lines, lines_opt orelse max_read_lines));
    const available = lines.items.len;
    const requested_end = end_line_opt orelse (start_line + max_lines_window - 1);
    const capped_end = @min(available, @min(requested_end, start_line + max_lines_window - 1));
    const lines_truncated = capped_end < total;

    var numbered: std.ArrayList(u8) = .empty;
    defer numbered.deinit(allocator);
    var line_num = start_line;
    while (line_num <= capped_end) : (line_num += 1) {
        const chunk = try std.fmt.allocPrint(allocator, "{d}: {s}\n", .{ line_num, lines.items[line_num - 1] });
        defer allocator.free(chunk);
        try numbered.appendSlice(allocator, chunk);
    }

    const offset = @min(byte_offset_opt orelse 0, numbered.items.len);
    const start_byte = utf8Floor(numbered.items, offset);
    const remaining = numbered.items[start_byte..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const header = try std.fmt.allocPrint(allocator, "Lines {d}-{d} of {d} from {s}\n", .{ start_line, capped_end, total, abs_path });
    defer allocator.free(header);
    try out.appendSlice(allocator, header);

    if (remaining.len > max_read_bytes) {
        const cut = utf8Floor(remaining, max_read_bytes);
        try out.appendSlice(allocator, remaining[0..cut]);
        const next_offset = start_byte + cut;
        const note = if (lines_truncated)
            try std.fmt.allocPrint(allocator, "\n[Truncated at {d} bytes. Pass ByteOffset={d} to continue this window, or StartLine={d} for subsequent lines.]", .{ max_read_bytes, next_offset, capped_end + 1 })
        else
            try std.fmt.allocPrint(allocator, "\n[Truncated at {d} bytes. Pass ByteOffset={d} to continue.]", .{ max_read_bytes, next_offset });
        defer allocator.free(note);
        try out.appendSlice(allocator, note);
    } else {
        try out.appendSlice(allocator, std.mem.trimEnd(u8, remaining, "\n"));
        if (lines_truncated) {
            const note = try std.fmt.allocPrint(allocator, "\n[Showing through line {d} of {d}. Pass StartLine={d} to continue.]", .{ capped_end, total, capped_end + 1 });
            defer allocator.free(note);
            try out.appendSlice(allocator, note);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn writeFile(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    content: []const u8,
    overwrite: bool,
    append_file: bool,
) ![]const u8 {
    if (overwrite and append_file) return error.ConflictingWriteFlags;

    const exists = blk: {
        const st = Io.Dir.statFile(Io.Dir.cwd(), io, abs_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        if (st.kind != .file) return error.NotARegularFile;
        break :blk true;
    };

    if (exists and !overwrite and !append_file) return error.FileAlreadyExists;

    if (std.fs.path.dirname(abs_path)) |parent| {
        Io.Dir.createDirPath(Io.Dir.cwd(), io, parent) catch {};
    }

    if (exists and append_file) {
        const file = try Io.Dir.createFile(Io.Dir.cwd(), io, abs_path, .{ .truncate = false, .read = true });
        defer file.close(io);
        const st = try file.stat(io);
        var offset: u64 = st.size;
        if (offset > 0) {
            var last: [1]u8 = undefined;
            const got = try file.readPositionalAll(io, &last, offset - 1);
            if (got == 1 and last[0] != '\n') {
                try file.writePositionalAll(io, "\n", offset);
                offset += 1;
            }
        }
        try file.writePositionalAll(io, content, offset);
        return std.fmt.allocPrint(allocator, "Appended {d} bytes to {s}", .{ content.len, abs_path });
    }

    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = abs_path, .data = content });
    return std.fmt.allocPrint(allocator, "Wrote {s} ({d} bytes)", .{ abs_path, content.len });
}

pub fn editFile(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    target: []const u8,
    replacement: []const u8,
    replace_all: bool,
) ![]const u8 {
    if (target.len == 0) return error.EmptyTarget;
    const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_text_file_bytes));
    defer allocator.free(raw);
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;

    const has_bom = std.mem.startsWith(u8, raw, "\xEF\xBB\xBF");
    const body = if (has_bom) raw[3..] else raw;

    const count = std.mem.count(u8, body, target);
    if (count == 0) return error.TargetNotFound;
    if (!replace_all and count > 1) return error.TargetNotUnique;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (has_bom) try out.appendSlice(allocator, "\xEF\xBB\xBF");

    var pos: usize = 0;
    var replaced: usize = 0;
    while (std.mem.indexOfPos(u8, body, pos, target)) |hit| {
        try out.appendSlice(allocator, body[pos..hit]);
        try out.appendSlice(allocator, replacement);
        pos = hit + target.len;
        replaced += 1;
        if (!replace_all) break;
    }
    try out.appendSlice(allocator, body[pos..]);

    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = abs_path, .data = out.items });
    return std.fmt.allocPrint(allocator, "Edited {s} ({d} replacement{s})", .{
        abs_path,
        replaced,
        if (replaced == 1) "" else "s",
    });
}

pub const EditOp = struct {
    target: []const u8,
    replacement: []const u8,
    replace_all: bool = false,
};

/// Applies all edits atomically: validates every rule on an in-memory copy, then writes once.
pub fn editFileMulti(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    edits: []const EditOp,
) ![]const u8 {
    if (edits.len == 0 or edits.len > 50) return error.InvalidEdits;
    const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_text_file_bytes));
    defer allocator.free(raw);
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;

    const has_bom = std.mem.startsWith(u8, raw, "\xEF\xBB\xBF");
    var body: []u8 = try allocator.dupe(u8, if (has_bom) raw[3..] else raw);
    defer allocator.free(body);

    var total_replaced: usize = 0;
    for (edits, 0..) |e, idx| {
        if (e.target.len == 0) return error.EmptyTarget;
        const count = std.mem.count(u8, body, e.target);
        if (count == 0) return error.TargetNotFoundAtIndex;
        if (!e.replace_all and count > 1) return error.TargetNotUniqueAtIndex;
        _ = idx;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var pos: usize = 0;
        var replaced: usize = 0;
        while (std.mem.indexOfPos(u8, body, pos, e.target)) |hit| {
            try out.appendSlice(allocator, body[pos..hit]);
            try out.appendSlice(allocator, e.replacement);
            pos = hit + e.target.len;
            replaced += 1;
            if (!e.replace_all) break;
        }
        try out.appendSlice(allocator, body[pos..]);
        allocator.free(body);
        body = try out.toOwnedSlice(allocator);
        total_replaced += replaced;
    }

    var final_out: std.ArrayList(u8) = .empty;
    defer final_out.deinit(allocator);
    if (has_bom) try final_out.appendSlice(allocator, "\xEF\xBB\xBF");
    try final_out.appendSlice(allocator, body);
    try Io.Dir.writeFile(Io.Dir.cwd(), io, .{ .sub_path = abs_path, .data = final_out.items });
    return std.fmt.allocPrint(allocator, "Edited {s} ({d} replacement{s} across {d} edit{s})", .{
        abs_path,
        total_replaced,
        if (total_replaced == 1) "" else "s",
        edits.len,
        if (edits.len == 1) "" else "s",
    });
}

pub fn describeTargetMatches(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    target: []const u8,
) ![]const u8 {
    const raw = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_text_file_bytes));
    defer allocator.free(raw);
    const body = if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF")) raw[3..] else raw;

    var count: usize = 0;
    var lines_buf: std.ArrayList(u8) = .empty;
    defer lines_buf.deinit(allocator);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body, pos, target)) |hit| {
        count += 1;
        if (count <= 10) {
            const line_no = std.mem.count(u8, body[0..hit], "\n") + 1;
            if (lines_buf.items.len > 0) try lines_buf.appendSlice(allocator, ", ");
            const s = try std.fmt.allocPrint(allocator, "L{d}", .{line_no});
            defer allocator.free(s);
            try lines_buf.appendSlice(allocator, s);
        }
        pos = hit + target.len;
    }
    const suffix = if (count > 10) ", ..." else "";
    return std.fmt.allocPrint(
        allocator,
        "Error: TargetNotUnique ({s}: {d} matches at {s}{s}). Provide more surrounding context or set ReplaceAll: true.",
        .{ abs_path, count, lines_buf.items, suffix },
    );
}

test "utf8Floor never splits continuation bytes" {
    const s = "a\xC3\xA9b"; // "aéb"
    try std.testing.expectEqual(@as(usize, 1), utf8Floor(s, 2));
    try std.testing.expectEqual(@as(usize, 3), utf8Floor(s, 3));
}

test "writeFile append and editFile BOM and uniqueness" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const p = try std.fs.path.join(a, &.{ dir, "sample.txt" });
    defer a.free(p);

    const w1 = try writeFile(a, io, p, "\xEF\xBB\xBFfoo bar foo", false, false);
    a.free(w1);
    const w2 = try writeFile(a, io, p, "baz", false, true);
    a.free(w2);

    try std.testing.expectError(error.TargetNotUnique, editFile(a, io, p, "foo", "qux", false));
    const e1 = try editFile(a, io, p, "bar", "BAR", false);
    a.free(e1);
    const out = try Io.Dir.readFileAlloc(Io.Dir.cwd(), io, p, a, .limited(4096));
    defer a.free(out);
    try std.testing.expectEqualStrings("\xEF\xBB\xBFfoo BAR foo\nbaz", out);
}
