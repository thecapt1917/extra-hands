# Tools & MCP Gateway

Extra Hands exposes **17 built-in tools** plus any downstream MCP servers configured in `mcp.json`.

## Built-in Tools

| Category | Tools |
| --- | --- |
| Context & Info | `server_info`, `workspace_context`, `list_skills` |
| Files | `read_file`, `write_file`, `edit_file` |
| Search & Outline | `list_dir`, `find_by_name`, `grep_search`, `code_outline` |
| Shell | `run_command`, `manage_task` |
| Session State | `session_memory`, `manage_plan` |
| Code Mode (embedded) | `execute`, `poll_execution`, `cancel_execution` |

## Embedded Code Mode

Code Mode runs inside the same `extra-hands` binary by spawning `extra-hands __extra-hands-code-worker` over NDJSON `stdin`/`stdout` (no separate Go worker or Python runtime required).

## External MCP Gateway (`mcp.json`)

Register additional `stdio` or HTTP MCP servers in `mcp.json`. Extra Hands prefixes their tool names as `<server>__<tool>`.

```json
{
  "servers": {
    "demo": {
      "transport": "stdio",
      "command": "python",
      "args": ["path/to/mock_mcp_server.py"],
      "enabled": true,
      "timeout_ms": 10000,
      "allow_tools": ["echo", "add"],
      "deny_tools": ["denied_tool"]
    }
  }
}
```

See [Configuration & CLI Reference](configuration.md) for where Extra Hands looks for `mcp.json`.
