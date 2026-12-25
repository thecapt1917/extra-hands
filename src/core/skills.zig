const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const path_mod = @import("path.zig");
const files_mod = @import("files.zig");

pub const max_skills: usize = 200;
pub const max_instructions_bytes: usize = 8 * 1024;
pub const max_json_bytes: usize = 56 * 1024;
pub const max_convention_bytes: usize = 16 * 1024;

pub const Convention = struct {
    name: []const u8,
    path: []const u8,
    content: []const u8 = "",
    truncated: bool = false,
};

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
};

pub const Index = struct {
    workspace: []const u8,
    conventions: []const Convention,
    skills: []const Skill,
    omitted: usize,
};

fn sanitizeOneLine(allocator: std.mem.Allocator, raw: []const u8, max_len: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var prev_space = true;
    for (raw) |ch| {
        const is_ws = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
        if (is_ws) {
            if (!prev_space and out.items.len < max_len) {
                try out.append(allocator, ' ');
            }
            prev_space = true;
        } else if (ch >= 0x20 and ch != 0x7F) {
            if (out.items.len >= max_len) break;
            try out.append(allocator, ch);
            prev_space = false;
        }
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    return allocator.dupe(u8, trimmed);
}

fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn parseFrontmatter(allocator: std.mem.Allocator, data: []const u8, fallback_name: []const u8) !struct { name: []const u8, description: []const u8 } {
    var name: []const u8 = fallback_name;
    var desc: []const u8 = "";

    var rest = data;
    if (std.mem.startsWith(u8, rest, "\xEF\xBB\xBF")) rest = rest[3..];
    if (std.mem.startsWith(u8, rest, "---")) {
        var it = std.mem.splitScalar(u8, rest, '\n');
        _ = it.next(); // opening ---
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "---")) break;
            if (std.mem.startsWith(u8, line, "name:")) {
                const v = stripQuotes(std.mem.trim(u8, line[5..], " \t"));
                if (v.len > 0) name = v;
            } else if (std.mem.startsWith(u8, line, "description:")) {
                const v = stripQuotes(std.mem.trim(u8, line[12..], " \t"));
                desc = v;
            }
        }
    }
    return .{
        .name = try sanitizeOneLine(allocator, name, 80),
        .description = try sanitizeOneLine(allocator, desc, 240),
    };
}

fn skillLessThan(_: void, a: Skill, b: Skill) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn loadIndex(allocator: std.mem.Allocator, io: Io, workspace: []const u8, home: []const u8, include_bodies: bool) !Index {
    var convs: std.ArrayList(Convention) = .empty;
    var skills: std.ArrayList(Skill) = .empty;
    var omitted: usize = 0;

    // Conventions: AGENTS.md and CLAUDE.md at workspace root.
    for ([_][]const u8{ "AGENTS.md", "CLAUDE.md" }) |fname| {
        const p = try std.fs.path.join(allocator, &.{ workspace, fname });
        const allowed = path_mod.ensureAllowed(allocator, io, p, workspace, home) catch continue;
        const st = Io.Dir.statFile(Io.Dir.cwd(), io, allowed, .{}) catch continue;
        if (st.kind != .file) continue;

        var content: []const u8 = "";
        var truncated = false;
        if (include_bodies) {
            if (Io.Dir.readFileAlloc(Io.Dir.cwd(), io, allowed, allocator, .limited(max_convention_bytes + 4096))) |raw| {
                defer allocator.free(raw);
                if (raw.len > max_convention_bytes) {
                    const cut = files_mod.utf8Floor(raw, max_convention_bytes);
                    content = try allocator.dupe(u8, raw[0..cut]);
                    truncated = true;
                } else {
                    content = try allocator.dupe(u8, raw);
                }
            } else |_| {}
        }
        try convs.append(allocator, .{
            .name = fname,
            .path = allowed,
            .content = content,
            .truncated = truncated,
        });
    }

    // Skills: strictly <workspace>/.agents/skills/*/SKILL.md
    const skills_dir = try std.fs.path.join(allocator, &.{ workspace, ".agents", "skills" });
    defer allocator.free(skills_dir);
    if (Io.Dir.openDirAbsolute(io, skills_dir, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            const skill_path = try std.fs.path.join(allocator, &.{ skills_dir, entry.name, "SKILL.md" });
            defer allocator.free(skill_path);
            const allowed = path_mod.ensureAllowedReadWithOptions(allocator, io, skill_path, workspace, home, false) catch {
                continue;
            };
            const st = Io.Dir.statFile(Io.Dir.cwd(), io, allowed, .{}) catch continue;
            if (st.kind != .file) continue;
            const raw = Io.Dir.readFileAlloc(Io.Dir.cwd(), io, allowed, allocator, .limited(64 * 1024)) catch continue;
            defer allocator.free(raw);
            const fm = try parseFrontmatter(allocator, raw, entry.name);
            try skills.append(allocator, .{
                .name = fm.name,
                .description = fm.description,
                .path = allowed,
            });
        }
    } else |_| {}

    std.mem.sort(Skill, skills.items, {}, skillLessThan);
    if (skills.items.len > max_skills) {
        omitted = skills.items.len - max_skills;
        skills.items.len = max_skills;
    }

    return .{
        .workspace = try allocator.dupe(u8, workspace),
        .conventions = try convs.toOwnedSlice(allocator),
        .skills = try skills.toOwnedSlice(allocator),
        .omitted = omitted,
    };
}

