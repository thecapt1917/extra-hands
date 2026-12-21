#!/usr/bin/env python3
"""Phase 4 end-to-end HTTP, OAuth 2.1, Host allowlist & /web console test."""
import base64
import hashlib
import http.client
import json
import os
import re
import subprocess
import tempfile
import time
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ROOT / "bin" / ("extra-hands.exe" if os.name == "nt" else "extra-hands")


def req(port, method, path, body=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    conn.request(method, path, body=body, headers=headers or {})
    resp = conn.getresponse()
    data = resp.read().decode("utf-8", errors="replace")
    hdrs = {k.lower(): v for k, v in resp.getheaders()}
    conn.close()
    return resp.status, hdrs, data


def wait_health(port, timeout=5.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            st, _, data = req(port, "GET", "/healthz")
            if st == 200 and '"ok":true' in data:
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise RuntimeError(f"Server did not become healthy on port {port}")


def main():
    assert EXE.exists(), f"Missing {EXE}"
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp) / "eh-home"
        ws = Path(tmp) / "ws"
        ws.mkdir(parents=True)
        (ws / "hello.txt").write_text("hi from http mcp\n", encoding="utf-8")

        env = os.environ.copy()
        env["EXTRA_HANDS_HOME"] = str(home)

        # Initialize config in cloudflare mode so OAuth is enforced on /mcp.
        subprocess.run(
            [str(EXE), "init", "--connect", "cloudflare", "--port", "18765", "--public-url", "https://space.example.com", "--workspace", str(ws)],
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        owner_pw = subprocess.run(
            [str(EXE), "password"],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        assert len(owner_pw) >= 24, owner_pw

        proc = subprocess.Popen(
            [str(EXE), "serve", "--port", "18765", "--bearer-token", "static-secret-xyz", "--no-audit-log"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            wait_health(18765)
            print("[PASS] /healthz up on 127.0.0.1:18765")

            # 1. Discovery routes
            st, _, body = req(18765, "GET", "/.well-known/oauth-authorization-server")
            meta = json.loads(body)
            assert st == 200 and meta["issuer"] == "https://space.example.com", (st, body)
            st, _, body = req(18765, "GET", "/.well-known/oauth-protected-resource")
            pr = json.loads(body)
            assert st == 200 and pr["resource"] == "https://space.example.com/mcp", (st, body)
            print("[PASS] OAuth discovery metadata")

            # 2. Icon endpoint
            st, hdrs, body = req(18765, "GET", "/icon.svg")
            assert st == 200 and "<svg" in body, (st, hdrs)
            print("[PASS] /icon.svg")

            # 3. Host allowlist (403 on evil host, allowed on exact public host)
            st, _, _ = req(18765, "POST", "/mcp", body="{}", headers={"Host": "evil.example.com", "Content-Type": "application/json"})
            assert st == 403, f"expected 403 for evil host, got {st}"
            st, hdrs, _ = req(18765, "POST", "/mcp", body="{}", headers={"Host": "space.example.com", "Content-Type": "application/json"})
            assert st == 401 and 'error="invalid_token"' in hdrs.get("www-authenticate", ""), (st, hdrs)
            print("[PASS] Host allowlist (403) & WWW-Authenticate (401)")

            # 4. Static Bearer bypasses OAuth
            mcp_req = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "server_info", "arguments": {}}})
            st, _, body = req(18765, "POST", "/mcp", body=mcp_req, headers={"Authorization": "Bearer static-secret-xyz", "Content-Type": "application/json"})
            assert st == 200 and "0.1.13" in body, (st, body)
            print("[PASS] Static Bearer token on /mcp")

            # 5. Full OAuth 2.1 DCR -> authorize -> approve -> token (PKCE S256) -> refresh -> /mcp
            reg_body = json.dumps({"client_name": "Test Client", "redirect_uris": ["https://claude.ai/api/mcp/auth_callback"], "token_endpoint_auth_method": "none"})
            st, _, body = req(18765, "POST", "/register", body=reg_body, headers={"Content-Type": "application/json"})
            assert st == 201, (st, body)
            client_id = json.loads(body)["client_id"]

            verifier = "verifier-string-with-sufficient-entropy-0123456789"
            challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
            q = urllib.parse.urlencode({
                "client_id": client_id,
                "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "state": "xyz",
            })
            st, _, html = req(18765, "GET", f"/authorize?{q}")
            assert st == 200 and 'name="txn"' in html, (st, html)
            txn = re.search(r'name="txn" value="([^"]+)"', html).group(1)

            # Wrong password -> 403
            form_bad = urllib.parse.urlencode({"txn": txn, "password": "wrong"})
            st, _, _ = req(18765, "POST", "/authorize", body=form_bad, headers={"Content-Type": "application/x-www-form-urlencoded"})
            assert st == 403, st

            # Right password -> 302 with code
            form_ok = urllib.parse.urlencode({"txn": txn, "password": owner_pw})
            st, hdrs, _ = req(18765, "POST", "/authorize", body=form_ok, headers={"Content-Type": "application/x-www-form-urlencoded"})
            assert st == 302, (st, hdrs)
            loc = hdrs["location"]
            code = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)["code"][0]

            # Exchange code for tokens
            tok_form = urllib.parse.urlencode({
                "grant_type": "authorization_code",
                "client_id": client_id,
                "code": code,
                "code_verifier": verifier,
                "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
            })
            st, _, body = req(18765, "POST", "/token", body=tok_form, headers={"Content-Type": "application/x-www-form-urlencoded"})
            assert st == 200, (st, body)
            toks = json.loads(body)
            access = toks["access_token"]
            refresh = toks["refresh_token"]

            # Call /mcp with OAuth access token
            st, _, body = req(18765, "POST", "/mcp", body=mcp_req, headers={"Authorization": f"Bearer {access}", "Content-Type": "application/json"})
            assert st == 200 and "extra-hands" in body, (st, body)

            # Refresh token rotation
            ref_form = urllib.parse.urlencode({"grant_type": "refresh_token", "client_id": client_id, "refresh_token": refresh})
            st, _, body = req(18765, "POST", "/token", body=ref_form, headers={"Content-Type": "application/x-www-form-urlencoded"})
            assert st == 200 and json.loads(body)["access_token"] != access, (st, body)
            print("[PASS] Full OAuth 2.1 DCR -> authorize -> token -> /mcp -> refresh")

            # 6. /web/ console login & dashboard
            st, hdrs, html = req(18765, "GET", "/web/")
            assert st == 200 and "Audit Login" in html, (st, html)
            st, hdrs, _ = req(18765, "POST", "/web/login", body=urllib.parse.urlencode({"password": owner_pw}), headers={"Content-Type": "application/x-www-form-urlencoded"})
            assert st == 302 and "eh_session=" in hdrs.get("set-cookie", ""), (st, hdrs)
            cookie = hdrs["set-cookie"].split(";")[0]
            st, _, html = req(18765, "GET", "/web/", headers={"Cookie": cookie})
            assert st == 200 and "Recent Tool Calls" in html and "server_info" in html, (st, html)
            assert 'id="live"' in html and "/web/events" in html, (st, html)
            print("[PASS] /web/ login + live dashboard")

            # 6b. /web/events SSE auth gate (do not read the streaming body)
            st, _, _ = req(18765, "GET", "/web/events")
            assert st == 401, (st, _)
            conn = http.client.HTTPConnection("127.0.0.1", 18765, timeout=5)
            conn.request("GET", "/web/events", headers={"Cookie": cookie})
            resp = conn.getresponse()
            assert resp.status == 200 and "text/event-stream" in resp.getheader("content-type", ""), (resp.status, resp.getheaders())
            conn.close()
            print("[PASS] /web/events requires session and streams SSE")

            # 7. doctor reports running
            doc = subprocess.run([str(EXE), "doctor"], env=env, check=True, capture_output=True, text=True).stdout
            assert "running (" in doc, doc
            print("[PASS] doctor reports running server")
        finally:
            proc.kill()
            proc.wait(timeout=5)

    print("ALL PHASE 4 HTTP/OAUTH/WEB CHECKS PASSED")


if __name__ == "__main__":
    main()
