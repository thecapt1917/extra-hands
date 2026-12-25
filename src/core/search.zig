const std = @import("std");
const Io = std.Io;
const path_mod = @import("path.zig");
const regex_mod = @import("regex");

const max_grep_file_bytes: usize = 2 * 1024 * 1024;
const max_grep_matches: usize = 500;

const skip_dirs = [_][]const u8{
    ".git",
    "node_modules",
    "vendor",
    "dist",
    "build",
    "target",
    ".next",
    ".venv",
    "__pycache__",
};

pub fn shouldSkipDir(name: []const u8) bool {
    for (skip_dirs) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var pi: usize = 0;
    var ni: usize = 0;
    var star_pi: ?usize = null;
    var star_ni: usize = 0;

    while (ni < name.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == name[ni])) {
            pi += 1;
            ni += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ni = ni;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ni += 1;
            ni = star_ni;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') : (pi += 1) {}
    return pi == pattern.len;
}

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn listDir(allocator: std.mem.Allocator, io: Io, abs_path: []const u8) ![]const u8 {
    var dir = Io.Dir.openDirAbsolute(io, abs_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.DirectoryNotFound,
        else => return err,
    };
    defer dir.close(io);

    var entries: std.ArrayList([]const u8) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e);
        entries.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const label = if (entry.kind == .directory)
            try std.fmt.allocPrint(allocator, "{s}/", .{entry.name})
        else
            try allocator.dupe(u8, entry.name);
        try entries.append(allocator, label);
    }
    std.mem.sort([]const u8, entries.items, {}, strLessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const header = try std.fmt.allocPrint(allocator, "{d} entries in {s}", .{ entries.items.len, abs_path });
    defer allocator.free(header);
    try out.appendSlice(allocator, header);
    for (entries.items) |e| {
        try out.append(allocator, '\n');
        try out.appendSlice(allocator, e);
    }
    return out.toOwnedSlice(allocator);
}

pub fn findByName(
    allocator: std.mem.Allocator,
    io: Io,
    abs_root: []const u8,
    pattern: []const u8,
    workspace: []const u8,
    home: []const u8,
) ![]const u8 {
    return findByNameOpts(allocator, io, abs_root, pattern, workspace, home, false);
}

