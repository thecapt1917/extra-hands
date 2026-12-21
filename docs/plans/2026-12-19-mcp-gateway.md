# External MCP Gateway (Aggregator) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enable Extra Hands to connect to external local `stdio` MCP servers configured by the user, expose their tools under `<server>__<tool>` namespaces to Claude Web / ChatGPT Web / Gemini (and Code Mode), and record all calls in the existing audit log and `/web/` monitor.

**Architecture:** Add a dedicated config parser (`src/mcp/downstream_config.zig`) and a thread-safe downstream client/aggregator (`src/mcp/gateway.zig`) that spawns configured `stdio` MCP servers, runs `initialize` + `tools/list`, and proxies `tools/call` over NDJSON JSON-RPC with per-call timeouts and automatic restart on crash. Wire `gateway: ?*gateway_mod.Gateway` into `registry.Services` so both `stdio` and Streamable HTTP `/mcp` transports (plus Code Mode's `codeInvokeAdapter`) automatically expose, route, and audit downstream tools without duplicating server logic.

**Tech Stack:** Zig `0.17.1` (std.Io, std.json, std.process, std.atomic spinlocks, `std.heap.smp_allocator`), Python 3 (`tests/parity/` mock MCP server and integration tests).

**Spec:** User request: `web ai agent (claude web, chatgpt, gemini) > extra-hands > mcp server` (Phase 1: `stdio` downstream transport with `<server>__<tool>` namespacing).

## Global Constraints

- Never auto-load `mcp.json` from the active workspace directory (untrusted repos must not spawn arbitrary processes). Load only from `EXTRA_HANDS_MCP_CONFIG` (if set) or `<configDir>/mcp.json` (`~/.extra-hands/mcp.json`).
- Keep `gemini-hands-go/` strictly read-only and never modify it.
- Keep `bin/extra-hands.exe` as a single self-contained Zig binary (no new external runtime dependencies).
- Zig `0.17.1` constraints: use `std.atomic.Value(bool)` spinlocks (no `std.Thread.Mutex`) and `std.Io.sleep` (no `std.Thread.sleep`).
- Downstream tool names must use the exact `<server>__<tool>` format so they stay valid identifiers in both MCP and Code Mode (`tools.<server>__<tool>(...)`).
- Downstream tool calls must flow through `registry.call()` so `audit.jsonl` and `/web/` log them uniformly with built-in tools.
- Out of scope for Phase 1 (future plan): downstream Streamable HTTP transport, downstream OAuth client flows, and `resources`/`prompts` forwarding.

## Review Focus

1. **Invalid or missing `mcp.json`:** Missing file must be treated as "0 external servers configured" (no startup failure); malformed JSON or invalid server names must fail gracefully with a clear stderr warning instead of crashing `extra-hands.exe`.
2. **Tool schema bloat / name collision:** Duplicate server names, server names containing `__`, or non-identifier characters (`[a-zA-Z0-9_-]` only) must be rejected; optional `allow_tools` / `deny_tools` arrays let users restrict which downstream tools enter `tools/list`.
3. **Downstream server crash or hang:** If a downstream stdio process exits unexpectedly or stops responding, the active call must return an error (`DownstreamTimeout` or `DownstreamClosed`) without hanging or crashing `extra-hands.exe`, and the next call must be able to respawn the child cleanly.
4. **Non-JSON noise on downstream stderr/stdout:** Downstream servers often print banners to stderr; `stderr` must be ignored/drained so the pipe never fills up and deadlocks the child process.
5. **Graceful shutdown:** When `extra-hands.exe` shuts down (`deinit`), every spawned downstream child process must be terminated cleanly so no orphan processes remain.

---

## File Structure

- Create: `src/mcp/downstream_config.zig` — JSON parser and validator for `mcp.json` (`ServerSpec`, `Config`, `load`).
- Create: `src/mcp/gateway.zig` — `Client` (single stdio MCP server connection with spinlock, spawn, handshake, `tools/list`, `tools/call`, restart, kill) and `Gateway` (holds all clients, merged `tools/list` fragment builder, `<server>__<tool>` router, status snapshot for `/web/`).
- Modify: `src/tools/registry.zig` — add `gateway: ?*gateway_mod.Gateway = null` to `Services`, append downstream tools in `toolsListJson`, route `<server>__<tool>` calls in `dispatch`.
- Modify: `src/mcp/stdio.zig` — pass `svc.gateway` into `registry.toolsListJson`.
- Modify: `src/http/server.zig` — pass `svc.gateway` into `registry.toolsListJson`.
- Modify: `src/http/web.zig` — add a compact `External MCP` section in the right rail showing server name, status (`up`/`down`/`disabled`), and tool count.
- Modify: `src/main.zig` — register new modules in `comptime {}`, initialize `Gateway` + `defer gw.deinit()` in `runStdio` and `runServe`, pass `.gateway = &gw` in `Services`.
- Test: `tests/parity/mock_mcp_server.py` (minimal stdio MCP mock server) and `tests/parity/test_mcp_gateway.py` (end-to-end stdio + HTTP + Code Mode + crash recovery + allow/deny tests).

---

### Task 1: Downstream Config Parser (`src/mcp/downstream_config.zig`)

**Files:**
- Create: `src/mcp/downstream_config.zig`
- Modify: `src/main.zig` (add `_ = @import("mcp/downstream_config.zig");` in `comptime {}`)

**Interfaces:**
- Produces:
  ```zig
  pub const EnvEntry = struct { key: []const u8, value: []const u8 };
  pub const ServerSpec = struct {
      name: []const u8,
      command: []const u8,
      args: []const []const u8,
      env: []const EnvEntry,
      enabled: bool = true,
      timeout_ms: u32 = 30_000,
      allow_tools: []const []const u8,
      deny_tools: []const []const u8,
  };
  pub const Config = struct {
      servers: []ServerSpec,
      pub fn deinit(self: *Config, allocator: std.mem.Allocator) void;
  };
  pub fn isValidServerName(name: []const u8) bool;
  pub fn resolvePath(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8;
  pub fn parseJson(allocator: std.mem.Allocator, bytes: []const u8) !Config;
  pub fn load(allocator: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) !Config;
  pub fn toolAllowed(spec: *const ServerSpec, tool_name: []const u8) bool;
  ```

Expected `mcp.json` schema:
```json
{
  "servers": {
    "mock": {
      "transport": "stdio",
      "command": "python",
      "args": ["tests/parity/mock_mcp_server.py"],
      "env": { "FOO": "bar" },
      "enabled": true,
      "timeout_ms": 15000,
      "allow_tools": ["echo", "add"],
      "deny_tools": ["dangerous"]
    }
  }
}
```

- [ ] **Step 1: Write Zig unit tests inside `src/mcp/downstream_config.zig`**
  Test cases:
  1. Valid JSON parses `name`, `command`, `args`, `env`, `enabled`, `timeout_ms` (clamped `1000..120000`), `allow_tools`, `deny_tools`.
  2. `isValidServerName`: accepts `"mock"`, `"my-srv_1"`; rejects `""`, `"a__b"`, `"a b"`, `"a/b"`, `"a.b"`.
  3. Duplicate or invalid server names return error or skip safely with clear error tag (`InvalidServerName`, `UnsupportedTransport`).
  4. `toolAllowed`: empty `allow_tools` allows all except `deny_tools`; non-empty `allow_tools` restricts to listed tools minus `deny_tools`.
  5. `load` returns empty `Config` (`servers.len == 0`) when file does not exist (`error.FileNotFound`).

- [ ] **Step 2: Run unit tests to verify they fail**
  Run: `zig build test`
  Expected: FAIL (`downstream_config.zig` does not exist yet).

- [ ] **Step 3: Implement `src/mcp/downstream_config.zig` and register in `src/main.zig` `comptime {}`**
  - `resolvePath`: returns `EXTRA_HANDS_MCP_CONFIG` if set and non-empty, otherwise `std.fs.path.join(allocator, &.{ try config.configDir(...), "mcp.json" })`.
  - Default `transport` to `"stdio"` when omitted; reject any value other than `"stdio"` with `error.UnsupportedTransport` (Phase 1).
  - Clamp `timeout_ms` to `1_000..120_000` (default `30_000`).

- [ ] **Step 4: Run unit tests to verify they pass**
  Run: `powershell -ExecutionPolicy Bypass -File build.ps1 -Test -SkipWorker`
  Expected: exit code 0, all Zig unit tests PASS.

---

### Task 2: Downstream Stdio MCP Client & Gateway (`src/mcp/gateway.zig`)

**Files:**
- Create: `src/mcp/gateway.zig`
- Modify: `src/main.zig` (add `_ = @import("mcp/gateway.zig");` in `comptime {}`)

**Interfaces:**
- Consumes: `downstream_config.Config`, `downstream_config.ServerSpec`, `downstream_config.toolAllowed`.
- Produces:
  ```zig
  pub const ToolMeta = struct {
      raw_name: []const u8,
      exposed_name: []const u8, // "<server>__<raw_name>"
      tool_json: []const u8,    // full MCP tool JSON object with rewritten "name"
  };
  pub const StatusSnapshot = struct {
      name: []const u8,
      state: []const u8, // "up" | "down" | "disabled"
      tool_count: usize,
  };
  pub const CallResult = struct {
      text: []const u8,
      is_error: bool,
  };
  pub const Gateway = struct {
      pub fn init(allocator: std.mem.Allocator, io: Io, cfg: downstream_config.Config) Gateway;
      pub fn deinit(self: *Gateway) void;
      pub fn startAll(self: *Gateway) void; // best-effort handshake; never fails server startup
      pub fn appendToolsJson(self: *Gateway, allocator: std.mem.Allocator, out: *std.ArrayList(u8), first: *bool) !void;
      pub fn splitNamespaced(full_name: []const u8) ?struct { server: []const u8, tool: []const u8 };
      pub fn callTool(self: *Gateway, allocator: std.mem.Allocator, server_name: []const u8, raw_tool: []const u8, args_val: ?std.json.Value) !CallResult;
      pub fn statusSnapshots(self: *Gateway, allocator: std.mem.Allocator) ![]StatusSnapshot;
  };
  ```

- [ ] **Step 1: Write unit tests for `splitNamespaced` and tool JSON rewriting inside `src/mcp/gateway.zig`**
  Test cases:
  1. `splitNamespaced("mock__echo")` -> `.{ .server = "mock", .tool = "echo" }`.
  2. `splitNamespaced("mock__nested__op")` -> `.{ .server = "mock", .tool = "nested__op" }` (split on first `__`).
  3. `splitNamespaced("read_file")` -> `null`.
  4. `splitNamespaced("__bad")` and `splitNamespaced("bad__")` -> `null`.

- [ ] **Step 2: Run unit tests to verify they fail**
  Run: `zig build test`
  Expected: FAIL (`gateway.zig` not yet created).

- [ ] **Step 3: Implement `src/mcp/gateway.zig`**
  - Each `Client` holds its own `locked: std.atomic.Value(bool)` spinlock, `child: ?std.process.Child`, `next_id: u64`, `tools: std.ArrayList(ToolMeta)`, and `state: enum { disabled, down, up }`.
  - Spawn with `.stdin = .pipe`, `.stdout = .pipe`, `.stderr = .ignore` (prevents stderr pipe deadlock).
  - Merge `spec.env` on top of parent environment using `std.process.Environ.Map` when `spec.env.len > 0`.
  - Handshake sequence on connect:
    1. Send `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"extra-hands","version":"0.1.13"}}}`.
    2. Send notification `{"jsonrpc":"2.0","method":"notifications/initialized"}`.
    3. Send `tools/list`, filter with `downstream_config.toolAllowed`, rewrite `"name"` to `<server>__<raw_name>`, cache serialized JSON objects.
  - On `callTool`: lock client, lazily respawn & handshake if `child == null`, write JSON-RPC `tools/call`, read lines until matching `id` (skipping notifications or unrelated lines). On pipe error/EOF, kill child, mark `down`, return `error.DownstreamClosed`.
  - Timeout guard: spawn a lightweight helper thread or poll deadline; if elapsed > `spec.timeout_ms`, kill child so `readLine` unblocks and return `error.DownstreamTimeout`.
  - `extractTextContent`: join `content[i].text` entries for `type == "text"`, or fallback to raw serialized JSON string if no text blocks exist; propagate `result.isError`.
  - `deinit`: kill every active child process and free all owned memory.

- [ ] **Step 4: Run unit tests to verify they pass**
  Run: `powershell -ExecutionPolicy Bypass -File build.ps1 -Test -SkipWorker`
  Expected: exit code 0.

---

### Task 3: Integrate Gateway into Registry, Stdio, HTTP, and `main.zig`

**Files:**
- Modify: `src/tools/registry.zig`
- Modify: `src/mcp/stdio.zig`
- Modify: `src/http/server.zig`
- Modify: `src/main.zig`

**Interfaces:**
- Consumes: `gateway_mod.Gateway` from Task 2.
- Produces:
  - `registry.Services` adds `gateway: ?*gateway_mod.Gateway = null`.
  - `registry.toolsListJson(allocator: std.mem.Allocator, yolo: bool, has_worker: bool, gateway: ?*gateway_mod.Gateway) ![]u8`.

- [ ] **Step 1: Update `src/tools/registry.zig`**
  - Add `gateway: ?*gateway_mod.Gateway = null` to `Services`.
  - Update `toolsListJson` to take `gateway: ?*gateway_mod.Gateway`. Before closing `]}`, if `gateway != null`, call `gateway.appendToolsJson(allocator, &out, &first)` (`first = false` because built-in tools already exist).
  - In `dispatch`, right before `return error.UnknownTool;`:
    - If `gateway_mod.Gateway.splitNamespaced(tool_name)` matches and `svc.gateway` is non-null, call `gw.callTool(allocator, parts.server, parts.tool, args_val)` and return `.{ .text = res.text, .is_error = res.is_error }`.
    - (Because this runs inside `dispatch`, `registry.call()` automatically logs it to `audit.jsonl` and `/web/`, and Code Mode `tools.<server>__<tool>(...)` works automatically via `codeInvokeAdapter`.)

- [ ] **Step 2: Update `src/mcp/stdio.zig` and `src/http/server.zig`**
  - Pass `svc.gateway` to `registry.toolsListJson(...)`.

- [ ] **Step 3: Update `src/main.zig`**
  - In both `runStdio` and `runServe`: load `downstream_config.load(alloc, io, env)` (on parse error, print warning to stderr and continue with empty config), initialize `var gw = gateway_mod.Gateway.init(alloc, io, mcp_cfg); defer gw.deinit(); gw.startAll();`, and pass `.gateway = &gw` in `Services`.
  - Log `ext_mcp=<N>` count in the startup banner.

- [ ] **Step 4: Build and run existing regression suites**
  Run: `powershell -ExecutionPolicy Bypass -File build.ps1 -Test -SkipWorker`
  Expected: exit code 0, zero regressions across existing unit tests.

---

### Task 4: Compact `/web/` Monitor Integration (`src/http/web.zig`)

**Files:**
- Modify: `src/http/web.zig`
- Modify: `src/http/server.zig` (pass `svc.gateway` into `dashboardHtml`)

**Interfaces:**
- Consumes: `Gateway.statusSnapshots(allocator)` from Task 2.

- [ ] **Step 1: Add compact `External MCP` section to the right rail in `src/http/web.zig`**
  - Update `dashboardHtml` signature to accept `gateway: ?*gateway_mod.Gateway`.
  - Render a compact `rail-sec` below `Session Memory` listing each external server: `name`, status pill (`pill-ink` for `up`, `pill-tag` for `down`/`disabled`), and `<N> tools`.
  - Omit or show `"No external MCP servers configured."` when empty.
  - Strictly preserve Anthropic Design System tokens (`#faf9f5`, `#f5f4ed`, `#141413`, 1px hairlines, zero shadows).

- [ ] **Step 2: Build and verify `/web/` compiles cleanly**
  Run: `powershell -ExecutionPolicy Bypass -File build.ps1 -SkipWorker`
  Expected: exit code 0.

---

### Task 5: End-to-End Integration Tests (`tests/parity/test_mcp_gateway.py`)

**Files:**
- Create: `tests/parity/mock_mcp_server.py`
- Create: `tests/parity/test_mcp_gateway.py`

- [ ] **Step 1: Write `tests/parity/mock_mcp_server.py`**
  Minimal NDJSON stdio MCP server implementing:
  - `initialize` (returns serverInfo + capabilities)
  - `notifications/initialized` (ignored)
  - `tools/list` (returns `echo`, `add`, `denied_tool`, `crash_once`, `slow`)
  - `tools/call`:
    - `echo`: returns input `text`
    - `add`: returns `str(a + b)`
    - `fail`: returns `isError: true`
    - `crash_once`: exits process with code 1 (to verify auto-restart)
    - `slow`: sleeps longer than `timeout_ms` (to verify timeout recovery)
  - Writes a startup line to `stderr` (verifies Review Focus #4: stderr never deadlocks).

- [ ] **Step 2: Write `tests/parity/test_mcp_gateway.py`**
  Tests executed against real `bin/extra-hands.exe` with `EXTRA_HANDS_MCP_CONFIG` pointing to a temp `mcp.json`:
  1. `tools/list` includes `mock__echo` and `mock__add`, excludes `mock__denied_tool` (`deny_tools`).
  2. `tools/call` `mock__echo` returns exact echoed text.
  3. `tools/call` `mock__add` returns exact sum.
  4. `tools/call` `mock__fail` propagates `isError: true`.
  5. Code Mode `execute` can call `await tools.mock__add({"a": 7, "b": 5})` and return `12`.
  6. `mock__crash_once` returns error without killing `extra-hands.exe`, and a subsequent `mock__echo` succeeds (auto-respawn).
  7. `mock__slow` returns `DownstreamTimeout` within configured `timeout_ms` + margin, and a subsequent `mock__echo` succeeds.
  8. Missing `EXTRA_HANDS_MCP_CONFIG` starts cleanly with 0 external servers.
  9. HTTP `/mcp` exposes `mock__echo`, logs it in `audit.jsonl`, and `/web/` renders `mock` under `External MCP`.

- [ ] **Step 3: Run full test chain**
  Run:
  ```powershell
  python tests\parity\test_mcp_gateway.py
  python tests\parity\test_extreme_edge.py
  python tests\parity\test_active_cancel.py
  python tests\parity\test_stdio_phase2_3.py
  python tests\parity\test_http_phase4.py
  python tests\parity\test_web_round2.py
  ```
  Expected: ALL tests PASS with exit code 0.

---

## Self-Review Checklist

- **Spec coverage:** External MCP servers behind Extra Hands for Claude Web, ChatGPT Web, and Gemini (`stdio` transport, config loader, namespaced routing, Code Mode access, audit log + `/web/` status, integration tests).
- **Review Focus coverage:** Invalid/missing config (Task 1 & 3), schema bloat/collisions & allow/deny (Task 1 & 5), crash/hang recovery (Task 2 & 5), stderr noise (Task 2 & 5), graceful shutdown (Task 2).
- **Type consistency:** `downstream_config.Config`/`ServerSpec`/`toolAllowed`, `gateway_mod.Gateway` (`appendToolsJson`, `splitNamespaced`, `callTool`, `statusSnapshots`), `registry.Services.gateway`, `registry.toolsListJson(..., gateway)`.
