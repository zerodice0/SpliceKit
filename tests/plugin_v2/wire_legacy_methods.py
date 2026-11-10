#!/usr/bin/env python3
"""Exercise the production general-method registry through the inherited-FD helper."""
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
missing = object()


def rpc(method, params=missing):
    request = {"jsonrpc": "2.0", "id": len(frames) + 1, "method": method}
    if params is not missing:
        request["params"] = params
    left.sendall(json.dumps(request).encode() + b"\n")
    line = reader.readline()
    assert line, "helper closed before response"
    response = json.loads(line)
    frames.append({"sent": request, "received": response})
    assert response["jsonrpc"] == "2.0" and response["id"] == request["id"]
    return response


try:
    prefix = "legacy.registry"
    fixture = root / "legacy-method-fixture.dylib"
    loaded = rpc("debug.loadPlugin", {"action": "load", "mode": "pinnedV2", "path": str(fixture),
                                    "pluginId": prefix, "dataPath": str(root)})
    assert set(loaded) == {"jsonrpc", "id", "result"}, loaded
    receipt = loaded["result"]
    assert receipt["imageIdentity"]["sha256"] == hashlib.sha256(fixture.read_bytes()).hexdigest()
    assert receipt["providerImageIdentity"]["sha256"] == hashlib.sha256((root / "libPluginV2Harness.dylib").read_bytes()).hexdigest()
    first = rpc(prefix + ".accumulate", {"value": 4})["result"]
    assert first == {"total": 4, "calls": 1, "checksum": 49, "paramsCount": 1}, first
    second = rpc(prefix + ".accumulate", {"value": 7})["result"]
    assert second == {"total": 11, "calls": 2, "checksum": 70, "paramsCount": 1}, second
    normalized = rpc(prefix + ".accumulate", ["not-a-dictionary"])["result"]
    assert normalized == {"total": 11, "calls": 3, "checksum": 70, "paramsCount": 0}, normalized
    omitted = rpc(prefix + ".accumulate")["result"]
    assert omitted == {"total": 11, "calls": 4, "checksum": 70, "paramsCount": 0}, omitted
    scalar = rpc(prefix + ".scalarError")
    assert set(scalar) == {"jsonrpc", "id", "error"} and scalar["error"]["code"] == -32000, scalar
    assert isinstance(scalar["error"]["message"], str), scalar
    dictionary = rpc(prefix + ".dictionaryError")
    assert set(dictionary) == {"jsonrpc", "id", "result"}, dictionary
    assert dictionary["result"]["error"]["code"] == 23, dictionary
    methods = rpc("plugin.listMethods")["result"]
    catalog = {entry["name"]: entry for entry in methods["methods"]}
    assert catalog[prefix + ".accumulate"]["copyMarker"] == "registered", catalog
    assert catalog[prefix + ".owned"]["readOnly"] is True, catalog
    owned = rpc(prefix + ".owned")["result"]
    assert owned["route"] == "owned", owned
    assert owned["identity"]["ownerId"] == receipt["ownerId"], owned
    assert owned["identity"]["runtimeGeneration"] == receipt["runtimeGeneration"], owned
    retired = rpc(prefix + ".retire")["result"]
    assert retired["retiredAtTotal"] == 11, retired
    gone = rpc(prefix + ".retire")
    assert set(gone) == {"jsonrpc", "id", "error"} and gone["error"]["code"] == -32601, gone
    child = rpc(prefix + ".spawned")["result"]
    assert child["derived"] == 114, child
    catalog = {entry["name"]: entry for entry in rpc("plugin.listMethods")["result"]["methods"]}
    assert prefix + ".retire" not in catalog and prefix + ".spawned" in catalog, catalog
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
    print(json.dumps({"case": "legacy-methods-wire", "status": "passed" if passed and helper.returncode == 0 else "failed",
                      "command": command, "helperExit": helper.returncode,
                      "helperOutput": helper_output.decode(errors="replace"), "frames": frames}), flush=True)
assert passed and helper.returncode == 0
