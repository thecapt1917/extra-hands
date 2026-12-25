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

/// Validates read access: `raw` must be absolute and not sensitive.
/// When `allow_outside` is false, allows the path if either its resolved real target
/// OR its lexical path (e.g. a symlink/junction placed inside `workspace`) sits inside
/// `workspace`. Sensitive credential roots are always checked against the real target.
pub fn ensureAllowedReadWithOptions(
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
        var ok = try within(allocator, canon_path, canon_ws);
        if (!ok) {
            const lex_path = try std.fs.path.resolve(allocator, &.{raw});
            defer allocator.free(lex_path);
            const lex_ws = try std.fs.path.resolve(allocator, &.{workspace});
            defer allocator.free(lex_ws);
            ok = (try within(allocator, lex_path, canon_ws)) or (try within(allocator, lex_path, lex_ws));
        }
        if (!ok) {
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
    const is_win = builtin.os.tag == .windows;
    const root = if (is_win) "D:\\proj" else "/proj";
    const nested = if (is_win) "D:\\proj\\src\\main.zig" else "/proj/src/main.zig";
    const sibling = if (is_win) "D:\\proj2\\a.zig" else "/proj2/a.zig";
    const home = if (is_win) "C:\\Users\\me" else "/home/me";
    const ssh = if (is_win) "C:\\Users\\me\\.ssh\\id_ed25519" else "/home/me/.ssh/id_ed25519";
    const auth = if (is_win) "C:\\Users\\me\\.extra-hands\\auth.json" else "/home/me/.extra-hands/auth.json";
    const safe = if (is_win) "C:\\Users\\me\\code\\main.zig" else "/home/me/code/main.zig";

    try std.testing.expect(try within(a, nested, root));
    try std.testing.expect(try within(a, root, root));
    try std.testing.expect(!(try within(a, sibling, root)));
    try std.testing.expect(try isSensitive(a, ssh, home));
    try std.testing.expect(try isSensitive(a, auth, home));
    try std.testing.expect(!(try isSensitive(a, safe, home)));
}

test "ensureAllowedWithOptions enforces sensitive paths even when allow_outside is true" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const is_win = builtin.os.tag == .windows;
    const ws = if (is_win) "D:\\proj" else "/proj";
    const outside = if (is_win) "D:\\other\\file.txt" else "/other/file.txt";
    const home = if (is_win) "C:\\Users\\me" else "/home/me";
    const ssh = if (is_win) "C:\\Users\\me\\.ssh\\id_rsa" else "/home/me/.ssh/id_rsa";
    const auth = if (is_win) "C:\\Users\\me\\.extra-hands\\auth.json" else "/home/me/.extra-hands/auth.json";

    try std.testing.expectError(
        error.OutsideWorkspace,
        ensureAllowedWithOptions(a, io, outside, ws, home, false),
    );
    const ok = try ensureAllowedWithOptions(a, io, outside, ws, home, true);
    defer a.free(ok);
    try std.testing.expectError(
        error.SensitivePath,
        ensureAllowedWithOptions(a, io, ssh, ws, home, true),
    );
    try std.testing.expectError(
        error.SensitivePath,
        ensureAllowedWithOptions(a, io, auth, ws, home, true),
    );
}
