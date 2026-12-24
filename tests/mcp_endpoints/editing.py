"""System, timeline, and editing endpoint cases."""

from . import support
from .support import _res, expect_error, ok, rpc, skip



# ── Test Groups ─────────────────────────────────────────────

def test_system():
    print("\n[system.*]")
    ok("version", rpc("system.version"),
       lambda r: "splicekit_version" in str(r))
    ok("getClasses", rpc("system.getClasses", {"filter": "FFAnchoredTimeline"}),
       lambda r: len(_res(r).get("classes", [])) > 0)
    ok("getMethods", rpc("system.getMethods", {"className": "NSObject", "filter": "init"}))
    ok("getProperties", rpc("system.getProperties", {"className": "NSApplication"}))
    ok("getProtocols", rpc("system.getProtocols", {"className": "NSObject"}))
    ok("getSuperchain", rpc("system.getSuperchain", {"className": "NSWindow"}),
       lambda r: "NSResponder" in str(r))
    ok("getIvars", rpc("system.getIvars", {"className": "NSApplication"}))
    ok("callMethod", rpc("system.callMethod", {
        "className": "NSProcessInfo", "selector": "processInfo", "classMethod": True
    }))
    ok("callMethodWithArgs", rpc("system.callMethodWithArgs", {
        "target": "NSProcessInfo",
        "selector": "processInfo",
        "args": [],
        "classMethod": True,
        "returnHandle": True
    }), lambda r: "handle" in str(r))
    expect_error("swizzle (stub)", rpc("system.swizzle", {}))


def test_rpc_batch():
    print("\n[rpc.batch]")
    calls = [
        {"method": "system.version", "as": "version"},
        {"method": "system.getClasses", "params": {"filter": "$version.splicekit_version"}},
        {"method": "system.getClasses", "params": {"filter": "$version.no_such_field"}},
        {"method": "system.version"},
    ]
    r = rpc("rpc.batch", {"calls": calls, "stopOnError": True})
    ok("alias reference and early stop", r, lambda r: (
        (result := _res(r)).get("completed") == 3
        and result.get("failed") == 1
        and result.get("stoppedAt") == 2
        and len(rows := result.get("results", [])) == 3
        and "classes" in rows[1].get("result", {})
        and rows[2].get("error", {}).get("code") == -32602
    ))

    r = rpc("rpc.batch", {"calls": calls, "stopOnError": False})
    ok("continued after failed reference", r, lambda r: (
        (result := _res(r)).get("completed") == 4
        and result.get("failed") == 1
        and "stoppedAt" not in result
        and len(rows := result.get("results", [])) == 4
        and "splicekit_version" in rows[3].get("result", {})
    ))


def test_timeline():
    print("\n[timeline.*]")
    ok("action (toggleSnapping)", rpc("timeline.action", {"action": "toggleSnapping"}))
    ok("action (toggleSnapping back)", rpc("timeline.action", {"action": "toggleSnapping"}))
    # getState may error if no project open — that's ok, we just test it responds
    r = rpc("timeline.getState")
    if "error" in str(r) and "No active" in str(r):
        skip("getState", "no project open")
    else:
        ok("getState", r)
    r = rpc("timeline.getDetailedState")
    if "error" in str(r) and "No active" in str(r):
        skip("getDetailedState", "no project open")
    else:
        ok("getDetailedState", r)


def test_timeline_direct():
    print("\n[timeline.directAction]")
    expect_error("missing params", rpc("timeline.directAction", {}), "action or selector")
    expect_error("unknown action", rpc("timeline.directAction", {"action": "fakeAction999"}), "Unknown")
    # Raw selector fallback
    r = rpc("timeline.directAction", {"selector": "sequence"})
    res = _res(r)
    if "error" in str(res) and "No active" in str(res):
        skip("raw selector", "no project open")
    else:
        ok("raw selector", r)


def test_playback():
    print("\n[playback.*]")
    ok("action (goToStart)", rpc("playback.action", {"action": "goToStart"}))
    r = rpc("playback.getPosition")
    if "error" in str(r) and ("No active" in str(r) or "No player" in str(r)):
        skip("getPosition", "no project open")
    else:
        ok("getPosition", r)
    r = rpc("playback.seekToTime", {"seconds": 0.0})
    if "error" in str(r) and "No active" in str(r):
        skip("seekToTime", "no project open")
    else:
        ok("seekToTime", r)


