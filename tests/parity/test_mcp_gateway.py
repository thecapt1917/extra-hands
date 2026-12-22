import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
EXE = os.path.join(ROOT, "bin", "extra-hands.exe")
MOCK = os.path.join(ROOT, "tests", "parity", "mock_mcp_server.py")


def rpc_stdio(proc, obj):
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    if not line:
        raise RuntimeError("EOF from extra-hands.exe")
    return json.loads(line)


def call_stdio(proc, req_id, name, args):
    resp = rpc_stdio(proc, {
        "jsonrpc": "2.0",
        "id": req_id,
        "method": "tools/call",
        "params": {"name": name, "arguments": args},
    })
    assert "result" in resp, resp
    res = resp["result"]
    return res["content"][0]["text"], bool(res.get("isError", False))


def http_req(port, method, path, body=None, headers=None):
    hdrs = dict(headers or {})
    data = body.encode("utf-8") if isinstance(body, str) else body
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, headers=hdrs, method=method)

    class NoRedir(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None

    opener = urllib.request.build_opener(NoRedir)
    try:
        with opener.open(req, timeout=10) as r:
            return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        return e.code, {k.lower(): v for k, v in e.headers.items()}, e.read().decode("utf-8")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        cfg_path = os.path.join(tmp, "mcp.json")
        with open(cfg_path, "w", encoding="utf-8") as f:
            json.dump({
                "servers": {
                    "mock": {
                        "transport": "stdio",
                        "command": sys.executable,
                        "args": [MOCK],
                        "enabled": True,
                        "timeout_ms": 1200,
                        "deny_tools": ["denied_tool"],
                    }
                }
            }, f)

        env = os.environ.copy()
        env["EXTRA_HANDS_HOME"] = os.path.join(tmp, "home")
        env["EXTRA_HANDS_MCP_CONFIG"] = cfg_path

        # --- Part A: stdio gateway tests ---
        proc = subprocess.Popen(
            [EXE, "stdio", "--workspace", tmp],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
            encoding="utf-8",
        )
        try:
            init = rpc_stdio(proc, {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "gw-test", "version": "1"}},
            })
            assert "result" in init, init

            listed = rpc_stdio(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            names = {t["name"] for t in listed["result"]["tools"]}
            assert "mock__echo" in names and "mock__add" in names, names
            assert "mock__denied_tool" not in names, names
            print("[PASS] 1. tools/list exposes namespaced tools & enforces deny_tools")

            txt, err = call_stdio(proc, 3, "mock__echo", {"text": "halo-gateway"})
            assert not err and txt == "halo-gateway", (txt, err)
            print("[PASS] 2. mock__echo forwards args & text result")

            txt, err = call_stdio(proc, 4, "mock__add", {"a": 19, "b": 23})
            assert not err and txt == "42", (txt, err)
            print("[PASS] 3. mock__add returns 42")

            txt, err = call_stdio(proc, 5, "mock__fail", {})
            assert err and "boom" in txt, (txt, err)
            print("[PASS] 4. mock__fail propagates isError=true")

            txt, err = call_stdio(proc, 6, "execute", {"code": 'r = await tools.mock__add({"a": 7, "b": 5})\nreturn r["text"]'})
            assert not err, txt
            d = json.loads(txt)
            assert d["status"] == "done" and d["result"] == "12", d
            print("[PASS] 5. Code Mode calls await tools.mock__add -> 12")

            txt, err = call_stdio(proc, 7, "mock__crash_once", {})
            assert err, (txt, err)
            txt2, err2 = call_stdio(proc, 8, "mock__echo", {"text": "after-crash"})
            assert not err2 and txt2 == "after-crash", (txt2, err2)
            print("[PASS] 6. Downstream crash handled & auto-respawned")

            t0 = time.monotonic()
            txt, err = call_stdio(proc, 9, "mock__slow", {})
            dt = time.monotonic() - t0
            assert err and "DownstreamTimeout" in txt and dt < 4.0, (txt, err, dt)
            txt2, err2 = call_stdio(proc, 10, "mock__echo", {"text": "after-timeout"})
            assert not err2 and txt2 == "after-timeout", (txt2, err2)
            print(f"[PASS] 7. Downstream timeout fired in {dt:.2f}s & recovered")
        finally:
            proc.kill()
            proc.wait(timeout=5)

        # --- Part B: missing mcp.json starts cleanly ---
        env_empty = env.copy()
        env_empty["EXTRA_HANDS_MCP_CONFIG"] = os.path.join(tmp, "missing.json")
        proc2 = subprocess.Popen(
            [EXE, "stdio", "--workspace", tmp],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env_empty,
            text=True,
            encoding="utf-8",
        )
        try:
            listed = rpc_stdio(proc2, {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})
            names = {t["name"] for t in listed["result"]["tools"]}
            assert "server_info" in names and not any(n.startswith("mock__") for n in names)
            print("[PASS] 8. Missing mcp.json starts cleanly with 0 external servers")
        finally:
            proc2.kill()
            proc2.wait(timeout=5)

        # --- Part C: HTTP /mcp + /web/ External MCP section ---
        port = 18779
        token = "gw-test-token"
        audit_path = os.path.join(tmp, "audit.jsonl")
        srv = subprocess.Popen(
            [EXE, "serve", "--port", str(port), "--listen-host", "127.0.0.1", "--workspace", tmp, "--audit-log", audit_path, "--bearer-token", token],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
            encoding="utf-8",
        )
        try:
            for _ in range(30):
                try:
                    st, _, _ = http_req(port, "GET", "/healthz")
                    if st == 200:
                        break
                except Exception:
                    time.sleep(0.15)
            owner_pw = subprocess.run([EXE, "password"], env=env, check=True, capture_output=True, text=True).stdout.strip()
            st, _, body = http_req(port, "POST", "/mcp", body=json.dumps({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"name": "mock__echo", "arguments": {"text": "http-gw"}},
            }), headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"})
            assert st == 200 and "http-gw" in body, (st, body)
            with open(audit_path, "r", encoding="utf-8") as af:
                assert "mock__echo" in af.read()

            st, hdrs, _ = http_req(port, "POST", "/web/login", body=urllib.parse.urlencode({"password": owner_pw}), headers={"Content-Type": "application/x-www-form-urlencoded"})
            cookie = hdrs["set-cookie"].split(";")[0]
            st, _, html = http_req(port, "GET", "/web/", headers={"Cookie": cookie})
            assert st == 200 and "External MCP" in html and "mock" in html, (st, html[:400])
            print("[PASS] 9. HTTP /mcp routes mock__echo, audits it, and /web/ shows External MCP")
        finally:
            srv.kill()
            srv.wait(timeout=5)

    print("ALL 9 MCP GATEWAY TESTS PASSED")


if __name__ == "__main__":
    main()
