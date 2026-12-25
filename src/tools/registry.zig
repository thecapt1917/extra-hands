const std = @import("std");
const config = @import("../config.zig");
const version = @import("../version.zig");
const runtime_mod = @import("../core/runtime.zig");
const files_mod = @import("../core/files.zig");
const search_mod = @import("../core/search.zig");
const outline_mod = @import("../core/outline.zig");
const skills_mod = @import("../core/skills.zig");
const shell_mod = @import("../core/shell.zig");
const guard_mod = @import("../core/guard.zig");
const codemode_mod = @import("../core/codemode.zig");
const gateway_mod = @import("../mcp/gateway.zig");

pub const max_tool_output_bytes: usize = 64 * 1024;

pub const static_guide =
    \\Extra Hands operates directly on the configured local workspace.
    \\Pass absolute paths inside the workspace. Call workspace_context first to load live AGENTS.md/CLAUDE.md rules and skills.
;

pub const Services = struct {
    tasks: *shell_mod.TaskManager,
    code: *codemode_mod.Manager,
    gateway: ?*gateway_mod.Gateway = null,
    mode: []const u8 = "stdio",
    local_mcp: ?[]const u8 = null,
    public_mcp: ?[]const u8 = null,
};

pub const ToolResult = struct {
    text: []const u8 = "",
    image_mime: ?[]const u8 = null,
    image_data: ?[]const u8 = null,
    is_error: bool = false,
};



pub fn instructions(allocator: std.mem.Allocator, rt: *runtime_mod.Runtime) ![]u8 {
    const idx = try skills_mod.loadIndex(allocator, rt.io, rt.workspace, rt.home, false);
    return skills_mod.renderInstructions(allocator, static_guide, idx);
}

