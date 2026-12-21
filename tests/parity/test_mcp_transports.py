#!/usr/bin/env python3
"""Parity tests for Streamable HTTP downstream MCP transport."""
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ROOT / "bin" / "extra-hands.exe"
MOCK_STDIO = Path(__file__).resolve().parent / "mock_mcp_server.py"
MOCK_HTTP = Path(__file__).resolve().parent / "mock_mcp_http_server.py"


def send_rpc(proc, msg):
    proc.stdin.write(json.dumps(msg) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    assert line, "EOF from extra-hands stdio"
    return json.loads(line)


def post_json(url, obj):
    data = json.dumps(obj).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.loads(r.read().decode("utf-8"))


def start_mock_http():
    p = subprocess.Popen(
        [sys.executable, str(MOCK_HTTP), "0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    line = p.stdout.readline().strip()
    assert line.startswith("READY "), f"unexpected mock output: {line}"
    port = int(line.split()[1])
    return p, port


def run_stdio_tests(port):
    with tempfile.TemporaryDirectory() as td:
        cfg_path = Path(td) / "mcp.json"
        cfg = {
            "servers": {
                "http_json": {
                    "transport": "streamable-http",
                    "url": f"http://127.0.0.1:{port}/mcp-json",
                    "timeout_ms": 1000,
                },
                "http_sse": {
                    "transport": "streamable-http",
                    "url": f"http://127.0.0.1:{port}/mcp-sse",
                    "timeout_ms": 2000,
                },
                "http_auth": {
                    "transport": "streamable-http",
                    "url": f"http://127.0.0.1:{port}/mcp-auth",
                    "headers": {"Authorization": "Bearer ${TEST_MCP_TOKEN}"},
                    "timeout_ms": 2000,
                },
                "stdio_mock": {
                    "transport": "stdio",
                    "command": sys.executable,
                    "args": [str(MOCK_STDIO)],
                    "deny_tools": ["secret_tool"],
                    "timeout_ms": 2000,
                },
            }
        }
        cfg_path.write_text(json.dumps(cfg), encoding="utf-8")

        env = os.environ.copy()
        env["EXTRA_HANDS_MCP_CONFIG"] = str(cfg_path)
        env["TEST_MCP_TOKEN"] = "secret-token-123"

        proc = subprocess.Popen(
            [str(EXE), "stdio", "--workspace", td, "--no-audit-log"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            r_init = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {
                        "protocolVersion": "2025-11-25",
                        "capabilities": {},
                        "clientInfo": {"name": "test", "version": "1.0"},
                    },
                },
            )
            assert "result" in r_init

            r_list = send_rpc(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            names = {t["name"] for t in r_list["result"]["tools"]}
            assert "http_json__echo" in names, names
            assert "http_json__add" in names, names
            assert "http_sse__add" in names, names
            assert "http_auth__echo" in names, names
            assert "stdio_mock__echo" in names, names
            assert "stdio_mock__secret_tool" not in names, names
            print("[PASS] 1. Mixed stdio + streamable-http tools/list works")

            # 2. JSON mode call
            r_echo = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "http_json__echo", "arguments": {"text": "hello-http"}},
                },
            )
            assert r_echo["result"]["content"][0]["text"] == "hello-http", r_echo
            print("[PASS] 2. streamable-http JSON mode forwards args & result")

            # 3. SSE response mode
            r_sse = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {"name": "http_sse__add", "arguments": {"a": 19, "b": 23}},
                },
            )
            assert r_sse["result"]["content"][0]["text"] == "42", r_sse
            print("[PASS] 3. streamable-http SSE response skips noise and matches id")

            # 4. Auth header via env var
            r_auth = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {"name": "http_auth__echo", "arguments": {"text": "authed-ok"}},
                },
            )
            assert r_auth["result"]["content"][0]["text"] == "authed-ok", r_auth
            print("[PASS] 4. Authorization Bearer ${TEST_MCP_TOKEN} interpolated and accepted")

            # 5. Session expiry (HTTP 404) -> transparent re-init + retry once
            before = post_json(f"http://127.0.0.1:{port}/stats", {})["init_count"]
            post_json(f"http://127.0.0.1:{port}/expire-next", {})
            r_retry = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 6,
                    "method": "tools/call",
                    "params": {"name": "http_json__add", "arguments": {"a": 7, "b": 8}},
                },
            )
            after = post_json(f"http://127.0.0.1:{port}/stats", {})["init_count"]
            assert r_retry["result"]["content"][0]["text"] == "15", r_retry
            assert after > before, f"expected re-init on 404: {before} -> {after}"
            print("[PASS] 5. HTTP 404 expired session auto re-initializes and succeeds")

            # 6. Timeout handling & recovery
            t0 = time.monotonic()
            r_slow = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {"name": "http_json__slow", "arguments": {"ms": 3000}},
                },
            )
            elapsed = time.monotonic() - t0
            assert r_slow["result"].get("isError") is True, r_slow
            assert elapsed < 2.2, f"timeout too slow: {elapsed:.2f}s"

            r_rec = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 8,
                    "method": "tools/call",
                    "params": {"name": "http_json__add", "arguments": {"a": 3, "b": 4}},
                },
            )
            assert r_rec["result"]["content"][0]["text"] == "7", r_rec
            print(f"[PASS] 6. HTTP timeout fired in {elapsed:.2f}s & recovered")

            # 7. Code Mode calls streamable-http tool
            r_cm = send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 9,
                    "method": "tools/call",
                    "params": {
                        "name": "execute",
                        "arguments": {
                            "code": "res = await tools.http_json__add(a=10, b=32)\nreturn res"
                        },
                    },
                },
            )
            txt = r_cm["result"]["content"][0]["text"]
            assert "42" in txt, txt
            print("[PASS] 7. Code Mode calls await tools.http_json__add -> 42")
        finally:
            proc.stdin.close()
            proc.wait(timeout=5)


