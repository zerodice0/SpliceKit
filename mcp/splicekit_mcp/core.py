"""MCP server configuration, JSON-RPC bridge, and connection tools."""

import socket
import json
import sys
import functools
import threading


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


READ_ONLY = {
    "readOnlyHint": True,
    "destructiveHint": False,
    "idempotentHint": True,
    "openWorldHint": False,
}

LOCAL_WRITE = {
    "readOnlyHint": False,
    "destructiveHint": False,
    "idempotentHint": False,
    "openWorldHint": False,
}

DESTRUCTIVE_LOCAL_WRITE = {
    "readOnlyHint": False,
    "destructiveHint": True,
    "idempotentHint": False,
    "openWorldHint": False,
}

READ_ONLY_TOOLS = {
    "bridge_status",
    "background_render_status",
    "dual_timeline_status",
    "get_timeline_clips",
    "get_selected_clips",
    "verify_action",
    "get_object_property",
    "generate_fcpxml",
    "get_clip_effects",
    "analyze_timeline",
    "get_active_libraries",
    "is_library_updating",
    "get_classes",
    "get_methods",
    "get_properties",
    "get_ivars",
    "get_protocols",
    "get_superchain",
    "explore_class",
    "search_methods",
    "get_transcript",
    "search_transcript",
    "list_effects",
    "list_transitions",
    "search_commands",
    "get_livecam_status",
    "visionpro_status",
    "visionpro_list_clients",
    "list_menus",
    "get_inspector_properties",
    "get_title_text",
    "verify_captions",
    "get_playhead_position",
    "detect_dialog",
    "get_viewer_zoom",
    "get_bridge_options",
    "detect_scene_changes",
    "detect_beats",
    "analyze_song_structure",
    "toggle_structure_blocks",
    "get_sections",
    "flexmusic_list_songs",
    "flexmusic_get_song",
    "flexmusic_get_timing",
    "montage_analyze_clips",
    "montage_plan_edit",
    "debug_get_config",
    "dump_runtime_metadata",
    "list_loaded_images",
    "get_image_sections",
    "get_image_symbols",
    "get_notification_names",
    "debug_threads",
    "debug_eval",
    "browser_list_clips",
    "braw_probe",
    "get_caption_state",
    "get_caption_styles",
    "verify_native_captions",
    "list_handles",
    "inspect_handle",
    "plugin_list",
    "plugin_list_methods",
    "reload_plugin_tools",
    "mixer_get_state",
    "import_url_status",
    "bridge_alive",
    "bridge_describe",
    "bridge_safety_tags",
    "events_subscribe",
    "events_unsubscribe",
    "events_status",
    "async_status",
}

DESTRUCTIVE_TOOLS = {
    "timeline_action",
    "timeline_destructive_action",
    "history_action",
    "batch_export",
    "call_method",
    "call_method_with_args",
    "set_object_property",
    "import_fcpxml",
    "import_otio",
    "batch_timeline_actions",
    "bridge_batch",
    "delete_transcript_words",
    "move_transcript_words",
    "delete_transcript_silences",
    "blade_at_times",
    "trim_clips_to_beats",
    "sync_clips_to_song_beats",
    "assemble_random_clips_to_song_beats",
    "build_song_cut",
    "apply_effect",
    "apply_transition",
    "apply_transition_to_all_clips",
    "batch_apply_effect",
    "batch_color_correct",
    "execute_command",
    "ai_command",
    "execute_menu_command",
    "set_inspector_property",
    "share_project",
    "create_project",
    "create_event",
    "create_library",
    "click_dialog_button",
    "fill_dialog_field",
    "toggle_dialog_checkbox",
    "select_dialog_popup",
    "dismiss_dialog",
    "flexmusic_render_to_file",
    "flexmusic_add_to_timeline",
    "montage_assemble",
    "montage_auto",
    "debug_set_config",
    "debug_reset_config",
    "debug_enable_preset",
    "debug_load_plugin",
    "direct_timeline_action",
    "browser_append_clip",
    "browser_place_clips",
    "import_media",
    "paste_fcpxml",
    "stabilize_subject",
    "insert_title",
    "generate_captions",
    "export_captions_srt",
    "export_captions_txt",
    "generate_native_captions",
    "blade_scene_changes",
    "beat_sync_blade",
    "song_structure_blocks",
    "song_structure_sections",
    "remove_structure_blocks",
    "hide_sections",
    "ai_command_gemma",
    "deploy_and_restart",
    "lua_execute",
    "lua_execute_file",
    "lua_reset",
    "lua_watch",
    "raw_call",
    "mixer_set_volume",
    "mixer_set_all_volumes",
    "mixer_apply_bus_effect",
    "mixer_set_bus_effect_enabled",
    "mixer_remove_bus_effect",
    "import_url",
    "cancel_import_url",
}

