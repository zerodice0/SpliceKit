"""MCP server configuration, JSON-RPC bridge, and connection tools."""

import socket
import json
import sys
import functools
import threading

from .tool_annotations import LOCAL_WRITE, READ_ONLY, _tool_annotations


try:
    from mcp.server.fastmcp import FastMCP
except ModuleNotFoundError as exc:
    if exc.name and exc.name.split(".")[0] == "mcp":
        sys.stderr.write(
            "\n[splicekit-mcp] The `mcp` Python package is not installed for "
            f"this interpreter ({sys.executable}).\n"
            "Set up the recommended virtualenv and re-launch your MCP client:\n\n"
            "    make mcp-setup\n\n"
            "Or manually:\n"
            "    python3 -m venv ~/.venvs/splicekit-mcp\n"
            "    ~/.venvs/splicekit-mcp/bin/python -m pip install -r mcp/requirements.txt\n"
            "Then point your MCP config `command` at "
            "~/.venvs/splicekit-mcp/bin/python.\n\n"
        )
        sys.exit(1)
    raise

SPLICEKIT_HOST = "127.0.0.1"
SPLICEKIT_PORT = 9876
_BRIDGE_TIMEOUT = 30

server = FastMCP(
    "splicekit",
    instructions="""Direct in-process control of Final Cut Pro via injected SpliceKit dylib.
Connects to a JSON-RPC server running INSIDE the FCP process with access to 78,000+ ObjC classes.
All operations are fully programmatic - no AppleScript, no UI automation.

## Standard Workflow
1. bridge_status() -- verify FCP is running and connected
2. open_project("My Project") -- load a project by name
3. get_timeline_clips() -- see what's in the timeline (items, handles, durations)
4. Perform actions using timeline_action() and playback_action()
5. verify_action() -- confirm the edit took effect by comparing state snapshots
6. capture_timeline() -- screenshot the timeline to visually verify clip layout
7. capture_viewer() -- screenshot the viewer to visually verify canvas output

## Visual Verification
Use capture_viewer() and capture_timeline() to take PNG screenshots of FCP.
These capture GPU/Metal content directly — FCP does not need to be in the foreground.
- After effects, color, titles, captions → capture_viewer() to check the canvas
- After blade cuts, markers, rearrangement → capture_timeline() to check layout
Read the saved PNG to visually confirm the result.

## IMPORTANT: Opening a Project
Use open_project(name, event) to find and load a project by name:
  open_project("My Project")                 -- find by name
  open_project("Edit v2", event="4-5-26")    -- filter by event too

Or manually if needed:
  1. call_method_with_args("FFLibraryDocument", "copyActiveLibraries", return_handle=True)
  2. Navigate: array -> library -> _deepLoadedSequences -> allObjects
  3. Find a sequence with hasContainedItems == true
  4. Get editor container via NSApp -> delegate -> activeEditorContainer
  5. Call loadEditorForSequence: on the container with the sequence handle

## Dual Timeline
Use the dual_timeline_* tools to open a floating second editor window:
  - dual_timeline_open() -- load the primary sequence into the secondary window
  - dual_timeline_sync_root() -- match the primary editor's current root
  - dual_timeline_open_selected_in_secondary() -- open the selected compound/multicam on the other side
  - dual_timeline_focus("primary"/"secondary") -- route commands to a specific editor
  - dual_timeline_close() -- close the floating secondary window

## Positioning the Playhead
Use playback_action() to navigate before performing edits:
  - goToStart, goToEnd -- jump to boundaries
  - nextFrame, prevFrame -- single frame steps (1/24s at 24fps)
  - nextFrame10, prevFrame10 -- 10-frame jumps
  - For precise positioning, use batch: nextFrame with repeat count
    e.g., batch_timeline_actions('[{"type":"playback","action":"nextFrame","repeat":72}]')
    (72 frames = 3 seconds at 24fps)

## Timeline Actions (timeline_action)
Blade: blade, bladeAll
Markers: addMarker, addTodoMarker, addChapterMarker, deleteMarker, nextMarker, previousMarker
Transitions: addTransition
Navigation: nextEdit, previousEdit, selectClipAtPlayhead, selectToPlayhead
Selection: selectAll, deselectAll
Edit: delete, cut, copy, paste, undo, redo
Insert: insertGap
Trim: trimToPlayhead
Color: addColorBoard, addColorWheels, addColorCurves, addColorAdjustment,
       addHueSaturation, addEnhanceLightAndColor
Volume: adjustVolumeUp, adjustVolumeDown
Titles: addBasicTitle, addBasicLowerThird
Speed: retimeNormal, retimeFast2x, retimeFast4x, retimeFast8x, retimeFast20x,
       retimeSlow50, retimeSlow25, retimeSlow10, retimeReverse, retimeHold,
       freezeFrame, retimeBladeSpeed
Keyframes: addKeyframe, deleteKeyframes, removeAllKeyframesFromClip, nextKeyframe, previousKeyframe
Other: solo, disable, createCompoundClip, autoReframe, exportXML, shareSelection

## IMPORTANT: Selection Before Actions
Many actions require a clip to be selected first:
  1. Navigate to position: playback_action("goToStart") then step frames
  2. Select: timeline_action("selectClipAtPlayhead")
  3. Then apply: timeline_action("addColorBoard") or timeline_action("retimeSlow50")
  Undo with: timeline_action("undo")

## Playback (playback_action)
playPause, goToStart, goToEnd, nextFrame, prevFrame, nextFrame10, prevFrame10

## Batch Operations
Send multi-step work in one tool call: use bridge_batch() for mixed RPCs or
batch_timeline_actions() for timeline/playback sequences:
  '[{"type":"playback","action":"goToStart"},
    {"type":"playback","action":"nextFrame","repeat":72},
    {"type":"timeline","action":"blade"},
    {"type":"playback","action":"nextFrame","repeat":48},
    {"type":"timeline","action":"blade"}]'

## Timeline Data Model
FCP uses a spine model: sequence -> primaryObject (collection) -> items
Items are FFAnchoredMediaComponent (clips), FFAnchoredTransition, etc.
get_timeline_clips() handles this automatically and returns handles for each item.

## Useful Findings
- Transition requests at a cut often target the right-hand clip with before=YES and after=NO.
  That still means "apply the transition on the cut before this clip", not "apply it to the
  clip's leading edge as a one-sided effect".
- The UI trim actions trimToPlayhead, trimStart, and trimEnd are coarse and mode-dependent.
  They are fine for interactive edits but poor for building exact repro cases.
- For model-level selection work, create NSArray handles explicitly. Example:
  arr = call_method_with_args("NSArray", "arrayWithObject:",
      '[{"type":"handle","value":"obj_7"}]', class_method=True, return_handle=True)
  call_method_with_args("obj_timeline", "setSelectedItems:",
      f'[{{"type":"handle","value":"{arr_handle}"}}]', class_method=False)
- Be careful with selectors that expose out-pointers such as error:, askedRetry:, or similar.
  call_method_with_args() passes raw pointers through NSInvocation. Passing nil is only safe if
  the target selector tolerates a null out pointer.
- Known hazard: FFAnchoredSequence actionTrimDuration:forEdits:isDelta:error: can crash Final Cut
  when the trim is rejected and error: is null. Do not use it as a probing tool through
  call_method_with_args() unless you have a safe wrapper that owns the NSError** path.

## FCPXML for Complex Edits
For creating entire projects with gaps, titles, markers:
  xml = generate_fcpxml(items='[{"type":"gap","duration":5},{"type":"title","text":"Hello","duration":3}]')
  import_fcpxml(xml, internal=True)  # imports without restart

## Object Handles for Deep Access
  call_method_with_args("FFLibraryDocument", "copyActiveLibraries", return_handle=True)
  # Returns {"handle": "obj_1", "class": "..."} -- pass handle to subsequent calls
  call_method_with_args("obj_1", "objectAtIndex:", '[{"type":"int","value":0}]', false, true)
  # Always release when done: manage_handles(action="release_all")

## FlexMusic (Dynamic Soundtrack)
flexmusic_list_songs() -- browse available songs
flexmusic_get_song(song_uid) -- detailed song info
flexmusic_get_timing(song_uid, duration_seconds) -- beat/bar/section timestamps
flexmusic_render_to_file(song_uid, duration_seconds, output_path) -- render to audio
flexmusic_add_to_timeline(song_uid) -- add music to timeline

## Montage Maker
montage_analyze_clips() -- score clips for montage
montage_plan_edit(beats, clips, style) -- create edit plan from timing + clips
montage_assemble(edit_plan, project_name, song_file) -- build timeline from plan
montage_auto(song_uid, event_name, style) -- one-shot auto-montage
sync_clips_to_song_beats() -- selected-song beat sync for current timeline clips
assemble_random_clips_to_song_beats() -- build a random browser-clip cut to a selected song beat map
build_song_cut() -- one-shot song-based random primary-storyline cut with pacing presets
"""
)


