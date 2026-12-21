# Extra Hands (Zig 0.17.1)

Pure-Zig rewrite of **Extra Hands** (`./gemini-hands-go/`, v`0.1.13`). The **Code Mode** interpreter is written in Zig (`src/codemode/`) and shipped inside the single `extra-hands` binary; `execute` spawns `extra-hands __extra-hands-code-worker` as an isolated child process speaking NDJSON over `stdin`/`stdout`. The Go worker (`worker/`) is kept only as a frozen reference implementation. The only external Zig dependency is `muhammad-fiaz/regex.zig` (0.0.2), used by both `grep_search` and the Code Mode `re` module.

## Binary Size Comparison (Windows x86_64)

| Artifact | Size | Notes |
|---|---:|---|
| `bin/extra-hands.exe` (Zig `ReleaseSmall`) | **1.68 MB** | Single binary: MCP (`stdio` + HTTP), 14 native tools, Code Mode worker, OAuth 2.1, `/web/` console |
| `bin/extra-hands-worker.exe` (Go `CGO_ENABLED=0`) | **3.50 MB** | Frozen Go reference sidecar (not used by `extra-hands`) |
| Reference `gemini-hands-go/bin/extra-hands.exe` | **16.90 MB** | Original Go single binary |

`execute` always uses the built-in Zig Code Mode worker: `extra-hands __extra-hands-code-worker` (same process boundary, NDJSON over stdio).

## Requirements

- **Zig `0.17.1`**
- **Python `3.10+`** (only for running parity test scripts under `tests/parity/`)

## Build

```powershell
# 1. Core Zig server (ReleaseSmall) — includes the Code Mode worker
zig build -Doptimize=ReleaseSmall
copy /Y zig-out\bin\extra-hands.exe bin\extra-hands.exe

```

## Usage

```text
extra-hands serve [flags]       Start Streamable HTTP MCP + OAuth 2.1 + /web/ server
extra-hands serve --stdio       Same as stdio
extra-hands stdio [flags]       Run MCP server over stdio
extra-hands stop                Stop running HTTP server (from http.json)
extra-hands doctor | status     Inspect config, URL, Code Mode, and running server
extra-hands config [show|path|set <key=value ...>]
extra-hands init --connect <local|tailscale|cloudflare|public> [--port N] [--workspace PATH] [--public-url URL] [--hold-ms N]
extra-hands url                 Print MCP URL
extra-hands password            Print owner password
extra-hands version             Print version
extra-hands help                Show help
```

Legacy compatibility:
- Reads `EXTRA_HANDS_*` environment variables with fallback to `GEMINI_HANDS_*` / `GEMINI_SPACE_HOME`.
- State lives in `~/.extra-hands` (or `EXTRA_HANDS_HOME`); legacy `~/.gemini-hands` is not reused.

## Tools (17 Total)

- **Context & Info:** `server_info`, `workspace_context`, `list_skills`
- **Files:** `read_file`, `write_file`, `edit_file`
- **Search & Outline:** `list_dir`, `find_by_name`, `grep_search` (regex via `regex.zig`), `code_outline`
- **Shell:** `run_command`, `manage_task`
- **Session State:** `session_memory`, `manage_plan`
- **Code Mode (built in):** `execute`, `poll_execution`, `cancel_execution`

## Test & Verify

```powershell
zig build test
python tests\parity\test_worker_zig.py
python tests\parity\test_stdio_phase1.py
python tests\parity\test_stdio_phase2_3.py
python tests\parity\test_http_phase4.py
python tests\parity\test_pre_web.py
python tests\parity\test_web_fixes.py
python tests\parity\test_web_round2.py
python tests\parity\test_active_cancel.py
python tests\parity\test_edge_cases.py
python tests\parity\test_extreme_edge.py
python tests\parity\test_mcp_gateway.py
python tests\parity\test_mcp_transports.py
```

## Known Follow-Ups Beyond Baseline Parity

- Native macOS Seatbelt (`sandbox-exec`) and Linux `bubblewrap` (`bwrap`) policy probes in `src/core/sandbox.zig` (currently compiles on Unix with `sandbox: none` fallback).
- Optional Win32 Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) attachment for orphaned grandchild processes on hard crashes.
- Real connector smoke tests against Gemini, ChatGPT, and Claude through an external HTTPS tunnel (`cloudflared`, Tailscale Funnel, or reverse proxy).
