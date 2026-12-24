#!/usr/bin/env python3
"""
Comprehensive test suite for all SpliceKit MCP endpoints.

Tests every JSON-RPC endpoint exposed by the ObjC server to verify:
1. The endpoint responds (no Method not found)
2. The response has the expected structure
3. Error cases return proper error messages

Usage:
    python3 tests/test_mcp_endpoints.py              # run all tests
    python3 tests/test_mcp_endpoints.py --group debug # run only debug tests
    python3 tests/test_mcp_endpoints.py --verbose     # show all responses

Requires: FCP running with SpliceKit injected, bridge on 127.0.0.1:9876
"""

import argparse
import sys

from mcp_endpoints import support
from mcp_endpoints.diagnostics import (
    test_debug_breakpoint,
    test_debug_config,
    test_debug_crash,
    test_debug_eval,
    test_debug_framerate,
    test_debug_notification,
    test_debug_plugin,
    test_debug_runtime,
    test_debug_threads,
    test_debug_trace,
    test_debug_watch,
)
from mcp_endpoints.editing import (
    test_background_render,
    test_beats,
    test_browser,
    test_command,
    test_dialog,
    test_dual_timeline,
    test_effects,
    test_fcpxml,
    test_flexmusic,
    test_inspector,
    test_livecam,
    test_menu,
    test_montage,
    test_new_actions,
    test_object,
    test_options,
    test_playback,
    test_project,
    test_roles,
    test_rpc_batch,
    test_scene,
    test_share,
    test_stabilize,
    test_system,
    test_timeline,
    test_timeline_direct,
    test_titles,
    test_tool,
    test_transcript,
    test_transitions,
    test_url_import,
    test_view,
    test_viewer,
)
from mcp_endpoints.support import _res, rpc



# ── Run ─────────────────────────────────────────────────────

TEST_GROUPS = {
    "system": test_system,
    "rpc_batch": test_rpc_batch,
    "timeline": test_timeline,
    "timeline_direct": test_timeline_direct,
    "playback": test_playback,
    "effects": test_effects,
    "transitions": test_transitions,
    "fcpxml": test_fcpxml,
    "url_import": test_url_import,
    "inspector": test_inspector,
    "menu": test_menu,
    "tool": test_tool,
    "view": test_view,
    "viewer": test_viewer,
    "roles": test_roles,
    "share": test_share,
    "project": test_project,
    "object": test_object,
    "dialog": test_dialog,
    "command": test_command,
    "dual_timeline": test_dual_timeline,
    "scene": test_scene,
    "beats": test_beats,
    "browser": test_browser,
    "titles": test_titles,
    "stabilize": test_stabilize,
    "transcript": test_transcript,
    "livecam": test_livecam,
    "options": test_options,
    "flexmusic": test_flexmusic,
    "montage": test_montage,
    "debug_config": test_debug_config,
    "debug_framerate": test_debug_framerate,
    "debug_runtime": test_debug_runtime,
    "debug_breakpoint": test_debug_breakpoint,
    "debug_trace": test_debug_trace,
    "debug_watch": test_debug_watch,
    "debug_crash": test_debug_crash,
    "debug_threads": test_debug_threads,
    "debug_eval": test_debug_eval,
    "debug_plugin": test_debug_plugin,
    "debug_notification": test_debug_notification,
    "new_actions": test_new_actions,
}


def main():
    parser = argparse.ArgumentParser(description="Test SpliceKit MCP endpoints")
    parser.add_argument("--group", help="Run only this test group")
    parser.add_argument("--verbose", "-v", action="store_true", help="Show all responses")
    args = parser.parse_args()
    support.VERBOSE = args.verbose

    # Verify connection
    try:
        r = rpc("system.version", timeout=3)
        ver = _res(r).get("splicekit_version", "?")
        pid = _res(r).get("pid", "?")
        print(f"Connected to SpliceKit {ver} (FCP pid {pid})")
    except Exception as e:
        print(f"Cannot connect to SpliceKit: {e}")
        print("Make sure modded FCP is running with SpliceKit injected.")
        sys.exit(1)

    print("=" * 60)
    print("SpliceKit Endpoint Test Suite")
    print("=" * 60)

    if args.group:
        if args.group in TEST_GROUPS:
            TEST_GROUPS[args.group]()
        else:
            print(f"Unknown group: {args.group}")
            print(f"Available: {', '.join(TEST_GROUPS.keys())}")
            sys.exit(1)
    else:
        for group_fn in TEST_GROUPS.values():
            group_fn()

    print("\n" + "=" * 60)
    total = support.PASSED + support.FAILED
    print(f"Results: {support.PASSED} passed, {support.FAILED} failed, {support.SKIPPED} skipped, {total} total")
    if support.FAILED == 0:
        print("ALL TESTS PASSED")
    print("=" * 60)
    sys.exit(1 if support.FAILED > 0 else 0)


if __name__ == "__main__":
    main()
