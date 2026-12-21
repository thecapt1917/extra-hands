#!/usr/bin/env python3
"""Parity tests for edge cases:
2. read_file inline PNG image & >64 KB output truncation
3. await gather([...]) routed through the Zig host (execute tool)
4. run_command holdMs timeout -> background TaskId (expected to flag gap if unimplemented)
"""
import base64
import json
import os
import struct
import subprocess
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ROOT / "bin" / ("extra-hands.exe" if os.name == "nt" else "extra-hands")


def make_1x1_png() -> bytes:
    """Generates a valid minimal 1x1 RGB PNG in pure Python."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    sig = b"\x89PNG\r\n\x1a\n"
    ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    raw_scanline = b"\x00\xff\x00\x00"  # filter=0, red pixel
    idat = zlib.compress(raw_scanline)
    return sig + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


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
    results = {}

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        ws = Path(tmp).resolve()

        # Fixture 2a: 1x1 PNG
        png_bytes = make_1x1_png()
        png_path = ws / "pixel.png"
        png_path.write_bytes(png_bytes)

        # Fixture 2b: >64 KB text file (e.g. 90 KB across 300 lines)
        big_lines = [f"LINE_{i:04d}_" + ("X" * 300) for i in range(300)]
        big_path = ws / "big.txt"
        big_path.write_text("\n".join(big_lines) + "\n", encoding="utf-8")

        # Fixture 3: small files for gather([...])
        for n in (1, 2, 3):
            (ws / f"g{n}.txt").write_text(f"gather-content-{n}\n", encoding="utf-8")

        proc = subprocess.Popen(
            [str(EXE), "stdio", "--workspace", str(ws), "--hold-ms", "600", "--no-audit-log"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )
        try:
            rpc(proc, 1, "initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "edge-test", "version": "1"}})

            # Test 2a: read_file inline PNG
            try:
                r = call_tool(proc, 2, "read_file", {"Path": str(png_path)})
                assert not r["result"]["isError"], r
                c0 = r["result"]["content"][0]
                assert c0["type"] == "image" and c0["mimeType"] == "image/png", c0
                decoded = base64.b64decode(c0["data"])
                assert decoded == png_bytes, "decoded PNG bytes differ from input"
                results["2a_inline_png"] = "PASS"
                print("[PASS] 2a. read_file inline PNG (type=image, mimeType=image/png, exact bytes)")
            except Exception as e:
                results["2a_inline_png"] = f"FAIL: {e}"
                print(f"[FAIL] 2a. read_file inline PNG: {e}")

            # Test 2b: read_file >46080 byte window truncation + ByteOffset continuation
            try:
                r1 = call_tool(proc, 3, "read_file", {"Path": str(big_path)})
                assert not r1["result"]["isError"], r1
                t1 = r1["result"]["content"][0]["text"]
                assert "Truncated at 46080 bytes" in t1 and "ByteOffset=" in t1, t1[-200:]
                # Follow up with ByteOffset=46080
                r2 = call_tool(proc, 4, "read_file", {"Path": str(big_path), "ByteOffset": 46080})
                assert not r2["result"]["isError"], r2
                t2 = r2["result"]["content"][0]["text"]
                assert "LINE_" in t2 and len(t2) > 1000, t2[:200]
                results["2b_read_truncation"] = "PASS"
                print("[PASS] 2b. read_file 46080-byte truncation & ByteOffset continuation")
            except Exception as e:
                results["2b_read_truncation"] = f"FAIL: {e}"
                print(f"[FAIL] 2b. read_file truncation: {e}")

            # Test 2c: >64 KB single tool output cap (also verifies Windows cmd.exe quoting)
            try:
                cmd = "python -c \"print('A' * 80000)\""
                r = call_tool(proc, 5, "run_command", {"CommandLine": cmd})
                txt = r["result"]["content"][0]["text"]
                assert len(txt) <= 66000, f"output too large: {len(txt)}"
                assert "truncated at 64 kb" in txt.lower(), f"missing 64 KB truncation notice; tail={txt[-120:]!r}"
                results["2c_64kb_cap"] = "PASS"
                print("[PASS] 2c. 64 KB tool output cap")
            except Exception as e:
                results["2c_64kb_cap"] = f"FAIL: {e}"
                print(f"[FAIL] 2c. 64 KB tool output cap: {e}")

            # Test 3: await gather([...]) through Zig host
            try:
                paths = [str(ws / f"g{n}.txt").replace("\\", "\\\\") for n in (1, 2, 3)]
                code = (
                    f"res = await gather(["
                    f"tools.read_file({{'Path': '{paths[0]}'}}), "
                    f"tools.read_file({{'Path': '{paths[1]}'}}), "
                    f"tools.read_file({{'Path': '{paths[2]}'}})"
                    f"])\n"
                    "return [r['text'] for r in res]"
                )
                r = call_tool(proc, 6, "execute", {"code": code})
                assert not r["result"]["isError"], r
                payload = json.loads(r["result"]["content"][0]["text"])
                assert payload["status"] == "done", payload
                texts = payload["result"]
                assert len(texts) == 3, texts
                for n in (1, 2, 3):
                    assert f"gather-content-{n}" in texts[n - 1], texts[n - 1]
                results["3_gather_via_zig"] = "PASS"
                print("[PASS] 3. await gather([...]) routed through Zig host")
            except Exception as e:
                results["3_gather_via_zig"] = f"FAIL: {e}"
                print(f"[FAIL] 3. await gather([...]) via Zig host: {e}")

            # Test 4: run_command with holdMs=600 should return a background TaskId instead of blocking for 3s
            try:
                sleep_cmd = "ping -n 4 127.0.0.1 >nul" if os.name == "nt" else "sleep 3"
                t0 = time.monotonic()
                r = call_tool(proc, 7, "run_command", {"CommandLine": sleep_cmd, "WaitMsBeforeAsync": 500})
                elapsed = time.monotonic() - t0
                txt = r["result"]["content"][0]["text"]
                has_task_id = "task-" in txt.lower()
                if has_task_id and elapsed < 2.2:
                    import re
                    m = re.search(r"task-\d+", txt, re.IGNORECASE)
                    if m:
                        call_tool(proc, 8, "manage_task", {"Action": "kill", "TaskId": m.group(0)})
                    results["4_holdms_bg_task"] = "PASS"
                    print(f"[PASS] 4. run_command holdMs -> background TaskId ({elapsed:.2f}s)")
                else:
                    raise AssertionError(f"blocked {elapsed:.2f}s and returned no TaskId: {txt!r}")
            except Exception as e:
                results["4_holdms_bg_task"] = f"FAIL: {e}"
                print(f"[FAIL] 4. run_command holdMs -> background TaskId: {e}")
        finally:
            proc.stdin.close()
            proc.wait(timeout=5)

    passed = sum(1 for v in results.values() if v == "PASS")
    total = len(results)
    print(f"\nSUMMARY: {passed}/{total} passed")
    if passed != total:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
