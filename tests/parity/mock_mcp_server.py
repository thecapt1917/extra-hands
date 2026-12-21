import json
import sys
import time

# Banner noise on stderr to verify downstream stderr never deadlocks.
sys.stderr.write("mock_mcp_server starting up...\n")
sys.stderr.flush()

TOOLS = [
    {
        "name": "echo",
        "description": "Echo back input text.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "add",
        "description": "Add two integers.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "a": {"type": "integer"},
                "b": {"type": "integer"},
            },
            "required": ["a", "b"],
        },
    },
    {
        "name": "denied_tool",
        "description": "Must be filtered out by deny_tools.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "fail",
        "description": "Return an MCP error result.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "crash_once",
        "description": "Exit abruptly to test auto-respawn.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "slow",
        "description": "Sleep longer than timeout_ms.",
        "inputSchema": {"type": "object", "properties": {}},
    },
]


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method", "")

    if method.startswith("notifications/"):
        continue
    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": "2025-11-25",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "mock-mcp", "version": "1.0.0"},
            },
        })
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
    elif method == "tools/call":
        params = msg.get("params", {})
        name = params.get("name", "")
        args = params.get("arguments", {}) or {}
        if name == "echo":
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {"content": [{"type": "text", "text": str(args.get("text", ""))}]},
            })
        elif name == "add":
            total = int(args.get("a", 0)) + int(args.get("b", 0))
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {"content": [{"type": "text", "text": str(total)}]},
            })
        elif name == "fail":
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "content": [{"type": "text", "text": "boom"}],
                    "isError": True,
                },
            })
        elif name == "crash_once":
            sys.exit(1)
        elif name == "slow":
            time.sleep(5.0)
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {"content": [{"type": "text", "text": "too-late"}]},
            })
        else:
            send({
                "jsonrpc": "2.0",
                "id": mid,
                "error": {"code": -32601, "message": f"Unknown mock tool: {name}"},
            })