pub fn toolsListJson(allocator: std.mem.Allocator, yolo: bool, has_worker: bool, gateway: ?*gateway_mod.Gateway) ![]u8 {
    const destructive = if (yolo) "false" else "true";
    const base = try std.fmt.allocPrint(allocator,
        "{{\"tools\":[" ++
        "{{\"name\":\"server_info\",\"description\":\"Report current mode, workspace, sandbox status, and version. Does not read files.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{}}}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"workspace_context\",\"description\":\"Return live workspace root, inlined AGENTS.md/CLAUDE.md contents (up to 16 KB each), and the up-to-date .agents/skills/*/SKILL.md index as JSON within 56 KB.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{}}}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"list_skills\",\"description\":\"Return the workspace skill and convention index as JSON (no file bodies).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{}}}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"list_dir\",\"description\":\"List one directory inside the workspace.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"type\":\"string\",\"description\":\"Absolute directory path inside the workspace.\"}}}},\"required\":[\"Path\"]}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"read_file\",\"description\":\"Read a text file (1-based line numbers, max 800 lines / 46080 bytes) or inline PNG/JPEG/GIF/WebP image up to 5 MB. Mode 'head' (default) reads forward; Mode 'tail' with Lines returns the last N lines.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"type\":\"string\",\"description\":\"Absolute file path inside the workspace.\"}},\"StartLine\":{{\"type\":\"integer\"}},\"EndLine\":{{\"type\":\"integer\"}},\"ByteOffset\":{{\"type\":\"integer\"}},\"Mode\":{{\"type\":\"string\",\"enum\":[\"head\",\"tail\"]}},\"Lines\":{{\"type\":\"integer\"}}}},\"required\":[\"Path\"]}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"write_file\",\"description\":\"Create or overwrite a regular file inside the workspace. Existing files require Overwrite or Append.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"type\":\"string\"}},\"Content\":{{\"type\":\"string\"}},\"Overwrite\":{{\"type\":\"boolean\"}},\"Append\":{{\"type\":\"boolean\"}}}},\"required\":[\"Path\",\"Content\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":{s},\"idempotentHint\":false,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"edit_file\",\"description\":\"Replace exact Target text with Replacement inside an existing workspace file (unique match unless ReplaceAll is true). Pass Edits (array of {{Target, Replacement, ReplaceAll?}}) to apply multiple edits atomically.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"type\":\"string\"}},\"Target\":{{\"type\":\"string\"}},\"Replacement\":{{\"type\":\"string\"}},\"ReplaceAll\":{{\"type\":\"boolean\"}},\"Edits\":{{\"type\":\"array\",\"items\":{{\"type\":\"object\",\"properties\":{{\"Target\":{{\"type\":\"string\"}},\"Replacement\":{{\"type\":\"string\"}},\"ReplaceAll\":{{\"type\":\"boolean\"}}}},\"required\":[\"Target\",\"Replacement\"]}}}}}},\"required\":[\"Path\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":{s},\"idempotentHint\":false,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"find_by_name\",\"description\":\"Find files or directories by name glob inside the workspace (e.g. *.zig).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"type\":\"string\"}},\"Pattern\":{{\"type\":\"string\"}}}},\"required\":[\"Path\",\"Pattern\"]}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"grep_search\",\"description\":\"Search file contents inside the workspace with literal or regex matching. Path accepts a string or array of paths; optional Glob filters file names (e.g. *.zig).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"oneOf\":[{{\"type\":\"string\"}},{{\"type\":\"array\",\"items\":{{\"type\":\"string\"}}}}]}},\"Query\":{{\"type\":\"string\"}},\"CaseInsensitive\":{{\"type\":\"boolean\"}},\"IsRegex\":{{\"type\":\"boolean\"}},\"Glob\":{{\"type\":\"string\"}}}},\"required\":[\"Path\",\"Query\"]}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"code_outline\",\"description\":\"Deterministic structural outline (symbols and Markdown headings with line numbers) for a file or directory. MaxDepth (default 4, max 10) controls directory recursion depth; IncludePrivate (default false) reveals non-exported/private symbols (including JS/TS declarations without export and indented Python class methods).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Path\":{{\"type\":\"string\"}},\"MaxDepth\":{{\"type\":\"integer\"}},\"MaxFiles\":{{\"type\":\"integer\"}},\"IncludePrivate\":{{\"type\":\"boolean\"}}}},\"required\":[\"Path\"]}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"run_command\",\"description\":\"Run a shell command inside the workspace (Windows uses cmd.exe; use cd or echo %cd% instead of pwd). Destructive commands require Confirm unless sandboxed or --yolo.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"CommandLine\":{{\"type\":\"string\"}},\"toolSummary\":{{\"type\":\"string\"}},\"WaitMsBeforeAsync\":{{\"type\":\"integer\"}},\"IsDaemon\":{{\"type\":\"boolean\"}},\"Confirm\":{{\"type\":\"boolean\"}}}},\"required\":[\"CommandLine\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":{s},\"idempotentHint\":false,\"openWorldHint\":true}}}}," ++
        "{{\"name\":\"manage_task\",\"description\":\"List, inspect status, send input to, or kill background tasks scoped to the current session.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Action\":{{\"type\":\"string\",\"enum\":[\"list\",\"status\",\"send_input\",\"kill\"]}},\"TaskId\":{{\"type\":\"string\"}},\"Input\":{{\"type\":\"string\"}}}},\"required\":[\"Action\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":false,\"idempotentHint\":false,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"session_memory\",\"description\":\"In-memory session scratchpad shared with mem.* in execute (up to 64 keys, 256 KB/value, 2 MB total).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Action\":{{\"type\":\"string\",\"enum\":[\"get\",\"set\",\"delete\",\"list\",\"clear\"]}},\"Key\":{{\"type\":\"string\"}},\"Value\":{{\"type\":\"string\"}}}},\"required\":[\"Action\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"project_notes\",\"description\":\"Persistent workspace-scoped notes saved to disk under ~/.extra-hands/projects/<hash>/notes.json (survives restarts and new chats; up to 64 keys / 64 KB total). Use this for durable decisions, conventions, and context instead of session_memory.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Action\":{{\"type\":\"string\",\"enum\":[\"get\",\"set\",\"delete\",\"list\",\"clear\"]}},\"Key\":{{\"type\":\"string\"}},\"Value\":{{\"type\":\"string\"}}}},\"required\":[\"Action\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
        "{{\"name\":\"manage_plan\",\"description\":\"Session-scoped checklist (Goal, up to 25 Steps, up to 25 Findings).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"Action\":{{\"type\":\"string\",\"enum\":[\"set\",\"get\",\"clear\"]}},\"Goal\":{{\"type\":\"string\"}},\"Steps\":{{\"type\":\"array\",\"items\":{{\"type\":\"object\",\"properties\":{{\"Title\":{{\"type\":\"string\"}},\"Status\":{{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\",\"skipped\",\"failed\"]}},\"Note\":{{\"type\":\"string\"}}}},\"required\":[\"Title\"]}}}},\"Findings\":{{\"type\":\"array\",\"items\":{{\"type\":\"string\"}}}}}},\"required\":[\"Action\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}"
    , .{ destructive, destructive, destructive });

    const full = if (!has_worker)
        try std.fmt.allocPrint(allocator, "{s}", .{base})
    else
        try std.fmt.allocPrint(allocator,
            "{s}," ++
            "{{\"name\":\"execute\",\"description\":\"Run an isolated Python-subset Code Mode snippet calling await tools.*, await gather([...]), and sync mem.set/mem.get (do NOT await mem.*). Pass un-awaited coroutines to gather(). Module imports (e.g. time) are blocked. Prefer absolute workspace paths. To populate the response 'result' field, end with an expression or use top-level 'return <expr>' (assignments and print() return null; print() output goes to 'logs'). Tool errors appear as r['isError']==True and set has_tool_error/tool_errors on the response while execute status stays 'done'; Python exceptions yield status 'error'. If execution runs longer than yield_time_ms (default 10000), it returns status 'running' with an execution_id for direct poll_execution or cancel_execution. Example: res = await tools.read_file({{\\\"Path\\\": \\\"README.md\\\"}}); return res.\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"code\":{{\"type\":\"string\"}},\"yield_time_ms\":{{\"type\":\"integer\"}}}},\"required\":[\"code\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":{s},\"idempotentHint\":false,\"openWorldHint\":true}}}}," ++
            "{{\"name\":\"poll_execution\",\"description\":\"Inspect a running or completed Code Mode execution record by execution_id. Direct MCP tool call only (blocked inside execute).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"execution_id\":{{\"type\":\"string\"}}}},\"required\":[\"execution_id\"]}},\"annotations\":{{\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}," ++
            "{{\"name\":\"cancel_execution\",\"description\":\"Cancel a running Code Mode execution by execution_id (idempotent on completed records). Direct MCP tool call only (blocked inside execute).\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"execution_id\":{{\"type\":\"string\"}}}},\"required\":[\"execution_id\"]}},\"annotations\":{{\"readOnlyHint\":false,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false}}}}"
        , .{ base, destructive });
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, full);
    if (gateway) |gw| {
        var first = false;
        try gw.appendToolsJson(allocator, &out, &first);
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

fn capOutput(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len <= max_tool_output_bytes) return text;
    const cut = files_mod.utf8Floor(text, max_tool_output_bytes);
    return std.fmt.allocPrint(allocator, "{s}\n[Output truncated at 64 KB. Narrow your query.]", .{text[0..cut]});
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn getBoolOpt(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const v = obj.get(key) orelse return null;
    if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    return null;
}

fn codeInvokeAdapter(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    session_id: []const u8,
    tool_name: []const u8,
    args_val: ?std.json.Value,
    raw_args_json: []const u8,
) anyerror!codemode_mod.InvokeResult {
    const svc = rt.services orelse return error.ServicesUnavailable;
    const res = try call(allocator, rt, svc, session_id, tool_name, args_val, raw_args_json);
    return .{ .text = res.text, .is_error = res.is_error };
}

pub fn call(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    svc: Services,
    session_id: []const u8,
    tool_name: []const u8,
    args_val: ?std.json.Value,
    raw_args_json: []const u8,
) !ToolResult {
    const res = dispatch(allocator, rt, svc, session_id, tool_name, args_val) catch |err| {
        const path_ctx: ?[]const u8 = if (args_val) |av| (if (av == .object) getString(av.object, "Path") else null) else null;
        const msg = if (path_ctx != null and (err == error.FileNotFound or err == error.DirectoryNotFound or err == error.OutsideWorkspace or err == error.NotDir))
            try std.fmt.allocPrint(allocator, "Error: {s} ({s})", .{ @errorName(err), path_ctx.? })
        else
            try std.fmt.allocPrint(allocator, "Error: {s}", .{@errorName(err)});
        rt.audit.record(session_id, tool_name, raw_args_json, msg, true);
        return .{ .text = msg, .is_error = true };
    };
    const capped = if (res.image_data == null) try capOutput(allocator, res.text) else res.text;
    rt.audit.record(session_id, tool_name, raw_args_json, if (res.image_mime) |m| m else capped, res.is_error);
    return .{
        .text = capped,
        .image_mime = res.image_mime,
        .image_data = res.image_data,
        .is_error = res.is_error,
    };
}

fn dispatch(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.Runtime,
    svc: Services,
    session_id: []const u8,
    tool_name: []const u8,
    args_val: ?std.json.Value,
) !ToolResult {
    const obj: std.json.ObjectMap = if (args_val) |v| (if (v == .object) v.object else return error.InvalidArguments) else .empty;

    if (std.mem.eql(u8, tool_name, "server_info")) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"name\":");
        try config.appendJsonString(allocator, &out, version.app_name);
        try out.appendSlice(allocator, ",\"version\":");
        try config.appendJsonString(allocator, &out, version.version);
        try out.appendSlice(allocator, ",\"mode\":");
        try config.appendJsonString(allocator, &out, svc.mode);
        if (svc.local_mcp) |u| {
            try out.appendSlice(allocator, ",\"localMcp\":");
            try config.appendJsonString(allocator, &out, u);
        }
        if (svc.public_mcp) |u| {
            try out.appendSlice(allocator, ",\"publicMcp\":");
            try config.appendJsonString(allocator, &out, u);
        }
        try out.appendSlice(allocator, ",\"workspace\":");
        try config.appendJsonString(allocator, &out, rt.workspace);
        try out.appendSlice(allocator, ",\"sandbox\":");
        try config.appendJsonString(allocator, &out, rt.sandbox_mode.str());
        try out.appendSlice(allocator, ",\"yolo\":");
        try out.appendSlice(allocator, if (rt.yolo) "true" else "false");
        try out.appendSlice(allocator, ",\"allowOutsideRead\":");
        try out.appendSlice(allocator, if (rt.allowOutsideRead()) "true" else "false");
        try out.appendSlice(allocator, ",\"codemode\":");
        try out.appendSlice(allocator, if (svc.code.available()) "true}" else "false}");
        return .{ .text = try out.toOwnedSlice(allocator) };
    }
    if (std.mem.eql(u8, tool_name, "workspace_context")) {
        const idx = try skills_mod.loadIndex(allocator, rt.io, rt.workspace, rt.home, true);
        const base_json = try skills_mod.indexToJsonAlloc(allocator, idx, true);
        const pcount = rt.projectNotesCount();
        if (base_json.len > 0 and base_json[base_json.len - 1] == '}') {
            return .{ .text = try std.fmt.allocPrint(allocator, "{s},\"projectNotesCount\":{d}}}", .{ base_json[0 .. base_json.len - 1], pcount }) };
        }
        return .{ .text = base_json };
    }
    if (std.mem.eql(u8, tool_name, "list_skills")) {
        const idx = try skills_mod.loadIndex(allocator, rt.io, rt.workspace, rt.home, false);
        return .{ .text = try skills_mod.indexToJsonAlloc(allocator, idx, false) };
    }
    if (std.mem.eql(u8, tool_name, "list_dir")) {
        const raw_path = getString(obj, "Path") orelse return error.MissingPath;
        const allowed = try rt.ensureAllowedRead(allocator, raw_path);
        return .{ .text = try search_mod.listDir(allocator, rt.io, allowed) };
    }
    if (std.mem.eql(u8, tool_name, "find_by_name")) {
        const raw_path = getString(obj, "Path") orelse return error.MissingPath;
        const pattern = getString(obj, "Pattern") orelse return error.MissingPattern;
        const allowed = try rt.ensureAllowedRead(allocator, raw_path);
        return .{ .text = try search_mod.findByNameOpts(allocator, rt.io, allowed, pattern, rt.workspace, rt.home, rt.allowOutsideRead()) };
    }
    if (std.mem.eql(u8, tool_name, "grep_search")) {
        const query = getString(obj, "Query") orelse return error.MissingQuery;
        var roots: std.ArrayList([]const u8) = .empty;
        const pv = obj.get("Path") orelse return error.MissingPath;
        switch (pv) {
            .string => |s| try roots.append(allocator, try rt.ensureAllowedRead(allocator, s)),
            .array => |arr| {
                if (arr.items.len == 0) return error.MissingPath;
                for (arr.items) |item| {
                    if (item != .string) return error.InvalidPath;
                    try roots.append(allocator, try rt.ensureAllowedRead(allocator, item.string));
                }
            },
            else => return error.InvalidPath,
        }
        return .{ .text = try search_mod.grepSearchMultiOpts(allocator, rt.io, roots.items, query, getBool(obj, "CaseInsensitive"), getBool(obj, "IsRegex"), getString(obj, "Glob"), rt.workspace, rt.home, rt.allowOutsideRead()) };
    }
    if (std.mem.eql(u8, tool_name, "code_outline")) {
        const raw_path = getString(obj, "Path") orelse return error.MissingPath;
        const allowed = try rt.ensureAllowedRead(allocator, raw_path);
        return .{ .text = try outline_mod.codeOutline(allocator, rt.io, allowed, .{
            .max_depth = getUsize(obj, "MaxDepth"),
            .max_files = getUsize(obj, "MaxFiles"),
            .include_private = getBoolOpt(obj, "IncludePrivate"),
            .allow_outside = rt.allowOutsideRead(),
        }, rt.workspace, rt.home) };
    }
    if (std.mem.eql(u8, tool_name, "read_file")) {
        const raw_path = getString(obj, "Path") orelse return error.MissingPath;
        const allowed = try rt.ensureAllowedRead(allocator, raw_path);
        const mode: files_mod.ReadMode = if (obj.get("Mode")) |mv| blk: {
            if (mv != .string) return error.InvalidReadMode;
            if (std.mem.eql(u8, mv.string, "head")) break :blk .head;
            if (std.mem.eql(u8, mv.string, "tail")) break :blk .tail;
            return error.InvalidReadMode;
        } else .head;
        const r = try files_mod.readFileMode(allocator, rt.io, allowed, getUsize(obj, "StartLine"), getUsize(obj, "EndLine"), getUsize(obj, "ByteOffset"), mode, getUsize(obj, "Lines"));
        return switch (r) {
            .text => |t| .{ .text = t },
            .image => |img| .{ .image_mime = img.mime, .image_data = img.data },
        };
    }
    if (std.mem.eql(u8, tool_name, "write_file")) {
        const raw_path = getString(obj, "Path") orelse return error.MissingPath;
        const content = getString(obj, "Content") orelse return error.MissingContent;
        const allowed = try rt.ensureAllowedWrite(allocator, raw_path);
        try rt.ensureClaim(session_id, allowed);
        return .{ .text = try files_mod.writeFile(allocator, rt.io, allowed, content, getBool(obj, "Overwrite"), getBool(obj, "Append")) };
    }
    if (std.mem.eql(u8, tool_name, "edit_file")) {
        const raw_path = getString(obj, "Path") orelse return error.MissingPath;
        const allowed = try rt.ensureAllowedWrite(allocator, raw_path);
        try rt.ensureClaim(session_id, allowed);
        if (obj.get("Edits")) |ev| {
            if (ev != .array or ev.array.items.len == 0) return error.InvalidEdits;
            var ops: std.ArrayList(files_mod.EditOp) = .empty;
            for (ev.array.items) |item| {
                if (item != .object) return error.InvalidEdits;
                const t = getString(item.object, "Target") orelse return error.MissingTarget;
                const r = getString(item.object, "Replacement") orelse return error.MissingReplacement;
                try ops.append(allocator, .{ .target = t, .replacement = r, .replace_all = getBool(item.object, "ReplaceAll") });
            }
            const msg = files_mod.editFileMulti(allocator, rt.io, allowed, ops.items) catch |err| {
                return .{ .text = try std.fmt.allocPrint(allocator, "Error: {s}", .{@errorName(err)}), .is_error = true };
            };
            return .{ .text = msg };
        }
        const target = getString(obj, "Target") orelse return error.MissingTarget;
        const replacement = getString(obj, "Replacement") orelse return error.MissingReplacement;
        const msg = files_mod.editFile(allocator, rt.io, allowed, target, replacement, getBool(obj, "ReplaceAll")) catch |err| {
            if (err == error.TargetNotUnique) {
                const detail = files_mod.describeTargetMatches(allocator, rt.io, allowed, target) catch return err;
                return .{ .text = detail, .is_error = true };
            }
            return err;
        };
        return .{ .text = msg };
    }
    if (std.mem.eql(u8, tool_name, "run_command")) {
        const cmd = getString(obj, "CommandLine") orelse return error.MissingCommandLine;
        const sandbox_active = rt.sandbox_mode != .none;
        const temp_dir = config.getEnvAny(rt.env, &.{ "TEMP", "TMP", "TMPDIR" });
        var wait_ms_opt: ?u32 = null;
        if (obj.get("WaitMsBeforeAsync")) |wv| {
            if (wv != .integer or wv.integer < 0) return error.InvalidWaitMsBeforeAsync;
            wait_ms_opt = if (wv.integer > 10_000) 10_000 else @intCast(wv.integer);
        }
        const is_daemon = getBool(obj, "IsDaemon");
        var effective_confirm = getBool(obj, "Confirm");
        var approved_id: ?[]const u8 = null;
        var session_auto_reason: ?[]const u8 = null;
        const hold_ms = shell_mod.effectiveHoldMs(wait_ms_opt, is_daemon, rt.cfg.hold_ms);
        if (!rt.yolo and !sandbox_active and rt.webApprovalRequired()) {
            if (guard_mod.destructiveReason(cmd)) |reason| {
                if (rt.isSessionAllowed(session_id, reason) and commandStaysInWorkspace(rt.workspace, cmd)) {
                    effective_confirm = true;
                    session_auto_reason = reason;
                } else if (!(effective_confirm and rt.consumeApproval(session_id, cmd))) {
                    const approval = try rt.requestApproval(session_id, cmd, reason);
                    switch (rt.waitApproval(approval.id, runtime_mod.approval_wait_ms)) {
                        .approved => {
                            effective_confirm = true;
                            approved_id = approval.id;
                        },
                        .denied => {
                            const msg = try std.fmt.allocPrint(
                                allocator,
                                "Owner denied destructive command request {s} ({s}). Command was not executed: {s}",
                                .{ approval.id, reason, cmd },
                            );
                            return .{ .text = msg, .is_error = true };
                        },
                        .timeout => {
                            const u = try rt.webApprovalUrl(allocator);
                            const where = if (u.len > 0) u else "/web/";
                            const msg = try std.fmt.allocPrint(
                                allocator,
                                "Refused a destructive command ({s}). Timed out waiting for owner approval of request {s} on the audit page ({s}). Approve it there, then retry the same command with Confirm set to true. Command: {s}",
                                .{ reason, approval.id, where, cmd },
                            );
                            return .{ .text = msg, .is_error = true };
                        },
                    }
                }
            }
        }
        const out = try svc.tasks.runCommand(allocator, session_id, rt.workspace, cmd, is_daemon, hold_ms, effective_confirm, rt.yolo, sandbox_active, temp_dir);
        if (session_auto_reason) |sar| {
            return .{ .text = try std.fmt.allocPrint(allocator, "[Auto-approved by session rule (workspace only): {s}]\n{s}", .{ sar, out }) };
        }
        if (approved_id) |aid| {
            return .{ .text = try std.fmt.allocPrint(allocator, "[Approved by owner via local dashboard (request {s})]\n{s}", .{ aid, out }) };
        }
        return .{ .text = out };
    }
    if (std.mem.eql(u8, tool_name, "manage_task")) {
        const action = getString(obj, "Action") orelse return error.MissingAction;
        return .{ .text = try svc.tasks.manageTask(allocator, session_id, action, getString(obj, "TaskId"), getString(obj, "Input")) };
    }
    if (std.mem.eql(u8, tool_name, "session_memory") or std.mem.eql(u8, tool_name, "project_notes")) {
        const is_project = std.mem.eql(u8, tool_name, "project_notes");
        if (!is_project and std.mem.eql(u8, session_id, runtime_mod.project_scope)) {
            return error.ReservedSessionScope;
        }
        const target_scope = if (is_project) runtime_mod.project_scope else session_id;
        const action = getString(obj, "Action") orelse return error.MissingAction;
        if (std.mem.eql(u8, action, "set")) {
            const key = getString(obj, "Key") orelse return error.MissingKey;
            const val = getString(obj, "Value") orelse return error.MissingValue;
            const n = try rt.memSet(target_scope, key, val);
            return .{ .text = try std.fmt.allocPrint(allocator, "Stored {s} ({d} bytes).", .{ key, n }) };
        }
        if (std.mem.eql(u8, action, "get")) {
            const key = getString(obj, "Key") orelse return error.MissingKey;
            if (try rt.memGet(allocator, target_scope, key)) |v| return .{ .text = v };
            return .{ .text = try std.fmt.allocPrint(allocator, "Key \"{s}\" not found.", .{key}) };
        }
        if (std.mem.eql(u8, action, "delete")) {
            const key = getString(obj, "Key") orelse return error.MissingKey;
            return .{ .text = if (rt.memDelete(target_scope, key)) "deleted" else "not_found" };
        }
        if (std.mem.eql(u8, action, "list")) {
            return .{ .text = try rt.memListJson(allocator, target_scope) };
        }
        if (std.mem.eql(u8, action, "clear")) {
            const n = rt.memClear(target_scope);
            return .{ .text = try std.fmt.allocPrint(allocator, "Cleared {d} key(s).", .{n}) };
        }
        return error.UnknownAction;
    }
    if (std.mem.eql(u8, tool_name, "manage_plan")) {
        const action = getString(obj, "Action") orelse return error.MissingAction;
        if (std.mem.eql(u8, action, "get")) {
            return .{ .text = try rt.planGetJson(allocator, session_id) };
        }
        if (std.mem.eql(u8, action, "clear")) {
            return .{ .text = if (rt.planClear(session_id)) "cleared" else "empty" };
        }
        if (std.mem.eql(u8, action, "set")) {
            const goal = getString(obj, "Goal") orelse "";
            var steps_list: std.ArrayList(runtime_mod.PlanStep) = .empty;
            if (obj.get("Steps")) |sv| {
                if (sv != .array) return error.InvalidSteps;
                for (sv.array.items) |item| {
                    if (item != .object) return error.InvalidStep;
                    const title = getString(item.object, "Title") orelse getString(item.object, "title") orelse return error.MissingStepTitle;
                    const status = getString(item.object, "Status") orelse getString(item.object, "status") orelse "pending";
                    const note = getString(item.object, "Note") orelse getString(item.object, "note") orelse "";
                    try steps_list.append(allocator, .{ .title = title, .status = status, .note = note });
                }
            }
            var findings_list: std.ArrayList([]const u8) = .empty;
            if (obj.get("Findings")) |fv| {
                if (fv == .array) {
                    for (fv.array.items) |item| {
                        if (item == .string) try findings_list.append(allocator, item.string);
                    }
                }
            }
            try rt.planSet(session_id, goal, steps_list.items, findings_list.items);
            return .{ .text = try rt.planGetJson(allocator, session_id) };
        }
        return error.UnknownAction;
    }
    if (std.mem.eql(u8, tool_name, "execute")) {
        if (!svc.code.available()) return error.WorkerNotAvailable;
        const code = getString(obj, "code") orelse return error.MissingCode;
        const yield_ms: u32 = if (obj.get("yield_time_ms")) |yv| blk: {
            const y: i64 = switch (yv) {
                .integer => |n| n,
                .float => |f| @intFromFloat(f),
                else => break :blk 10_000,
            };
            if (y < 100) break :blk 100;
            if (y > 55_000) break :blk 55_000;
            break :blk @intCast(y);
        } else 10_000;
        return .{ .text = try svc.code.execute(allocator, rt, session_id, code, yield_ms, codeInvokeAdapter) };
    }
    if (std.mem.eql(u8, tool_name, "poll_execution")) {
        if (!svc.code.available()) return error.WorkerNotAvailable;
        const id = getString(obj, "execution_id") orelse return error.MissingExecutionId;
        return .{ .text = try svc.code.poll(allocator, session_id, id) };
    }
    if (std.mem.eql(u8, tool_name, "cancel_execution")) {
        if (!svc.code.available()) return error.WorkerNotAvailable;
        const id = getString(obj, "execution_id") orelse return error.MissingExecutionId;
        return .{ .text = try svc.code.cancel(allocator, session_id, id) };
    }
    if (svc.gateway) |gw| {
        if (gateway_mod.Gateway.splitNamespaced(tool_name)) |ns| {
            const res = try gw.callTool(allocator, ns.server, ns.tool, args_val);
            return .{ .text = res.text, .is_error = res.is_error };
        }
    }
    return error.UnknownTool;
}

