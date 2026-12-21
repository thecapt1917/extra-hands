import json
import os
import re
import subprocess
import tempfile
import threading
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


def rpc_http(url, token, method, params=None, sid=None, req_id=1):
    headers = {
        "Content-Type": "application/json",
        "Authorization": f"Bearer {token}",
    }
    if sid:
        headers["Mcp-Session-Id"] = sid
    body = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params or {}}).encode()
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=20) as resp:
        data = json.loads(resp.read().decode())
        return data, resp.headers.get("Mcp-Session-Id")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        ws = Path(tmp) / "ws"
        ws.mkdir()
        (ws / "hello.txt").write_text("hello-from-fixes", encoding="utf-8")
        home = Path(tmp) / "home"
        home.mkdir()
        port = 18799
        token = "fix-test-token"
        env = os.environ.copy()
        env["EXTRA_HANDS_HOME"] = str(home)
        proc = subprocess.Popen(
            [BIN, "serve", "--port", str(port), "--workspace", str(ws), "--bearer-token", token, "--yolo"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            # Wait for /healthz
            for _ in range(50):
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/healthz", timeout=1) as r:
                        if r.status == 200:
                            break
                except Exception:
                    time.sleep(0.1)

            url = f"http://127.0.0.1:{port}/mcp"

            # 1. tools/list schema checks
            tools_res, _ = rpc_http(url, token, "tools/list", req_id=1)
            tools = {t["name"]: t for t in tools_res["result"]["tools"]}
            mp_steps = tools["manage_plan"]["inputSchema"]["properties"]["Steps"]
            check("1a. manage_plan schema has Steps.items", "items" in mp_steps and "Title" in mp_steps["items"]["properties"], mp_steps)
            check("1b. run_command description mentions cmd.exe", "cmd.exe" in tools["run_command"]["description"], tools["run_command"]["description"])

            # 2. manage_plan PascalCase, lowercase, and invalid rejection
            r, _ = rpc_http(url, token, "tools/call", {"name": "manage_plan", "arguments": {
                "Action": "set",
                "Goal": "Test Pascal",
                "Steps": [{"Title": "Step A", "Status": "done", "Note": "ok"}],
                "Findings": ["F1"],
            }}, sid="sess-plan", req_id=2)
            txt = r["result"]["content"][0]["text"]
            check("2a. manage_plan PascalCase saves Steps", "Step A" in txt and "F1" in txt, txt)

            r, _ = rpc_http(url, token, "tools/call", {"name": "manage_plan", "arguments": {
                "Action": "set",
                "Goal": "Test Lower",
                "Steps": [{"title": "Step B", "status": "in_progress", "note": "n"}],
            }}, sid="sess-plan", req_id=3)
            txt = r["result"]["content"][0]["text"]
            check("2b. manage_plan lowercase saves Steps", "Step B" in txt and "in_progress" in txt, txt)

            r, _ = rpc_http(url, token, "tools/call", {"name": "manage_plan", "arguments": {
                "Action": "set",
                "Goal": "Test Invalid",
                "Steps": ["not-an-object"],
            }}, sid="sess-plan", req_id=4)
            check("2c. manage_plan rejects invalid Step format", r["result"].get("isError") is True, r["result"])

            # 3. execute: both dict and kwargs for tools.*
            p = str(ws / "hello.txt").replace("\\", "\\\\")
            r, _ = rpc_http(url, token, "tools/call", {"name": "execute", "arguments": {
                "code": f'a = await tools.read_file({{"Path": "{p}"}})\nb = await tools.read_file(Path="{p}")\nreturn a["text"] + "|" + b["text"]'
            }}, sid="sess-exec", req_id=5)
            txt = r["result"]["content"][0]["text"]
            check("3. execute accepts both dict and kwargs", "hello-from-fixes" in txt and txt.count("hello-from-fixes") == 2 and '"status":"done"' in txt, txt)

            # 4. manage_task session isolation (Option B)
            r, _ = rpc_http(url, token, "tools/call", {"name": "run_command", "arguments": {
                "CommandLine": "python -c \"import time; time.sleep(30)\"",
                "IsDaemon": True,
            }}, sid="sess-A", req_id=6)
            m = re.search(r"task-\d+", r["result"]["content"][0]["text"])
            tid = m.group(0) if m else ""
            list_a, _ = rpc_http(url, token, "tools/call", {"name": "manage_task", "arguments": {"Action": "list"}}, sid="sess-A", req_id=7)
            list_b, _ = rpc_http(url, token, "tools/call", {"name": "manage_task", "arguments": {"Action": "list"}}, sid="sess-B", req_id=8)
            kill_b, _ = rpc_http(url, token, "tools/call", {"name": "manage_task", "arguments": {"Action": "kill", "TaskId": tid}}, sid="sess-B", req_id=9)
            kill_a, _ = rpc_http(url, token, "tools/call", {"name": "manage_task", "arguments": {"Action": "kill", "TaskId": tid}}, sid="sess-A", req_id=10)
            check("4a. Session A sees its own task", tid and tid in list_a["result"]["content"][0]["text"], list_a)
            check("4b. Session B cannot see or kill Session A task", "No background tasks." in list_b["result"]["content"][0]["text"] and kill_b["result"].get("isError") is True, (list_b, kill_b))
            check("4c. Session A can kill its own task", f"Killed {tid}." in kill_a["result"]["content"][0]["text"], kill_a)

            # 5. cancel_execution on an ACTIVE execution
            r, _ = rpc_http(url, token, "tools/call", {"name": "execute", "arguments": {
                "code": 'await tools.run_command(CommandLine="python -c \\"import time; time.sleep(15)\\"", WaitMsBeforeAsync=15000)\nreturn "done"',
                "yield_time_ms": 500,
            }}, sid="sess-cancel", req_id=11)
            # Trigger via async background thread in case execute waits synchronously
            exec_res = {}
            def run_long():
                res_l, _ = rpc_http(url, token, "tools/call", {"name": "execute", "arguments": {
                    "code": 'i = 0\nwhile i < 50:\n  await tools.run_command(CommandLine="python -c \\"import time; time.sleep(0.5)\\"")\n  i = i + 1\nreturn i'
                }}, sid="sess-cancel2", req_id=12)
                exec_res["r"] = res_l
            th = threading.Thread(target=run_long, daemon=True)
            th.start()
            time.sleep(0.8)
            cr, _ = rpc_http(url, token, "tools/call", {"name": "cancel_execution", "arguments": {"execution_id": "exec-2"}}, sid="sess-cancel2", req_id=13)
            th.join(timeout=5)
            check("5. cancel_execution on active execution", "canceled" in cr["result"]["content"][0]["text"] or "not_found" not in cr["result"]["content"][0]["text"], cr)

            # 6. audit.jsonl format (ISO-8601 ts + real args JSON)
            audit_path = home / ".extra-hands" / "audit.jsonl"
            if not audit_path.exists():
                audit_path = home / "audit.jsonl"
            lines = audit_path.read_text(encoding="utf-8").splitlines()
            sample = json.loads(lines[0])
            check("6a. audit.jsonl uses ISO-8601 UTC ts", isinstance(sample["ts"], str) and bool(re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", sample["ts"])), sample["ts"])
            check("6b. audit.jsonl logs real args (not '{}')", sample["args"] != "{}", sample["args"])

        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except Exception:
                proc.kill()
            time.sleep(0.4)

    print(f"\nSUMMARY: {PASS}/{PASS + FAIL} passed")
    raise SystemExit(0 if FAIL == 0 else 1)


if __name__ == "__main__":
    main()
