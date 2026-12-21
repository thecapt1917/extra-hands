# MCP Gateway Additional Transports Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `streamable-http` (Phase 2a) and optional legacy `sse` (Phase 2b) downstream MCP transports to `extra-hands-zig` alongside existing `stdio`, with secret-safe env interpolation, session lifecycle handling, and `/web/` transport visibility.

**Status:** Tasks 1–4 **DONE & MERGED to `main`** (branch `feat/mcp-gateway`). Task 5 (`sse` legacy) **ditunda** sesuai permintaan pengguna.
- `fa82da2` — Task 1: `src/mcp/downstream_config.zig`
- `5c1797e`, `a12fa22` — Task 2: `src/mcp/http_transport.zig`, `src/main.zig`
- `3cbea45` — Task 3: `src/mcp/gateway.zig`, `src/http/web.zig`
- Verified: `build.ps1 -Test -SkipWorker` PASS (`extra-hands.exe` 1,227,776 bytes), `test_mcp_transports.py` **9/9 PASS**, `test_mcp_gateway.py` **9/9 PASS**, full parity regression PASS.

**Architecture:** Extract transport mechanics inside `src/mcp/gateway.zig` into a tagged union (`stdio` | `streamable_http` | `sse`) while keeping JSON-RPC routing, `tools/list` caching, `allow_tools`/`deny_tools` filtering, `<server>__<tool>` namespacing, audit logging, and Code Mode worker forwarding unchanged. Extend `src/mcp/downstream_config.zig` to parse and validate `url`, `headers` (with `${VAR}` env expansion), and `allow_insecure_http`.

**Tech Stack:** Zig `0.17.1` (`std.http.Client`, `std.json`, `std.Thread`), Python `3` (stdlib `http.server` for parity mock server), PowerShell (`build.ps1 -Test`).

**Spec:** Inline architecture design from previous turn (MCP Gateway Phase 2: `streamable-http` + legacy `sse`).

## Global Constraints

- Never modify `gemini-hands-go/` (read-only reference).
- Never commit `REWRITE2ZIG.md`, `docs/`, `tests/`, `.env`, `bin/`, `zig-out/`, `.zig-cache/`.
- Never auto-load `mcp.json` from the active workspace (only `EXTRA_HANDS_MCP_CONFIG` or `<configDir>/mcp.json`).
- Keep `./.env` as primary config and `~/.extra-hands/` for runtime state.
- Use no-space/hyphenated git commit messages when committing via Windows `cmd.exe`.
- Never log or render secret header values (`Authorization`, `x-api-key`, `Cookie`, `Proxy-Authorization`) in logs, error responses, or `/web/`.
- Enforce `timeout_ms` clamped to `1000..120000` (default `30000`) and response body size cap (`8 * 1024 * 1024` bytes).
- Allow `https://` for any host and `http://` only for loopback (`127.0.0.1`, `localhost`, `::1`) unless `allow_insecure_http: true` is explicitly set.

## Review Focus

- **Unresolved `${VAR}` in `headers`:** Config loading must fail explicitly with the variable name (never its value) instead of sending an empty header like `Bearer `.
- **CRLF header injection:** Header keys or values containing `\r` or `\n` must be rejected during config validation before any HTTP request is issued.
- **Expired `Mcp-Session-Id` (HTTP `404`):** A `streamable-http` client must clear the stale session ID, re-run `initialize` + `notifications/initialized` once, and retry the failed call transparently.
- **Multi-line / non-matching SSE events:** When parsing `text/event-stream`, comments (`:`), retry lines, unrelated notifications, or JSON-RPC messages with a different `id` must be skipped until the event matching the request `id` arrives (or timeout fires).
- **HTTP redirect / cross-origin SSE `endpoint`:** In legacy `sse` mode, an `endpoint` event pointing to a different scheme/host/port than the configured `url` must be rejected to prevent credential leakage / SSRF.

---

### File Structure

- Modify: `src/mcp/downstream_config.zig` — Add `Transport` enum (`stdio`, `streamable_http`, `sse`), `Header` KV struct, `url`, `headers`, `allow_insecure_http`, URL/header validation, and `${VAR}` expansion.
- Modify: `src/mcp/gateway.zig` — Split `Client` transport state into tagged union `TransportState` (`stdio`, `streamable_http`, `sse`) and expose `transport_name` in status snapshot for `/web/`.
- Create: `src/mcp/http_transport.zig` — Self-contained `StreamableHttpTransport` (POST JSON/SSE parsing, `Mcp-Session-Id` tracking, 404 re-init retry, DELETE on close, response cap, header masking helper).
- Create: `src/mcp/sse_transport.zig` — Optional Phase 2b `SseTransport` (`GET` event stream reader thread, `endpoint` same-origin validation, `POST` requests, `id`-keyed response slot, clean shutdown).
- Modify: `src/http/web.zig` — Add `Transport` column (`stdio` / `http` / `sse`) to the `External MCP` table in the right rail.
- Create: `tests/parity/mock_mcp_http_server.py` (gitignored) — Python mock supporting both `streamable-http` (JSON + SSE responses, session ID + 404 expiry, slow endpoint, auth header check) and legacy `sse`.
- Create: `tests/parity/test_mcp_transports.py` (gitignored) — End-to-end parity tests covering all Review Focus cases and mixed `stdio` + `streamable-http` usage.

