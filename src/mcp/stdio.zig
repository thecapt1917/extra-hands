const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const version = @import("../version.zig");
const runtime_mod = @import("../core/runtime.zig");
const registry = @import("../tools/registry.zig");

const max_line_bytes: usize = 8 * 1024 * 1024;
const session_id = "stdio";

fn writeRawLine(io: Io, stdout: *Io.File.Writer, line: []const u8) !void {
    _ = io;
    try stdout.interface.writeAll(line);
    try stdout.interface.writeAll("\n");
    try stdout.interface.flush();
}

fn appendId(allocator: std.mem.Allocator, out: *std.ArrayList(u8), id_val: ?std.json.Value) !void {
    const id = id_val orelse {
        try out.appendSlice(allocator, "null");
        return;
    };
    switch (id) {
        .integer => |n| {
            const s = try std.fmt.allocPrint(allocator, "{d}", .{n});
            defer allocator.free(s);
            try out.appendSlice(allocator, s);
        },
        .string => |s| try config.appendJsonString(allocator, out, s),
        else => try out.appendSlice(allocator, "null"),
    }
}

fn writeError(allocator: std.mem.Allocator, io: Io, stdout: *Io.File.Writer, id_val: ?std.json.Value, code: i32, message: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendId(allocator, &out, id_val);
    const mid = try std.fmt.allocPrint(allocator, ",\"error\":{{\"code\":{d},\"message\":", .{code});
    defer allocator.free(mid);
    try out.appendSlice(allocator, mid);
    try config.appendJsonString(allocator, &out, message);
    try out.appendSlice(allocator, "}}");
    try writeRawLine(io, stdout, out.items);
}

fn stringifyArgsCompact(allocator: std.mem.Allocator, val: ?std.json.Value) ![]u8 {
    const v = val orelse return allocator.dupe(u8, "{}");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{");
    if (v == .object) {
        var first = true;
        var it = v.object.iterator();
        while (it.next()) |kv| {
            if (!first) try out.appendSlice(allocator, ",");
            first = false;
            try config.appendJsonString(allocator, &out, kv.key_ptr.*);
            try out.appendSlice(allocator, ":");
            switch (kv.value_ptr.*) {
                .string => |s| try config.appendJsonString(allocator, &out, s),
                .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
                .integer => |n| {
                    const s = try std.fmt.allocPrint(allocator, "{d}", .{n});
                    defer allocator.free(s);
                    try out.appendSlice(allocator, s);
                },
                else => try out.appendSlice(allocator, "..."),
            }
        }
    }
    try out.appendSlice(allocator, "}");
    return out.toOwnedSlice(allocator);
}

pub fn serve(base_allocator: std.mem.Allocator, io: Io, rt: *runtime_mod.Runtime, svc: registry.Services) !void {
    rt.services = svc;
    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);

    var stdin_buf: [16 * 1024]u8 = undefined;
    var stdin_reader: Io.File.Reader = .init(.stdin(), io, &stdin_buf);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(base_allocator);

    while (true) {
        line_buf.clearRetainingCapacity();
        const read_more = readLine(&stdin_reader.interface, base_allocator, &line_buf, max_line_bytes) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const trimmed = std.mem.trim(u8, line_buf.items, " \t\r\n");
        if (trimmed.len == 0) {
            if (!read_more) break;
            continue;
        }

        var req_arena = std.heap.ArenaAllocator.init(base_allocator);
        defer req_arena.deinit();
        const a = req_arena.allocator();

        handleLine(a, io, rt, svc, &stdout_writer, trimmed) catch |err| {
            std.debug.print("extra-hands stdio error: {s}\n", .{@errorName(err)});
        };
        if (!read_more) break;
    }
}

fn readLine(reader: *Io.Reader, allocator: std.mem.Allocator, out: *std.ArrayList(u8), limit: usize) !bool {
    while (out.items.len < limit) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (out.items.len > 0) return false;
                return error.EndOfStream;
            },
            else => return err,
        };
        if (b == '\n') return true;
        try out.append(allocator, b);
    }
    return error.LineTooLong;
}

pub const supported_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };
pub const max_batch_items: usize = 64;

pub fn negotiateProtocolVersion(requested: ?[]const u8) []const u8 {
    const req = requested orelse return "2025-11-25";
    for (supported_versions) |v| {
        if (std.mem.eql(u8, v, req)) return v;
    }
    return "2025-11-25";
}

fn handleLine(
    allocator: std.mem.Allocator,
    io: Io,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    stdout: *Io.File.Writer,
    line: []const u8,
) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch {
        try writeError(allocator, io, stdout, null, -32700, "Parse error");
        return;
    };
    if (parsed.value == .array) {
        const items = parsed.value.array.items;
        if (items.len == 0 or items.len > max_batch_items) {
            try writeError(allocator, io, stdout, null, -32600, "Invalid Request");
            return;
        }
        var results: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (item != .object) {
                try results.append(allocator, try allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}"));
                continue;
            }
            if (try handleObject(allocator, io, rt, svc, stdout, item.object, false)) |b| {
                try results.append(allocator, b);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        try out.append(allocator, '[');
        for (results.items, 0..) |r, i| {
            if (i > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, r);
        }
        try out.append(allocator, ']');
        try writeRawLine(io, stdout, out.items);
        return;
    }
    if (parsed.value != .object) {
        try writeError(allocator, io, stdout, null, -32600, "Invalid Request");
        return;
    }
    if (try handleObject(allocator, io, rt, svc, stdout, parsed.value.object, false)) |b| {
        try writeRawLine(io, stdout, b);
    }
}

