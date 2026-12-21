#!/usr/bin/env python3
"""Pre-web verification suite: HTTP concurrency, disconnects, lifecycle, audit log, and negative security checks."""
import base64
import concurrent.futures
import hashlib
import http.client
import json
import os
import re
import socket
import subprocess
import tempfile
import time
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ROOT / "bin" / ("extra-hands.exe" if os.name == "nt" else "extra-hands")
PORT = 18770


def req(port, method, path, body=None, headers=None, timeout=10):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read().decode("utf-8", errors="replace")
        hdrs = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, hdrs, data
    finally:
        conn.close()


def wait_health(port, timeout=6.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            st, _, data = req(port, "GET", "/healthz", timeout=2)
            if st == 200 and '"ok":true' in data:
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise RuntimeError(f"Server did not become healthy on port {port}")


def mcp_call(port, token, req_id, tool_name, arguments, timeout=15):
    payload = json.dumps({
        "jsonrpc": "2.0",
        "id": req_id,
        "method": "tools/call",
        "params": {"name": tool_name, "arguments": arguments},
    })
    return req(
        port,
        "POST",
        "/mcp",
        body=payload,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        timeout=timeout,
    )


def main():
    assert EXE.exists(), f"Missing {EXE}"
    results = {}

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        home = Path(tmp) / "eh-home"
        ws = Path(tmp) / "ws"
        ws.mkdir(parents=True)
        outside = Path(tmp) / "secret.txt"
        outside.write_text("TOP_SECRET_OUTSIDE_WS\n", encoding="utf-8")

        for i in range(6):
            (ws / f"note_{i}.txt").write_text(f"hello note {i}\nneedle_token_{i}\n", encoding="utf-8")

        png_bytes = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        )
        png_path = ws / "pixel.png"
        png_path.write_bytes(png_bytes)

        env = os.environ.copy()
        env["EXTRA_HANDS_HOME"] = str(home)
        token = "preweb-secret-token-123"

        subprocess.run(
            [
                str(EXE),
                "init",
                "--connect",
                "cloudflare",
                "--port",
                str(PORT),
                "--public-url",
                "https://space.example.com",
                "--workspace",
                str(ws),
            ],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        owner_pw = subprocess.run(
            [str(EXE), "password"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()

        # Run WITH audit logging enabled to test audit.jsonl!
        proc = subprocess.Popen(
            [str(EXE), "serve", "--port", str(PORT), "--bearer-token", token],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            wait_health(PORT)

            # 1. Concurrency: 16 parallel HTTP /mcp calls (read_file, grep_search, execute)
            try:
                def worker(idx):
                    mod = idx % 3
                    if mod == 0:
                        p = str(ws / f"note_{idx % 6}.txt")
                        st, _, body = mcp_call(PORT, token, idx, "read_file", {"Path": p})
                        assert st == 200 and f"hello note {idx % 6}" in body, (idx, st, body[:200])
                    elif mod == 1:
                        st, _, body = mcp_call(
                            PORT, token, idx, "grep_search", {"Path": str(ws), "Query": f"needle_token_{idx % 6}"}
                        )
                        assert st == 200 and f"note_{idx % 6}.txt" in body, (idx, st, body[:200])
                    else:
                        code = f"return {idx} * {idx}"
                        st, _, body = mcp_call(PORT, token, idx, "execute", {"code": code})
                        assert st == 200 and str(idx * idx) in body, (idx, st, body[:200])
                    return True

                with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                    futs = [ex.submit(worker, i) for i in range(1, 17)]
                    assert all(f.result(timeout=20) for f in futs)
                results["1_concurrency"] = "PASS"
                print("[PASS] 1. Concurrency: 16 parallel /mcp calls (read_file, grep_search, execute)")
            except Exception as e:
                results["1_concurrency"] = f"FAIL: {e}"
                print(f"[FAIL] 1. Concurrency: {e}")

            # 2. Abrupt client disconnect mid-request; server must stay responsive
            try:
                for _ in range(5):
                    s = socket.create_connection(("127.0.0.1", PORT), timeout=2)
                    raw = (
                        f"POST /mcp HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{PORT}\r\n"
                        f"Authorization: Bearer {token}\r\n"
                        f"Content-Type: application/json\r\n"
                        f"Content-Length: 500\r\n\r\n"
                        f'{{"jsonrpc":"2.0"'
                    ).encode("utf-8")
                    s.sendall(raw)
                    s.close()
                time.sleep(0.2)
                st, _, body = mcp_call(PORT, token, 99, "server_info", {})
                assert st == 200 and "0.1.13" in body, (st, body)
                results["2_disconnect"] = "PASS"
                print("[PASS] 2. Abrupt client disconnects tolerated; server stays healthy")
            except Exception as e:
                results["2_disconnect"] = f"FAIL: {e}"
                print(f"[FAIL] 2. Abrupt client disconnect: {e}")

            # 3. Negative HTTP security & error handling
            try:
                # 3a. Wrong bearer token -> 401
                st, hdrs, _ = req(
                    PORT,
                    "POST",
                    "/mcp",
                    body='{"jsonrpc":"2.0","id":1,"method":"ping"}',
                    headers={"Authorization": "Bearer wrong-token", "Content-Type": "application/json"},
                )
                assert st == 401, f"expected 401 for wrong bearer, got {st}"

                # 3b. Evil Host -> 403
                st, _, _ = req(PORT, "GET", "/healthz", headers={"Host": "evil.attacker.com"})
                # /healthz may bypass Host allowlist; check /mcp which must enforce it.
                st, _, _ = req(
                    PORT,
                    "POST",
                    "/mcp",
                    body="{}",
                    headers={"Host": "evil.attacker.com", "Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                )
                assert st == 403, f"expected 403 for evil Host on /mcp, got {st}"

                # 3c. Malformed JSON body -> 400 or JSON-RPC error (never 500/crash)
                st, _, body = req(
                    PORT,
                    "POST",
                    "/mcp",
                    body="{not valid json",
                    headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                )
                assert st in (200, 400), f"unexpected status for bad JSON: {st} {body}"

                # 3d. Wrong PKCE verifier -> 400/401/403
                reg_body = json.dumps({
                    "client_name": "PKCE Bad Test",
                    "redirect_uris": ["https://claude.ai/api/mcp/auth_callback"],
                    "token_endpoint_auth_method": "none",
                })
                st, _, body = req(PORT, "POST", "/register", body=reg_body, headers={"Content-Type": "application/json"})
                assert st == 201, (st, body)
                client_id = json.loads(body)["client_id"]
                good_verifier = "good-verifier-entropy-0123456789abcdef"
                challenge = base64.urlsafe_b64encode(hashlib.sha256(good_verifier.encode()).digest()).rstrip(b"=").decode()
                q = urllib.parse.urlencode({
                    "client_id": client_id,
                    "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
                    "code_challenge": challenge,
                    "code_challenge_method": "S256",
                    "state": "s1",
                })
                st, _, html = req(PORT, "GET", f"/authorize?{q}")
                assert st == 200, (st, html[:200])
                txn = re.search(r'name="txn" value="([^"]+)"', html).group(1)
                form_ok = urllib.parse.urlencode({"txn": txn, "password": owner_pw})
                st, hdrs, _ = req(PORT, "POST", "/authorize", body=form_ok, headers={"Content-Type": "application/x-www-form-urlencoded"})
                assert st == 302, (st, hdrs)
                code = urllib.parse.parse_qs(urllib.parse.urlparse(hdrs["location"]).query)["code"][0]
                tok_bad = urllib.parse.urlencode({
                    "grant_type": "authorization_code",
                    "client_id": client_id,
                    "code": code,
                    "code_verifier": "WRONG-VERIFIER-ENTROPY-0123456789",
                    "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
                })
                st, _, _ = req(PORT, "POST", "/token", body=tok_bad, headers={"Content-Type": "application/x-www-form-urlencoded"})
                assert st in (400, 401, 403), f"expected rejection for bad PKCE verifier, got {st}"

                # 3e. Path traversal blocked on read_file, write_file, edit_file
                trav_path = str(ws / ".." / "secret.txt")
                for tool_name, args in [
                    ("read_file", {"Path": trav_path}),
                    ("write_file", {"Path": trav_path, "Content": "pwn", "Overwrite": True}),
                    ("edit_file", {"Path": trav_path, "Target": "TOP_SECRET", "Replacement": "X"}),
                ]:
                    st, _, body = mcp_call(PORT, token, 200, tool_name, args)
                    parsed = json.loads(body)
                    assert st == 200 and parsed["result"]["isError"] is True, (tool_name, parsed)
                assert outside.read_text(encoding="utf-8").strip() == "TOP_SECRET_OUTSIDE_WS"

                # 3f. Reflected XSS escaped on /authorize, state CRLF rejected & encoded, CORS scoped
                xss_form = urllib.parse.urlencode({"txn": '"><script>alert(1)</script>', "password": "wrong"})
                st, hdrs, body = req(PORT, "POST", "/authorize", body=xss_form, headers={"Content-Type": "application/x-www-form-urlencoded"})
                assert st == 403 and "<script>alert(1)</script>" not in body and "&lt;script&gt;" in body, (st, body[:300])
                assert "access-control-allow-origin" not in hdrs, hdrs

                q_crlf = urllib.parse.urlencode({
                    "client_id": client_id,
                    "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
                    "code_challenge": challenge,
                    "code_challenge_method": "S256",
                    "state": "bad\r\nX-Evil: 1",
                })
                st, _, _ = req(PORT, "GET", f"/authorize?{q_crlf}")
                assert st == 400, f"expected 400 for CRLF state, got {st}"

                q_enc = urllib.parse.urlencode({
                    "client_id": client_id,
                    "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
                    "code_challenge": challenge,
                    "code_challenge_method": "S256",
                    "state": "a&evil=1",
                })
                st, _, html = req(PORT, "GET", f"/authorize?{q_enc}")
                assert st == 200, (st, html[:200])
                txn2 = re.search(r'name="txn" value="([^"]+)"', html).group(1)
                form_ok2 = urllib.parse.urlencode({"txn": txn2, "password": owner_pw})
                st, hdrs, _ = req(PORT, "POST", "/authorize", body=form_ok2, headers={"Content-Type": "application/x-www-form-urlencoded"})
                assert st == 302 and "state=a%26evil%3D1" in hdrs.get("location", ""), (st, hdrs)

                # 3g. HTTP /mcp read_file inline PNG
                st, hdrs, body = mcp_call(PORT, token, 210, "read_file", {"Path": str(png_path)})
                assert st == 200 and hdrs.get("access-control-allow-origin") == "*", (st, hdrs)
                content = json.loads(body)["result"]["content"][0]
                assert content["type"] == "image" and content["mimeType"] == "image/png", content
                assert base64.b64decode(content["data"]) == png_bytes

                results["3_security_negative"] = "PASS"
                print("[PASS] 3. Security negatives + XSS/CRLF/CORS/HTTP inline PNG")
            except Exception as e:
                results["3_security_negative"] = f"FAIL: {e}"
                print(f"[FAIL] 3. Security negatives: {e}")

            # 4. Audit log (audit.jsonl): written, args clipped <=500, output clipped <=1500, visible in /web/
            try:
                long_content = "Z" * 2500
                long_file = ws / "long_audit.txt"
                st, _, body = mcp_call(PORT, token, 300, "write_file", {"Path": str(long_file), "Content": long_content})
                assert st == 200, (st, body)
                st, _, body = mcp_call(PORT, token, 301, "read_file", {"Path": str(long_file)})
                assert st == 200, (st, body)
                time.sleep(0.2)

                audit_path = home / "audit.jsonl"
                assert audit_path.exists(), f"missing {audit_path}"
                lines = [json.loads(ln) for ln in audit_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
                assert len(lines) >= 2, f"too few audit entries: {len(lines)}"
                for entry in lines:
                    if isinstance(entry.get("args"), str):
                        assert len(entry["args"]) <= 520, f"args not clipped: {len(entry['args'])}"
                    if isinstance(entry.get("output"), str):
                        assert len(entry["output"]) <= 1520, f"output not clipped: {len(entry['output'])}"

                # Visible in /web/ dashboard
                st, hdrs, _ = req(
                    PORT,
                    "POST",
                    "/web/login",
                    body=urllib.parse.urlencode({"password": owner_pw}),
                    headers={"Content-Type": "application/x-www-form-urlencoded"},
                )
                assert st == 302, (st, hdrs)
                cookie = hdrs["set-cookie"].split(";")[0]
                assert owner_pw not in cookie, "session cookie leaked owner password!"
                st, hdrs_web, html = req(PORT, "GET", "/web/", headers={"Cookie": cookie})
                assert "access-control-allow-origin" not in hdrs_web, hdrs_web
                assert st == 200 and "write_file" in html and "read_file" in html, (st, html[:300])
                import re as _re
                _m = _re.search(r'name="csrf" value="([^"]+)"', html)
                assert _m, "csrf token missing from dashboard"
                csrf = _m.group(1)
                # Logout invalidates the session server-side
                req(PORT, "POST", "/web/logout", body=urllib.parse.urlencode({"csrf": csrf}), headers={"Cookie": cookie, "Content-Type": "application/x-www-form-urlencoded"})
                st, _, html_after = req(PORT, "GET", "/web/", headers={"Cookie": cookie})
                assert st == 200 and "Audit Login" in html_after, "old cookie still valid after logout!"

                results["4_audit_log"] = "PASS"
                print(f"[PASS] 4. audit.jsonl ({len(lines)} entries, clipping OK, visible in /web/)")
            except Exception as e:
                results["4_audit_log"] = f"FAIL: {e}"
                print(f"[FAIL] 4. audit.jsonl: {e}")

            # 5. Lifecycle: doctor (running) -> stop -> doctor (stopped)
            try:
                doc1 = subprocess.run([str(EXE), "doctor"], env=env, capture_output=True, text=True).stdout
                assert "running (" in doc1, doc1
                stop_res = subprocess.run([str(EXE), "stop"], env=env, capture_output=True, text=True)
                assert stop_res.returncode == 0, (stop_res.returncode, stop_res.stdout, stop_res.stderr)
                proc.wait(timeout=5)
                doc2 = subprocess.run([str(EXE), "doctor"], env=env, capture_output=True, text=True).stdout
                assert "running (" not in doc2, doc2
                results["5_lifecycle"] = "PASS"
                print("[PASS] 5. Lifecycle: doctor (running) -> stop -> doctor (stopped)")
            except Exception as e:
                results["5_lifecycle"] = f"FAIL: {e}"
                print(f"[FAIL] 5. Lifecycle: {e}")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)

    passed = sum(1 for v in results.values() if v == "PASS")
    total = len(results)
    print(f"\nSUMMARY: {passed}/{total} passed")
    if passed != total:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
