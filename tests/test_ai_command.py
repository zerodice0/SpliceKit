#!/usr/bin/env python3
"""
Comprehensive test suite for Apple Intelligence ai_command.

Tests 120+ natural language queries against the command.ai endpoint,
validates the returned action plans, and reports pass/fail with details.

Usage:
    python3 tests/test_ai_command.py              # run all tests
    python3 tests/test_ai_command.py --group effects  # run one group
    python3 tests/test_ai_command.py --execute    # actually execute actions (will modify timeline!)

Requires: FCP running with SpliceKit injected, bridge on 127.0.0.1:9876
"""

import socket
import json
import sys
import time
import argparse

from ai_command import finishing, timeline, workflows, workspace

# ── Connection ──────────────────────────────────────────────

HOST = "127.0.0.1"
PORT = 9876
_id = 0


def rpc(method, params=None, timeout=90):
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


# ── Test Framework ─────────────────────────────────────────

PASSED = 0
FAILED = 0
ERRORS = 0
RESULTS = []  # (query, status, actions, details)


ENGINE = "standard"  # default to standard mode for action-array tests


def run_test(query, validate_fn, description=""):
    """Run a single ai_command test."""
    global PASSED, FAILED, ERRORS
    label = description or query

    try:
        r = rpc("command.ai", {"query": query, "engine": ENGINE})
    except Exception as e:
        print(f"  ERROR {label}: {e}")
        ERRORS += 1
        RESULTS.append((query, "ERROR", [], str(e)))
        return

    result = r.get("result", r)
    if isinstance(result, dict) and result.get("error"):
        # Check if it's a timeout or AI unavailable — still an error
        err = str(result["error"])
        print(f"  ERROR {label}: {err[:120]}")
        ERRORS += 1
        RESULTS.append((query, "ERROR", [], err))
        return

    actions = result.get("actions", [])
    if not actions:
        print(f"  FAIL  {label}: no actions returned")
        FAILED += 1
        RESULTS.append((query, "FAIL", [], "no actions"))
        return

    ok, detail = validate_fn(actions)
    actions_str = json.dumps(actions, separators=(",", ":"))
    if len(actions_str) > 200:
        actions_str = actions_str[:200] + "..."

    if ok:
        print(f"  OK    {label}")
        PASSED += 1
        RESULTS.append((query, "OK", actions, ""))
    else:
        print(f"  FAIL  {label}: {detail}")
        print(f"         got: {actions_str}")
        FAILED += 1
        RESULTS.append((query, "FAIL", actions, detail))


# ── Test Definitions ───────────────────────────────────────
# Over 120 natural language queries organized by category

