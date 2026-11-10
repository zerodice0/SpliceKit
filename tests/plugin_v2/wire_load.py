#!/usr/bin/env python3
"""Exercise canonical loader envelopes through the real inherited-FD helper."""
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

def request(request_id, params):
    outgoing = {"jsonrpc": "2.0", "id": request_id, "method": "debug.loadPlugin", "params": params}
    left.sendall(json.dumps(outgoing).encode() + b"\n")
    line = reader.readline()
    assert line, "helper closed before loader response (legacy fallback traps)"
    incoming = json.loads(line)
    frames.append({"sent": outgoing, "received": incoming})
    assert incoming["id"] == request_id and incoming["jsonrpc"] == "2.0"
    return incoming

def error(response, code):
    assert set(response) == {"jsonrpc", "id", "error"}, response
    assert response["error"]["code"] == -32000, response
    assert isinstance(response["error"]["message"], str), response
    assert response["error"]["data"] == {"domain": "SpliceKit.PluginV2", "code": code}, response

try:
    params = {"action": "load", "mode": "pinnedV2", "path": str(root / "fixture1.dylib"),
              "pluginId": "wire.one", "dataPath": str(root)}
    success = request(1, params)
    assert set(success) == {"jsonrpc", "id", "result"}, success
    receipt = success["result"]
    assert receipt["abiVersion"] == 2 and receipt["pinPolicy"] == "processLifetime"
    assert receipt["imageIdentity"]["sha256"] == hashlib.sha256((root / "fixture1.dylib").read_bytes()).hexdigest()
    assert receipt["providerImageIdentity"]["sha256"] == hashlib.sha256((root / "libPluginV2Harness.dylib").read_bytes()).hexdigest()
    error(request(2, params), 2)
    missing_key = dict(params)
    del missing_key["dataPath"]
    error(request(3, missing_key), 1)
    error(request(4, dict(params, extra=True)), 1)
    error(request(5, dict(params, mode="unsupported")), 1)
    error(request(6, dict(params, path=str(root / "missing-image.dylib"), pluginId="wire.missing")), 4)
    error(request(7, dict(params, path=str(root / "fixture3.dylib"), pluginId="wire.failed")), 6)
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
    print(json.dumps({"case": "load-wire", "status": "passed" if passed and helper.returncode == 0 else "failed",
                      "command": command, "helperExit": helper.returncode,
                      "helperOutput": helper_output.decode(errors="replace"), "frames": frames}), flush=True)
assert passed and helper.returncode == 0