pub fn findByNameOpts(
    allocator: std.mem.Allocator,
    io: Io,
    abs_root: []const u8,
    pattern: []const u8,
    workspace: []const u8,
    home: []const u8,
    allow_outside: bool,
) ![]const u8 {
    var matches: std.ArrayList([]const u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    try walkFind(allocator, io, abs_root, pattern, workspace, home, allow_outside, 0, &matches);
    std.mem.sort([]const u8, matches.items, {}, strLessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (matches.items.len == 0) {
        return std.fmt.allocPrint(allocator, "No matches for {s} under {s}", .{ pattern, abs_root });
    }
    for (matches.items, 0..) |m, i| {
        if (i > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, m);
    }
    return out.toOwnedSlice(allocator);
}

fn walkFind(
    allocator: std.mem.Allocator,
    io: Io,
    abs_dir: []const u8,
    pattern: []const u8,
    workspace: []const u8,
    home: []const u8,
    allow_outside: bool,
    depth: usize,
    matches: *std.ArrayList([]const u8),
) !void {
    if (depth > 24 or matches.items.len >= 500) return;
    var dir = Io.Dir.openDirAbsolute(io, abs_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (matches.items.len >= 500) break;
        const full = try std.fs.path.join(allocator, &.{ abs_dir, entry.name });
        defer allocator.free(full);

        // Directories and symlinks are realpath-checked; plain entries under an
        // already-allowed directory only need the lexical check.
        if (entry.kind == .directory or entry.kind == .sym_link) {
            const allowed = path_mod.ensureAllowedReadWithOptions(allocator, io, full, workspace, home, allow_outside) catch continue;
            defer allocator.free(allowed);
            if (globMatch(pattern, entry.name)) {
                const label = try std.fmt.allocPrint(allocator, "{s}/", .{allowed});
                try matches.append(allocator, label);
            }
            if (entry.kind == .directory and !shouldSkipDir(entry.name)) {
                try walkFind(allocator, io, allowed, pattern, workspace, home, allow_outside, depth + 1, matches);
            }
            continue;
        }
        if ((!allow_outside and !(try path_mod.within(allocator, full, workspace))) or try path_mod.isSensitive(allocator, full, home)) continue;
        if (globMatch(pattern, entry.name)) {
            try matches.append(allocator, try allocator.dupe(u8, full));
        }
    }
}

fn containsCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn grepSearch(
    allocator: std.mem.Allocator,
    io: Io,
    abs_root: []const u8,
    query: []const u8,
    case_insensitive: bool,
    is_regex: bool,
    workspace: []const u8,
    home: []const u8,
) ![]const u8 {
    return grepSearchMulti(allocator, io, &.{abs_root}, query, case_insensitive, is_regex, null, workspace, home);
}

pub fn grepSearchMulti(
    allocator: std.mem.Allocator,
    io: Io,
    roots: []const []const u8,
    query: []const u8,
    case_insensitive: bool,
    is_regex: bool,
    glob_opt: ?[]const u8,
    workspace: []const u8,
    home: []const u8,
) ![]const u8 {
    return grepSearchMultiOpts(allocator, io, roots, query, case_insensitive, is_regex, glob_opt, workspace, home, false);
}

pub fn grepSearchMultiOpts(
    allocator: std.mem.Allocator,
    io: Io,
    roots: []const []const u8,
    query: []const u8,
    case_insensitive: bool,
    is_regex: bool,
    glob_opt: ?[]const u8,
    workspace: []const u8,
    home: []const u8,
    allow_outside: bool,
) ![]const u8 {
    if (query.len == 0) return error.EmptyQuery;
    if (roots.len == 0) return error.MissingPath;
    var compiled_opt: ?regex_mod.Regex = if (is_regex) regex_mod.compile(allocator, query, .{ .caseInsensitive = case_insensitive, .ascii = true }) catch return error.InvalidPattern else null;
    defer if (compiled_opt) |*re| re.deinit();
    const compiled: ?*regex_mod.Regex = if (compiled_opt) |*re| re else null;

    var matches: std.ArrayList([]const u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    for (roots) |abs_root| {
        if (matches.items.len >= max_grep_matches) break;
        const st = try Io.Dir.statFile(Io.Dir.cwd(), io, abs_root, .{});
        if (st.kind == .file) {
            if (glob_opt) |g| {
                if (!globMatch(g, std.fs.path.basename(abs_root))) continue;
            }
            try grepFile(allocator, io, abs_root, query, case_insensitive, compiled, &matches);
        } else if (st.kind == .directory) {
            try walkGrep(allocator, io, abs_root, query, case_insensitive, compiled, glob_opt, workspace, home, allow_outside, 0, &matches);
        } else {
            return error.UnsupportedPathKind;
        }
    }

    if (matches.items.len == 0) {
        return std.fmt.allocPrint(allocator, "No matches for {s} under {s}", .{ query, roots[0] });
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (matches.items, 0..) |m, i| {
        if (i > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, m);
    }
    if (matches.items.len >= max_grep_matches) {
        try out.appendSlice(allocator, "\n[Truncated at 500 matches. Narrow your query.]");
    }
    return out.toOwnedSlice(allocator);
}

fn walkGrep(
    allocator: std.mem.Allocator,
    io: Io,
    abs_dir: []const u8,
    query: []const u8,
    case_insensitive: bool,
    compiled: ?*regex_mod.Regex,
    glob_opt: ?[]const u8,
    workspace: []const u8,
    home: []const u8,
    allow_outside: bool,
    depth: usize,
    matches: *std.ArrayList([]const u8),
) !void {
    if (depth > 24 or matches.items.len >= max_grep_matches) return;
    var dir = Io.Dir.openDirAbsolute(io, abs_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (matches.items.len >= max_grep_matches) break;
        const full = try std.fs.path.join(allocator, &.{ abs_dir, entry.name });
        defer allocator.free(full);

        if (entry.kind == .directory) {
            const allowed = path_mod.ensureAllowedReadWithOptions(allocator, io, full, workspace, home, allow_outside) catch continue;
            defer allocator.free(allowed);
            if (!shouldSkipDir(entry.name)) {
                try walkGrep(allocator, io, allowed, query, case_insensitive, compiled, glob_opt, workspace, home, allow_outside, depth + 1, matches);
            }
        } else if (entry.kind == .file) {
            if ((!allow_outside and !(try path_mod.within(allocator, full, workspace))) or try path_mod.isSensitive(allocator, full, home)) continue;
            if (glob_opt) |g| {
                if (!globMatch(g, entry.name)) continue;
            }
            try grepFile(allocator, io, full, query, case_insensitive, compiled, matches);
        }
    }
}

fn grepFile(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    query: []const u8,
    case_insensitive: bool,
    compiled: ?*regex_mod.Regex,
    matches: *std.ArrayList([]const u8),
) !void {
    const st = Io.Dir.statFile(Io.Dir.cwd(), io, abs_path, .{}) catch return;
    if (st.size > max_grep_file_bytes) return;
    const raw = Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_grep_file_bytes)) catch return;
    defer allocator.free(raw);
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return; // skip binary files

    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |raw_line| {
        line_no += 1;
        if (matches.items.len >= max_grep_matches) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const hit = if (compiled) |re|
            re.isMatch(line, .{})
        else if (case_insensitive)
            containsCaseInsensitive(line, query)
        else
            std.mem.indexOf(u8, line, query) != null;

        if (hit) {
            const preview = if (line.len > 240) line[0..240] else line;
            const row = try std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ abs_path, line_no, preview });
            try matches.append(allocator, row);
        }
    }
}

test "globMatch handles wildcards" {
    try std.testing.expect(globMatch("*.zig", "main.zig"));
    try std.testing.expect(!globMatch("*.zig", "main.go"));
    try std.testing.expect(globMatch("test_?.py", "test_1.py"));
    try std.testing.expect(globMatch("build.*", "build.zig.zon"));
}
