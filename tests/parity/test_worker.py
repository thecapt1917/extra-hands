#!/usr/bin/env python3
"""Phase 0 parity smoke test for bin/extra-hands-worker(.exe) NDJSON protocol."""
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKER = ROOT / "bin" / ("extra-hands-worker.exe" if os.name == "nt" else "extra-hands-worker")


def start_worker():
    assert WORKER.exists(), f"Missing worker binary: {WORKER}"
    return subprocess.Popen(
        [str(WORKER)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        bufsize=1,
    )


def send_json(proc, obj):
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()


def recv_json(proc):
    line = proc.stdout.readline()
    if not line:
        raise EOFError("worker closed stdout unexpectedly")
    return json.loads(line)


def test_log_and_done():
    proc = start_worker()
    try:
        send_json(proc, {"code": "print('hello-ndjson')\nreturn 40 + 2", "tool_timeout_ms": 5000})
        log_msg = recv_json(proc)
        assert log_msg == {"type": "log", "line": "hello-ndjson"}, log_msg
        done_msg = recv_json(proc)
        assert done_msg == {"type": "done", "result": 42}, done_msg
        proc.wait(timeout=5)
    finally:
        proc.kill()
    print("[PASS] log and done")


def test_tool_call_round_trip():
    proc = start_worker()
    try:
        code = "r = await tools.read_file({'Path': 'a.txt'})\nreturn r"
        send_json(proc, {"code": code, "tool_timeout_ms": 5000})
        call = recv_json(proc)
        assert call["type"] == "call" and call["name"] == "read_file", call
        assert call["args"] == {"Path": "a.txt"}, call
        send_json(proc, {"id": call["id"], "text": "hello world", "isError": False})
        done = recv_json(proc)
        assert done == {"type": "done", "result": {"text": "hello world", "isError": False}}, done
        proc.wait(timeout=5)
    finally:
        proc.kill()
    print("[PASS] tool call round-trip")


def test_gather_multiplexing():
    proc = start_worker()
    try:
        code = (
            "res = await gather(["
            "tools.read_file({'Path': '1.txt'}), "
            "tools.read_file({'Path': '2.txt'}), "
            "tools.read_file({'Path': '3.txt'})"
            "])\n"
            "return [x['text'] for x in res]"
        )
        send_json(proc, {"code": code, "tool_timeout_ms": 5000})
        calls = [recv_json(proc) for _ in range(3)]
        assert all(c["type"] == "call" for c in calls), calls
        ids = {c["id"] for c in calls}
        assert len(ids) == 3, f"expected 3 distinct IDs, got {ids}"
        # Reply out of order to verify ID multiplexing.
        for c in reversed(calls):
            send_json(proc, {"id": c["id"], "text": f"body:{c['args']['Path']}", "isError": False})
        done = recv_json(proc)
        assert done == {"type": "done", "result": ["body:1.txt", "body:2.txt", "body:3.txt"]}, done
        proc.wait(timeout=5)
    finally:
        proc.kill()
    print("[PASS] gather concurrent multiplexing")


def test_mem_round_trip():
    proc = start_worker()
    try:
        store = {}
        code = "mem.set('k', {'n': 7})\nreturn mem.get('k')"
        send_json(proc, {"code": code, "tool_timeout_ms": 5000})
        while True:
            msg = recv_json(proc)
            if msg["type"] == "done":
                assert msg["result"] == {"n": 7}, msg
                break
            assert msg["type"] == "mem", msg
            op, key = msg["op"], msg["key"]
            if op == "set":
                store[key] = msg["value"]
                send_json(proc, {"id": msg["id"], "value": "", "found": True, "error": ""})
            elif op == "get":
                val = store.get(key, "")
                send_json(proc, {"id": msg["id"], "value": val, "found": key in store, "error": ""})
            else:
                raise AssertionError(f"unexpected mem op: {msg}")
        proc.wait(timeout=5)
    finally:
        proc.kill()
    print("[PASS] mem round-trip")


def test_invalid_json_error():
    proc = start_worker()
    try:
        proc.stdin.write("{not-json\n")
        proc.stdin.flush()
        msg = recv_json(proc)
        assert msg["type"] == "error" and "run request" in msg["error"], msg
        proc.wait(timeout=5)
    finally:
        proc.kill()
    print("[PASS] invalid JSON error")


def test_timeout_kill():
    proc = start_worker()
    try:
        send_json(proc, {"code": "while True:\n  pass", "tool_timeout_ms": 2000})
        time.sleep(0.2)
        assert proc.poll() is None, "worker should still be running"
        proc.kill()
        code = proc.wait(timeout=5)
        assert code is not None
    finally:
        if proc.poll() is None:
            proc.kill()
    print("[PASS] kill on runaway loop")


if __name__ == "__main__":
    test_log_and_done()
    test_tool_call_round_trip()
    test_gather_multiplexing()
    test_mem_round_trip()
    test_invalid_json_error()
    test_timeout_kill()
    print("ALL PHASE 0 CHECKS PASSED")