# The catalog determines execution and report order.
TESTS = {
    # ── Navigation & Playback ──────────────────────────────
    "navigation": workspace.CASES["navigation"],

    # ── Blade / Cut ────────────────────────────────────────
    "blade": timeline.CASES["blade"],

    # ── Delete / Remove ────────────────────────────────────
    "delete": timeline.CASES["delete"],

    # ── Markers ────────────────────────────────────────────
    "markers": timeline.CASES["markers"],

    # ── Effects ────────────────────────────────────────────
    "effects": finishing.CASES["effects"],

    # ── Transitions ────────────────────────────────────────
    "transitions": finishing.CASES["transitions"],

    # ── Color Correction ──────────────────────────────────
    "color": finishing.CASES["color"],

    # ── Speed / Retime ─────────────────────────────────────
    "speed": timeline.CASES["speed"],

    # ── Titles ─────────────────────────────────────────────
    "titles": finishing.CASES["titles"],

    # ── Audio ──────────────────────────────────────────────
    "audio": finishing.CASES["audio"],

    # ── Selection & Organization ───────────────────────────
    "selection": timeline.CASES["selection"],

    # ── Undo / Redo ────────────────────────────────────────
    "undo": timeline.CASES["undo"],

    # ── View / Timeline UI ─────────────────────────────────
    "view": workspace.CASES["view"],

    # ── Complex Multi-step ─────────────────────────────────
    "complex": workflows.CASES["complex"],

    # ── Preferences / Settings ────────────────────────────
    "preferences": workspace.CASES["preferences"],

    # ── Project Management ────────────────────────────────
    "project": workspace.CASES["project"],

    # ── Trim / Precision Editing ──────────────────────────
    "trim": timeline.CASES["trim"],

    # ── Range / In-Out Points ─────────────────────────────
    "range": timeline.CASES["range"],

    # ── Audio Extended ────────────────────────────────────
    "audio_extended": finishing.CASES["audio_extended"],

    # ── Multicam ──────────────────────────────────────────
    "multicam": timeline.CASES["multicam"],

    # ── Captions / Subtitles ──────────────────────────────
    "captions": finishing.CASES["captions"],

    # ── Rating / Organization ─────────────────────────────
    "rating": workspace.CASES["rating"],

    # ── Clip Operations Extended ──────────────────────────
    "clip_ops": timeline.CASES["clip_ops"],

    # ── View / UI Toggles ─────────────────────────────────
    "view_extended": workspace.CASES["view_extended"],

    # ── Effects Extended ──────────────────────────────────
    "effects_extended": finishing.CASES["effects_extended"],

    # ── Speed Extended ────────────────────────────────────
    "speed_extended": timeline.CASES["speed_extended"],

    # ── Auditions ─────────────────────────────────────────
    "auditions": timeline.CASES["auditions"],

    # ── Keywords ──────────────────────────────────────────
    "keywords": workspace.CASES["keywords"],

    # ── Find / Search ─────────────────────────────────────
    "find": workspace.CASES["find"],

    # ── Reveal / Location ─────────────────────────────────
    "reveal": workspace.CASES["reveal"],

    # ── Transform / Spatial ───────────────────────────────
    "transform": finishing.CASES["transform"],

    # ── Voiceover / Recording ─────────────────────────────
    "voiceover": finishing.CASES["voiceover"],

    # ── Color Extended ────────────────────────────────────
    "color_extended": finishing.CASES["color_extended"],

    # ── Roles ─────────────────────────────────────────────
    "roles": workspace.CASES["roles"],

    # ── Complex Multi-step Extended ───────────────────────
    "complex_extended": workflows.CASES["complex_extended"],

    # ── Transitions Extended ──────────────────────────────
    "transitions_extended": finishing.CASES["transitions_extended"],

    # ── Edit Modes ────────────────────────────────────────
    "edit_modes": timeline.CASES["edit_modes"],

    # ── Background Tasks / Window ─────────────────────────
    "window": workspace.CASES["window"],

    # ── Edge Cases / Tricky Phrasings ─────────────────────
    "edge_cases": workflows.CASES["edge_cases"],
}

# ── Main ───────────────────────────────────────────────────

def main():
    global ENGINE
    parser = argparse.ArgumentParser(description="Test Apple Intelligence ai_command")
    parser.add_argument("--group", help="Run only this test group")
    parser.add_argument("--execute", action="store_true", help="Actually execute actions (modifies timeline!)")
    parser.add_argument("--query", help="Run a single query")
    parser.add_argument("--engine", default="standard", choices=["standard", "agentic", "gemma"],
                        help="AI engine to use (default: standard)")
    args = parser.parse_args()
    ENGINE = args.engine

    # Check bridge
    print("Checking bridge connection...")
    try:
        r = rpc("bridge.status")
        res = r.get("result", r)
        print(f"Connected: FCP {res.get('fcp_version', '?')} / SpliceKit {res.get('splicekit_version', '?')}\n")
    except Exception as e:
        print(f"Cannot connect to bridge: {e}")
        sys.exit(1)

    # Single query mode
    if args.query:
        print(f"Testing: {args.query}")
        r = rpc("command.ai", {"query": args.query})
        result = r.get("result", r)
        print(json.dumps(result, indent=2))
        return

    start = time.time()

    # Run tests
    groups = TESTS if not args.group else {args.group: TESTS.get(args.group, [])}
    total_tests = sum(len(tests) for tests in groups.values())
    print(f"Running {total_tests} tests across {len(groups)} groups...\n")

    for group_name, tests in groups.items():
        if not tests:
            print(f"Unknown group: {group_name}")
            continue
        print(f"[{group_name}] ({len(tests)} tests)")
        for query, validator, desc in tests:
            run_test(query, validator, desc)
        print()

    elapsed = time.time() - start

    # Summary
    print("=" * 60)
    print(f"RESULTS: {PASSED} passed, {FAILED} failed, {ERRORS} errors")
    print(f"Total: {PASSED + FAILED + ERRORS} tests in {elapsed:.1f}s")
    print(f"Average: {elapsed / max(PASSED + FAILED + ERRORS, 1):.1f}s per test")
    print("=" * 60)

    # Show failures
    failures = [(q, s, a, d) for q, s, a, d in RESULTS if s != "OK"]
    if failures:
        print(f"\nFailed/Error tests ({len(failures)}):")
        for query, status, actions, detail in failures:
            print(f"  [{status}] \"{query}\": {detail}")
            if actions:
                print(f"         actions: {json.dumps(actions, separators=(',',':'))[:200]}")

    sys.exit(1 if FAILED + ERRORS > 0 else 0)


if __name__ == "__main__":
    main()
