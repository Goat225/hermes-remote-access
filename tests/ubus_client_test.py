#!/usr/bin/env python3
"""Mock-server tests for scripts/openwrt/ubus-readonly-client.py.

No router needed: starts a local HTTP server that answers the /ubus JSON-RPC
calls the client makes and runs the client's `selftest` against it.

Locks in the denial gate: only an explicit access denial (ubus status 6 or
JSON-RPC -32002) counts as a PASS. A permissive ACL that returns NOT_FOUND (4)
or METHOD_NOT_FOUND (3) must make selftest fail.
"""
import http.server
import json
import os
import subprocess
import sys
import threading
import unittest
from pathlib import Path

CLIENT = Path(__file__).resolve().parent.parent / "scripts" / "openwrt" / "ubus-readonly-client.py"


class Handler(http.server.BaseHTTPRequestHandler):
    mode = "strict"

    def log_message(self, format, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        req = json.loads(self.rfile.read(length) or b"{}")
        params = req.get("params") or []
        obj = params[1] if len(params) > 1 else None
        meth = params[2] if len(params) > 2 else None

        if obj == "session" and meth == "login":
            resp = {"jsonrpc": "2.0", "id": 1, "result": [0, {"ubus_rpc_session": "0" * 32}]}
        elif obj == "system" and meth in ("board", "info"):
            resp = {"jsonrpc": "2.0", "id": 1, "result": [0, {"ok": True}]}
        elif obj == "log" and meth == "read":
            if self.mode == "emptylog":
                resp = {"jsonrpc": "2.0", "id": 1, "result": [0, {"log": []}]}
            else:
                resp = {"jsonrpc": "2.0", "id": 1, "result": [0, {"log": [{"msg": "mock"}]}]}
        elif obj == "uci" and meth == "set":
            if self.mode == "permissive":
                resp = {"jsonrpc": "2.0", "id": 1, "result": [4]}  # NOT_FOUND
            else:
                resp = {"jsonrpc": "2.0", "id": 1, "error": {"code": -32002, "message": "Access denied"}}
        elif obj == "file" and meth == "exec":
            if self.mode == "permissive":
                resp = {"jsonrpc": "2.0", "id": 1, "result": [3]}  # METHOD_NOT_FOUND
            else:
                resp = {"jsonrpc": "2.0", "id": 1, "result": [6]}  # PERMISSION_DENIED
        else:
            resp = {"jsonrpc": "2.0", "id": 1, "error": {"code": -32601, "message": "unexpected call"}}

        body = json.dumps(resp).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class MockServer:
    def __init__(self, mode):
        handler = type("ModeHandler", (Handler,), {"mode": mode})
        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}/ubus"

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)


def run_selftest(url):
    env = dict(os.environ, ROUTER_UBUS_URL=url, ROUTER_UBUS_USER="hermes",
               ROUTER_UBUS_PASSWORD="mock")
    return subprocess.run([sys.executable, str(CLIENT), "selftest"],
                          env=env, capture_output=True, text=True, timeout=30)


class DenialGateTest(unittest.TestCase):
    def test_explicit_denials_pass(self):
        # strict mode: uci.set returns JSON-RPC -32002, file.exec returns ubus status 6
        with MockServer("strict") as srv:
            r = run_selftest(srv.url)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("RESULT: all checks passed", r.stdout)

    def test_permissive_acl_fails(self):
        # a wrong ACL returns NOT_FOUND / METHOD_NOT_FOUND, not a denial
        with MockServer("permissive") as srv:
            r = run_selftest(srv.url)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("FAIL  uci.set denied", r.stdout)
        self.assertIn("FAIL  file.exec denied", r.stdout)
        self.assertIn("RESULT: 2 check(s) failed", r.stdout)

    def test_empty_log_ring_fails(self):
        # {"log": []} is a non-empty dict payload but not a real read
        with MockServer("emptylog") as srv:
            r = run_selftest(srv.url)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("FAIL  log.read", r.stdout)
        self.assertIn("RESULT: 1 check(s) failed", r.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
