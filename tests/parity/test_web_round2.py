import json
import os
import re
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path

BIN = str(Path("bin/extra-hands.exe").resolve())
PASS = 0
FAIL = 0


def check(name, ok, detail=""):
    global PASS, FAIL
    if ok:
        PASS += 1
        print(f"[PASS] {name}")
    else:
        FAIL += 1
        print(f"[FAIL] {name}: {detail}")


def rpc_http(url, token, method, params=None, sid="s1", req_id=1):
    headers = {"Content-Type": "application/json", "Authorization": f"Bearer {token}", "Mcp-Session-Id": sid}
    body = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params or {}}).encode()
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode())


def main():
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        ws = Path(tmp) / "ws"
        ws.mkdir()
        (ws / "keep.txt").write_text("do-not-delete", encoding="utf-8")
        home = Path(tmp) / "home"
        home.mkdir()
        port = 18811
        token = "verify-token"
        env = os.environ.copy()
        env["EXTRA_HANDS_HOME"] = str(home)
        proc = subprocess.Popen(
            [BIN, "serve", "--port", str(port), "--workspace", str(ws), "--bearer-token", token, "--no-sandbox"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            for _ in range(50):
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/healthz", timeout=1) as r:
                        if r.status == 200:
                            break
                except Exception:
                    time.sleep(0.1)
            url = f"http://127.0.0.1:{port}/mcp"

            # 1. Destructive guard on Windows relative del / rmdir /s /q (no --yolo, --no-sandbox)
            r1 = rpc_http(url, token, "tools/call", {"name": "run_command", "arguments": {"CommandLine": "del keep.txt"}}, req_id=1)
            check("1a. del blocked without Confirm", r1["result"].get("isError") is True and (ws / "keep.txt").exists(), r1)

            r2 = rpc_http(url, token, "tools/call", {"name": "run_command", "arguments": {"CommandLine": "rmdir /s /q sub_dir"}}, req_id=2)
            check("1b. rmdir /s /q blocked without Confirm", r2["result"].get("isError") is True, r2)

            r3 = rpc_http(url, token, "tools/call", {"name": "run_command", "arguments": {"CommandLine": "del keep.txt", "Confirm": True}}, req_id=3)
            check("1c. del allowed with Confirm=True", r3["result"].get("isError") is False and not (ws / "keep.txt").exists(), r3)

            # 2. Daemon send_input captures output AND flips status running -> done
            d1 = rpc_http(url, token, "tools/call", {"name": "run_command", "arguments": {
                "CommandLine": "python -u -c \"import sys; print('READY', flush=True); x = sys.stdin.readline().strip(); print('ECHO:' + x, flush=True)\"",
                "IsDaemon": True,
            }}, req_id=4)
            m = re.search(r"task-\d+", d1["result"]["content"][0]["text"])
            tid = m.group(0) if m else ""
            time.sleep(0.4)
            _ = rpc_http(url, token, "tools/call", {"name": "manage_task", "arguments": {"Action": "send_input", "TaskId": tid, "Input": "ping-ok\n"}}, req_id=5)
            time.sleep(0.5)
            st = rpc_http(url, token, "tools/call", {"name": "manage_task", "arguments": {"Action": "status", "TaskId": tid}}, req_id=6)
            st_txt = st["result"]["content"][0]["text"]
            check("2. daemon send_input shows output & transitions to done", "status=done" in st_txt and "ECHO:ping-ok" in st_txt, st_txt)

            # 3. Code Mode splitlines()
            ex = rpc_http(url, token, "tools/call", {"name": "execute", "arguments": {
                "code": 'return "a\\r\\nb\\nc\\n".splitlines()'
            }}, req_id=7)
            ex_txt = ex["result"]["content"][0]["text"]
            check("3a. str.splitlines() works in execute", '["a","b","c"]' in ex_txt and '"status":"done"' in ex_txt, ex_txt)

            ex2 = rpc_http(url, token, "tools/call", {"name": "execute", "arguments": {
                "code": 'return "a\\nb\\n".splitlines(keepends=True)'
            }}, req_id=8)
            ex2_txt = ex2["result"]["content"][0]["text"]
            check("3b. str.splitlines(keepends=True) works", '["a\\n","b\\n"]' in ex2_txt and '"status":"done"' in ex2_txt, ex2_txt)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except Exception:
                proc.kill()

    print(f"\nSUMMARY: {PASS}/{PASS + FAIL} passed")
    raise SystemExit(0 if FAIL == 0 else 1)


if __name__ == "__main__":
    main()