/// Handles one JSON-RPC request object. Returns the response JSON text (without newline) or null for notifications.
fn handleObject(
    allocator: std.mem.Allocator,
    io: Io,
    rt: *runtime_mod.Runtime,
    svc: registry.Services,
    stdout: *Io.File.Writer,
    obj: std.json.ObjectMap,
    emit: bool,
) !?[]const u8 {
    const id_val = obj.get("id");
    const method_val = obj.get("method") orelse {
        if (emit and id_val != null) try writeError(allocator, io, stdout, id_val, -32600, "Missing method");
        return null;
    };
    if (method_val != .string) {
        if (emit) try writeError(allocator, io, stdout, id_val, -32600, "Invalid method");
        return null;
    }
    const method = method_val.string;

    // Notifications have no id and expect no reply.
    if (std.mem.startsWith(u8, method, "notifications/") and id_val == null) {
        return null;
    }

    if (std.mem.eql(u8, method, "initialize")) {
        const instr = try registry.instructions(allocator, rt);
        var req_ver: ?[]const u8 = null;
        if (obj.get("params")) |pv| {
            if (pv == .object) {
                if (pv.object.get("protocolVersion")) |vv| {
                    if (vv == .string) req_ver = vv.string;
                }
            }
        }
        const proto = negotiateProtocolVersion(req_ver);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendId(allocator, &out, id_val);
        try out.appendSlice(allocator, ",\"result\":{\"protocolVersion\":");
        try config.appendJsonString(allocator, &out, proto);
        try out.appendSlice(allocator, ",\"capabilities\":{\"tools\":{\"listChanged\":false}},\"serverInfo\":{\"name\":");
        try config.appendJsonString(allocator, &out, version.app_name);
        try out.appendSlice(allocator, ",\"title\":\"Extra Hands\",\"version\":");
        try config.appendJsonString(allocator, &out, version.version);
        try out.appendSlice(allocator, "},\"instructions\":");
        try config.appendJsonString(allocator, &out, instr);
        try out.appendSlice(allocator, "}}");
        if (emit) try writeRawLine(io, stdout, out.items);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.eql(u8, method, "ping")) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendId(allocator, &out, id_val);
        try out.appendSlice(allocator, ",\"result\":{}}");
        if (emit) try writeRawLine(io, stdout, out.items);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        const list_json = try registry.toolsListJson(allocator, rt.yolo, svc.code.available(), svc.gateway);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendId(allocator, &out, id_val);
        try out.appendSlice(allocator, ",\"result\":");
        try out.appendSlice(allocator, list_json);
        try out.appendSlice(allocator, "}");
        if (emit) try writeRawLine(io, stdout, out.items);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse {
            if (emit) try writeError(allocator, io, stdout, id_val, -32602, "Missing params");
            return null;
        };
        if (params != .object) {
            if (emit) try writeError(allocator, io, stdout, id_val, -32602, "Invalid params");
            return null;
        }
        const name_v = params.object.get("name") orelse {
            if (emit) try writeError(allocator, io, stdout, id_val, -32602, "Missing tool name");
            return null;
        };
        if (name_v != .string) {
            if (emit) try writeError(allocator, io, stdout, id_val, -32602, "Invalid tool name");
            return null;
        }
        const args_val = params.object.get("arguments");
        const args_str = try stringifyArgsCompact(allocator, args_val);
        const res = try registry.call(allocator, rt, svc, session_id, name_v.string, args_val, args_str);

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendId(allocator, &out, id_val);
        try out.appendSlice(allocator, ",\"result\":{\"content\":[");
        if (res.image_mime) |mime| {
            const img = res.image_data orelse &.{};
            const enc_len = std.base64.standard.Encoder.calcSize(img.len);
            const b64 = try allocator.alloc(u8, enc_len);
            _ = std.base64.standard.Encoder.encode(b64, img);
            try out.appendSlice(allocator, "{\"type\":\"image\",\"mimeType\":");
            try config.appendJsonString(allocator, &out, mime);
            try out.appendSlice(allocator, ",\"data\":");
            try config.appendJsonString(allocator, &out, b64);
            try out.appendSlice(allocator, "}");
        } else {
            try out.appendSlice(allocator, "{\"type\":\"text\",\"text\":");
            try config.appendJsonString(allocator, &out, res.text);
            try out.appendSlice(allocator, "}");
        }
        try out.appendSlice(allocator, "],\"isError\":");
        try out.appendSlice(allocator, if (res.is_error) "true}}" else "false}}");
        if (emit) try writeRawLine(io, stdout, out.items);
        return try out.toOwnedSlice(allocator);
    }

    if (id_val != null) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendId(allocator, &out, id_val);
        try out.appendSlice(allocator, ",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
        if (emit) try writeRawLine(io, stdout, out.items);
        return try out.toOwnedSlice(allocator);
    }
    return null;
}


test "negotiateProtocolVersion falls back to latest or echoes supported" {
    try std.testing.expectEqualStrings("2024-11-05", negotiateProtocolVersion("2024-11-05"));
    try std.testing.expectEqualStrings("2025-11-25", negotiateProtocolVersion("2025-11-25"));
    try std.testing.expectEqualStrings("2025-11-25", negotiateProtocolVersion("1999-01-01"));
    try std.testing.expectEqualStrings("2025-11-25", negotiateProtocolVersion(null));
}