def test_effects():
    print("\n[effects.*]")
    r = rpc("effects.list")
    if "error" in str(r) and ("No active" in str(r) or "Registry" in str(r)):
        skip("list", "no active timeline or registry unavailable")
    else:
        ok("list", r)
    ok("listAvailable", rpc("effects.listAvailable", {"type": "effect.video.transition"}),
       lambda r: len(_res(r).get("effects", [])) > 0)
    r = rpc("effects.getClipEffects")
    if "error" in str(r):
        skip("getClipEffects", "no clip selected")
    else:
        ok("getClipEffects", r)


def test_transitions():
    print("\n[transitions.*]")
    ok("list", rpc("transitions.list"),
       lambda r: len(_res(r).get("transitions", [])) > 0)
    # apply would modify timeline, skip unless project open
    skip("apply", "would modify timeline")


def test_fcpxml():
    print("\n[fcpxml.*]")
    # import needs XML, just test error handling
    expect_error("import (no xml)", rpc("fcpxml.import", {}), "xml")
    expect_error("pasteImport (no xml)", rpc("fcpxml.pasteImport", {}), "xml")


def test_url_import():
    print("\n[urlImport.*]")
    expect_error("import (no url)", rpc("urlImport.import", {}), "url")
    expect_error("import (bad url)", rpc("urlImport.import", {"url": "not-a-url"}), "Invalid URL")
    expect_error("status (no job_id)", rpc("urlImport.status", {}), "job_id")
    expect_error("status (unknown job)", rpc("urlImport.status", {"job_id": "missing-job"}), "Unknown")
    expect_error("cancel (no job_id)", rpc("urlImport.cancel", {}), "job_id")


def test_inspector():
    print("\n[inspector.*]")
    r = rpc("inspector.get")
    if "error" in str(r):
        skip("get", "no clip selected")
    else:
        ok("get", r)
    # set would modify state, skip
    skip("set", "would modify clip properties")


def test_menu():
    print("\n[menu.*]")
    ok("list", rpc("menu.list"),
       lambda r: len(_res(r).get("menus", _res(r).get("items", []))) > 0)
    # execute would trigger a menu action
    skip("execute", "would trigger menu action")


def test_tool():
    print("\n[tool.select]")
    ok("select (select)", rpc("tool.select", {"tool": "select"}))


def test_view():
    print("\n[view.*]")
    ok("toggle (inspector)", rpc("view.toggle", {"panel": "inspector"}))
    ok("toggle (inspector back)", rpc("view.toggle", {"panel": "inspector"}))


def test_viewer():
    print("\n[viewer.*]")
    r = rpc("viewer.getZoom")
    if "error" in str(r):
        skip("getZoom", "no viewer")
    else:
        ok("getZoom", r, lambda r: "zoom" in str(r))


def test_roles():
    print("\n[roles.*]")
    skip("assign", "would modify clip roles")


def test_share():
    print("\n[share.*]")
    skip("export", "would trigger export")


def test_project():
    print("\n[project.*]")
    # Don't actually create projects/events/libraries — just test error paths
    skip("create", "would create project")
    skip("createEvent", "would create event")
    skip("createLibrary", "would create library")


def test_object():
    print("\n[object.*]")
    ok("list", rpc("object.list"))
    expect_error("get (bad handle)", rpc("object.get", {"handle": "obj_99999"}), "not found")
    expect_error("getProperty (bad)", rpc("object.getProperty", {"handle": "obj_99999", "key": "x"}))


def test_dialog():
    print("\n[dialog.*]")
    ok("detect", rpc("dialog.detect"))
    # Other dialog actions need an open dialog
    skip("click/fill/checkbox/popup/dismiss", "no dialog open")


def test_command():
    print("\n[command.*]")
    ok("search", rpc("command.search", {"query": "blade"}))
    skip("execute/show/hide/ai", "would trigger command palette")