pub fn indexToJsonAlloc(allocator: std.mem.Allocator, idx: Index, include_bodies: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"workspace\":");
    try config.appendJsonString(allocator, &out, idx.workspace);
    try out.appendSlice(allocator, ",\"conventions\":[");
    for (idx.conventions, 0..) |c, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"name\":");
        try config.appendJsonString(allocator, &out, c.name);
        try out.appendSlice(allocator, ",\"path\":");
        try config.appendJsonString(allocator, &out, c.path);
        if (include_bodies) {
            try out.appendSlice(allocator, ",\"truncated\":");
            try out.appendSlice(allocator, if (c.truncated) "true" else "false");
            try out.appendSlice(allocator, ",\"content\":");
            try config.appendJsonString(allocator, &out, c.content);
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "],\"skills\":[");

    var written_skills: usize = 0;
    var extra_omitted: usize = 0;
    for (idx.skills) |s| {
        var entry: std.ArrayList(u8) = .empty;
        defer entry.deinit(allocator);
        if (written_skills > 0) try entry.append(allocator, ',');
        try entry.appendSlice(allocator, "{\"name\":");
        try config.appendJsonString(allocator, &entry, s.name);
        try entry.appendSlice(allocator, ",\"description\":");
        try config.appendJsonString(allocator, &entry, s.description);
        try entry.appendSlice(allocator, ",\"path\":");
        try config.appendJsonString(allocator, &entry, s.path);
        try entry.append(allocator, '}');

        if (out.items.len + entry.items.len + 48 > max_json_bytes) {
            extra_omitted = idx.skills.len - written_skills;
            break;
        }
        try out.appendSlice(allocator, entry.items);
        written_skills += 1;
    }
    const tail = try std.fmt.allocPrint(allocator, "],\"omitted\":{d}}}", .{idx.omitted + extra_omitted});
    defer allocator.free(tail);
    try out.appendSlice(allocator, tail);
    return out.toOwnedSlice(allocator);
}

pub fn renderInstructions(allocator: std.mem.Allocator, static_guide: []const u8, idx: Index) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, static_guide);
    const root_line = try std.fmt.allocPrint(allocator, "\nWorkspace root: {s}\n", .{idx.workspace});
    defer allocator.free(root_line);
    try out.appendSlice(allocator, root_line);

    for (idx.conventions) |c| {
        const line = try std.fmt.allocPrint(allocator, "Convention ({s}): read {s} before acting.\n", .{ c.name, c.path });
        defer allocator.free(line);
        if (out.items.len + line.len > max_instructions_bytes) break;
        try out.appendSlice(allocator, line);
    }

    var shown: usize = 0;
    for (idx.skills) |s| {
        const line = try std.fmt.allocPrint(allocator, "- {s} — {s} — {s}\n", .{ s.name, s.description, s.path });
        defer allocator.free(line);
        if (out.items.len + line.len + 64 > max_instructions_bytes) break;
        try out.appendSlice(allocator, line);
        shown += 1;
    }
    const omitted_total = idx.omitted + (idx.skills.len - shown);
    if (omitted_total > 0) {
        const more = try std.fmt.allocPrint(allocator, "… and {d} more skills, call list_skills\n", .{omitted_total});
        defer allocator.free(more);
        if (out.items.len + more.len <= max_instructions_bytes) {
            try out.appendSlice(allocator, more);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "parseFrontmatter strips quotes and sanitizes newlines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fm = try parseFrontmatter(a, "---\nname: \"my-skill\"\ndescription: 'Line one\t  two'\n---\n# Body", "fallback");
    try std.testing.expectEqualStrings("my-skill", fm.name);
    try std.testing.expectEqualStrings("Line one two", fm.description);
}
