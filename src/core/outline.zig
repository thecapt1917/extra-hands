const std = @import("std");
const Io = std.Io;
const path_mod = @import("path.zig");
const files_mod = @import("files.zig");
const search_mod = @import("search.zig");

pub const default_max_depth: usize = 4;
pub const max_max_depth: usize = 10;
pub const default_max_files: usize = 80;
pub const max_max_files: usize = 300;
pub const max_file_bytes: usize = 2 * 1024 * 1024;
pub const max_output_bytes: usize = 48 * 1024;

pub const Options = struct {
    max_depth: ?usize = null,
    max_files: ?usize = null,
    include_private: ?bool = null,
    allow_outside: bool = false,
};

const Lang = enum { go, zig, python, js_ts, rust, c_like, ruby, php, shell, markdown, unknown };

fn detectLang(abs_path: []const u8) Lang {
    const ext = std.fs.path.extension(abs_path);
    if (std.ascii.eqlIgnoreCase(ext, ".go")) return .go;
    if (std.ascii.eqlIgnoreCase(ext, ".zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(ext, ".py")) return .python;
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".ts") or std.ascii.eqlIgnoreCase(ext, ".jsx") or std.ascii.eqlIgnoreCase(ext, ".tsx") or std.ascii.eqlIgnoreCase(ext, ".mjs") or std.ascii.eqlIgnoreCase(ext, ".cjs")) return .js_ts;
    if (std.ascii.eqlIgnoreCase(ext, ".rs")) return .rust;
    if (std.ascii.eqlIgnoreCase(ext, ".c") or std.ascii.eqlIgnoreCase(ext, ".h") or std.ascii.eqlIgnoreCase(ext, ".cc") or std.ascii.eqlIgnoreCase(ext, ".cpp") or std.ascii.eqlIgnoreCase(ext, ".hpp") or std.ascii.eqlIgnoreCase(ext, ".java") or std.ascii.eqlIgnoreCase(ext, ".kt") or std.ascii.eqlIgnoreCase(ext, ".cs") or std.ascii.eqlIgnoreCase(ext, ".swift")) return .c_like;
    if (std.ascii.eqlIgnoreCase(ext, ".rb")) return .ruby;
    if (std.ascii.eqlIgnoreCase(ext, ".php")) return .php;
    if (std.ascii.eqlIgnoreCase(ext, ".sh") or std.ascii.eqlIgnoreCase(ext, ".bash") or std.ascii.eqlIgnoreCase(ext, ".zsh")) return .shell;
    if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown")) return .markdown;
    return .unknown;
}

fn trimLine(raw: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.trimEnd(u8, raw, "\r"), " \t");
}

fn isGoExported(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "func ")) {
        var rest = std.mem.trimStart(u8, line[5..], " \t");
        if (rest.len > 0 and rest[0] == '(') {
            const close = std.mem.indexOfScalar(u8, rest, ')') orelse return false;
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
        }
        return rest.len > 0 and std.ascii.isUpper(rest[0]);
    }
    if (std.mem.startsWith(u8, line, "type ")) {
        const rest = std.mem.trimStart(u8, line[5..], " \t");
        return rest.len > 0 and std.ascii.isUpper(rest[0]);
    }
    return false;
}