def test_dual_timeline():
    print("\n[dualTimeline.*]")
    ok("status", rpc("dualTimeline.status"),
       lambda r: "primary" in str(_res(r)) and "secondaryIdentifier" in str(_res(r)))
    skip("open/syncRoot/openSelected/focus/close", "would modify window focus/layout")


def test_scene():
    print("\n[scene.detect]")
    skip("detect", "needs media on timeline")


def test_beats():
    print("\n[beats.detect]")
    # The ObjC handler just returns an error saying to use MCP tool
    r = rpc("beats.detect", {"file_path": "/tmp/nonexistent.wav"})
    # This is expected to error (either "use MCP tool" or "file not found")
    expect_error("detect (no file)", r)


def test_browser():
    print("\n[browser.*]")
    r = rpc("browser.listClips")
    if "error" in str(r) and "No active" in str(r):
        skip("listClips", "no library open")
    else:
        ok("listClips", r)
    expect_error("appendClip (no args)", rpc("browser.appendClip", {}))


def test_titles():
    print("\n[titles.insert]")
    expect_error("insert (no args)", rpc("titles.insert", {}), "effectID or name")


def test_stabilize():
    print("\n[stabilize.subject]")
    r = rpc("stabilize.subject")
    if "error" in str(r):
        # Expected: no clip selected or no timeline
        expect_error("subject (no selection)", r)
    else:
        ok("subject", r)


def test_transcript():
    print("\n[transcript.*]")
    r = rpc("transcript.getState")
    ok("getState", r)
    ok("setEngine", rpc("transcript.setEngine", {"engine": "fcpNative"}))
    expect_error("setEngine bad", rpc("transcript.setEngine", {"engine": "nonexistent"}), "Unknown")
    skip("open/close/delete/move/search/setSpeaker/setSilence/deleteSilences",
         "would modify transcript state")


def test_livecam():
    print("\n[liveCam.*]")
    status = rpc("liveCam.status")
    ok("status", status, lambda resp: isinstance(_res(resp), dict))

    show = rpc("liveCam.show")
    ok("show", show, lambda resp: isinstance(_res(resp), dict) and "visible" in _res(resp))

    status_after_show = rpc("liveCam.status")
    ok("status after show", status_after_show,
       lambda resp: isinstance(_res(resp), dict) and _res(resp).get("visible") is True)

    hide = rpc("liveCam.hide")
    ok("hide", hide, lambda resp: isinstance(_res(resp), dict) and "visible" in _res(resp))

    status_after_hide = rpc("liveCam.status")
    ok("status after hide", status_after_hide,
       lambda resp: isinstance(_res(resp), dict) and _res(resp).get("visible") is False)


def test_options():
    print("\n[options.*]")
    ok("get", rpc("options.get"))


def test_background_render():
    print("\n[backgroundRender.*]")
    ok("status", rpc("backgroundRender.status"),
       lambda r: "available" in str(_res(r)) or "taskQueue" in str(_res(r)))
    skip("control", "would transiently modify background render scheduling")


def test_flexmusic():
    print("\n[flexmusic.*]")
    skip("all", "needs FlexMusic setup")


def test_montage():
    print("\n[montage.*]")
    skip("all", "needs clips on timeline")


# ── New actionMap entries ───────────────────────────────────

def test_new_actions():
    print("\n[new actionMap entries]")
    # These send through the responder chain — they may error with "No responder"
    # if no project is open, but the point is they don't return "Method not found"
    for action_name in ["dropMenuCancel", "retimeTurnOnOpticalFlowHigh",
                        "resetCinematic", "trimEdgeAtPlayhead",
                        "setCaptionPlaybackEnabled", "deleteActiveVariant"]:
        r = rpc("timeline.action", {"action": action_name})
        res = _res(r)
        err = str(res.get("error", "")) if isinstance(res, dict) else ""
        if "Method not found" in err:
            print(f"  FAIL  {action_name}: not registered in actionMap")
            support.FAILED += 1
        elif "No responder" in err or "No active" in err or "does not respond" in err:
            # Expected when no project/clip is active — action IS registered
            print(f"  OK    {action_name} (registered, needs active target)")
            support.PASSED += 1
        else:
            ok(action_name, r)
