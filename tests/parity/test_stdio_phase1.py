#!/usr/bin/env python3
"""Phase 1 end-to-end MCP stdio smoke test for bin/extra-hands(.exe)."""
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
        (ws / "AGENTS.md").write_text("# Test Rules\nAlways be precise.\n", encoding="utf-8")
        skill_dir = ws / ".agents" / "skills" / "demo-skill"
        skill_dir.mkdir(parents=True)
        (skill_dir / "SKILL.md").write_text(
            "---\nname: demo-skill\ndescription: Demo skill description\n---\n# Body\n",
            encoding="utf-8",
        )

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
            # 1. initialize
            r = rpc(proc, 1, "initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
            assert r["result"]["serverInfo"]["name"] == "extra-hands", r
            assert "demo-skill" in r["result"]["instructions"], r
            assert str(ws) in r["result"]["instructions"], r
            print("[PASS] initialize + instructions")

            # notification (no reply expected)
            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            proc.stdin.flush()

            # 2. ping
            assert rpc(proc, 2, "ping")["result"] == {}
            print("[PASS] ping")

            # 3. tools/list
            r = rpc(proc, 3, "tools/list")
            names = {t["name"] for t in r["result"]["tools"]}
            expected = {"server_info", "workspace_context", "list_skills", "list_dir", "read_file", "write_file", "edit_file", "find_by_name"}
            assert expected.issubset(names), f"missing {expected - names}, got {names}"
            print("[PASS] tools/list (8 Phase 1 tools)")

            # 4. server_info
            info = json.loads(call_tool(proc, 4, "server_info")["result"]["content"][0]["text"])
            assert info["mode"] == "stdio" and info["version"] == "0.1.13" and info["sandbox"] == "none", info
            print("[PASS] server_info")

            # 5. workspace_context & list_skills
            wc = json.loads(call_tool(proc, 5, "workspace_context")["result"]["content"][0]["text"])
            assert len(wc["conventions"]) == 1 and "Always be precise." in wc["conventions"][0]["content"], wc
            assert len(wc["skills"]) == 1 and wc["skills"][0]["name"] == "demo-skill", wc
            ls = json.loads(call_tool(proc, 6, "list_skills")["result"]["content"][0]["text"])
            assert "content" not in ls["conventions"][0], ls
            print("[PASS] workspace_context & list_skills")

            # 6. write_file / duplicate refuse / overwrite / append
            target = str(ws / "hello.txt")
            r = call_tool(proc, 7, "write_file", {"Path": target, "Content": "line1\nline2\n"})
            assert not r["result"]["isError"], r
            r_dup = call_tool(proc, 8, "write_file", {"Path": target, "Content": "dup"})
            assert r_dup["result"]["isError"] and "FileAlreadyExists" in r_dup["result"]["content"][0]["text"], r_dup
            r_app = call_tool(proc, 9, "write_file", {"Path": target, "Content": "line3", "Append": True})
            assert not r_app["result"]["isError"], r_app
            print("[PASS] write_file + duplicate refusal + append")

            # 7. read_file
            r_read = call_tool(proc, 10, "read_file", {"Path": target, "StartLine": 2, "EndLine": 3})
            txt = r_read["result"]["content"][0]["text"]
            assert "2: line2" in txt and "3: line3" in txt and "1: line1" not in txt, txt
            print("[PASS] read_file line window")

            # 8. edit_file (unique + non-unique reject + ReplaceAll)
            r_ed = call_tool(proc, 11, "edit_file", {"Path": target, "Target": "line2", "Replacement": "LINE_TWO"})
            assert not r_ed["result"]["isError"], r_ed
            r_nonuniq = call_tool(proc, 12, "edit_file", {"Path": target, "Target": "line", "Replacement": "L"})
            # line1 and line3 both match 'line'
            assert r_nonuniq["result"]["isError"] and "TargetNotUnique" in r_nonuniq["result"]["content"][0]["text"], r_nonuniq
            r_all = call_tool(proc, 13, "edit_file", {"Path": target, "Target": "line", "Replacement": "L", "ReplaceAll": True})
            assert not r_all["result"]["isError"] and "2 replacements" in r_all["result"]["content"][0]["text"], r_all
            print("[PASS] edit_file uniqueness + ReplaceAll")

            # 9. list_dir & find_by_name
            r_ld = call_tool(proc, 14, "list_dir", {"Path": str(ws)})
            assert "hello.txt" in r_ld["result"]["content"][0]["text"], r_ld
            r_find = call_tool(proc, 15, "find_by_name", {"Path": str(ws), "Pattern": "*.md"})
            ftxt = r_find["result"]["content"][0]["text"]
            assert "AGENTS.md" in ftxt and "SKILL.md" in ftxt, ftxt
            print("[PASS] list_dir & find_by_name")

            # 10. workspace escape rejection
            outside = str(ws.parent / "outside.txt")
            r_esc = call_tool(proc, 16, "read_file", {"Path": outside})
            assert r_esc["result"]["isError"] and "OutsideWorkspace" in r_esc["result"]["content"][0]["text"], r_esc
            r_rel = call_tool(proc, 17, "read_file", {"Path": "relative.txt"})
            assert r_rel["result"]["isError"] and "PathNotAbsolute" in r_rel["result"]["content"][0]["text"], r_rel
            print("[PASS] workspace confinement & absolute path check")
        finally:
            proc.stdin.close()
            proc.wait(timeout=5)
    print("ALL PHASE 1 STDIO CHECKS PASSED")


if __name__ == "__main__":
    main()