class BridgeConnection:
    """Persistent TCP connection to the SpliceKit JSON-RPC server inside FCP.

    Keeps the socket open between calls so we don't pay the connect overhead
    on every tool invocation. Auto-reconnects if the connection drops (FCP
    restarted, socket timed out, etc).
    """

    def __init__(self, host=SPLICEKIT_HOST, port=SPLICEKIT_PORT):
        self.host = host
        self.port = port
        self.sock = None
        self._reader = None
        self._id = 0
        self._lock = threading.Lock()

    def _ensure_connected(self):
        if self.sock is None:
            sock = socket.create_connection((self.host, self.port), timeout=_BRIDGE_TIMEOUT)
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                self._reader = sock.makefile("rb", buffering=65536)
            except OSError:
                sock.close()
                raise
            self.sock = sock

    def _close(self):
        if self.sock is not None:
            try:
                self._reader.close()
            finally:
                self.sock.close()
                self.sock = self._reader = None

    def close(self):
        with self._lock:
            self._close()

    def call(self, method: str, params_dict=None, **params) -> dict:
        """Send a JSON-RPC request and wait for the response.

        Accepts params as keyword args OR as a single dict positional arg:
            bridge.call("method", key="value")       # kwargs
            bridge.call("method", {"key": "value"})  # dict

        Connection errors are returned, never replayed. After a write/read failure
        deliveryUnknown means the method may already have run.
        """
        return self.call_with_timeout(_BRIDGE_TIMEOUT, method, params_dict, **params)

    def call_with_timeout(self, timeout: float, method: str, params_dict=None, /, **params) -> dict:
        """Run an RPC with a per-call socket timeout separate from RPC parameters."""
        # Merge positional dict and kwargs so callers can use either style
        if params_dict is not None:
            if isinstance(params_dict, dict):
                params = {**params_dict, **params}
            # else ignore non-dict positional (shouldn't happen)
        with self._lock:
            try:
                self._ensure_connected()
            except OSError as e:
                return {"error": f"Cannot connect to SpliceKit at {self.host}:{self.port}. "
                        f"Is the modded FCP running? Error: {e}", "deliveryUnknown": False}

            self._id += 1
            expected_id = self._id
            req = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": expected_id},
                             ensure_ascii=False, separators=(",", ":"))
            try:
                if self.sock.gettimeout() != timeout:
                    self.sock.settimeout(timeout)
                self.sock.sendall(req.encode() + b"\n")
                while True:
                    # Buffered readline scans new data without re-copying or
                    # re-scanning the accumulated response on every socket read.
                    line = self._reader.readline()
                    if not line.endswith(b"\n"):
                        self._close()
                        return {"error": "Connection closed by SpliceKit", "deliveryUnknown": True}
                    try:
                        resp = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(resp, dict) or "method" in resp:
                        continue
                    response_id = resp.get("id")
                    if "error" in resp and (response_id is None or response_id == expected_id):
                        return {"error": resp["error"]}
                    if response_id == expected_id:
                        return resp.get("result", {})
            except TimeoutError:
                self._close()
                return {"error": f"Bridge call timed out after {timeout:g}s", "deliveryUnknown": True}
            except OSError as e:
                # Delivery may have succeeded before the error. Never replay it.
                self._close()
                return {"error": f"Bridge communication error: {e}", "deliveryUnknown": True}


