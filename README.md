<div align="center">

<img src="docs/banner.svg" alt="Extra Hands — a tiny local MCP server written in pure Zig" width="100%">

<br>

![Version](https://img.shields.io/badge/version-1.0.0-141413?style=for-the-badge)
![Zig](https://img.shields.io/badge/Zig-0.17.1-F7A41D?style=for-the-badge&logo=zig&logoColor=white)
![MCP](https://img.shields.io/badge/MCP-stdio_+_Streamable_HTTP-6D28D9?style=for-the-badge)
![OAuth](https://img.shields.io/badge/OAuth-2.1-2563EB?style=for-the-badge)
![Code Mode](https://img.shields.io/badge/Code_Mode-embedded-D97757?style=for-the-badge)
![Binary](https://img.shields.io/badge/binary-1.72_MB-2E7D32?style=for-the-badge)
![Dependencies](https://img.shields.io/badge/dependencies-1-0EA5E9?style=for-the-badge)
![Platform](https://img.shields.io/badge/platform-Windows_%7C_Linux_%7C_macOS-4B5563?style=for-the-badge)
![Tests](https://img.shields.io/badge/tests-passing-16A34A?style=for-the-badge)

**A tiny, single-binary local MCP server written in pure Zig `0.17.1`.**  
Connect web AI agents (Claude, ChatGPT, Gemini, Muse, and more) to your local workspace with OAuth 2.1, destructive-command approvals, an embedded Code Mode runtime, and a local-only live dashboard.

[Run Extra Hands](#1-run-extra-hands) · [Connect Web AI](#2-connect-a-web-ai-agent) · [Configuration](docs/configuration.md) · [Security](docs/security.md) · [Tools](docs/tools.md) · [Development](docs/development.md)

</div>

---

## How it works

<p align="center">
  <img src="docs/demo-files.svg" alt="Extra Hands demo — Web AI Agent editing local workspace files over MCP" width="100%">
</p>

## At a glance

| | |
| --- | --- |
| **Version** | `1.0.0` |
| **Author** | TheCapt1917 ([github.com/thecapt1917](https://github.com/thecapt1917)) |
| **Binary (Windows x86_64)** | **1.72 MB** (`ReleaseSmall`) vs **16.90 MB** reference Go binary |
| **External dependencies** | just one — `muhammad-fiaz/regex.zig` (`0.0.2`) |
| **Transports** | `stdio` + Streamable HTTP (`/mcp`) |
| **State directory** | `~/.extra-hands` (override with `EXTRA_HANDS_HOME`) |

---

## 1. Run Extra Hands

### Build from source

Requires **Zig `0.17.1`**.

```powershell
zig build -Doptimize=ReleaseSmall
copy /Y zig-out\bin\extra-hands.exe bin\extra-hands.exe
```

### Initialize `.env`

```powershell
extra-hands init --port 7676 --workspace D:\path\to\project --public-url https://mcp.example.com
```

This creates `.env` with your port, workspace root, and public URL. If you already have `.env.example`, you can copy and edit it manually.

### Start the server

Check your owner password once, then start the HTTP server:

```powershell
extra-hands password
extra-hands serve
```

Check status or stop the server anytime:

```powershell
extra-hands doctor
extra-hands stop
```

---

## 2. Connect a Web AI Agent

Web AI agents need an HTTPS URL that reaches your local server.

### Step 1: Expose `127.0.0.1:7676` over HTTPS

Point your HTTPS tunnel or reverse proxy to the local port (default `127.0.0.1:7676`):

- **Cloudflare Tunnel:** route `https://mcp.example.com` → `http://127.0.0.1:7676`
- **Tailscale Funnel / ngrok / Caddy:** forward your public HTTPS hostname → `http://127.0.0.1:7676`

Your MCP server stays bound to `127.0.0.1` by default, and `/mcp` always requires OAuth 2.1 or a static Bearer token.

### Step 2: Add the MCP URL in your AI client

Add this URL as a remote MCP server in your web AI client (Claude Web, ChatGPT, Gemini, Muse, etc.):

```text
https://mcp.example.com/mcp
```

When prompted to authorize:
1. The client opens `https://mcp.example.com/authorize` in your browser.
2. Enter the **owner password** printed by `extra-hands password`.
3. Approve the connection. Your client receives an OAuth 2.1 token and discovers all 18 built-in tools (plus any downstream servers configured in `mcp.json`).

### Step 3: Open the local dashboard

Open the dashboard **locally** on the machine running Extra Hands:

```text
http://localhost:7676/web/
```

Log in with the same owner password to:
- Watch live tool calls and active tasks
- Click **Enable Alerts** for sound, browser notification, toast, and tab-badge alerts
- Click **Approve once**, **Allow for session (workspace)**, or **Deny** on destructive commands
- View and revoke active session rules

> Opening `https://mcp.example.com/web/` through a tunnel returns `403` with an **Open Local Dashboard** button pointing to `http://localhost:7676/web/`. The dashboard is strictly local-only.

### Quick check

After connecting, try asking your web AI agent:

```text
Call server_info and workspace_context, then tell me the server version, active workspace, yolo status, and allowOutsideRead.
```

### Install the Agent Skill (optional)

If your web AI agent supports Agent Skills (`SKILL.md`), install [`skills/extra-hands/SKILL.md`](skills/extra-hands/SKILL.md) so it automatically starts sessions with `workspace_context` and `project_notes`, picks the right file/search/Code Mode tools, and handles local `/web/` approvals cleanly.

---

## Documentation

- [Agent Skill (`SKILL.md`)](skills/extra-hands/SKILL.md) — ready-to-install workflow guide for web AI agents
- [Configuration & CLI Reference](docs/configuration.md) — commands, flags, `.env` precedence, and `mcp.json` discovery
- [Security Model](docs/security.md) — path rules, symlinks, `--outside-read`, command guard, session rules, and `--yolo`
- [Tools & MCP Gateway](docs/tools.md) — all 18 built-in tools (including `project_notes`), embedded Code Mode, and downstream MCP servers
- [Development & Testing](docs/development.md) — building, Zig unit tests, Python parity suite, and roadmap

---

## Support

If Extra Hands saves you time, you can support its development:

<p>
  <a href="https://trakteer.id/stpn17/tip" target="_blank"><img src="https://cdn.trakteer.id/images/embed/trbtn-red-5.png" alt="Support me on Trakteer" height="36"></a>
  <a href="https://ko-fi.com/stpn_17" target="_blank"><img src="https://cdn.prod.website-files.com/5c14e387dab576fe667689cf/670f5a01c01ea9191809398c_support_me_on_kofi_blue.avif" alt="Support me on Ko-fi" height="36"></a>
</p>

<div align="center">

**Extra Hands** — your workspace, in the hands of your AI.

</div>
