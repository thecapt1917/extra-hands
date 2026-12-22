const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const sensitive_rel_roots = [_][]const u8{
    ".extra-hands",
    ".gemini-hands",
    ".ssh",
    ".gnupg",
    ".aws",
    ".kube",
    ".docker",
    ".gemini",
    ".config/gh",
    ".config/gcloud",
};

pub fn isAbsolute(raw: []const u8) bool {
    return std.fs.path.isAbsolute(raw);
}

/// Normalizes separators to '/' on Windows comparison and strips trailing slashes (preserving root).
fn normalizeForCompare(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, p.len);
    for (p, 0..) |ch, i| {
        if (builtin.os.tag == .windows) {
            out[i] = if (ch == '\\') '/' else std.ascii.toLower(ch);
        } else {
            out[i] = ch;
        }
    }
    var len = out.len;
    while (len > 1 and out[len - 1] == '/') {
        if (builtin.os.tag == .windows and len == 3 and out[1] == ':') break;
        len -= 1;
    }
    return allocator.realloc(out, len);
}

/// Resolves an absolute path lexically and, if the file or an ancestor exists, via realpath.
pub fn canonical(allocator: std.mem.Allocator, io: Io, raw: []const u8) ![]const u8 {
    const resolved = try std.fs.path.resolve(allocator, &.{raw});
    errdefer allocator.free(resolved);

    // Try realpath on the full path first; if missing, walk up to nearest existing ancestor.
    if (Io.Dir.realPathFileAlloc(Io.Dir.cwd(), io, resolved, allocator)) |real| {
        defer allocator.free(real);
        allocator.free(resolved);
        return allocator.dupe(u8, real);
    } else |_| {}

    var tail: std.ArrayList([]const u8) = .empty;
    defer tail.deinit(allocator);
    var cur: []const u8 = resolved;
    while (true) {
        const base = std.fs.path.basename(cur);
        const dir = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, dir, cur)) break;
        try tail.append(allocator, base);
        if (Io.Dir.realPathFileAlloc(Io.Dir.cwd(), io, dir, allocator)) |real_dir| {
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(allocator);
            try parts.append(allocator, real_dir);
            var i: usize = tail.items.len;
            while (i > 0) {
                i -= 1;
                try parts.append(allocator, tail.items[i]);
            }
            const joined = try std.fs.path.join(allocator, parts.items);
            allocator.free(real_dir);
            allocator.free(resolved);
            return joined;
        } else |_| {}
        cur = dir;
    }
    return resolved;
}

/// Returns true if `path` equals `parent` or is strictly inside `parent`.
pub fn within(allocator: std.mem.Allocator, path: []const u8, parent: []const u8) !bool {
    const np = try normalizeForCompare(allocator, path);
    defer allocator.free(np);
    const npar = try normalizeForCompare(allocator, parent);
    defer allocator.free(npar);
    if (std.mem.eql(u8, np, npar)) return true;
    if (npar.len == 1 and npar[0] == '/') {
        return np.len > 1 and np[0] == '/';
    }
    if (!std.mem.startsWith(u8, np, npar)) return false;
    return np.len > npar.len and np[npar.len] == '/';
}

/// Returns true if `abs_path` sits inside any sensitive credential root under `home`.
pub fn isSensitive(allocator: std.mem.Allocator, abs_path: []const u8, home: []const u8) !bool {
    if (home.len == 0) return false;
    for (sensitive_rel_roots) |rel| {
        const root = try std.fs.path.join(allocator, &.{ home, rel });
        defer allocator.free(root);
        if (try within(allocator, abs_path, root)) return true;
    }
    return false;
}

/// Validates that `raw` is absolute, resolves symlinks, sits inside `workspace`
/// (unless `allow_outside` is true), and is not sensitive.
pub fn ensureAllowedWithOptions(
    allocator: std.mem.Allocator,
    io: Io,
    raw: []const u8,
    workspace: []const u8,
    home: []const u8,
    allow_outside: bool,
) ![]const u8 {
    if (!isAbsolute(raw)) return error.PathNotAbsolute;
    const canon_path = try canonical(allocator, io, raw);
    errdefer allocator.free(canon_path);

    if (!allow_outside) {
        const canon_ws = try canonical(allocator, io, workspace);
        defer allocator.free(canon_ws);
        if (!(try within(allocator, canon_path, canon_ws))) {
            return error.OutsideWorkspace;
        }
    }
    if (try isSensitive(allocator, canon_path, home)) {
        return error.SensitivePath;
    }
    return canon_path;
}

/// Validates that `raw` is absolute, resolves symlinks, sits inside `workspace`, and is not sensitive.
pub fn ensureAllowed(
    allocator: std.mem.Allocator,
    io: Io,
    raw: []const u8,
    workspace: []const u8,
    home: []const u8,
) ![]const u8 {
    return ensureAllowedWithOptions(allocator, io, raw, workspace, home, false);
}

test "within and sensitive path checks" {
    const a = std.testing.allocator;
    try std.testing.expect(try within(a, "D:\\proj\\src\\main.zig", "D:\\proj"));
    try std.testing.expect(try within(a, "D:\\proj", "D:\\proj"));
    try std.testing.expect(!(try within(a, "D:\\proj2\\a.zig", "D:\\proj")));
    try std.testing.expect(try isSensitive(a, "C:\\Users\\me\\.ssh\\id_ed25519", "C:\\Users\\me"));
    try std.testing.expect(try isSensitive(a, "C:\\Users\\me\\.extra-hands\\auth.json", "C:\\Users\\me"));
    try std.testing.expect(!(try isSensitive(a, "C:\\Users\\me\\code\\main.zig", "C:\\Users\\me")));
}

test "ensureAllowedWithOptions enforces sensitive paths even when allow_outside is true" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(
        error.OutsideWorkspace,
        ensureAllowedWithOptions(a, io, "D:\\other\\file.txt", "D:\\proj", "C:\\Users\\me", false),
    );
    const ok = try ensureAllowedWithOptions(a, io, "D:\\other\\file.txt", "D:\\proj", "C:\\Users\\me", true);
    defer a.free(ok);
    try std.testing.expectError(
        error.SensitivePath,
        ensureAllowedWithOptions(a, io, "C:\\Users\\me\\.ssh\\id_rsa", "D:\\proj", "C:\\Users\\me", true),
    );
    try std.testing.expectError(
        error.SensitivePath,
        ensureAllowedWithOptions(a, io, "C:\\Users\\me\\.extra-hands\\auth.json", "D:\\proj", "C:\\Users\\me", true),
    );
}
