#!/usr/bin/env python3
"""Build and exercise the production v2 boundary without loading FCP or its SDK."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time

CASES = ("loader", "contexts", "events", "framing", "status", "provider-pin", "load-wire",
         "legacy-methods-wire", "init-rollback-wire", "transport-wire")
parser = argparse.ArgumentParser()
parser.add_argument("--output", required=True, type=Path)
parser.add_argument("--case", action="append", choices=CASES)
args = parser.parse_args()
cases = args.case or CASES
out = args.output.resolve()
if str(out).startswith(("/tmp/", "/private/tmp/")):
    parser.error("use a helper-managed agent-work output directory")
out.mkdir(parents=True, exist_ok=True)
repo = Path(__file__).resolve().parents[2]
tests = repo / "tests/plugin_v2"
run = out / ("run-" + str(time.time_ns()))
run.mkdir()
records = []

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def execute(command, label, env=None):
    timed_out = False
    try:
        result = subprocess.run([str(x) for x in command], cwd=repo, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180)
    except subprocess.TimeoutExpired as error:
        timed_out = True
        result = subprocess.CompletedProcess(command, None, error.output or b"")
    log = run / (label + ".log")
    log.write_bytes(result.stdout)
    records.append({"label": label, "command": shlex.join([str(x) for x in command]),
                    "returncode": result.returncode, "timedOut": timed_out, "log": str(log), "logSHA256": digest(log)})
    (run / "results.json").write_text(json.dumps(records, indent=2) + "\n")
    print(label, "FAIL" if timed_out or result.returncode else "PASS", log, flush=True)
    if timed_out or result.returncode:
        print(result.stdout.decode(errors="replace"), flush=True)
        raise SystemExit(124 if timed_out else result.returncode)
    return result.stdout

clang = subprocess.check_output(["xcrun", "--find", "clang"], text=True).strip()
sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
compiler = subprocess.check_output([clang, "--version"], text=True)
(run / "compiler.txt").write_text(compiler)
flags = [clang, "-isysroot", sdk, "-arch", "arm64", "-mmacosx-version-min=14.0", "-fobjc-arc", "-fblocks", "-fmodules",
         "-fmodules-cache-path=" + str(out / "ModuleCache"), "-Wno-nullability-completeness",
         "-Wno-deprecated-declarations", "-I", str(repo / "Sources"),
         "-I", str(repo / "vendor/lua-5.4.7/src"), "-framework", "Foundation", "-framework", "AppKit"]
plugin_v2 = repo / "Sources/PluginV2"
headers = list((repo / "Sources").glob("*.h")) + list(tests.glob("*.h"))
headers.extend(sorted(plugin_v2.glob("*.h")))
lib = out / "libPluginV2Harness.dylib"

def build(output, sources, extra, label, dependencies=()):
    command = flags + extra + [str(p) for p in sources] + ["-o", str(output)]
    inputs = sources + headers + list(dependencies)
    fingerprint = hashlib.sha256((compiler + shlex.join(command) +
        json.dumps({str(p): digest(p) for p in inputs}, sort_keys=True)).encode()).hexdigest()
    stamp = output.with_suffix(output.suffix + ".inputs.json")
    if output.exists() and stamp.exists() and json.loads(stamp.read_text()).get("fingerprint") == fingerprint:
        records.append({"label": label, "reusedIdenticalInputs": True, "outputSHA256": digest(output)})
        return
    execute(command, label)
    stamp.write_text(json.dumps({"fingerprint": fingerprint, "command": shlex.join(command),
        "inputs": {str(p): digest(p) for p in inputs}, "outputSHA256": digest(output)}, indent=2) + "\n")

build(lib, [plugin_v2 / "SpliceKitPluginV2.m", plugin_v2 / "SpliceKitPluginV2Transport.m",
            plugin_v2 / "SpliceKitPluginV2TransportRequests.m",
            repo / "Sources/SpliceKitPluginRegistry.m",
            repo / "Sources/SpliceKitRuntime.m", repo / "Sources/SpliceKitPlugins.m", tests / "Support.m"],
      ["-dynamiclib", "-install_name", str(lib)], "compile-production-boundary")
if any(case not in ("legacy-methods-wire", "init-rollback-wire", "transport-wire") for case in cases):
    for kind in (1, 2, 3):
        build(out / f"fixture{kind}.dylib", [tests / "Fixture.m"],
              ["-dynamiclib", f"-DFIXTURE_KIND={kind}", f"-DFIXTURE_FAIL={int(kind == 3)}", str(lib)],
              f"compile-fixture{kind}", [lib])
    if "status" in cases:
        build(out / "status-fixture.dylib", [tests / "StatusFixture.m"],
              ["-dynamiclib", str(lib)], "compile-status-fixture", [lib])
    build(out / "harness", [tests / "Harness.m"], [str(lib)], "compile-harness", [lib])
if "legacy-methods-wire" in cases or "transport-wire" in cases:
    build(out / "legacy-method-fixture.dylib", [tests / "LegacyMethodFixture.m"],
          ["-dynamiclib", str(lib)], "compile-legacy-method-fixture", [lib])
if "init-rollback-wire" in cases:
    for kind in range(4):
        build(out / f"rollback-fixture{kind}.dylib", [tests / "InitRollbackFixture.m"],
              ["-dynamiclib", f"-DROLLBACK_KIND={kind}", str(lib)],
              f"compile-rollback-fixture{kind}", [lib])
build(out / "plugin-v2-helper", [tests / "Helper.m"], [str(lib)], "compile-integration-helper", [lib])
alias_names = ("alias.dylib", "hardlink.dylib", "copy.dylib", "uuid-alias.dylib") if "loader" in cases else ()
for name in alias_names:
    alias = out / name
    if alias.exists() or alias.is_symlink():
        continue
    if name == "alias.dylib":
        alias.symlink_to(out / "fixture1.dylib")
    elif name == "hardlink.dylib":
        os.link(out / "fixture1.dylib", alias)
    else:
        alias.write_bytes((out / "fixture1.dylib").read_bytes() + (b"uuid-alias" if name == "uuid-alias.dylib" else b""))
for case in cases:
    env = dict(os.environ, SPLICEKIT_FIXTURE_LOG=str(run / (case + "-constructors.log")))
    if case == "legacy-methods-wire":
        command = [sys.executable, str(tests / "wire_legacy_methods.py"), str(out)]
    elif case == "init-rollback-wire":
        command = [sys.executable, str(tests / "wire_init_rollback.py"), str(out)]
    elif case == "transport-wire":
        command = [sys.executable, str(tests / "wire_transport.py"), str(out)]
    elif case == "load-wire":
        command = [sys.executable, str(tests / "wire_load.py"), str(out)]
    else:
        command = [out / "harness", out, case]
    execute(command, "behavior-" + case, env)
execute(["nm", "-gU", lib], "boundary-exports")
(run / "results.json").write_text(json.dumps(records, indent=2) + "\n")
print("Evidence:", run)