---

### Task 1: Extend Downstream Config Parser (`streamable-http` & `sse`)

**Files:**
- Modify: `src/mcp/downstream_config.zig`

**Interfaces:**
- Produces:
  - `pub const Transport = enum { stdio, streamable_http, sse };`
  - `pub const Header = struct { name: []const u8, value: []const u8 };`
  - `ServerConfig` fields added: `transport: Transport`, `url: ?[]const u8`, `headers: []const Header`, `allow_insecure_http: bool`.
  - `pub fn parseConfigJson(allocator, json_bytes, env_lookup) !Config` (keep backward-compatible wrapper reading process env).
  - `pub fn isSensitiveHeader(name: []const u8) bool` (case-insensitive check for `authorization`, `x-api-key`, `cookie`, `proxy-authorization`).

- [x] **Step 1: Add failing Zig unit tests in `src/mcp/downstream_config.zig`**
  - `streamable-http` config parses `url`, `headers` with `${TOKEN}` expansion, rejects `command`/`args`.
  - `sse` config parses valid `https://` URL and rejects `file://` URL.
  - Non-loopback `http://` fails unless `allow_insecure_http: true`.
  - Loopback `http://127.0.0.1:9000/mcp` and `http://localhost:9000/mcp` pass without `allow_insecure_http`.
  - Missing `${MISSING_VAR}` returns explicit error naming `MISSING_VAR`.
  - Header containing `\r` or `\n` is rejected.
  - Existing `stdio` tests continue to pass unchanged.
- [ ] **Step 2: Run `zig build test`**
  - Expected: FAIL (new fields/types not yet defined).
- [ ] **Step 3: Implement `Transport`, `Header`, URL scheme/loopback check, CRLF guard, `${VAR}` interpolation, and `isSensitiveHeader`**
- [ ] **Step 4: Run `zig build test`**
  - Expected: PASS.
- [ ] **Step 5: Commit**
  ```bash
  git add src/mcp/downstream_config.zig
  git commit -m feat(mcp):extend-config-for-http-and-sse
  ```

---

### Task 2: Implement `StreamableHttpTransport` (`src/mcp/http_transport.zig`)

**Files:**
- Create: `src/mcp/http_transport.zig`
- Modify: `src/main.zig` (register module in `comptime {}` for unit tests)

**Interfaces:**
- Consumes: `downstream_config.ServerConfig`, `downstream_config.Header`, `downstream_config.isSensitiveHeader`.
- Produces:
  - `pub const StreamableHttpTransport = struct`
    - `pub fn init(allocator, cfg: ServerConfig) !StreamableHttpTransport`
    - `pub fn sendRequest(self, allocator, id: u64, method: []const u8, params_json: []const u8, timeout_ms: u32) ![]u8`
    - `pub fn sendNotification(self, method: []const u8, params_json: []const u8, timeout_ms: u32) !void`
    - `pub fn resetSession(self) void`
    - `pub fn close(self) void`
  - `pub fn parseSseJsonRpcMatch(allocator, sse_body: []const u8, expected_id: u64) !?[]u8` (pure helper, unit-testable offline).

- [x] **Step 1: Add failing Zig unit tests in `src/mcp/http_transport.zig`**
  - `parseSseJsonRpcMatch` extracts JSON-RPC object for `expected_id` while skipping comments (`:`), `retry:`, unrelated notifications, and multi-line `data:` concatenation.
  - `parseSseJsonRpcMatch` returns `null` when only non-matching IDs exist.
  - Response body cap enforcement returns `error.ResponseTooLarge`.
- [ ] **Step 2: Run `zig build test`**
  - Expected: FAIL (`http_transport.zig` missing).
- [ ] **Step 3: Implement `StreamableHttpTransport` and `parseSseJsonRpcMatch`**
  - Send `Content-Type: application/json`, `Accept: application/json, text/event-stream`, optional `Mcp-Session-Id`, and configured `headers`.
  - Capture `Mcp-Session-Id` from response headers (case-insensitive) on `initialize`.
  - On HTTP `404` during non-`initialize` call, clear session ID and return `error.SessionExpired` so `gateway.zig` re-initializes once and retries.
  - On `close()`, send best-effort `DELETE <url>` with `Mcp-Session-Id` if active.
  - Never include sensitive header values in formatted error messages.