fn matchSymbol(lang: Lang, raw_line: []const u8, line: []const u8, include_private: bool, in_fence: *bool) bool {
    if (lang == .markdown) {
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~")) {
            in_fence.* = !in_fence.*;
            return false;
        }
        if (in_fence.*) return false;
        return std.mem.startsWith(u8, line, "# ") or
            std.mem.startsWith(u8, line, "## ") or
            std.mem.startsWith(u8, line, "### ") or
            std.mem.startsWith(u8, line, "#### ");
    }
    if (line.len == 0) return false;
    return switch (lang) {
        .go => {
            const ok = std.mem.startsWith(u8, line, "func ") or std.mem.startsWith(u8, line, "type ");
            if (!ok) return false;
            return include_private or isGoExported(line);
        },
        .zig => {
            if (std.mem.startsWith(u8, line, "pub fn ") or std.mem.startsWith(u8, line, "pub const ")) return true;
            if (!include_private) return false;
            return std.mem.startsWith(u8, line, "fn ") or std.mem.startsWith(u8, line, "test ");
        },
        .python => {
            const indented = raw_line.len > 0 and (raw_line[0] == ' ' or raw_line[0] == '\t');
            if (indented and !include_private) return false;
            if (std.mem.startsWith(u8, line, "def ")) {
                const name = std.mem.trimStart(u8, line[4..], " \t");
                return include_private or !std.mem.startsWith(u8, name, "_");
            }
            if (std.mem.startsWith(u8, line, "async def ")) {
                const name = std.mem.trimStart(u8, line[10..], " \t");
                return include_private or !std.mem.startsWith(u8, name, "_");
            }
            return std.mem.startsWith(u8, line, "class ");
        },
        .js_ts => {
            if (std.mem.startsWith(u8, line, "export ")) return true;
            if (!include_private) return false;
            return std.mem.startsWith(u8, line, "function ") or
                std.mem.startsWith(u8, line, "async function ") or
                std.mem.startsWith(u8, line, "class ") or
                std.mem.startsWith(u8, line, "interface ") or
                std.mem.startsWith(u8, line, "type ");
        },
        .rust => {
            if (std.mem.startsWith(u8, line, "pub fn ") or
                std.mem.startsWith(u8, line, "pub async fn ") or
                std.mem.startsWith(u8, line, "pub struct ") or
                std.mem.startsWith(u8, line, "pub enum ") or
                std.mem.startsWith(u8, line, "pub trait ")) return true;
            if (!include_private) return false;
            return std.mem.startsWith(u8, line, "fn ") or
                std.mem.startsWith(u8, line, "struct ") or
                std.mem.startsWith(u8, line, "enum ") or
                std.mem.startsWith(u8, line, "trait ") or
                std.mem.startsWith(u8, line, "impl ");
        },
        .c_like => {
            if (std.mem.startsWith(u8, line, "public ")) return true;
            if (!include_private) return false;
            return std.mem.startsWith(u8, line, "class ") or
                std.mem.startsWith(u8, line, "struct ") or
                std.mem.startsWith(u8, line, "interface ") or
                std.mem.startsWith(u8, line, "enum ") or
                std.mem.startsWith(u8, line, "func ");
        },
        .ruby => std.mem.startsWith(u8, line, "def ") or std.mem.startsWith(u8, line, "class ") or std.mem.startsWith(u8, line, "module "),
        .php => std.mem.startsWith(u8, line, "function ") or std.mem.startsWith(u8, line, "public function ") or std.mem.startsWith(u8, line, "class ") or std.mem.startsWith(u8, line, "interface "),
        .shell => std.mem.startsWith(u8, line, "function ") or (std.mem.indexOf(u8, line, "() {") != null),
        .markdown => unreachable,
        .unknown => false,
    };
}

fn outlineFile(allocator: std.mem.Allocator, io: Io, abs_path: []const u8, include_private: bool, out: *std.ArrayList(u8)) !bool {
    const lang = detectLang(abs_path);
    if (lang == .unknown) return false;
    const st = Io.Dir.statFile(Io.Dir.cwd(), io, abs_path, .{}) catch return false;
    if (st.size > max_file_bytes) return false;
    const raw = Io.Dir.readFileAlloc(Io.Dir.cwd(), io, abs_path, allocator, .limited(max_file_bytes)) catch return false;
    defer allocator.free(raw);

    var body = raw;
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) body = body[3..];
    if (body.len > 0 and body[body.len - 1] == '\n') body = body[0 .. body.len - 1];
    if (body.len > 0 and body[body.len - 1] == '\r') body = body[0 .. body.len - 1];

    var symbols: std.ArrayList(u8) = .empty;
    defer symbols.deinit(allocator);
    var in_fence = false;
    var line_no: usize = 0;
    var count: usize = 0;
    if (body.len > 0) {
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |raw_line| {
            line_no += 1;
            const line = trimLine(raw_line);
            if (matchSymbol(lang, raw_line, line, include_private, &in_fence)) {
                const sig = if (line.len > 140) line[0..140] else line;
                const entry = try std.fmt.allocPrint(allocator, "  L{d:<4} {s}\n", .{ line_no, sig });
                defer allocator.free(entry);
                try symbols.appendSlice(allocator, entry);
                count += 1;
            }
        }
    }
    if (count == 0) return false;
    const header = try std.fmt.allocPrint(allocator, "{s} ({d} lines)\n", .{ abs_path, line_no });
    defer allocator.free(header);
    try out.appendSlice(allocator, header);
    try out.appendSlice(allocator, symbols.items);
    return true;
}

