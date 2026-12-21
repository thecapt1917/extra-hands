#!/usr/bin/env python3
"""Minimal Streamable HTTP MCP mock server for parity tests.

Endpoints:
  POST /mcp-json   -> application/json responses + Mcp-Session-Id tracking
  POST /mcp-sse    -> text/event-stream responses (comments, notifications, matching id)
  POST /mcp-auth   -> requires Authorization: Bearer secret-token-123
  DELETE /*        -> acknowledges session close
  POST /expire-next -> makes next non-initialize call return HTTP 404 once
"""
import json
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
EXPIRE_NEXT = {"flag": False}
VALID_SESSIONS = set()
INIT_COUNT = {"n": 0}
DELETE_COUNT = {"n": 0}

TOOLS = [
    {
        "name": "echo",
        "description": "Echo back message",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "add",
        "description": "Add two integers",
        "inputSchema": {
            "type": "object",
            "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
            "required": ["a", "b"],
        },
    },
    {
        "name": "slow",
        "description": "Sleep longer than timeout_ms",
        "inputSchema": {"type": "object", "properties": {"ms": {"type": "integer"}}},
    },
]


def handle_rpc(msg):
    req_id = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}

    if method == "initialize":
        with LOCK:
            INIT_COUNT["n"] += 1
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": "2025-11-25",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "mock-http-mcp", "version": "1.0.0"},
            },
        }
    if method == "notifications/initialized":
        return None
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}
    if method == "tools/call":
        name = params.get("name", "")
        args = params.get("arguments") or {}
        if name == "echo":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": str(args.get("text", ""))}]},
            }
        if name == "add":
            total = int(args.get("a", 0)) + int(args.get("b", 0))
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": str(total)}]},
            }
        if name == "slow":
            ms = int(args.get("ms", 3000))
            time.sleep(ms / 1000.0)
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": "slept"}]},
            }
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"isError": True, "content": [{"type": "text", "text": f"unknown tool: {name}"}]},
        }
    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send_json(self, code, obj, extra_headers=None):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _send_sse(self, code, resp_obj, extra_headers=None):
        req_id = resp_obj.get("id")
        sse = (
            ": keepalive\r\n"
            "retry: 500\r\n\r\n"
            "event: message\r\n"
            f'data: {{"jsonrpc":"2.0","method":"notifications/progress","params":{{"for":{json.dumps(req_id)}}}}}\r\n\r\n'
            "event: message\r\n"
            f"data: {json.dumps(resp_obj)}\r\n\r\n"
        ).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Content-Length", str(len(sse)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(sse)

    def do_DELETE(self):
        with LOCK:
            sid = self.headers.get("Mcp-Session-Id")
            if sid:
                VALID_SESSIONS.discard(sid)
                DELETE_COUNT["n"] += 1
        self.send_response(204)
        self.end_headers()

    def do_POST(self):
        if self.path == "/expire-next":
            with LOCK:
                EXPIRE_NEXT["flag"] = True
            self._send_json(200, {"ok": True})
            return
        if self.path == "/stats":
            with LOCK:
                self._send_json(200, {"init_count": INIT_COUNT["n"], "delete_count": DELETE_COUNT["n"]})
            return

        if self.path == "/mcp-auth":
            auth = self.headers.get("Authorization", "")
            if auth != "Bearer secret-token-123":
                self._send_json(401, {"error": "unauthorized"})
                return

        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length > 0 else b""
        msg = json.loads(raw.decode("utf-8"))
        method = msg.get("method", "")

        if method != "initialize" and method != "notifications/initialized":
            with LOCK:
                if EXPIRE_NEXT["flag"]:
                    EXPIRE_NEXT["flag"] = False
                    self._send_json(404, {"error": "session expired"})
                    return

        resp = handle_rpc(msg)
        extra = {}
        if method == "initialize":
            sid = f"sess-{uuid.uuid4().hex[:8]}"
            with LOCK:
                VALID_SESSIONS.add(sid)
            extra["Mcp-Session-Id"] = sid

        if resp is None:
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if self.path == "/mcp-sse":
            self._send_sse(200, resp, extra)
        else:
            self._send_json(200, resp, extra)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    actual = srv.server_address[1]
    print(f"READY {actual}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
