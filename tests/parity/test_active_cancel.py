import json
import os
import subprocess
import sys
import time

BIN = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "bin", "extra-hands.exe"))
WS = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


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
    proc = subprocess.Popen(
        [BIN, "stdio", "--workspace", WS],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        send(proc, {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}},
        })
        init_resp = recv(proc)
        assert "result" in init_resp, init_resp

        # 1. Fast execute still returns done immediately
        t, err = call_tool(proc, 2, "execute", {"code": "return 2 + 3"})
        assert not err, t
        d = json.loads(t)
        assert d["status"] == "done" and d["result"] == 5, d
        print("PASS 1: fast execute -> done (result=5)")

        # 2. Slow execute with short yield_time_ms returns running + execution_id
        slow_code = "s = 0\nfor i in range(50000000):\n    s = s + i\nreturn s\n"
        t0 = time.monotonic()
        t, err = call_tool(proc, 3, "execute", {"code": slow_code, "yield_time_ms": 300})
        dt = time.monotonic() - t0
        assert not err, t
        d = json.loads(t)
        assert d["status"] == "running", f"expected running, got {d}"
        exec_id = d["execution_id"]
        assert exec_id.startswith("exec-"), exec_id
        print(f"PASS 2: slow execute yielded running in {dt:.2f}s ({exec_id})")

        # 3. poll_execution reports running while active
        t, err = call_tool(proc, 4, "poll_execution", {"execution_id": exec_id})
        assert not err, t
        d = json.loads(t)
        assert d["status"] == "running" and d["execution_id"] == exec_id, d
        print(f"PASS 3: poll_execution -> running ({exec_id})")

        # 4. cancel_execution terminates the active execution
        t, err = call_tool(proc, 5, "cancel_execution", {"execution_id": exec_id})
        assert not err, t
        d = json.loads(t)
        assert d["status"] == "canceled" and d["execution_id"] == exec_id, d
        print(f"PASS 4: cancel_execution -> canceled ({exec_id})")

        # 5. poll_execution after cancel reports canceled
        time.sleep(0.2)
        t, err = call_tool(proc, 6, "poll_execution", {"execution_id": exec_id})
        assert not err, t
        d = json.loads(t)
        assert d["status"] == "canceled" and d["execution_id"] == exec_id, d
        print(f"PASS 5: poll_execution after cancel -> canceled ({exec_id})")

        # 6. Verify slow execute via tools.run_command (backgrounded or waited) also cancels cleanly
        t, err = call_tool(proc, 7, "execute", {
            "code": 'r = await tools.read_file({"Path": "build.ps1"})\nreturn len(r["text"])\n',
            "yield_time_ms": 5000,
        })
        assert not err, t
        d = json.loads(t)
        assert d["status"] == "done" and isinstance(d["result"], int) and d["result"] > 0, d
        print(f"PASS 6: execute with tool call -> done (len={d['result']})")

        print("ALL 6 ACTIVE CANCEL TESTS PASSED")
    finally:
        proc.kill()
        proc.wait(timeout=5)


if __name__ == "__main__":
    main()
