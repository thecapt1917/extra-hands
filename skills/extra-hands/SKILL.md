---
name: extra-hands
description: Use when connected to the Extra Hands local MCP server to inspect, search, edit, run commands, manage plans, or persist workspace notes inside the owner's local project directory.
---

# Extra Hands Workflow

Extra Hands gives you controlled access to the owner's local workspace over MCP. Follow this workflow to work accurately, safely, and efficiently.

## 1. Start Every Session

1. Call `workspace_context` first to get:
   - the live absolute workspace root path,
   - inlined project conventions (`AGENTS.md` / `CLAUDE.md`),
   - the local skills index (`.agents/skills/*/SKILL.md`),
   - `projectNotesCount` (number of persistent workspace notes on disk).
2. If `projectNotesCount > 0`, call `project_notes` with `Action: "list"` (then `"get"` relevant keys) before making architectural or convention decisions.
3. Read any relevant `SKILL.md` bodies on demand with `read_file`.

## 2. Choose the Right Tool

Always pass **absolute paths** inside the workspace.

| Goal | Tool(s) |
| --- | --- |
| Explore structure | `list_dir`, `code_outline` (prefer before bulk `read_file`) |
| Find files or text | `find_by_name` (glob), `grep_search` (literal or regex, optional `Glob`) |
| Read files or images | `read_file` (1-based lines, max 800 lines / 46 KB; `Mode: "tail"` for end of logs; PNG/JPEG/GIF/WebP up to 5 MB) |
| Create files | `write_file` (existing files require `Overwrite: true` or `Append: true`) |
| Edit existing files | `edit_file` (prefer over `write_file`; unique `Target` match unless `ReplaceAll: true`; use `Edits` array for atomic multi-edit) |
| Run builds, tests, git | `run_command`, then `manage_task` if it returns a background task ID |
| Track multi-step work | `manage_plan` (`set` / `get` / `clear`, visible on `/web/`) |
| Temporary scratchpad | `session_memory` (in-memory, 2h TTL, up to 64 keys / 2 MB total, shared with `mem.*` in `execute`) |
| Durable workspace notes | `project_notes` (persisted on disk outside repo, up to 64 keys / 64 KB total; survives restarts and new chats) |
| Batch many read/search calls | `execute` (embedded Python-subset Code Mode), plus direct `poll_execution` / `cancel_execution` |
| External MCP servers | Prefixed as `<server>__<tool>` when configured in `mcp.json` |

## 3. Rules & Platform Pitfalls

- **Windows shell (`cmd.exe`):** `run_command` runs in `cmd.exe` on Windows. Use `cd` or `echo %cd%` instead of `pwd`. Avoid complex quote escaping or unescaped `|` pipes in inline commands.
- **Destructive commands & approvals:** Commands flagged by the security guard pause for owner approval on the local-only dashboard (`http://localhost:7676/web/`).
  - If a command times out waiting for approval, tell the owner which command is waiting and ask them to approve it on the local dashboard before retrying with `Confirm: true`.
  - When a command succeeds after approval, Extra Hands prepends `[Approved by owner via local dashboard ...]` or `[Auto-approved by session rule ...]`.
  - Do **not** work around refused commands using indirect scripts or alternate shells.
- **Workspace boundaries:**
  - Writes are strictly confined to the real workspace path (no writing through symlinks pointing outside).
  - Sensitive credential directories (`.ssh`, `.extra-hands`, `.gnupg`, `.aws`, `.kube`, `.docker`, `.gemini`, etc.) are always blocked even when outside-read is enabled.
- **Persistent vs. ephemeral memory:**
  - Store durable decisions, build quirks, and conventions in `project_notes`.
  - Never store secrets, tokens, or passwords in `project_notes` or `session_memory`.
  - Do not use `__project__` as a session ID.

## 4. Code Mode (`execute`) Tips

- Use `await tools.<name>({...})` and `await gather([...])` with un-awaited coroutines for parallel calls.
- Call `mem.get` / `mem.set` / `mem.keys` / `mem.delete` / `mem.clear` **synchronously** (do **not** `await mem.*`).
- Module imports (such as `import time` or `import os`) are blocked.
- Return data with a final expression or top-level `return <expr>` (`print()` writes to `logs` and returns `null`).
- Inspect `r["isError"]` on tool responses; tool errors do not raise Python exceptions.
- `poll_execution` and `cancel_execution` are direct MCP tool calls only (blocked inside `execute`).

## 5. Verification Before Finishing

- After editing code, run the project's build/test command via `run_command` and report the actual result.
- Keep commits clean: do not stage `.env`, `mcp.json`, build outputs, or local secrets unless explicitly asked.
- Summarize what changed, which files were edited, and any follow-up actions clearly.
