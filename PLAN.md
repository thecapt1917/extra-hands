# Extra Hands Zig Rewrite — Implementation Plan (`PLAN.md`)

**Goal:** Rewrite **Extra Hands** (`./gemini-hands-go/`, v`0.1.13`) from Go into a lightweight **Zig 0.17.1** binary (`extra-hands`), while preserving full behavioral parity across MCP clients (Gemini, ChatGPT, Claude, local `stdio`) and retaining **Code Mode** (`execute`) as an isolated Go sidecar binary (`extra-hands-worker`) speaking NDJSON over `stdin`/`stdout`.

---

## 1. Environment & Non-Negotiable Constraints

| Item | Verified Value / Decision |
|---|---|
| Host OS | Windows (`windows/amd64`) — primary dev & verification target |
| Zig Compiler | **`0.17.1`** (pin exact version; lock dependency hashes in `build.zig.zon`) |
| Go Compiler | **`go1.27.5 windows/amd64`** (used strictly to build `extra-hands-worker`, `CGO_ENABLED=0`) |
| Reference Source | `./gemini-hands-go/` (read-only parity reference) |
| Tunnels & TUI | **Out of scope.** No interactive TUI; no bundled/auto-managed `cloudflared` or `tailscale` |
| Legacy Compatibility | Read `EXTRA_HANDS_*` env vars with fallback to `GEMINI_HANDS_*` / `GEMINI_SPACE_HOME`; reuse `~/.gemini-hands/` when `~/.extra-hands/` does not exist yet |
| Tool API Contract | Preserve exact tool names, PascalCase argument names (`Path`, `CommandLine`, `Confirm`, etc.), and JSON response shapes |
| Binary Artifacts | `extra-hands` (pure Zig, required) + `extra-hands-worker` (optional Go sidecar; if absent, omit the 3 Code Mode tools cleanly) |

---

## 2. Target Project Layout

```text
D:\DEV\Zig\extra-hands-zig\
├── PLAN.md
├── REWRITE2ZIG.md
├── build.zig
├── build.zig.zon
├── gemini-hands-go/          # Reference Go implementation (v0.1.13)
├── worker/                   # Minimal Go sidecar wrapper -> extra-hands-worker
│   ├── cmd/extra-hands-worker/main.go
│   └── go.mod                # Or reuse gemini-hands-go module via new cmd/
├── src/
│   ├── main.zig              # CLI dispatch (stdio, serve, init, config, doctor, password, url, stop, version, help)
│   ├── version.zig           # Binary version string (0.1.13)
│   ├── config.zig            # config.json, defaults, env fallbacks, oauthAllowedHosts
│   ├── auth.zig              # auth.json ownerToken, constant-time compare, clipboard copy
│   ├── instance.zig          # http.json single-instance lock, listener PID detection, stop
│   ├── audit.zig             # audit.jsonl (0600, 5 MiB rotation -> .1) + 200-entry ring buffer
│   ├── mcp/
│   │   ├── jsonrpc.zig       # JSON-RPC 2.0 framing & error codes
│   │   ├── stdio.zig         # Line-delimited stdio transport (stdout protocol, stderr logs)
│   │   └── server.zig        # initialize, tools/list, tools/call, dynamic instructions
│   ├── core/
│   │   ├── path.zig          # Canonical path resolution, symlink-escape & workspace confinement
│   │   ├── guard.zig         # Sensitive credential roots + destructive command Refuse/Confirm parser
│   │   ├── skills.zig        # AGENTS.md / CLAUDE.md + .agents/skills/*/SKILL.md indexer (8 KB / 56 KB caps)
│   │   ├── files.zig         # read_file (text + inline images), write_file, edit_file
│   │   ├── search.zig        # list_dir, find_by_name, grep_search (zig-regex)
│   │   ├── outline.zig       # Deterministic code_outline (line scanner first; Tree-sitter optional later)
│   │   ├── runtime.zig       # Sessions, write-path claims, session_memory, manage_plan, notices
│   │   ├── shell.zig         # run_command, manage_task, Win32/POSIX process-tree kill, login PATH probe
│   │   ├── sandbox.zig       # macOS Seatbelt / Linux bwrap / Windows & fallback none
│   │   └── codemode.zig      # Lazy extra-hands-worker manager, NDJSON multiplexer, limits
│   ├── http/
│   │   ├── server.zig        # Streamable HTTP (/mcp), Host allowlist, /healthz, /icon.*, reqlog
│   │   ├── oauth.zig         # OAuth 2.1 (DCR, PKCE S256, oauth.json 0600, .well-known, CORS, 401 headers)
│   │   └── web.zig           # /web/ audit console (cookie auth, CSRF, approvals, tasks, plan, memory)
│   └── tools/
│       └── registry.zig      # Schemas, annotations (destructiveHint / --yolo), dispatch & output caps
└── tests/
    └── parity/               # Integration & NDJSON sidecar smoke tests
```

