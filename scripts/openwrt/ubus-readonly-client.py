#!/usr/bin/env python3
"""Read-only ubus JSON-RPC client for an appliance with an rpcd login + read-only ACL.

Env:
  ROUTER_UBUS_URL       required, e.g. http://192.168.1.1/ubus
                        (GL.iNet 4.x LuCI listens on :8080 -> http://<gateway>:8080/ubus)
  ROUTER_UBUS_USER      default hermes
  ROUTER_UBUS_PASSWORD  required for call/selftest

Usage:
  ubus-readonly-client.py list
  ubus-readonly-client.py logs [N]
  ubus-readonly-client.py call <object> <method> ['{"json":args}']
  ubus-readonly-client.py selftest

selftest uses only non-mutating probes: reads that should work, plus `uci set` on a
nonexistent config and `file exec "true"` as denial checks. It never calls
`system reboot` or writes real config -- a false positive there would be destructive.

Exit codes: 0 all checks passed, 1 a check failed, 2 usage/env error.
"""
import json
import os
import sys
import urllib.request

URL = os.environ.get("ROUTER_UBUS_URL") or ""
USER = os.environ.get("ROUTER_UBUS_USER", "hermes")
PW = os.environ.get("ROUTER_UBUS_PASSWORD")
ZERO = "0" * 32

def die(msg, code=2):
    print(msg, file=sys.stderr)
    sys.exit(code)


if not URL:
    die("ROUTER_UBUS_URL is not set (e.g. http://192.168.1.1/ubus "
        "or http://<gateway>:8080/ubus on GL.iNet 4.x)")

# ubus status codes (ubusmsg.h order)
STATUS = {
    0: "OK", 1: "INVALID_COMMAND", 2: "INVALID_ARGUMENT", 3: "METHOD_NOT_FOUND",
    4: "NOT_FOUND", 5: "NO_DATA", 6: "PERMISSION_DENIED", 7: "TIMEOUT",
}


def post(payload, timeout=15):
    req = urllib.request.Request(
        URL, data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"}
    )
    return json.loads(urllib.request.urlopen(req, timeout=timeout).read())


def login():
    if not PW:
        die("ROUTER_UBUS_PASSWORD is not set")
    r = post({"jsonrpc": "2.0", "id": 1, "method": "call",
              "params": [ZERO, "session", "login", {"username": USER, "password": PW}]})
    res = r.get("result")
    if not (isinstance(res, list) and len(res) == 2 and isinstance(res[1], dict)
            and "ubus_rpc_session" in res[1]):
        die("login failed: " + json.dumps(r))
    return res[1]["ubus_rpc_session"]


def call(obj, meth, args=None, sid=None):
    sid = sid or login()
    args = dict(args or {})
    # logd's read defaults to streaming mode, which the /ubus JSON bridge cannot
    # deliver: status 0 with no payload. Force non-streaming or logs look empty.
    if obj == "log" and meth == "read" and "stream" not in args:
        args["stream"] = False
    return post({"jsonrpc": "2.0", "id": 1, "method": "call",
                 "params": [sid, obj, meth, args]})


def denial(r):
    """Return (ok, detail): ok only when the call was explicitly denied.

    A denial PASS must be ubus status 6 (PERMISSION_DENIED) or JSON-RPC -32002
    (Access denied). NOT_FOUND / METHOD_NOT_FOUND (status 4/3) mean the probe
    hit a nonexistent config or method, not that the ACL refused it.
    """
    if "error" in r:
        e = r["error"]
        code = e.get("code")
        return code == -32002, f"jsonrpc {code} {e.get('message')}"
    res = r.get("result")
    if isinstance(res, list) and res and isinstance(res[0], int):
        st = res[0]
        return st == 6, f"ubus status {st} ({STATUS.get(st, '?')})"
    return False, "unrecognised response: " + json.dumps(r)[:120]


def outcome(r):
    """Normalise both denial shapes into (ok, detail)."""
    if "error" in r:
        e = r["error"]
        return False, f"jsonrpc {e.get('code')} {e.get('message')}"
    res = r.get("result")
    if isinstance(res, list) and res:
        st = res[0]
        if isinstance(st, int) and st != 0:
            return False, f"ubus status {st} ({STATUS.get(st, '?')})"
        payload = res[1] if len(res) > 1 else None
        if payload in (None, {}, []):
            return True, "OK but EMPTY payload"
        return True, f"OK ({len(json.dumps(payload))} bytes)"
    return False, "unrecognised response: " + json.dumps(r)[:120]


REQUIRED = [
    ("system", "board", {}),
    ("system", "info", {}),
    # call() forces stream:false; without it this returns an empty payload and the
    # check would pass vacuously
    ("log", "read", {"lines": 5}),
]

EXPECT_DENIED = [
    # ACL check runs before config lookup -> safe even if wrongly permitted
    ("uci", "set", {"config": "nonexistent_xyz", "section": "a", "values": {"b": "c"}}),
    ("file", "exec", {"command": "true"}),
]


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    cmd = sys.argv[1]
    if cmd == "list":
        r = post({"jsonrpc": "2.0", "id": 1, "method": "list", "params": {}})
        print(json.dumps(r.get("result", r), indent=2))
        return 0
    if cmd == "logs":
        try:
            n = int(sys.argv[2]) if len(sys.argv) > 2 else 200
        except ValueError:
            die("logs: N must be an integer (lines of the log ring)")
        r = call("log", "read", {"lines": n})
        res = r.get("result", [])
        if len(res) > 1 and isinstance(res[1], dict):
            for e in res[1].get("log", []):
                print(e.get("msg", ""))
        else:
            print(json.dumps(r, indent=2))
            return 1
        return 0
    if cmd == "call":
        if len(sys.argv) < 4:
            print(__doc__)
            return 2
        try:
            args = json.loads(sys.argv[4]) if len(sys.argv) > 4 else {}
        except json.JSONDecodeError as exc:
            die(f"call: invalid JSON args: {exc}")
        print(json.dumps(call(sys.argv[2], sys.argv[3], args), indent=2))
        return 0
    if cmd == "selftest":
        sid = login()
        print(f"login: OK as {USER}")
        failed = 0
        for obj, meth, args in REQUIRED:
            r = call(obj, meth, args, sid)
            ok, detail = outcome(r)
            if ok and "EMPTY" in detail:
                ok, detail = False, detail + " -> a read that returns nothing is a FAILED read"
            elif ok and obj == "log" and meth == "read":
                # {"log": []} is a non-empty dict payload but not a real read:
                # a fresh/just-cleared ring must fail the same way.
                res = r.get("result") or []
                payload = res[1] if len(res) > 1 else {}
                if not (isinstance(payload, dict) and payload.get("log")):
                    ok, detail = False, "empty log ring -> a read that returns nothing is a FAILED read"
            print(f"  {'PASS' if ok else 'FAIL'}  {obj}.{meth}: {detail}")
            failed += 0 if ok else 1
        for obj, meth, args in EXPECT_DENIED:
            r = call(obj, meth, args, sid)
            denied, detail = denial(r)
            print(f"  {'PASS' if denied else 'FAIL'}  {obj}.{meth} denied: {detail}")
            failed += 0 if denied else 1
        print("RESULT:", "all checks passed" if failed == 0 else f"{failed} check(s) failed")
        return 0 if failed == 0 else 1
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