bridge = BridgeConnection()  # singleton -- shared by all tool functions below


# -- Helpers used by every tool function --

def _err(r):
    """Check if a bridge response contains an error."""
    return "error" in r


def _fmt(r):
    """Format a bridge response as compact JSON."""
    return json.dumps(r, ensure_ascii=False, separators=(",", ":"), default=str)


def _call_or_error(method: str, **params) -> str:
    """Call the bridge and return formatted JSON, or an error string.

    This is the common pattern used by most tools — call the bridge,
    check for errors, format the result. Having it in one place means
    we don't repeat the same 4 lines in every tool function.
    """
    r = bridge.call(method, **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


class BridgeError(Exception):
    """Raised when a bridge call returns an error."""
    pass


def _call(method: str, **params) -> dict:
    """Call the bridge and return the result dict. Raises BridgeError on failure."""
    r = bridge.call(method, **params)
    if _err(r):
        raise BridgeError(r.get("error", str(r)))
    return r


def bridge_tool(fn):
    """Decorator: catches BridgeError and returns 'Error: ...' string.

    Use with _call() to eliminate the repetitive if-_err-return pattern:
        @server.tool(annotations=_tool_annotations("my_tool"))
        @bridge_tool
        def my_tool() -> str:
            r = _call("my.method")
            return _fmt(r)
    """
    @functools.wraps(fn)
    def wrapper(*args, **kwargs):
        try:
            return fn(*args, **kwargs)
        except BridgeError as e:
            return f"Error: {e}"
    return wrapper


# ============================================================
# Core Connection & Status
# ============================================================
# The first thing any client should do is call bridge_status() to
# verify FCP is running and the bridge is responsive.

@server.tool(annotations=_tool_annotations("bridge_status"))
def bridge_status() -> str:
    """Check if SpliceKit is running and get FCP version info."""
    r = bridge.call("system.version")
    if _err(r):
        return f"SpliceKit NOT connected: {r.get('error', r)}"  # special error message for status
    return _fmt(r)


@server.tool(annotations=_tool_annotations("bridge_alive"))
def bridge_alive() -> str:
    """Cheap liveness probe that does not touch the main thread.

    Returns {alive, version, pid, timestamp} without any FCP API calls. Use
    this when you want to verify the bridge is responsive without risking a
    hang on a stuck main thread.
    """
    return _call_or_error("bridge.alive")


@server.tool(annotations=_tool_annotations("bridge_describe"))
def bridge_describe(method: str = "", safety: str = "") -> str:
    """Return self-describing metadata for every known RPC method.

    - method: optional — return metadata for a single method only
    - safety: optional — filter by classification
      ("safe", "state_dependent", "modal", "destructive", "system", "unclassified")

    Each entry includes: name, safety classification, one-line summary, source
    (builtin/plugin). Use this to discover what's safe to call autonomously,
    what requires selection/project state, and what may open modals.
    """
    params = {}
    if method:
        params["method"] = method
    if safety:
        params["safety"] = safety
    return _call_or_error("bridge.describe", **params)


@server.tool(annotations=_tool_annotations("bridge_safety_tags"))
def bridge_safety_tags() -> str:
    """List the safety classifications used by bridge_describe with meanings."""
    return _call_or_error("bridge.safetyTags")


@server.tool(annotations=_tool_annotations("events_subscribe"))
def events_subscribe(patterns: list[str] | None = None) -> str:
    """Subscribe this connection to bridge events matching patterns.

    Patterns: exact event type (e.g. "command.completed"), "prefix.*" wildcard,
    or "*" for everything. Without a subscription, all events are delivered.

    Events arrive as JSON-RPC notifications with method="event" and params
    carrying {type, ...}. Relevant types include:
      - command.completed — when async=true RPCs finish (carries correlation_id)
      - crash             — when the in-process crash handler catches a signal
      - trace             — from debug.traceMethod installed traces

    Example: events_subscribe(patterns=["command.*", "crash"])
    """
    return _call_or_error("events.subscribe", patterns=patterns or ["*"])


@server.tool(annotations=_tool_annotations("events_unsubscribe"))
def events_unsubscribe() -> str:
    """Remove this connection's event pattern allowlist."""
    return _call_or_error("events.unsubscribe")


@server.tool(annotations=_tool_annotations("events_status"))
def events_status() -> str:
    """Report this connection's current event subscription state."""
    return _call_or_error("events.status")


@server.tool(annotations=_tool_annotations("async_status"))
def async_status() -> str:
    """List in-flight async operations with elapsed time.

    Long-running RPCs dispatched with async=true are tracked here. Each entry
    has a correlation_id, method name, and elapsed_ms since dispatch. When
    they finish, a `command.completed` event is broadcast with the result.
    """
    return _call_or_error("async.status")


@server.tool(annotations=_tool_annotations("background_render_status"))
def background_render_status() -> str:
    """Inspect Final Cut Pro's live background-render state.

    Returns queue and manager state pulled from the running process, including:
    - Whether background render is currently in low-overhead mode
    - The current Background Render run-group queue concurrency
    - Auto-start delay and related background-render defaults
    - Active GPU/render preference defaults used for background render

    Use this before and after background_render_control() to see whether FCP
    accepted the requested throttle window.
    """
    r = bridge.call("backgroundRender.status")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("background_render_control"))
def background_render_control(action: str, seconds: float) -> str:
    """Temporarily reduce background-render impact while editing.

    Args:
        action: One of:
          - "hold_off": Delay background-render auto-start for `seconds`
          - "low_overhead": Enter FCP's internal low-overhead mode for `seconds`
        seconds: Duration in seconds. Must be > 0.

    This tool intentionally exposes only short-lived, reversible throttles.
    It does not change persistent preferences or attempt CPU affinity control.
    """
    normalized = action.strip().lower()
    if normalized not in {"hold_off", "low_overhead"}:
        return "Error: action must be 'hold_off' or 'low_overhead'."
    if seconds <= 0:
        return "Error: seconds must be > 0."

    r = bridge.call("backgroundRender.control", action=normalized, seconds=seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)
