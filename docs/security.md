# Security Model

Extra Hands keeps local workspace access tight by default while staying practical for day-to-day development.

## Path Boundaries & Symlinks

- **Default:** all file tools stay inside `workspace`.
- **Symlinks / junctions for read:** read-only tools (`read_file`, `list_dir`, `find_by_name`, `grep_search`, `code_outline`, and `list_skills` / `workspace_context`) allow symlinks/junctions placed **inside** `workspace` without needing `--outside-read`.
- **Symlinks / junctions for write:** `write_file` and `edit_file` remain strict and require the resolved real path (`canonical`) to sit inside `workspace` (unless `--yolo` is enabled).
- **`--outside-read` / `EXTRA_HANDS_ALLOW_OUTSIDE_READ=1`:** lets read-only tools read paths outside `workspace`.
- **Sensitive paths:** checked against the resolved real path **even** when reading through a symlink or with `--outside-read` enabled. Blocked roots under `$HOME`:
  - `.extra-hands`, `.gemini-hands`, `.ssh`, `.gnupg`, `.aws`, `.kube`, `.docker`, `.gemini`, `.config/gh`, `.config/gcloud`.

## Authentication & Local-Only Dashboard

- `/mcp` always requires a valid OAuth 2.1 access token or static `--bearer-token`.
- The HTTP server binds to `127.0.0.1` by default.
- `/web/` and `/web/*` are restricted to local loopback connections (`127.x.x.x`, `::1`, or IPv4-mapped loopback) with a loopback `Host` header and no proxy headers (`Forwarded`, `CF-Connecting-IP`, `X-Forwarded-For`, `X-Forwarded-Host`, `X-Real-IP`, `True-Client-IP`). Tunnel requests receive `403` with an **Open Local Dashboard** button.
- `/authorize` stays reachable via tunnel so OAuth 2.1 sign-in from web AI clients works normally.

## Destructive-Command Guard & Approvals

When `--yolo` is off and `sandbox == "none"`, `src/core/guard.zig` catches risky shell patterns before execution:
- Windows: `del`, `erase`, `rd`/`rmdir` with `/s` (any flag order), `Remove-Item`, `format`, `diskpart`
- Cross-platform / Unix: `rm -rf`, `rm -fr`, `chmod -R`/`chown -R` on `/` or `~`, `find ... -delete`, `mkfs`, `dd if=`, `shutdown`, `reboot`, `git reset --hard`, `git clean -f`, `git push --force`, `git push -f`
- Any command referencing a sensitive credential directory

In `serve` mode, matching commands pause (long-poll up to 45 s) for owner action in `/web/`:
- **Approve once** — executes the command and prefixes output with:
  ```text
  [Approved by owner via local dashboard (request <id>)]
  ```
- **Allow for session (workspace)** — approves and stores `(session, reason)` in memory until server restart or manual **Revoke**. Subsequent matching commands **that stay inside `workspace`** auto-approve with:
  ```text
  [Auto-approved by session rule (workspace only): <reason>]
  ```
  Commands containing `..`, `~`, `%`, `!`, `$home`, `$env:`, `cd`/`pushd`, UNC `\\`, paths outside `workspace`, or length > 1024 bytes still require manual approval.
- **Deny** — cancels execution and returns an error to the client.

## File Claims

`write_file` and `edit_file` claim the target file path for the active session so concurrent AI clients do not overwrite each other's files. Claims expire automatically after 2 hours (capped at 512 active claims).

## Known Limits

- Pattern-based shell guards cannot stop arbitrary interpreters (for example, `python -c "import os; os.remove(...)"` or Node scripts). Full filesystem isolation requires an OS sandbox.
- `--yolo` disables destructive-command guards, remote approvals, and workspace read/write boundaries. Extra Hands prints a warning on `stderr` and displays a red banner in `/web/`.