---

## 3. Exact Parity Constants & Contracts

Must match `./gemini-hands-go/` unless intentionally version-bumped:

- **Default port & hold:** `listenPort = 7676` (probe next 30 ports if busy), `holdMs = 45000` (clamped `500..55000`).
- **File I/O (`read_file`):** max `800` lines / `46080` bytes per text page (UTF-8 boundary safe, `ByteOffset` + `StartLine` pagination); inline PNG/JPEG/GIF/WebP up to `5 MB`.
- **Single tool output cap:** `64 KB` (with truncation note).
- **`initialize` instructions cap:** `8 KB` (root + `AGENTS.md`/`CLAUDE.md` + sanitized `.agents/skills/*/SKILL.md` lines).
- **`workspace_context` / `list_skills` JSON cap:** `56 KB` (`workspace_context` inlines each convention file up to `16 KB`; `list_skills` caps at `200` skills with `omitted` count).
- **`code_outline`:** default `MaxDepth = 4` (max `10`), `MaxFiles = 80` (max `300`), skip `.git`, `node_modules`, `vendor`, `dist`, `build`, `target`, `.next`, `.venv`, `__pycache__`, max `2 MiB` per file, output cap `48 KB`.
- **`session_memory` (`mem.*`):** max `64` keys, `256 KB` per value, `2 MB` total per scope, `2h` inactivity expiry.
- **`manage_plan`:** max `25` `Steps` (`pending`/`in_progress`/`done`/`skipped`/`failed`) + `25` `Findings` per scope.
- **Audit log:** `audit.jsonl`, mode `0600`, rotates to `audit.jsonl.1` at `5 MiB`, clips args to `500` chars and output to `1500` chars; `/web/` keeps latest `200` calls.
- **Code Mode sidecar (`internal/codemode/manage.go` & `worker.go`):**
  - `maxCalls = 64`, `maxMemOps = 256`, `maxConcurrentCalls = 8`, `maxRunning = 6`
  - `maxSeconds = 120`, default `tool_timeout_ms = 65000`, `maxDoneExecutions = 32`
  - `maxLogs = 200`, `maxLogChars = 2000`, `maxLogTotalBytes = 8 KiB`, `maxResultBytes = 24 KiB`, `maxErrorBytes = 4 KiB`, `maxStderrBytes = 4096`
  - Wire protocol (NDJSON, one JSON object per line):
    1. Host -> Worker (first line): `{"code": "...", "tool_timeout_ms": 65000}`
    2. Worker -> Host (tool call): `{"type": "call", "id": 1, "name": "read_file", "args": {...}}`
    3. Host -> Worker (tool result): `{"id": 1, "text": "...", "isError": false}` (optional `"fatal": true`)
    4. Worker -> Host (`mem.*` op): `{"type": "mem", "id": 2, "op": "get", "key": "...", "value": "<raw JSON>"}`
    5. Host -> Worker (`mem.*` result): `{"id": 2, "value": "<raw JSON>", "found": true, "error": ""}`
    6. Worker -> Host (log): `{"type": "log", "line": "..."}`
    7. Worker -> Host (done): `{"type": "done", "result": <value>}`
    8. Worker -> Host (error): `{"type": "error", "error": "..."}`
  - Note: `Confirm: true` is blocked from inside Code Mode.

