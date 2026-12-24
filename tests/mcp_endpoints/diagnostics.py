"""Live runtime diagnostics endpoint cases."""

from functools import partial

from .support import _res, connect, expect_error, ok, rpc, skip


# ── Debug endpoints ─────────────────────────────────────────

def test_debug_config():
    print("\n[debug.config]")
    ok("getConfig", rpc("debug.getConfig"),
       lambda r: "timeline_debug" in str(r))
    ok("setConfig", rpc("debug.setConfig", {"key": "TLKShowRenderBar", "value": "true"}))
    r = rpc("debug.resetConfig", {"scope": "tlk"})
    if "error" in str(r) and "background thread" in str(r):
        skip("resetConfig (tlk)", "TLK reload requires main thread")
    else:
        ok("resetConfig (tlk)", r)
    ok("enablePreset", rpc("debug.enablePreset", {"preset": "all_off"}))


def test_debug_framerate():
    print("\n[debug.framerate]")
    ok("start", rpc("debug.startFramerateMonitor", {"interval": 5.0}))
    ok("stop", rpc("debug.stopFramerateMonitor"))


def test_debug_runtime():
    print("\n[debug.runtime]")
    ok("listLoadedImages", rpc("debug.listLoadedImages"),
       lambda r: _res(r).get("count", 0) > 0)
    ok("getNotificationNames", rpc("debug.getNotificationNames"))
    ok("dumpRuntimeMetadata", rpc("debug.dumpRuntimeMetadata", {"binary": "Flexo", "classesOnly": True}))
    ok("getImageSymbols", rpc("debug.getImageSymbols", {"binary": "Flexo", "limit": 5}))
    ok("getImageSections", rpc("debug.getImageSections", {"binary": "Flexo"}))


def test_debug_breakpoint():
    # Breakpoints last as long as the connection that set them.
    with connect() as sock:
        _test_debug_breakpoint(partial(rpc, sock=sock))


def _test_debug_breakpoint(rpc):
    print("\n[debug.breakpoint]")
    rpc("debug.breakpoint", {"action": "removeAll"})

    ok("list (empty)", rpc("debug.breakpoint", {"action": "list"}),
       lambda r: _res(r).get("count") == 0)
    ok("add", rpc("debug.breakpoint", {
        "action": "add", "className": "NSApplication", "selector": "isActive"
    }), lambda r: "swizzle" in str(r))
    ok("list (1)", rpc("debug.breakpoint", {"action": "list"}),
       lambda r: _res(r).get("count") == 1)
    ok("disable", rpc("debug.breakpoint", {
        "action": "disable", "className": "NSApplication", "selector": "isActive"
    }))
    ok("inspect (not paused)", rpc("debug.breakpoint", {"action": "inspect"}),
       lambda r: _res(r).get("paused") == False)
    ok("enable", rpc("debug.breakpoint", {
        "action": "enable", "className": "NSApplication", "selector": "isActive"
    }))
    ok("remove", rpc("debug.breakpoint", {
        "action": "remove", "className": "NSApplication", "selector": "isActive"
    }))

    # Conditional + hitCount + oneShot
    ok("add conditional", rpc("debug.breakpoint", {
        "action": "add", "className": "NSApplication", "selector": "isActive",
        "condition": "isHidden", "hitCount": 10, "oneShot": True
    }))
    ok("removeAll", rpc("debug.breakpoint", {"action": "removeAll"}))

    # Multi-arg method
    ok("add multi-arg", rpc("debug.breakpoint", {
        "action": "add", "className": "PEAppController",
        "selector": "application:openFile:"
    }), lambda r: "swizzle" in str(r))
    ok("removeAll cleanup", rpc("debug.breakpoint", {"action": "removeAll"}))

    # Error cases
    expect_error("continue (not paused)", rpc("debug.breakpoint", {"action": "continue"}), "Not paused")
    expect_error("step (not paused)", rpc("debug.breakpoint", {"action": "step"}), "Not paused")
    expect_error("bad class", rpc("debug.breakpoint", {
        "action": "add", "className": "ZZZZZ", "selector": "x"
    }), "not found")
    expect_error("bad selector", rpc("debug.breakpoint", {
        "action": "add", "className": "NSApplication", "selector": "zzz999:"
    }), "not found")
    expect_error("missing params", rpc("debug.breakpoint", {"action": "add"}), "required")


