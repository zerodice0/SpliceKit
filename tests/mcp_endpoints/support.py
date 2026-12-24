"""RPC connection and assertions shared across the live endpoint cases."""

import socket
import json

# ── Connection ──────────────────────────────────────────────

HOST = "127.0.0.1"
PORT = 9876
_id = 0


def rpc(method, params=None, timeout=10):
    """Send a JSON-RPC request and return the parsed response."""
    global _id
    _id += 1
    req = {"jsonrpc": "2.0", "method": method, "id": _id}
    if params:
        req["params"] = params
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect((HOST, PORT))
    s.sendall((json.dumps(req) + "\n").encode())
    data = b""
    while b"\n" not in data:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    s.close()
    return json.loads(data.decode().strip())


# ── Test helpers ────────────────────────────────────────────

PASSED = 0
FAILED = 0
SKIPPED = 0
VERBOSE = False


def _res(r):
    """Extract result from response."""
    return r.get("result", r)


def ok(name, r, check=None):
    global PASSED, FAILED
    res = _res(r)
    err = None
    if isinstance(res, dict):
        err = res.get("error")
    if isinstance(r.get("error"), dict):
        err = r["error"].get("message", r["error"])

    if err:
        print(f"  FAIL  {name}: {str(err)[:150]}")
        FAILED += 1
        return False

    display = str(res)[:180]
    if check and not check(r):
        print(f"  FAIL  {name}: check failed — {display}")
        FAILED += 1
        return False

    if VERBOSE:
        print(f"  OK    {name}: {display}")
    else:
        print(f"  OK    {name}")
    PASSED += 1
    return True


def expect_error(name, r, substring=None):
    global PASSED, FAILED
    res = _res(r)
    err = None
    if isinstance(res, dict):
        err = res.get("error")
    if isinstance(r.get("error"), dict):
        err = r["error"].get("message", r["error"])
    if isinstance(r.get("error"), str):
        err = r["error"]

    if err:
        if substring and substring.lower() not in str(err).lower():
            print(f"  FAIL  {name}: expected '{substring}' in error, got: {str(err)[:120]}")
            FAILED += 1
            return
        print(f"  OK    {name}: (expected error)")
        PASSED += 1
    else:
        print(f"  FAIL  {name}: expected error but got success — {str(res)[:100]}")
        FAILED += 1


def skip(name, reason=""):
    global SKIPPED
    print(f"  SKIP  {name}{' — ' + reason if reason else ''}")
    SKIPPED += 1