fn isPathDelim(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '"' or c == '\'' or c == ';' or c == '&' or c == '|' or c == '=' or c == ',';
}

fn normSlash(c: u8) u8 {
    return if (c == '\\') '/' else std.ascii.toLower(c);
}

fn startsWithPathPrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0 or path.len < prefix.len) return false;
    var p_len = prefix.len;
    while (p_len > 1 and (prefix[p_len - 1] == '/' or prefix[p_len - 1] == '\\')) p_len -= 1;
    if (path.len < p_len) return false;
    for (0..p_len) |i| {
        if (normSlash(path[i]) != normSlash(prefix[i])) return false;
    }
    if (path.len == p_len) return true;
    const next = path[p_len];
    return next == '/' or next == '\\' or isPathDelim(next);
}

/// Conservative fail-closed check used before auto-approving a command via a
/// session allow rule. Returns false if the command references parent traversal,
/// home/env shortcuts, UNC paths, or any absolute drive path outside `workspace`.
pub fn commandStaysInWorkspace(workspace: []const u8, cmd: []const u8) bool {
    if (std.mem.indexOf(u8, cmd, "\\\\") != null) return false;
    if (std.mem.indexOfScalar(u8, cmd, '~') != null) return false;
    // Reject variable expansion (%VAR%, !VAR!) and directory changes (cd/pushd)
    // so relative commands cannot be redirected outside workspace.
    if (std.mem.indexOfScalar(u8, cmd, '%') != null) return false;
    if (std.mem.indexOfScalar(u8, cmd, '!') != null) return false;

    const blocked_vars = [_][]const u8{ "$home", "$env:", "cd ", "cd\t", "pushd ", "pushd\t" };
    var lower_buf: [1024]u8 = undefined;
    if (cmd.len <= lower_buf.len) {
        for (cmd, 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
        const low = lower_buf[0..cmd.len];
        for (blocked_vars) |bv| {
            if (std.mem.indexOf(u8, low, bv) != null) return false;
        }
    } else {
        // Very long command: stay fail-closed and require explicit approval.
        return false;
    }

    // Reject parent directory traversal (".." as a path segment).
    var i: usize = 0;
    while (i + 1 < cmd.len) : (i += 1) {
        if (cmd[i] == '.' and cmd[i + 1] == '.') {
            const prev_ok = (i == 0) or isPathDelim(cmd[i - 1]) or cmd[i - 1] == '/' or cmd[i - 1] == '\\';
            const next_ok = (i + 2 == cmd.len) or isPathDelim(cmd[i + 2]) or cmd[i + 2] == '/' or cmd[i + 2] == '\\';
            if (prev_ok and next_ok) return false;
        }
    }

    // Check Windows absolute drive paths (e.g., C:\... or D:/...).
    i = 0;
    while (i + 2 < cmd.len) : (i += 1) {
        const is_drive = std.ascii.isAlphabetic(cmd[i]) and cmd[i + 1] == ':' and (cmd[i + 2] == '\\' or cmd[i + 2] == '/');
        const at_token_start = (i == 0) or isPathDelim(cmd[i - 1]);
        if (is_drive and at_token_start) {
            var end = i;
            while (end < cmd.len and !isPathDelim(cmd[end])) : (end += 1) {}
            if (!startsWithPathPrefix(cmd[i..end], workspace)) return false;
            i = end;
        }
    }
    return true;
}

test "commandStaysInWorkspace allows workspace paths and rejects escapes" {
    const ws = "D:\\DEV\\ws";
    try std.testing.expect(commandStaysInWorkspace(ws, "del tmp.txt"));
    try std.testing.expect(commandStaysInWorkspace(ws, "rmdir /s /q build_tmp"));
    try std.testing.expect(commandStaysInWorkspace(ws, "del \"D:\\DEV\\ws\\sub\\a.txt\""));
    try std.testing.expect(commandStaysInWorkspace(ws, "del d:/dev/ws/a.txt"));

    try std.testing.expect(!commandStaysInWorkspace(ws, "del ..\\secret.txt"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "del C:\\Windows\\System32\\x"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "del D:\\DEV\\ws2\\a.txt"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "del %USERPROFILE%\\a.txt"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "rm -rf ~/Downloads"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "del \\\\server\\share\\a.txt"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "cd /d C:\\other && del *.txt"));
    try std.testing.expect(!commandStaysInWorkspace(ws, "del %SystemDrive%\\a.txt"));
}
