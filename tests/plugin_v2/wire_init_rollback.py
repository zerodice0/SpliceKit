#!/usr/bin/env python3
"""Exercise real init failure rollback, foreign records and namespace reservations."""
import hashlib
import json
from pathlib import Path
import socket
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
left, right = socket.socketpair()
left.settimeout(5)
try:
    command = [str(root / "plugin-v2-helper"), str(right.fileno())]
    helper = subprocess.Popen(command, pass_fds=(right.fileno(),), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
except BaseException:
    left.close()
    raise
finally:
    right.close()
reader = left.makefile("rb")
frames = []
passed = False


def rpc(method, params=None):
    request = {"jsonrpc": "2.0", "id": len(frames) + 1, "method": method, "params": params or {}}
    left.sendall(json.dumps(request).encode() + b"\n")
    line = reader.readline()
    assert line, "helper closed before response"
    response = json.loads(line)
    frames.append({"sent": request, "received": response})
    assert response["jsonrpc"] == "2.0" and response["id"] == request["id"]
    return response


def load(kind):
    return rpc("debug.loadPlugin", {"action": "load", "mode": "pinnedV2",
               "path": str(root / f"rollback-fixture{kind}.dylib"),
               "pluginId": f"rollback.install{kind}", "dataPath": str(root)})


def success_receipt(response, kind):
    assert set(response) == {"jsonrpc", "id", "result"}, response
    receipt = response["result"]
    assert receipt["imageIdentity"]["sha256"] == hashlib.sha256((root / f"rollback-fixture{kind}.dylib").read_bytes()).hexdigest()
    assert receipt["providerImageIdentity"]["sha256"] == hashlib.sha256((root / "libPluginV2Harness.dylib").read_bytes()).hexdigest()
    return receipt


def missing(method):
    response = rpc(method)
    assert set(response) == {"jsonrpc", "id", "error"} and response["error"]["code"] == -32601, response


def check_failure(mode, kind, code, seed_calls, delta):
    failed = load(kind)
    assert set(failed) == {"jsonrpc", "id", "error"}, failed
    assert failed["error"]["code"] == -32000, failed
    assert failed["error"]["data"] == {"domain": "SpliceKit.PluginV2", "code": code}, failed
    for suffix in ("new", "deleted", "reservation-only"):
        missing(f"rollback.{mode}.{suffix}")
    preexisting = rpc("rollback.preexisting", {"delta": delta})["result"]
    assert preexisting == {"value": 31 + delta, "calls": seed_calls}, preexisting
    removed = rpc("rollback.removeExisting", {"delta": 2})["result"]
    assert removed["value"] == 75, removed
    for suffix, base in (("race", 200), ("foreign", 300)):
        value = rpc(f"rollback.{mode}.{suffix}", {"delta": 3})["result"]
        assert value == {"value": base + kind + 3, "foreignThread": True}, value
    entries = rpc("plugin.listMethods")["result"]["methods"]
    catalog = {item["name"]: item for item in entries}
    assert catalog["rollback.preexisting"]["origin"] == "seed", catalog
    assert catalog["rollback.removeExisting"]["origin"] == "seed-remove", catalog
    for suffix in ("new", "deleted", "reservation-only"):
        assert f"rollback.{mode}.{suffix}" not in catalog, catalog
    for suffix in ("race", "foreign"):
        assert catalog[f"rollback.{mode}.{suffix}"]["origin"] == "foreign", catalog


try:
    success_receipt(load(0), 0)
    assert rpc("rollback.preexisting", {"delta": 2})["result"] == {"value": 33, "calls": 1}
    check_failure("no", 1, 6, 2, 5)
    assert rpc("rollback.seed.installOutside", {"stage": "after-no"})["result"]["ordinal"] == 1
    outside = rpc("rollback.outside.after-no", {"delta": 2})["result"]
    assert outside["value"] == 503, outside
    check_failure("throw", 2, 14, 3, 8)
    assert rpc("rollback.outside.after-no", {"delta": 2})["result"]["value"] == 503
    assert rpc("rollback.seed.installOutside", {"stage": "after-throw"})["result"]["ordinal"] == 2
    assert rpc("rollback.outside.after-throw", {"delta": 2})["result"]["value"] == 504
    # A subsequent real entry must begin with no stale thread scope. It claims
    # rolled-back names, while checking foreign/preexisting reservations still deny it.
    receipt = success_receipt(load(3), 3)
    for mode in ("no", "throw"):
        claimed = rpc(f"rollback.{mode}.new", {"value": 4})["result"]
        assert claimed["value"] == 51, claimed
        assert claimed["identity"]["ownerId"] == receipt["ownerId"], claimed
        assert claimed["identity"]["runtimeGeneration"] == receipt["runtimeGeneration"], claimed
    assert rpc("rollback.probe.general", {"value": 7})["result"] == {"value": 35, "calls": 1}
    assert rpc("rollback.probe.general", {"value": 9})["result"] == {"value": 45, "calls": 2}
    passed = True
finally:
    reader.close()
    left.close()
    try:
        helper_output, _ = helper.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        helper.kill()
        helper_output, _ = helper.communicate()
        passed = False
    print(json.dumps({"case": "init-rollback-wire", "status": "passed" if passed and helper.returncode == 0 else "failed",
                      "command": command, "helperExit": helper.returncode,
                      "helperOutput": helper_output.decode(errors="replace"), "frames": frames}), flush=True)
assert passed and helper.returncode == 0