pub fn codeOutline(
    allocator: std.mem.Allocator,
    io: Io,
    abs_path: []const u8,
    opt: Options,
    workspace: []const u8,
    home: []const u8,
) ![]const u8 {
    const st = try Io.Dir.statFile(Io.Dir.cwd(), io, abs_path, .{});
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (st.kind == .file) {
        const inc = opt.include_private orelse false;
        const found = try outlineFile(allocator, io, abs_path, inc, &out);
        if (!found) {
            return std.fmt.allocPrint(allocator, "No outline symbols found in {s}", .{abs_path});
        }
    } else if (st.kind == .directory) {
        const max_depth = @min(max_max_depth, opt.max_depth orelse default_max_depth);
        const max_files = @min(max_max_files, opt.max_files orelse default_max_files);
        const inc = opt.include_private orelse false;

        var matched_files: usize = 0;
        var omitted_files: usize = 0;
        try walkOutline(allocator, io, abs_path, 0, max_depth, max_files, inc, opt.allow_outside, workspace, home, &matched_files, &omitted_files, &out);

        if (matched_files == 0) {
            return std.fmt.allocPrint(allocator, "No outline symbols found under {s}", .{abs_path});
        }
        if (omitted_files > 0) {
            const note = try std.fmt.allocPrint(allocator, "[Omitted {d} additional files. Increase MaxFiles or narrow Path.]\n", .{omitted_files});
            defer allocator.free(note);
            try out.appendSlice(allocator, note);
        }
    } else {
        return error.UnsupportedPathKind;
    }

    if (out.items.len > max_output_bytes) {
        const cut = files_mod.utf8Floor(out.items, max_output_bytes);
        return std.fmt.allocPrint(allocator, "{s}\n[Outline truncated at 48 KB. Narrow Path or reduce MaxDepth/MaxFiles.]", .{out.items[0..cut]});
    }
    return out.toOwnedSlice(allocator);
}

fn walkOutline(
    allocator: std.mem.Allocator,
    io: Io,
    abs_dir: []const u8,
    depth: usize,
    max_depth: usize,
    max_files: usize,
    include_private: bool,
    allow_outside: bool,
    workspace: []const u8,
    home: []const u8,
    matched_files: *usize,
    omitted_files: *usize,
    out: *std.ArrayList(u8),
) !void {
    if (depth > max_depth or out.items.len >= max_output_bytes) return;
    var dir = Io.Dir.openDirAbsolute(io, abs_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const full = try std.fs.path.join(allocator, &.{ abs_dir, entry.name });
        defer allocator.free(full);

        if (entry.kind == .directory) {
            const allowed = path_mod.ensureAllowedReadWithOptions(allocator, io, full, workspace, home, allow_outside) catch continue;
            defer allocator.free(allowed);
            if (!search_mod.shouldSkipDir(entry.name) and depth < max_depth) {
                try walkOutline(allocator, io, allowed, depth + 1, max_depth, max_files, include_private, allow_outside, workspace, home, matched_files, omitted_files, out);
            }
        } else if (entry.kind == .file) {
            if ((!allow_outside and !(try path_mod.within(allocator, full, workspace))) or try path_mod.isSensitive(allocator, full, home)) continue;
            if (detectLang(full) == .unknown) continue;
            if (matched_files.* >= max_files) {
                omitted_files.* += 1;
                continue;
            }
            if (try outlineFile(allocator, io, full, include_private, out)) {
                matched_files.* += 1;
            }
        }
    }
}

test "markdown outline skips fenced code blocks" {
    var in_fence = false;
    try std.testing.expect(matchSymbol(.markdown, "# Heading", "# Heading", true, &in_fence));
    try std.testing.expect(!matchSymbol(.markdown, "```sh", "```sh", true, &in_fence));
    try std.testing.expect(!matchSymbol(.markdown, "# not a heading", "# not a heading", true, &in_fence));
    try std.testing.expect(!matchSymbol(.markdown, "```", "```", true, &in_fence));
    try std.testing.expect(matchSymbol(.markdown, "## Real", "## Real", true, &in_fence));
}
