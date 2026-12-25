# Extra Hands

A tiny, single-binary local MCP server written in pure Zig `0.17.1`. Connect web AI agents (Claude, ChatGPT, Gemini, Muse, and any OAuth 2.1 MCP client) to your local workspace with destructive-command approvals, an embedded Code Mode runtime, and a local-only dashboard.

- **Version:** `0.1.13`
- **Author:** TheCapt1917 ([github.com/thecapt1917](https://github.com/thecapt1917))
- **Binary size (Windows x86_64):** ~1.72 MB (`ReleaseSmall`)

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

Check status anytime with:

```powershell
extra-hands doctor
```

Stop a running server with:

```powershell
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
3. Approve the connection. Your client receives an OAuth 2.1 token and discovers all 17 built-in tools (plus any downstream servers configured in `mcp.json`).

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

---

## Documentation

- [Configuration & CLI Reference](docs/configuration.md) — commands, flags, `.env` precedence, and `mcp.json` discovery
- [Security Model](docs/security.md) — path rules, symlinks, `--outside-read`, command guard, session rules, and `--yolo`
- [Tools & MCP Gateway](docs/tools.md) — all 17 built-in tools, embedded Code Mode, and downstream MCP servers
- [Development & Testing](docs/development.md) — building, Zig unit tests, Python parity suite, and roadmap