### Complete 17-Tool Surface
1. Core & Context: `server_info`, `workspace_context`, `list_skills`
2. Files: `read_file`, `write_file`, `edit_file`
3. Search: `list_dir`, `find_by_name`, `grep_search`, `code_outline`
4. Shell: `run_command`, `manage_task`
5. State: `session_memory`, `manage_plan`
6. Code Mode (omitted if `extra-hands-worker` unavailable): `execute`, `poll_execution`, `cancel_execution`

---

## 4. Phased Implementation Plan

### Phase 0 — Extract Go Code Mode Sidecar (`extra-hands-worker`)
**Tasks:**
1. Add `gemini-hands-go/cmd/extra-hands-worker/main.go` calling `codemode.RunWorker()` directly (zero extra deps).
2. Build static binary: `CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../bin/extra-hands-worker.exe ./cmd/extra-hands-worker`.
3. Write a minimal smoke-test script (Python or PowerShell) verifying:
   - startup request -> `print(...)` -> `{"type":"log"}` -> `{"type":"done"}`
   - `await tools.read_file(...)` round-trip
   - `await gather([...])` concurrent ID multiplexing
   - `mem.set` / `mem.get` round-trip
   - invalid JSON / error path -> `{"type":"error"}`
   - process kill on timeout

**Exit Criteria:** Sidecar passes all 6 NDJSON cases with zero changes to `internal/codemode/`.

---

### Phase 1 — Zig 0.17.1 Skeleton, Config & `stdio` MCP Core
**Tasks:**
1. Initialize `build.zig` and `build.zig.zon` targeting Zig `0.17.1`.
2. Implement `src/config.zig`, `src/auth.zig`, `src/audit.zig`, and `src/version.zig` (including `EXTRA_HANDS_*` / `GEMINI_HANDS_*` env fallbacks and `~/.gemini-hands` reuse).
3. Implement `src/core/path.zig` (absolute-path check, canonical resolution, symlink-escape rejection, workspace allowlist) and sensitive-root denylist (`~/.extra-hands`, `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.kube`, `~/.docker`, `~/.gemini`, `~/.config/gh`, `~/.config/gcloud`).
4. Implement `src/mcp/jsonrpc.zig`, `src/mcp/stdio.zig`, and `src/mcp/server.zig` (evaluate `CoffeeImpliesCode/zig-agent-protocols` vs minimal bespoke JSON-RPC 2.0 `stdio` loop; prefer minimal bespoke if experimental library lacks clean error semantics).
5. Port tools: `server_info`, `workspace_context`, `list_skills`, `list_dir`, `read_file`, `write_file`, `edit_file`, `find_by_name`.
6. Implement write-path claims in `src/core/runtime.zig` (per-MCP-session for `stdio`/`local`; shared by OAuth client ID once Phase 4 lands).
7. Wire CLI subcommands: `stdio`, `version`, `help`, `config [show|path|set]`, `init`, `password`, `url`.

**Exit Criteria:**
- `zig build test` passes unit tests for path confinement, UTF-8 truncation, BOM/edit uniqueness, skills frontmatter sanitization, and JSON-RPC round-trips.
- Connecting `extra-hands.exe stdio` to a local MCP client lists the 8 tools, reads/writes/edits inside workspace, and rejects escapes & sensitive paths.

---

