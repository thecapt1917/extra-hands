# Extra Hands (Zig 0.17.1)

Pure-Zig rewrite of **Extra Hands** (`./gemini-hands-go/`, v`0.1.13`) with zero external Zig dependencies, keeping **Code Mode** (`execute`) as an optional, isolated Go sidecar (`extra-hands-worker`) speaking NDJSON over `stdin`/`stdout`.

## Binary Size Comparison (Windows x86_64)

| Artifact | Size | Notes |
|---|---:|---|
| `bin/extra-hands.exe` (Zig `ReleaseSmall`) | **831 KB** | Core MCP (`stdio` + HTTP), all 14 native tools, OAuth 2.1, `/web/` console |
| `bin/extra-hands-worker.exe` (Go `CGO_ENABLED=0`) | **3.50 MB** | Optional isolated Python-subset sidecar for `execute`, `poll_execution`, `cancel_execution` |
| Combined Zig + sidecar | **4.33 MB** | **3.9× smaller** than Go monolith (16.90 MB) |
| Reference `gemini-hands-go/bin/extra-hands.exe` | **16.90 MB** | Original Go single binary |

When `extra-hands-worker` is omitted from the executable directory (and `EXTRA_HANDS_WORKER` is unset), `extra-hands` degrades cleanly by exposing 14 tools and reporting `"codemode":false` in `server_info`.

## Requirements

- **Zig `0.17.1`**
- **Go `1.25+`** (only if building `extra-hands-worker`)
- **Python `3.10+`** (only for running parity test scripts under `tests/parity/`)

## Build

```powershell
# 1. Core Zig server (ReleaseSmall)
zig build -Doptimize=ReleaseSmall
copy /Y zig-out\bin\extra-hands.exe bin\extra-hands.exe

# 2. Optional Go Code Mode sidecar (standalone module, zero external deps)
cd worker
set CGO_ENABLED=0
go build -trimpath -ldflags=-w -o ..\bin\extra-hands-worker.exe ./cmd/extra-hands-worker
cd ..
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
- Reuses `~/.gemini-hands/` when `~/.extra-hands/` does not yet exist.

## Tools (17 Total)

- **Context & Info:** `server_info`, `workspace_context`, `list_skills`
- **Files:** `read_file`, `write_file`, `edit_file`
- **Search & Outline:** `list_dir`, `find_by_name`, `grep_search` (pure-Zig regex engine with step budget), `code_outline`
- **Shell:** `run_command`, `manage_task`
- **Session State:** `session_memory`, `manage_plan`
- **Code Mode (with `extra-hands-worker`):** `execute`, `poll_execution`, `cancel_execution`

## Test & Verify

```powershell
zig build test
python tests\parity\test_worker.py
python tests\parity\test_stdio_phase1.py
python tests\parity\test_stdio_phase2_3.py
python tests\parity\test_http_phase4.py
```

## Known Follow-Ups Beyond Baseline Parity

- Native macOS Seatbelt (`sandbox-exec`) and Linux `bubblewrap` (`bwrap`) policy probes in `src/core/sandbox.zig` (currently compiles on Unix with `sandbox: none` fallback).
- Optional Win32 Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) attachment for orphaned grandchild processes on hard crashes.
- Real connector smoke tests against Gemini, ChatGPT, and Claude through an external HTTPS tunnel (`cloudflared`, Tailscale Funnel, or reverse proxy).