- [ ] **Step 4: Run `zig build test`**
  - Expected: PASS.
- [ ] **Step 5: Commit**
  ```bash
  git add src/mcp/http_transport.zig src/main.zig
  git commit -m feat(mcp):add-streamable-http-transport
  ```

---

### Task 3: Refactor `Gateway` to Tagged-Union Transport + Status Field

**Files:**
- Modify: `src/mcp/gateway.zig`
- Modify: `src/http/web.zig`

**Interfaces:**
- Consumes: `downstream_config.Transport`, `http_transport.StreamableHttpTransport`.
- Produces:
  - `Client` uses `union(enum) { stdio: StdioTransport, streamable_http: http_transport.StreamableHttpTransport }` (Phase 2b adds `sse`).
  - `ServerStatus` adds `transport: []const u8` (`"stdio"`, `"http"`, or `"sse"`).
  - Transparent single retry on `error.SessionExpired` (re-run `initialize` → `notifications/initialized`, resend request once).

- [x] **Step 1: Add/update unit tests for `ServerStatus.transport` formatting in `src/mcp/gateway.zig` and `src/http/web.zig`**
- [ ] **Step 2: Run `zig build test`**
  - Expected: FAIL (`transport` field missing).
- [ ] **Step 3: Refactor `Client` in `src/mcp/gateway.zig` and add `Transport` column to `External MCP` table in `src/http/web.zig`**
- [ ] **Step 4: Run `zig build test` and `powershell -ExecutionPolicy Bypass -File build.ps1 -Test`**
  - Expected: PASS (Go worker + Zig build cleanly).
- [ ] **Step 5: Commit**
  ```bash
  git add src/mcp/gateway.zig src/http/web.zig
  git commit -m feat(mcp):wire-streamable-http-into-gateway-and-web
  ```

---

### Task 4: Parity Mock Server & End-to-End Tests (`streamable-http` + Mixed)

**Files:**
- Create: `tests/parity/mock_mcp_http_server.py` (gitignored)
- Create: `tests/parity/test_mcp_transports.py` (gitignored)

- [x] **Step 1: Write `tests/parity/mock_mcp_http_server.py`**
  - Routes: `/mcp-json` (returns `application/json`), `/mcp-sse` (returns `text/event-stream` with comment + notification + matching `id`), `/mcp-auth` (requires `Authorization: Bearer secret-token-123`).
  - Tracks `Mcp-Session-Id`; exposes `/expire-next` trigger returning HTTP `404` once; exposes `/slow` tool sleeping beyond `timeout_ms`.
- [ ] **Step 2: Write `tests/parity/test_mcp_transports.py` covering:**
  1. `streamable-http` JSON mode: `tools/list` + `echo` + `add`.
  2. `streamable-http` SSE response mode: skips noise/unrelated events, returns matching `id`.
  3. `Mcp-Session-Id` expiry (`404`): auto re-initializes once and succeeds.
  4. `Authorization: Bearer ${TEST_MCP_TOKEN}` works; missing env var fails startup cleanly without leaking secret.
  5. Slow tool hits `timeout_ms` and next call recovers.
  6. Mixed `stdio` + `streamable-http` in single `mcp.json`, callable from Code Mode (`await tools.http_mock__add(...)`), and `/web/` renders `Transport` column (`stdio` / `http`).
- [ ] **Step 3: Run `python tests\parity\test_mcp_transports.py` and existing `tests\parity\test_mcp_gateway.py`**
  - Expected: ALL PASS.

---

### Task 5 (Optional Phase 2b): Legacy `sse` Transport (`src/mcp/sse_transport.zig`)

**Files:**
- Create: `src/mcp/sse_transport.zig`
- Modify: `src/mcp/gateway.zig`, `src/main.zig`
- Extend: `tests/parity/mock_mcp_http_server.py`, `tests/parity/test_mcp_transports.py`

**Interfaces:**
- Produces: `SseTransport` (`init`, `sendRequest`, `sendNotification`, `close`) with background `GET` SSE reader thread, same-origin validation for the `endpoint` event URL, `id`-keyed response matching, and reconnect on stream drop.

- [ ] **Step 1: Add unit tests for `validateSameOrigin(base_url, endpoint_url)` (allows relative paths and identical scheme/host/port; rejects cross-origin host, port, or scheme)**
- [ ] **Step 2: Implement `SseTransport` and register in `gateway.zig` tagged union**
- [ ] **Step 3: Add legacy SSE test case to `test_mcp_transports.py` (including cross-origin `endpoint` rejection)**
- [ ] **Step 4: Run `build.ps1 -Test` and all parity suites**
- [ ] **Step 5: Commit**
  ```bash
  git add src/mcp/sse_transport.zig src/mcp/gateway.zig src/main.zig
  git commit -m feat(mcp):add-legacy-sse-transport
  ```