### Phase 2 — Search, Outline & Shell Execution
**Tasks:**
1. Integrate `zig-utils/zig-regex` (pure Zig, linear-time NFA / ReDoS-safe) for `grep_search` (`CaseInsensitive`, `IsRegex`, vendor dir skips, invalid-regex error handling).
2. Port `src/core/outline.zig` (`code_outline`) starting with the deterministic multi-language line scanner from `internal/search/outline.go` (Go, Python, TS/JS, Rust, C/C++/Java/Kotlin/C#/Swift, Ruby, PHP, Shell, Markdown headings skipping fenced code blocks). Tree-sitter stays an optional post-parity upgrade.
3. Implement `src/core/guard.zig` (`DestructiveReason` / `Refuse` / `Confirm` shell lexer + Windows command forms, fail-closed on unparseable commands).
4. Implement `src/core/shell.zig` (`run_command`, `manage_task`: `list`, `status`, `send_input`, `kill`, `holdMs` wait -> background task ID, `cmd.exe /C` on Windows, `zsh`/`/bin/sh` + login `PATH` probe on Unix, process-tree termination).
5. Implement `src/core/sandbox.zig`:
   - Windows: report `sandbox: "none"` and enforce static `Confirm`/`Refuse` guard (unless `--yolo`).
   - macOS/Linux (compile-gated): Seatbelt (`sandbox-exec`) and `bubblewrap` (`bwrap`) with virtual `$HOME`, safe `~/.ssh/config` + `known_hosts` read-only mounts, and `--sandbox-ro` / `EXTRA_HANDS_SANDBOX_RO`.

**Exit Criteria:**
- `grep_search` and `code_outline` match reference outputs on `./gemini-hands-go/` test fixtures.
- `run_command` handles foreground completion, `holdMs` timeout -> `TaskId`, `manage_task` `status`/`send_input`/`kill`, and destructive command refusal without `Confirm: true` (when `sandbox == "none"` and `--yolo` is off).

---

### Phase 3 — State Tools & Code Mode Sidecar Integration
**Tasks:**
1. Implement `session_memory` (`get`, `set`, `delete`, `list`, `clear`) and `manage_plan` (`set`, `get`, `clear`) in `src/core/runtime.zig` with exact caps and 2h inactivity expiry.
2. Implement `src/core/codemode.zig`:
   - Locate `extra-hands-worker` (sibling dir of `extra-hands` binary, or `EXTRA_HANDS_WORKER` env override).
   - Lazy spawn per `execute` call; omit `execute`, `poll_execution`, `cancel_execution` cleanly when binary is missing.
   - Enforce all exact limits from Section 3 (`maxCalls=64`, `maxConcurrentCalls=8`, `maxMemOps=256`, `maxRunning=6`, `maxSeconds=120`, log/result/error/stderr caps).
   - Multiplex concurrent `call` and `mem` NDJSON requests on the host thread(s), blocking `Confirm: true`.
   - Separate background-task completion notices into a distinct MCP content block.
3. Register `session_memory`, `manage_plan`, `execute`, `poll_execution`, `cancel_execution` in `src/tools/registry.zig`.

**Exit Criteria:**
- Parity tests pass for `await tools.*`, `await gather([...])` (up to 8 in-flight), `mem.*` persistence across executions, timeout kill, `cancel_execution`, and result/log truncation flags.

---

### Phase 4 — HTTP Server, OAuth 2.1 & `/web` Console
**Tasks:**
1. Integrate `karlseguin/http.zig` (`httpz`) in `src/http/server.zig` for:
   - `POST/GET/DELETE /mcp` (Streamable HTTP transport, loopback `Host` protection + exact allowlist for `publicBaseUrl` port 443)
   - `GET /healthz`, `GET /icon.png`, `GET /icon.svg`, `GET /favicon.png`
   - Optional HTTP request logger (`EXTRA_HANDS_HTTP_LOG`)
   - Single-instance `http.json` lock, port fallback (`+30`), `serve`, `stop`, and `doctor`/`status`.
2. Port `src/http/oauth.zig` from `internal/oauth/`:
   - Dynamic Client Registration (`POST /register`)
   - `GET/POST /authorize` with owner-password approval page & PKCE `S256`
   - `POST /token` supporting both HTTP Basic and form-body client credentials, single-use codes, refresh rotation
   - Persistence in `oauth.json` (mode `0600`)
   - Discovery routes: `/.well-known/oauth-authorization-server`, `/.well-known/oauth-authorization-server/mcp`, `/.well-known/openid-configuration`, `/.well-known/oauth-protected-resource`
   - Built-in redirect allowlist (Gemini, ChatGPT, Claude, loopback) + `oauthAllowedHosts`
   - Static bearer token (`EXTRA_HANDS_BEARER_TOKEN` / `--bearer-token`) alongside OAuth
   - CORS headers and exact `WWW-Authenticate` 401 semantics
   - Shared write-path/memory/plan/execution claims by OAuth client ID.
3. Port `src/http/web.zig` from `internal/web/`:
   - Owner-password login cookie, throttle, CSRF checks, security headers
   - Live views: pending destructive-command approvals (`Approve once`), running background tasks (`Kill`), active `manage_plan` checklists/findings, `session_memory` summaries, and latest 200 audit entries.

**Exit Criteria:**
- Full OAuth 2.1 end-to-end test passes (register -> authorize -> approve -> token -> refresh -> MCP tool call).
- Static bearer token works without OAuth.
- Non-allowlisted `Host` returns HTTP 403.
- `/web/` login, CSRF rejection on unsigned POSTs, approval flow, and task kill work cleanly.

---

### Phase 5 — Parity Verification, Packaging & Docs
**Tasks:**
1. Run side-by-side differential checks between `./gemini-hands-go/bin/extra-hands` and Zig `extra-hands` for:
   - `read_file` / `write_file` / `edit_file` edge cases (UTF-8, BOM, symlinks, oversize)
   - `audit.jsonl` rotation at 5 MiB
   - `--yolo` flag & `EXTRA_HANDS_YOLO=1` annotations + guard bypass (while keeping path/sandbox bounds)
   - Legacy `~/.gemini-hands/` & `GEMINI_HANDS_*` fallback
   - Windows process-tree cleanup on `stop`, `run_command` timeout, and `cancel_execution`.
2. Smoke-test real web/local clients (Gemini, ChatGPT, Claude, local `stdio`).
3. Release build scripts producing `extra-hands` + `extra-hands-worker` for `windows-x86_64`, `linux-x86_64`, `linux-aarch64`, `macos-arm64`, `macos-amd64`.
4. Update `README.md` with Zig build instructions and dual-binary notes.

---

## 5. Key Risks & Mitigations

| Risk | Mitigation |
|---|---|
| Zig `0.17.1` breaking changes in third-party packages | Pin exact commits/hashes in `build.zig.zon`; keep thin adapter modules (`src/mcp/stdio.zig`, `src/http/server.zig`, `src/core/search.zig`) so dependencies stay swappable |
| `httpz` or `zig-regex` compatibility hiccup on `0.17.1` | Verify compilation in a tiny spike at the start of Phase 2 / Phase 4 before porting full logic |
| Orphaned child processes on Windows (`run_command` / `extra-hands-worker`) | Assign child processes to a Win32 Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) on spawn so kills and crashes reap the full tree |
| Dual-artifact deployment (`extra-hands` + `extra-hands-worker`) | Keep worker lookup simple (same directory as executable + env override) and degrade gracefully by omitting only the 3 Code Mode tools |
| OAuth interoperability quirks across Gemini / ChatGPT / Claude | Port `internal/oauth/*_test.go` cases directly as HTTP integration tests before manual connector testing |

---

## 6. First Concrete Action
Start **Phase 0**: create `gemini-hands-go/cmd/extra-hands-worker/main.go`, build `bin/extra-hands-worker.exe`, and validate the NDJSON round-trip before writing any Zig code.
