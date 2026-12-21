import json
import os
import subprocess
import tempfile
import time

BIN = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "bin", "extra-hands.exe"))


def send(proc, obj):
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()


def recv(proc):
    line = proc.stdout.readline()
    if not line:
        raise RuntimeError("EOF from extra-hands.exe")
    return json.loads(line)


def call_tool(proc, req_id, name, args):
    send(proc, {
        "jsonrpc": "2.0",
        "id": req_id,
        "method": "tools/call",
        "params": {"name": name, "arguments": args},
    })
    resp = recv(proc)
    assert "result" in resp, f"Expected result for {name}, got {resp}"
    text = resp["result"]["content"][0]["text"]
    is_err = resp["result"].get("isError", False)
    return text, is_err


def main():
    with tempfile.TemporaryDirectory() as ws:
        # Prepare fixtures inside isolated temp workspace
        big_file = os.path.join(ws, "big.txt")
        with open(big_file, "w", encoding="utf-8") as f:
            for i in range(1, 1001):
                f.write(f"line-{i:04d} halo dunia 🚀 café\n")

        py_file = os.path.join(ws, "sample.py")
        with open(py_file, "w", encoding="utf-8") as f:
            f.write(
                "class Greeter:\n"
                "    def hello(self):\n"
                "        return 'hi'\n"
                "    def _secret(self):\n"
                "        return 'shh'\n"
                "def top():\n"
                "    return 1\n"
            )

        proc = subprocess.Popen(
            [BIN, "stdio", "--workspace", ws],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
        )
        try:
            send(proc, {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "edge", "version": "1"}},
            })
            assert "result" in recv(proc)

            # 1. Verify updated tool descriptions
            send(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            tools = {t["name"]: t["description"] for t in recv(proc)["result"]["tools"]}
            assert "IncludePrivate" in tools["code_outline"] and "MaxDepth" in tools["code_outline"]
            assert "has_tool_error" in tools["execute"] and "blocked" in tools["execute"].lower()
            assert "Direct MCP tool call only" in tools["poll_execution"]
            assert "Direct MCP tool call only" in tools["cancel_execution"]
            print("[PASS] 1. Updated tool descriptions verified")

            # 2. File ops: large file truncation + UTF-8 + line slice + missing file
            t, err = call_tool(proc, 3, "read_file", {"Path": big_file})
            assert not err and "line-0001" in t and "café" in t and "line-1000" not in t
            t, err = call_tool(proc, 4, "read_file", {"Path": big_file, "StartLine": 995, "EndLine": 1000})
            assert not err and "line-0995" in t and "line-1000" in t
            t, err = call_tool(proc, 5, "read_file", {"Path": os.path.join(ws, "nope.txt")})
            assert err
            print("[PASS] 2. File ops (large, UTF-8, slice, missing)")

            # 3. Search: regex, case-insensitive, special literal chars, invalid regex
            t, err = call_tool(proc, 6, "grep_search", {"Path": ws, "Query": r"line-000[12]", "IsRegex": True})
            assert not err and "line-0001" in t and "line-0002" in t
            t, err = call_tool(proc, 7, "grep_search", {"Path": ws, "Query": "HALO DUNIA", "CaseInsensitive": True})
            assert not err and "line-0001" in t
            t, err = call_tool(proc, 8, "grep_search", {"Path": ws, "Query": r"[invalid", "IsRegex": True})
            assert err
            print("[PASS] 3. Search (regex, CI, invalid regex)")

            # 4. code_outline IncludePrivate default + explicit + exact line count (no trailing newline +1)
            t, err = call_tool(proc, 9, "code_outline", {"Path": py_file})
            assert not err and "(7 lines)" in t and "class Greeter" in t and "def hello" not in t, t
            t, err = call_tool(proc, 91, "code_outline", {"Path": py_file, "IncludePrivate": False})
            assert not err and "(7 lines)" in t and "class Greeter" in t and "def hello" not in t, t
            t, err = call_tool(proc, 10, "code_outline", {"Path": py_file, "IncludePrivate": True})
            assert not err and "(7 lines)" in t and "def hello" in t and "def _secret" in t, t
            t, err = call_tool(proc, 92, "code_outline", {"Path": ws})
            assert not err and "def hello" not in t, t
            print("[PASS] 4. code_outline line count & IncludePrivate consistency")

            # 4b. Contextual errors: DirectoryNotFound + OutsideWorkspace + TargetNotUnique
            missing_dir = os.path.join(ws, "no_such_dir")
            t, err = call_tool(proc, 93, "list_dir", {"Path": missing_dir})
            assert err and "DirectoryNotFound" in t and "no_such_dir" in t, t
            dup_file = os.path.join(ws, "dup.txt")
            with open(dup_file, "w", encoding="utf-8") as f:
                f.write("alpha\nbeta\nalpha\n")
            t, err = call_tool(proc, 94, "edit_file", {"Path": dup_file, "Target": "alpha", "Replacement": "ALPHA"})
            assert err and "TargetNotUnique" in t and "2 matches" in t and "L1" in t and "L3" in t, t
            # 4c. session_memory get distinguishes missing key vs stored null
            t, err = call_tool(proc, 95, "session_memory", {"Action": "get", "Key": "missing_k"})
            assert not err and "not found" in t, t
            call_tool(proc, 96, "session_memory", {"Action": "set", "Key": "null_k", "Value": "null"})
            t, err = call_tool(proc, 97, "session_memory", {"Action": "get", "Key": "null_k"})
            assert not err and t == "null", t
            print("[PASS] 4b/c. DirectoryNotFound, TargetNotUnique detail, session_memory missing vs null")

            # 5. Code Mode: has_tool_error/tool_errors on failing tool call
            t, err = call_tool(proc, 11, "execute", {
                "code": 'r = await tools.read_file({"Path": "does_not_exist.txt"})\nreturn r["isError"]\n'
            })
            assert not err, t
            d = json.loads(t)
            assert d["status"] == "done" and d["result"] is True
            assert d.get("has_tool_error") is True and d.get("tool_errors") == 1, d
            print("[PASS] 5. execute exposes has_tool_error=true & tool_errors=1")

            # 6. Code Mode: recursive poll_execution blocked & counted as tool_error
            t, err = call_tool(proc, 12, "execute", {
                "code": 'r = await tools.poll_execution({"execution_id": "exec-1"})\nreturn r["isError"]\n'
            })
            assert not err, t
            d = json.loads(t)
            assert d.get("has_tool_error") is True or d["status"] == "error", d
            print("[PASS] 6. execute blocks recursive poll_execution")

            # 7. Code Mode: blocked import time + runtime exception -> status error
            t, err = call_tool(proc, 13, "execute", {"code": "import time\nreturn 1\n"})
            assert not err, t
            d = json.loads(t)
            assert d["status"] == "error", d
            t, err = call_tool(proc, 14, "execute", {"code": "return 1 / 0\n"})
            assert not err, t
            d = json.loads(t)
            assert d["status"] == "error", d
            print("[PASS] 7. execute import time & ZeroDivisionError -> status error")

            # 8. Code Mode: parallel gather() with un-awaited coroutines
            t, err = call_tool(proc, 15, "execute", {
                "code": (
                    f'a, b = await gather([tools.read_file({{"Path": "{big_file.replace(os.sep, "/")}", "StartLine": 1, "EndLine": 1}}), '
                    f'tools.read_file({{"Path": "{big_file.replace(os.sep, "/")}", "StartLine": 10, "EndLine": 10}})])\n'
                    'return [a["isError"], b["isError"]]\n'
                )
            })
            assert not err, t
            d = json.loads(t)
            assert d["status"] == "done" and d["result"] == [False, False] and "has_tool_error" not in d, d
            print("[PASS] 8. execute parallel gather() clean")

            # 9. Repeated cancel_execution on active execution is idempotent
            slow = "s = 0\nfor i in range(50000000):\n    s = s + i\nreturn s\n"
            t, err = call_tool(proc, 16, "execute", {"code": slow, "yield_time_ms": 200})
            d = json.loads(t)
            assert d["status"] == "running", d
            eid = d["execution_id"]
            t1, _ = call_tool(proc, 17, "cancel_execution", {"execution_id": eid})
            t2, _ = call_tool(proc, 18, "cancel_execution", {"execution_id": eid})
            assert json.loads(t1)["status"] == "canceled"
            assert json.loads(t2)["status"] == "canceled"
            print("[PASS] 9. Repeated cancel_execution is idempotent")

            # 10. Workspace boundary / path traversal blocked
            t, err = call_tool(proc, 19, "read_file", {"Path": r"C:\Windows\win.ini"})
            assert err
            t, err = call_tool(proc, 20, "read_file", {"Path": os.path.join(ws, "..", "..", "Windows", "win.ini")})
            assert err
            print("[PASS] 10. Path traversal & outside-root blocked")

            # 11. Background task repeated send_input & clean exit + stderr capture in status
            t, err = call_tool(proc, 21, "run_command", {
                "CommandLine": 'python -u -c "import sys; a=sys.stdin.readline().strip(); b=sys.stdin.readline().strip(); print(\'GOT:\',a,b); print(\'ERR_LINE\', file=sys.stderr)"',
                "IsDaemon": True,
                "WaitMsBeforeAsync": 500,
                "toolSummary": "stdin double test",
            })
            assert not err, t
            task_id = None
            for line in t.splitlines():
                if "task-" in line:
                    for tok in line.replace(":", " ").replace(".", " ").split():
                        if tok.startswith("task-"):
                            task_id = tok
                            break
            assert task_id, t
            call_tool(proc, 22, "manage_task", {"Action": "send_input", "TaskId": task_id, "Input": "one\n"})
            call_tool(proc, 23, "manage_task", {"Action": "send_input", "TaskId": task_id, "Input": "two\n"})
            time.sleep(0.6)
            t, err = call_tool(proc, 24, "manage_task", {"Action": "status", "TaskId": task_id})
            assert not err and "GOT: one two" in t and "[stderr]" in t and "ERR_LINE" in t and "done" in t, t
            print("[PASS] 11. Daemon repeated send_input, stderr in status & done transition")

            print("SUMMARY: ALL EXTREME EDGE TESTS PASSED")
        finally:
            proc.kill()
            proc.wait(timeout=5)


if __name__ == "__main__":
    main()
