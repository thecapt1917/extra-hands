# Configuration & CLI Reference

## Commands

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

## Flags (`serve` / `stdio` / `init`)

| Flag | Description |
| --- | --- |
| `--workspace <path>` | Workspace root directory |
| `--hold-ms <n>` | Foreground hold timeout in ms (`500..55000`) |
| `--outside-read` | Allow read tools outside workspace (sensitive credential dirs stay blocked) |
| `--port <n>` | Listen port for `serve` / `init` (default: `7676`) |
| `--listen-host <host>` | Listen host for `serve` (default: `127.0.0.1`) |
| `--public-url <url>` | Public base URL for MCP and OAuth discovery (`init`) |
| `--bearer-token <tok>` | Static bearer token accepted alongside OAuth (`serve`) |
| `--audit-log <path>` | Audit JSONL file path (`off` / `none` to disable) |
| `--no-audit-log` | Disable audit logging |
| `--no-sandbox` | Force `sandbox=none` |
| `--yolo` | Disable guards, approvals, and workspace boundaries (**DESTRUCTIVE**) |

## Environment Variables (`.env`)

Precedence (lowest to highest):
1. Built-in defaults
2. `<configDir>/.env` (`~/.extra-hands/.env`)
3. `EXTRA_HANDS_ENV_FILE` (if set) **or** `./.env` (when not running in isolated mode)
4. Process environment variables (`EXTRA_HANDS_*`)
5. CLI flags

| Variable | Default | Purpose |
| --- | --- | --- |
| `EXTRA_HANDS_PORT` | `7676` | HTTP listen port (`1..65535`) |
| `EXTRA_HANDS_LISTEN_HOST` | `127.0.0.1` | Optional listen host override |
| `EXTRA_HANDS_PUBLIC_URL` | *(empty)* | Public base URL for MCP & OAuth discovery |
| `EXTRA_HANDS_WORKSPACE` | *(cwd)* | Default workspace root directory (supports `~`) |
| `EXTRA_HANDS_HOLD_MS` | `45000` | Foreground hold timeout in ms (`500..55000`) |
| `EXTRA_HANDS_OAUTH_HOSTS` | *(empty)* | Comma-separated extra OAuth redirect hosts |
| `EXTRA_HANDS_ALLOW_OUTSIDE_READ` | `0` | Allow read tools outside workspace (`1` to enable) |

Leftover `EXTRA_HANDS_CONNECT=...` entries from older `.env` files are silently ignored.

## State & `mcp.json` Discovery

- State directory defaults to `~/.extra-hands` (override with `EXTRA_HANDS_HOME`).
- Persistent per-workspace notes (`project_notes`) are saved under `<configDir>/projects/<hash>/notes.json`.
- External MCP servers are loaded from `mcp.json` using this order:
  1. `EXTRA_HANDS_MCP_CONFIG` environment variable
  2. `mcp.json` in the same folder as the active `.env` file
  3. Fallback: `<configDir>/mcp.json` (`~/.extra-hands/mcp.json`)

See [Tools & MCP Gateway](tools.md) for an example `mcp.json`.