IDEMPOTENT_LOCAL_WRITE_TOOLS = {
    "seek_to_time",
    "set_timeline_range",
    "set_silence_threshold",
    "set_viewer_zoom",
    "set_bridge_option",
    "set_bridge_option_value",
    "set_workspace",
    "select_tool",
    "assign_role",
    "set_transcript_engine",
    "open_project",
    "select_clip_in_lane",
    "mixer_volume_begin",
    "mixer_volume_end",
    "open_livecam",
    "close_livecam",
}

CUSTOM_TOOL_TITLES = {
    "bridge_status": "Bridge Status",
    "background_render_status": "Background Render Status",
    "background_render_control": "Background Render Control",
    "get_timeline_clips": "Get Timeline Clips",
    "get_selected_clips": "Get Selected Clips",
    "set_timeline_range": "Set Timeline Range",
    "batch_export": "Batch Export Clips",
    "verify_action": "Verify Timeline Action",
    "call_method_with_args": "Call Method With Args",
    "manage_handles": "Manage Object Handles",
    "list_handles": "List Object Handles",
    "inspect_handle": "Inspect Object Handle",
    "release_handle": "Release Object Handle",
    "release_all_handles": "Release All Handles",
    "get_object_property": "Get Object Property",
    "set_object_property": "Set Object Property",
    "import_fcpxml": "Import FCPXML",
    "generate_fcpxml": "Generate FCPXML",
    "batch_timeline_actions": "Batch Timeline Actions",
    "import_srt_as_markers": "Import SRT As Markers",
    "blade_at_times": "Blade At Times",
    "trim_clips_to_beats": "Trim Clips To Beats",
    "sync_clips_to_song_beats": "Sync Clips To Song Beats",
    "assemble_random_clips_to_song_beats": "Assemble Random Clips To Song Beats",
    "build_song_cut": "Build Song Cut",
    "open_project": "Open Project",
    "select_clip_in_lane": "Select Clip In Lane",
    "capture_viewer": "Capture Viewer",
    "capture_timeline": "Capture Timeline",
    "capture_inspector": "Capture Inspector",
    "export_xml": "Export FCPXML",
    "export_otio": "Export OpenTimelineIO",
    "import_otio": "Import OpenTimelineIO",
    "is_library_updating": "Check Library Updating",
    "search_methods": "Search Methods",
    "raw_call": "Raw JSON-RPC Call",
    "ai_command_gemma": "AI Command Gemma",
    "delete_transcript_words": "Delete Transcript Words",
    "move_transcript_words": "Move Transcript Words",
    "close_transcript": "Close Transcript Panel",
    "search_transcript": "Search Transcript",
    "open_livecam": "Open LiveCam",
    "close_livecam": "Close LiveCam",
    "get_livecam_status": "Get LiveCam Status",
    "visionpro_status": "Vision Pro Status",
    "visionpro_open_panel": "Open Vision Pro Panel",
    "visionpro_close_panel": "Close Vision Pro Panel",
    "visionpro_start": "Start Vision Pro Discovery",
    "visionpro_stop": "Stop Vision Pro Discovery",
    "visionpro_list_clients": "List Vision Pro Clients",
    "visionpro_connect": "Connect to Vision Pro",
    "visionpro_disconnect": "Disconnect Vision Pro",
    "visionpro_load_aime": "Load Vision Pro AIME Metadata",
    "visionpro_send_aime": "Send AIME to Vision Pro",
    "visionpro_export_aime": "Export Vision Pro AIME",
    "visionpro_set_camera": "Set Vision Pro Camera",
    "visionpro_set_camera_calibration": "Set Vision Pro Camera Calibration",
    "visionpro_remove_camera": "Remove Vision Pro Camera",
    "visionpro_send_mask": "Send Vision Pro Camera Mask",
    "visionpro_set_max_clients": "Set Vision Pro Max Clients",
    "delete_transcript_silences": "Delete Transcript Silences",
    "set_silence_threshold": "Set Silence Threshold",
    "show_command_palette": "Show Command Palette",
    "hide_command_palette": "Hide Command Palette",
    "ai_command": "AI Command",
    "execute_menu_command": "Execute Menu Command",
    "get_inspector_properties": "Get Inspector Properties",
    "set_inspector_property": "Set Inspector Property",
    "get_title_text": "Get Title Text",
    "toggle_panel": "Toggle Panel",
    "get_playhead_position": "Get Playhead Position",
    "detect_dialog": "Detect Dialog",
    "click_dialog_button": "Click Dialog Button",
    "fill_dialog_field": "Fill Dialog Field",
    "toggle_dialog_checkbox": "Toggle Dialog Checkbox",
    "select_dialog_popup": "Select Dialog Popup",
    "dismiss_dialog": "Dismiss Dialog",
    "get_viewer_zoom": "Get Viewer Zoom",
    "set_viewer_zoom": "Set Viewer Zoom",
    "get_bridge_options": "Get Bridge Options",
    "set_bridge_option": "Set Bridge Option",
    "set_bridge_option_value": "Set Bridge Option Value",
    "apply_transition_to_all_clips": "Apply Transition To All Clips",
    "batch_apply_effect": "Batch Apply Effect",
    "batch_color_correct": "Batch Color Correct",
    "detect_beats": "Detect Beats",
    "analyze_song_structure": "Analyze Song Structure",
    "beat_sync_blade": "Beat Sync Blade",
    "song_structure_blocks": "Song Structure Blocks",
    "song_structure_sections": "Song Structure Sections",
    "toggle_structure_blocks": "Toggle Structure Blocks",
    "remove_structure_blocks": "Remove Structure Blocks",
    "get_sections": "Get Sections",
    "hide_sections": "Hide Sections",
    "flexmusic_list_songs": "List FlexMusic Songs",
    "flexmusic_get_song": "Get FlexMusic Song",
    "flexmusic_get_timing": "Get FlexMusic Timing",
    "flexmusic_render_to_file": "Render FlexMusic To File",
    "flexmusic_add_to_timeline": "Add FlexMusic To Timeline",
    "montage_analyze_clips": "Analyze Montage Clips",
    "montage_plan_edit": "Plan Montage Edit",
    "montage_assemble": "Assemble Montage",
    "montage_auto": "Auto Montage",
    "debug_get_config": "Get Debug Config",
    "debug_set_config": "Set Debug Config",
    "debug_reset_config": "Reset Debug Config",
    "debug_enable_preset": "Enable Debug Preset",
    "debug_start_framerate_monitor": "Start Framerate Monitor",
    "debug_stop_framerate_monitor": "Stop Framerate Monitor",
    "dump_runtime_metadata": "Dump Runtime Metadata",
    "list_loaded_images": "List Loaded Images",
    "get_image_sections": "Get Image Sections",
    "get_image_symbols": "Get Image Symbols",
    "get_notification_names": "Get Notification Names",
    "debug_trace_method": "Trace Method",
    "debug_watch": "Watch Property Changes",
    "debug_crash_handler": "Crash Handler",
    "debug_eval": "Evaluate Debug Expression",
    "debug_load_plugin": "Load Debug Plugin",
    "debug_observe_notification": "Observe Notifications",
    "direct_timeline_action": "Direct Timeline Action",
    "browser_list_clips": "List Browser Clips",
    "browser_append_clip": "Append Browser Clip",
    "browser_place_clips": "Place Browser Clips",
    "import_media": "Import Media Files",
    "paste_fcpxml": "Paste FCPXML",
    "stabilize_subject": "Stabilize Subject",
    "insert_title": "Insert Title",
    "set_transcript_engine": "Set Transcript Engine",
    "import_url": "Import Media URL",
    "import_url_status": "URL Import Status",
    "cancel_import_url": "Cancel URL Import",
    "open_captions": "Open Captions Panel",
    "close_captions": "Close Captions Panel",
    "get_caption_state": "Get Caption State",
    "get_caption_styles": "Get Caption Styles",
    "set_caption_style": "Set Caption Style",
    "set_caption_grouping": "Set Caption Grouping",
    "generate_captions": "Generate Captions",
    "export_captions_srt": "Export Captions SRT",
    "export_captions_txt": "Export Captions Text",
    "set_caption_words": "Set Caption Words",
    "generate_native_captions": "Generate Native Captions",
    "verify_native_captions": "Verify Native Captions",
    "mark_scene_changes": "Mark Scene Changes",
    "blade_scene_changes": "Blade Scene Changes",
    "timeline_navigation_action": "Timeline Navigation Action",
    "timeline_edit_action": "Timeline Edit Action",
    "timeline_destructive_action": "Timeline Destructive Action",
    "history_action": "Timeline History Action",
    "deploy_and_restart": "Deploy And Restart FCP",
    "lua_execute": "Execute Lua Code",
    "lua_execute_file": "Execute Lua File",
    "lua_reset": "Reset Lua VM",
    "lua_watch": "Watch Lua Files",
    "lua_state": "Get Lua State",
}


def _titleize_tool_name(name: str) -> str:
    return " ".join(part.upper() if part in {"ai", "fcpxml", "srt"} else part.capitalize()
                    for part in name.split("_"))


def _tool_annotations(name: str) -> dict:
    if name in READ_ONLY_TOOLS:
        annotations = dict(READ_ONLY)
    elif name in DESTRUCTIVE_TOOLS:
        annotations = dict(DESTRUCTIVE_LOCAL_WRITE)
    else:
        annotations = dict(LOCAL_WRITE)

    if name in IDEMPOTENT_LOCAL_WRITE_TOOLS:
        annotations["idempotentHint"] = True

    annotations["title"] = CUSTOM_TOOL_TITLES.get(name, _titleize_tool_name(name))
    return annotations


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
