<div align="center">

<img src="docs/banner.svg" alt="Extra Hands — a tiny local MCP server written in pure Zig" width="100%">

<br>

![Version](https://img.shields.io/badge/version-0.1.13-141413?style=for-the-badge)
![Zig](https://img.shields.io/badge/Zig-0.17.1-F7A41D?style=for-the-badge&logo=zig&logoColor=white)
![MCP](https://img.shields.io/badge/MCP-stdio_+_Streamable_HTTP-6D28D9?style=for-the-badge)
![OAuth](https://img.shields.io/badge/OAuth-2.1-2563EB?style=for-the-badge)
![Code Mode](https://img.shields.io/badge/Code_Mode-embedded-D97757?style=for-the-badge)
![Binary](https://img.shields.io/badge/binary-1.72_MB-2E7D32?style=for-the-badge)
![Dependencies](https://img.shields.io/badge/dependencies-1-0EA5E9?style=for-the-badge)
![Platform](https://img.shields.io/badge/platform-Windows_%7C_Linux_%7C_macOS-4B5563?style=for-the-badge)
![Tests](https://img.shields.io/badge/tests-passing-16A34A?style=for-the-badge)

**A tiny, single-binary local MCP server written in pure Zig `0.17.1`.**
Connect web AI clients (Claude, ChatGPT, Gemini, Muse, and more) to your local workspace with OAuth 2.1, destructive-command approvals, an embedded Code Mode runtime, and a local-only live dashboard.

[Highlights](#highlights) · [Quick Start](#quick-start) · [Commands](#commands--flags) · [Configuration](#configuration-env) · [Tools](#built-in-tools-17) · [Gateway](#external-mcp-gateway) · [Security](#security-model) · [Tests](#tests)

</div>

---

## At a glance

| | |
| --- | --- |
| **Version** | `0.1.13` |
| **Author** | TheCapt1917 ([github.com/thecapt1917](https://github.com/thecapt1917)) |
| **Binary (Windows x86_64)** | **1.72 MB** (`ReleaseSmall`) vs **16.90 MB** reference Go binary |
| **External dependencies** | just one — `muhammad-fiaz/regex.zig` (`0.0.2`) |
| **Transports** | `stdio` + Streamable HTTP (`/mcp`) |
| **State directory** | `~/.extra-hands` (override with `EXTRA_HANDS_HOME`) |

---

## Highlights

- **Single self-contained binary:** MCP over Streamable HTTP and `stdio`, 17 native tools, built-in Zig Code Mode interpreter (`extra-hands __extra-hands-code-worker` over NDJSON), OAuth 2.1 server, external MCP gateway, and `/web/` dashboard.
- **OAuth 2.1 enforced by default:** `/mcp` always requires a valid OAuth token or static Bearer token. Binds to `127.0.0.1` by default.
- **Local-only dashboard (`/web/`):** Requests arriving through a proxy or tunnel (checked by peer IP, `Host`, and proxy headers including `Forwarded`, `CF-Connecting-IP`, `X-Forwarded-*`, `X-Real-IP`, `True-Client-IP`) receive a `403` page with an **Open Local Dashboard** button pointing to `http://localhost:<port>/web/`. OAuth `/authorize` stays reachable over tunnels.
- **Destructive-command guard + live approval alerts:** Commands matching dangerous patterns pause and wait for your decision on `/web/`, complete with **Enable Alerts** (Web Audio chime, browser notification, toast, and tab badge).
- **Per-session workspace rules:** Click **Allow for session (workspace)** once to auto-approve that same guard reason (e.g., `del`) for the current session—**only** when the command stays inside your workspace. Manage or revoke active rules anytime from the dashboard.
- **External MCP gateway:** Aggregate other MCP servers into one endpoint as `<server>__<tool>`, over `stdio`, Streamable HTTP, or legacy SSE.
- **Clear tool-response markers:** AI clients see exactly when a command waited for you or matched a session rule:
  - `[Approved by owner via local dashboard (request <id>)]`
  - `[Auto-approved by session rule (workspace only): <reason>]`

---

## Quick Start

### 1. Build from source

Requires **Zig `0.17.1`**. (Python `3.10+` is only needed for `tests/parity/`.)

```powershell
zig build -Doptimize=ReleaseSmall
copy /Y zig-out\bin\extra-hands.exe bin\extra-hands.exe
```

### 2. Initialize configuration

```powershell
extra-hands init --port 7676 --workspace D:\path\to\project --public-url https://mcp.example.com
```

This writes `.env` in your config directory (`~/.extra-hands` or `./.env`). Copy `.env.example` if you prefer editing by hand.

### 3. Get the owner password and start the server

```powershell
extra-hands password
extra-hands serve
```

Then:
- Point your HTTPS tunnel (e.g., Cloudflare Tunnel, Tailscale Funnel, or reverse proxy) to `http://127.0.0.1:7676`.
- Add `https://mcp.example.com/mcp` to your MCP client and complete the OAuth prompt using the owner password.
- Open `http://localhost:7676/web/` locally to monitor tool calls, manage active session rules, and approve or deny destructive commands.

---

## Commands & Flags

```text
extra-hands <command> [flags]
```

| Command | Description |
| --- | --- |
| `serve [flags]` | Start HTTP MCP + OAuth 2.1 + local `/web/` dashboard |
| `stdio [flags]` | Run MCP server over `stdio` |
| `init [flags]` | Create default `.env` configuration |
| `config [show\|path\|set]` | Inspect or update configuration |
| `doctor` / `status` | Inspect config, URL, Code Mode, and running server |
| `url` | Print MCP URL |
| `password` | Print owner password |
| `rotate-password` | Rotate owner password and revoke all OAuth tokens |
| `revoke [flags]` | Revoke tokens (`--all` \| `--client <id>` \| `--token <tok>`) |
| `stop` | Stop running HTTP server |
| `version` | Print version |
| `help` | Show CLI help |

### Flags (`serve` / `stdio` / `init`)

| Flag | Description |
| --- | --- |
| `--workspace <path>` | Workspace root directory |
| `--hold-ms <n>` | Foreground command/execute hold timeout in ms (`500..55000`) |
| `--outside-read` | Allow read tools outside workspace (sensitive credential dirs stay blocked) |
| `--port <n>` | Listen port for `serve` / `init` (default: `7676`) |
| `--listen-host <host>` | Listen host for `serve` (default: `127.0.0.1`) |
| `--public-url <url>` | Public base URL for MCP and OAuth discovery (`init`) |
| `--bearer-token <tok>` | Static bearer token accepted alongside OAuth (`serve`) |
| `--audit-log <path>` | Audit JSONL file path (`off` / `none` to disable) |
| `--no-audit-log` | Disable audit logging |
| `--no-sandbox` | Force `sandbox=none` |
| `--yolo` | Disable guards, approvals, and workspace boundaries (**DESTRUCTIVE**) |

---

## Configuration (`.env`)

Precedence: `defaults < <configDir>/.env < ./.env < process env < CLI flags`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `EXTRA_HANDS_PORT` | `7676` | HTTP listen port (`1..65535`) |
| `EXTRA_HANDS_LISTEN_HOST` | `127.0.0.1` | Optional listen host override |
| `EXTRA_HANDS_PUBLIC_URL` | *(empty)* | Public base URL for MCP & OAuth discovery |
| `EXTRA_HANDS_WORKSPACE` | *(home directory)* | Default workspace root directory (supports `~`) |
| `EXTRA_HANDS_HOLD_MS` | `45000` | Foreground hold timeout in ms (`500..55000`) |
| `EXTRA_HANDS_OAUTH_HOSTS` | *(empty)* | Comma-separated extra OAuth redirect hosts |
| `EXTRA_HANDS_ALLOW_OUTSIDE_READ` | `0` | Allow read tools outside workspace (`1` to enable) |

- State lives in `~/.extra-hands` (override with `EXTRA_HANDS_HOME`).
- Downstream external MCP servers are configured in `mcp.json` next to the active `.env` file, with fallback to `~/.extra-hands/mcp.json` (override with `EXTRA_HANDS_MCP_CONFIG`).

---

## External MCP Gateway

Point Extra Hands at other MCP servers and their tools appear as `<server>__<tool>` — callable by any connected AI client and from Code Mode (`await tools.mock__add({...})`). See [`mcp.example.json`](mcp.example.json).

```json
{
  "servers": {
    "demo": {
      "transport": "stdio",
      "command": "python",
      "args": ["path/to/server.py"],
      "enabled": true,
      "timeout_ms": 10000,
      "allow_tools": ["echo", "add"],
      "deny_tools": ["dangerous"]
    },
    "remote": {
      "transport": "streamable-http",
      "url": "https://mcp.example.com/mcp",
      "headers": { "Authorization": "Bearer ${REMOTE_MCP_TOKEN}" },
      "enabled": false
    }
  }
}
```

- Transports: `stdio`, `streamable-http`, and legacy `sse`.
- `${VAR}` header interpolation, `allow_tools` / `deny_tools` filters, and per-server `timeout_ms`.
- Secret header values are never logged or rendered in `/web/`.
- Config is only loaded from the active `.env` directory, `EXTRA_HANDS_MCP_CONFIG`, or `~/.extra-hands/mcp.json`.

---

## Security Model

- **Path boundaries:** By default, all file tools stay inside `workspace`. With `--outside-read`, read-only tools can read outside `workspace`, while sensitive credential directories (`.ssh`, `.gnupg`, `.aws`, `.kube`, `.docker`, `.gemini`, `.extra-hands`, `.config/gh`, `.config/gcloud`) remain blocked.
- **Destructive-command guard:** Catches shell deletion and risky commands (`del`, `erase`, `rd`/`rmdir` with `/s` in any flag order, `Remove-Item`, `rm -rf`, `chmod`/`chown -R` on root/home, `find ... -delete`, `mkfs`, `dd if=`, `shutdown`/`reboot`, `git reset --hard`, `git clean -f`, `git push --force`, `format`, `diskpart`, and credential paths).
- **Session rules (workspace-only):** Approving with **Allow for session (workspace)** stores `(session, reason)` in memory until server restart or manual **Revoke** on `/web/`. Any command referencing `..`, `~`, `%`/`!`, `$home`, `$env:`, `cd`/`pushd`, UNC `\\`, or paths outside `workspace` still triggers manual approval.
- **File claims:** Concurrent sessions claiming the same file via `write_file` / `edit_file` are isolated; claims expire automatically after 2 hours.
- **Limit to know:** Pattern-based shell guards cannot stop arbitrary interpreters (e.g., `python -c "import os; os.remove(...)"`). When `--yolo` is enabled, guards, approvals, and workspace read/write boundaries are disabled—Extra Hands prints a terminal warning and shows a red banner on `/web/`.

---

## Built-in Tools (17)

| Group | Tools |
| --- | --- |
| **Context & Info** | `server_info`, `workspace_context`, `list_skills` |
| **Files** | `read_file`, `write_file`, `edit_file` |
| **Search & Outline** | `list_dir`, `find_by_name`, `grep_search`, `code_outline` |
| **Shell** | `run_command`, `manage_task` |
| **Session State** | `session_memory`, `manage_plan` |
| **Code Mode (embedded)** | `execute`, `poll_execution`, `cancel_execution` |

Code Mode runs a Python-subset interpreter built into the binary and talks to the host over NDJSON. It supports `await tools.*`, `await gather([...])`, and `mem.*`, with hard limits on calls, concurrency, runtime, and output size.

---

## Project Layout

```text
src/
├── main.zig              CLI dispatch (serve, stdio, init, config, doctor, …)
├── config.zig            .env loading, defaults, env fallbacks
├── auth.zig              Owner password (constant-time compare)
├── audit.zig             audit.jsonl + 5 MiB rotation
├── instance.zig          Single-instance lock, PID detection, stop
├── core/                 Paths, files, search, outline, shell, guard, sandbox, runtime
├── codemode/             Embedded Zig lexer/parser/evaluator + NDJSON worker
├── mcp/                  stdio, Streamable HTTP, downstream gateway
├── http/                 HTTP server, OAuth 2.1, /web/ dashboard
└── tools/registry.zig    17 tool schemas + dispatch + audit
```

---

## Tests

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

Or run the full chain through the build script:

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1 -Test
```

---

## Roadmap

- Native macOS Seatbelt (`sandbox-exec`) and Linux `bubblewrap` (`bwrap`) sandboxing in `src/core/sandbox.zig` (Windows already uses Win32 Job Objects for process-tree cleanup).

<div align="center">

**Extra Hands** — your workspace, in the hands of your AI.

</div>