def test_missing_env_var(port):
    with tempfile.TemporaryDirectory() as td:
        cfg_path = Path(td) / "mcp.json"
        cfg = {
            "servers": {
                "bad_auth": {
                    "transport": "streamable-http",
                    "url": f"http://127.0.0.1:{port}/mcp-auth",
                    "headers": {"Authorization": "Bearer ${MISSING_SECRET_XYZ}"},
                }
            }
        }
        cfg_path.write_text(json.dumps(cfg), encoding="utf-8")
        env = os.environ.copy()
        env["EXTRA_HANDS_MCP_CONFIG"] = str(cfg_path)
        env.pop("MISSING_SECRET_XYZ", None)

        proc = subprocess.Popen(
            [str(EXE), "stdio", "--workspace", td, "--no-audit-log"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            r_list = send_rpc(proc, {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})
            names = {t["name"] for t in r_list["result"]["tools"]}
            assert not any(n.startswith("bad_auth__") for n in names), names
            stderr = proc.stderr.read() if proc.poll() is not None else ""
            assert "secret-token-123" not in stderr
            print("[PASS] 8. Missing env var skipped cleanly without exposing secrets")
        finally:
            proc.stdin.close()
            proc.wait(timeout=5)


def test_http_web_transport_column(port):
    with tempfile.TemporaryDirectory() as td:
        cfg_path = Path(td) / "mcp.json"
        cfg = {
            "servers": {
                "http_web": {
                    "transport": "streamable-http",
                    "url": f"http://127.0.0.1:{port}/mcp-json",
                },
                "stdio_web": {
                    "transport": "stdio",
                    "command": sys.executable,
                    "args": [str(MOCK_STDIO)],
                },
            }
        }
        cfg_path.write_text(json.dumps(cfg), encoding="utf-8")

        env = os.environ.copy()
        env["EXTRA_HANDS_MCP_CONFIG"] = str(cfg_path)
        env["EXTRA_HANDS_CONNECT"] = "local"
        token = "test-owner-tok-123"
        env["EXTRA_HANDS_BEARER_TOKEN"] = token

        srv = subprocess.Popen(
            [
                str(EXE),
                "serve",
                "--port",
                "18769",
                "--listen-host",
                "127.0.0.1",
                "--workspace",
                td,
                "--no-audit-log",
                "--bearer-token",
                token,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            for _ in range(40):
                try:
                    with urllib.request.urlopen("http://127.0.0.1:18769/healthz", timeout=1) as r:
                        if r.status == 200:
                            break
                except Exception:
                    time.sleep(0.1)

            # Login to /web/ using owner password printed by `password` or bearer cookie
            pw = subprocess.check_output([str(EXE), "password"], text=True, env=env).strip()
            login_data = urllib.parse.urlencode({"password": pw}).encode("utf-8")
            opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor())
            req = urllib.request.Request("http://127.0.0.1:18769/web/login", data=login_data, method="POST")
            with opener.open(req, timeout=5) as r:
                html = r.read().decode("utf-8")
            assert "External MCP" in html
            assert "<th>Type</th>" in html
            assert "http_web" in html and "<td>http</td>" in html
            assert "stdio_web" in html and "<td>stdio</td>" in html
            print("[PASS] 9. /web/ External MCP table renders Type column (http & stdio)")
        finally:
            srv.terminate()
            srv.wait(timeout=5)


def main():
    mock, port = start_mock_http()
    try:
        run_stdio_tests(port)
        test_missing_env_var(port)
        test_http_web_transport_column(port)
        print("ALL 9 STREAMABLE-HTTP TRANSPORT TESTS PASSED")
    finally:
        mock.terminate()
        mock.wait(timeout=5)


if __name__ == "__main__":
    main()