def test_debug_trace():
    print("\n[debug.traceMethod]")
    rpc("debug.traceMethod", {"action": "removeAll"})
    rpc("debug.traceMethod", {"action": "clearLog"})

    ok("list (empty)", rpc("debug.traceMethod", {"action": "list"}),
       lambda r: _res(r).get("count") == 0)
    ok("add", rpc("debug.traceMethod", {
        "action": "add", "className": "NSApplication", "selector": "isActive"
    }), lambda r: "swizzle" in str(r))
    ok("list (1)", rpc("debug.traceMethod", {"action": "list"}),
       lambda r: _res(r).get("count") == 1)
    ok("getLog", rpc("debug.traceMethod", {"action": "getLog", "limit": 5}),
       lambda r: "log" in str(r))
    ok("remove", rpc("debug.traceMethod", {
        "action": "remove", "className": "NSApplication", "selector": "isActive"
    }))
    ok("clearLog", rpc("debug.traceMethod", {"action": "clearLog"}))
    ok("removeAll", rpc("debug.traceMethod", {"action": "removeAll"}))


def test_debug_watch():
    print("\n[debug.watch]")
    rpc("debug.watch", {"action": "removeAll"})

    ok("list (empty)", rpc("debug.watch", {"action": "list"}),
       lambda r: _res(r).get("count") == 0)
    ok("add", rpc("debug.watch", {
        "action": "add", "className": "NSApplication", "keyPath": "mainWindow"
    }), lambda r: "watching" in str(r))
    ok("list (1)", rpc("debug.watch", {"action": "list"}),
       lambda r: _res(r).get("count") == 1)
    ok("removeAll", rpc("debug.watch", {"action": "removeAll"}))
    expect_error("missing keyPath", rpc("debug.watch", {
        "action": "add", "className": "NSApplication"
    }), "keyPath")


def test_debug_crash():
    print("\n[debug.crashHandler]")
    ok("install", rpc("debug.crashHandler", {"action": "install"}))
    ok("status", rpc("debug.crashHandler", {"action": "status"}),
       lambda r: _res(r).get("installed") == True)
    ok("getLog", rpc("debug.crashHandler", {"action": "getLog"}),
       lambda r: "crashes" in str(r))
    ok("clearLog", rpc("debug.crashHandler", {"action": "clearLog"}))


def test_debug_threads():
    print("\n[debug.threads]")
    ok("basic", rpc("debug.threads"),
       lambda r: _res(r).get("totalThreadCount", 0) > 0)
    ok("detailed", rpc("debug.threads", {"detailed": True}),
       lambda r: len(_res(r).get("threads", [])) > 0)


def test_debug_eval():
    print("\n[debug.eval]")
    ok("expression", rpc("debug.eval", {"expression": "NSApp.delegate"}),
       lambda r: "PEAppController" in str(r))
    ok("chain", rpc("debug.eval", {"chain": ["delegate"]}),
       lambda r: "PEAppController" in str(r))
    ok("storeResult", rpc("debug.eval", {"expression": "NSApp.delegate", "storeResult": True}),
       lambda r: "handle" in str(r))
    ok("deep chain", rpc("debug.eval", {"expression": "NSApp.delegate.className"}))
    expect_error("bad property", rpc("debug.eval", {"expression": "NSApp.zzz999"}))


def test_debug_plugin():
    print("\n[debug.loadPlugin]")
    ok("list (empty)", rpc("debug.loadPlugin", {"action": "list"}),
       lambda r: _res(r).get("count", -1) >= 0)
    expect_error("load nonexistent", rpc("debug.loadPlugin", {
        "action": "load", "path": "/tmp/nope_99999.dylib"
    }), "resolve image")
    expect_error("missing path", rpc("debug.loadPlugin", {"action": "load"}), "path")


def test_debug_notification():
    print("\n[debug.observeNotification]")
    rpc("debug.observeNotification", {"action": "removeAll"})

    ok("list (empty)", rpc("debug.observeNotification", {"action": "list"}),
       lambda r: _res(r).get("count") == 0)
    ok("add specific", rpc("debug.observeNotification", {
        "action": "add", "name": "FFEffectsChangedNotification"
    }))
    ok("list (1)", rpc("debug.observeNotification", {"action": "list"}),
       lambda r: _res(r).get("count") == 1)
    ok("remove specific", rpc("debug.observeNotification", {
        "action": "remove", "name": "FFEffectsChangedNotification"
    }))
    ok("add wildcard", rpc("debug.observeNotification", {"action": "add", "name": "*"}))
    ok("removeAll", rpc("debug.observeNotification", {"action": "removeAll"}))
