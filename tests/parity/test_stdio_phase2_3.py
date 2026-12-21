#!/usr/bin/env python3
"""Phase 2 & 3 end-to-end MCP stdio parity test for bin/extra-hands(.exe)."""
import json
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ROOT / "bin" / ("extra-hands.exe" if os.name == "nt" else "extra-hands")


def rpc(proc, req_id, method, params=None):
    msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
    if params is not None:
        msg["params"] = params
    proc.stdin.write(json.dumps(msg) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    assert line, f"EOF waiting for response to {method}"
    return json.loads(line)


def call_tool(proc, req_id, name, arguments=None):
    return rpc(proc, req_id, "tools/call", {"name": name, "arguments": arguments or {}})


def main():
    assert EXE.exists(), f"Missing binary: {EXE}"
    with tempfile.TemporaryDirectory() as tmp:
        ws = Path(tmp).resolve()
        (ws / "sample.zig").write_text(
            "pub fn alpha() void {}\nfn beta_priv() void {}\npub const Answer = 42;\n",
            encoding="utf-8",
        )
        (ws / "README.md").write_text(
            "# Title\n```sh\n# not a heading\n```\n## Section Two\n",
            encoding="utf-8",
        )
        (ws / "note.txt").write_text("hello world\nFOO_123\nbar_456\n", encoding="utf-8")

        proc = subprocess.Popen(
            [str(EXE), "stdio", "--workspace", str(ws), "--no-audit-log"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )
        try:
            # 1. Initialize & verify all 17 tools
            r = rpc(proc, 1, "initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
            assert r["result"]["serverInfo"]["name"] == "extra-hands"
            tl = rpc(proc, 2, "tools/list")
            names = {t["name"] for t in tl["result"]["tools"]}
            assert len(names) == 17, f"expected 17 tools, got {len(names)}: {sorted(names)}"
            info = json.loads(call_tool(proc, 3, "server_info")["result"]["content"][0]["text"])
            assert info["codemode"] is True, info
            print("[PASS] 17 tools listed + codemode=true")

            # 2. grep_search (literal, case-insensitive, regex, invalid regex)
            g1 = call_tool(proc, 4, "grep_search", {"Path": str(ws), "Query": "foo_123", "CaseInsensitive": True})
            assert "FOO_123" in g1["result"]["content"][0]["text"], g1
            g2 = call_tool(proc, 5, "grep_search", {"Path": str(ws), "Query": "(FOO|BAR)_\\d+", "CaseInsensitive": True, "IsRegex": True})
            gt2 = g2["result"]["content"][0]["text"]
            assert "FOO_123" in gt2 and "bar_456" in gt2, gt2
            g_bad = call_tool(proc, 6, "grep_search", {"Path": str(ws), "Query": "[unclosed", "IsRegex": True})
            assert g_bad["result"]["isError"] and "InvalidPattern" in g_bad["result"]["content"][0]["text"], g_bad
            print("[PASS] grep_search literal, CI, regex, invalid pattern")

            # 3. code_outline (single file default public-only + IncludePrivate: true, directory public-only, markdown fence skip)
            o1 = call_tool(proc, 7, "code_outline", {"Path": str(ws / "sample.zig")})["result"]["content"][0]["text"]
            assert "alpha" in o1 and "beta_priv" not in o1, o1
            o1_priv = call_tool(proc, 70, "code_outline", {"Path": str(ws / "sample.zig"), "IncludePrivate": True})["result"]["content"][0]["text"]
            assert "alpha" in o1_priv and "beta_priv" in o1_priv, o1_priv
            o2 = call_tool(proc, 8, "code_outline", {"Path": str(ws)})["result"]["content"][0]["text"]
            assert "alpha" in o2 and "beta_priv" not in o2, o2
            assert "## Section Two" in o2 and "not a heading" not in o2, o2
            print("[PASS] code_outline single-file, directory, markdown fence skip")

            # 4. run_command foreground + destructive guard
            rc = call_tool(proc, 9, "run_command", {"CommandLine": "echo zig-ok"})
            assert not rc["result"]["isError"] and "zig-ok" in rc["result"]["content"][0]["text"], rc
            rd = call_tool(proc, 10, "run_command", {"CommandLine": "git reset --hard"})
            assert rd["result"]["isError"] and "DestructiveCommandRequiresConfirmation" in rd["result"]["content"][0]["text"], rd
            print("[PASS] run_command foreground + destructive guard")

            # 5. manage_task (list + daemon kill)
            mt0 = call_tool(proc, 11, "manage_task", {"Action": "list"})["result"]["content"][0]["text"]
            assert "No background tasks" in mt0, mt0
            daemon_cmd = "ping -n 30 127.0.0.1 >nul" if os.name == "nt" else "sleep 30"
            rd_bg = call_tool(proc, 12, "run_command", {"CommandLine": daemon_cmd, "IsDaemon": True})
            import re
            bg_text = rd_bg["result"]["content"][0]["text"]
            m_task = re.search(r"task-\d+", bg_text)
            assert not rd_bg["result"]["isError"] and m_task, rd_bg
            tid = m_task.group(0)
            rk = call_tool(proc, 13, "manage_task", {"Action": "kill", "TaskId": tid})
            assert not rk["result"]["isError"] and f"Killed {tid}" in rk["result"]["content"][0]["text"], rk
            print("[PASS] manage_task list + daemon kill")

            # 6. session_memory
            call_tool(proc, 14, "session_memory", {"Action": "set", "Key": "cfg", "Value": "{\"a\":10}"})
            mg = call_tool(proc, 15, "session_memory", {"Action": "get", "Key": "cfg"})["result"]["content"][0]["text"]
            assert mg == '{"a":10}', mg
            ml = json.loads(call_tool(proc, 16, "session_memory", {"Action": "list"})["result"]["content"][0]["text"])
            assert ml["count"] == 1, ml
            call_tool(proc, 17, "session_memory", {"Action": "delete", "Key": "cfg"})
            assert "not found" in call_tool(proc, 18, "session_memory", {"Action": "get", "Key": "cfg"})["result"]["content"][0]["text"]
            print("[PASS] session_memory CRUD")

            # 7. manage_plan
            ps = call_tool(proc, 19, "manage_plan", {
                "Action": "set",
                "Goal": "Ship Phase 3",
                "Steps": [{"Title": "Wire sidecar", "Status": "done"}],
                "Findings": ["Zero warnings"],
            })
            pj = json.loads(ps["result"]["content"][0]["text"])
            assert pj["goal"] == "Ship Phase 3" and pj["steps"][0]["status"] == "done" and pj["findings"] == ["Zero warnings"], pj
            assert call_tool(proc, 20, "manage_plan", {"Action": "clear"})["result"]["content"][0]["text"] == "cleared"
            print("[PASS] manage_plan set/get/clear")

            # 8. execute Code Mode end-to-end (tools.*, print log, mem.* shared with session_memory, poll_execution)
            note_path = str(ws / "note.txt").replace("\\", "\\\\")
            code = (
                "print('from-worker')\n"
                f"r = await tools.read_file({{'Path': '{note_path}'}})\n"
                "mem.set('shared', {'ok': True, 'len': len(r['text'])})\n"
                "return mem.get('shared')"
            )
            ex = call_tool(proc, 21, "execute", {"code": code})
            assert not ex["result"]["isError"], ex
            exj = json.loads(ex["result"]["content"][0]["text"])
            assert exj["status"] == "done", exj
            assert exj["result"]["ok"] is True and exj["result"]["len"] > 10, exj
            assert "from-worker" in exj["logs"], exj
            shared_val = json.loads(call_tool(proc, 22, "session_memory", {"Action": "get", "Key": "shared"})["result"]["content"][0]["text"])
            assert shared_val == exj["result"], shared_val
            polled = json.loads(call_tool(proc, 23, "poll_execution", {"execution_id": exj["execution_id"]})["result"]["content"][0]["text"])
            assert polled["status"] == "done", polled
            print("[PASS] execute Code Mode + tools.* + shared mem.* + poll_execution")

            # 9. Confirm: true blocked inside Code Mode
            ex_blk = call_tool(proc, 24, "execute", {"code": "await tools.run_command({'CommandLine': 'echo hi', 'Confirm': True})"})
            ebj = json.loads(ex_blk["result"]["content"][0]["text"])
            assert ebj["status"] == "error" and "Confirm: true is blocked" in ebj["error"], ebj
            print("[PASS] Confirm: true blocked inside Code Mode")
        finally:
            proc.stdin.close()
            proc.wait(timeout=5)

    print("ALL PHASE 2 & 3 STDIO CHECKS PASSED")


if __name__ == "__main__":
    main()
