"""Batched timeline edits, timeline analysis, and music-driven cuts."""

import json

from .core import (
    BridgeError,
    _BRIDGE_TIMEOUT,
    _err,
    _fmt,
    _tool_annotations,
    bridge,
    bridge_tool,
    server,
)


# ============================================================
# Effects & Color Correction
# ============================================================
# Tools for inspecting and applying effects on clips.

@server.tool(annotations=_tool_annotations("get_clip_effects"))
def get_clip_effects(handle: str = "") -> str:
    """Get the effects applied to a clip. If no handle provided, uses the first selected clip.
    Returns effect names, IDs, classes, and handles for further inspection.
    """
    params = {}
    if handle:
        params["handle"] = handle
    r = bridge.call("effects.getClipEffects", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Clip: {r.get('clipName', '?')} ({r.get('clipClass', '?')})"]
    effects = r.get("effects", [])
    lines.append(f"Effects: {r.get('effectCount', len(effects))}")
    for ef in effects:
        lines.append(f"  {ef.get('name', '?')} ({ef.get('class', '?')}) ID={ef.get('effectID', '')} handle={ef.get('handle', '')}")

    if r.get("effectStackHandle"):
        lines.append(f"\nEffect stack handle: {r['effectStackHandle']}")

    return "\n".join(lines)


# ============================================================
# Batch Operations
# ============================================================
# Lets the AI chain many small edits in one round-trip instead
# of making a separate tool call for each step.

_BATCH_CHUNK_SIZE = 50
_BATCH_TIMEOUT_MAX = 300
_BATCH_OUTCOME_UNKNOWN = "Whether the remaining edits were applied is unknown. Check the timeline before retrying."


def _batch_timeout(count: int, wait_seconds: float = 0) -> float:
    return min(_BATCH_TIMEOUT_MAX, _BRIDGE_TIMEOUT + 2 * count + wait_seconds)


def _timeline_wait_seconds(actions: list) -> float:
    seconds = 0.0
    for action in actions:
        if not isinstance(action, dict) or action.get("type") != "wait":
            continue
        delay = action.get("seconds", 0.5)
        if isinstance(delay, (float, int)) and 0 < delay < float("inf"):
            seconds += min(delay, _BATCH_TIMEOUT_MAX)
        else:
            seconds += 0.5
    return seconds


def _batch_interruption(error) -> str:
    message = error.get("message", error) if isinstance(error, dict) else error
    return f"{message}. {_BATCH_OUTCOME_UNKNOWN}"


def _batch_item_timed_out(error) -> bool:
    if isinstance(error, dict):
        if error.get("code") == -32001:
            return True
        error = error.get("message")
    return isinstance(error, str) and "timed out" in error.lower()


def _rpc_batch(calls: list[dict], stop_on_error: bool = True) -> dict:
    count = len(calls)
    wait_seconds = 0.0
    for call in calls:
        if isinstance(call, dict) and call.get("method") == "timeline.batchActions":
            params = call.get("params")
            actions = params.get("actions") if isinstance(params, dict) else None
            if isinstance(actions, list):
                count += len(actions)
                wait_seconds += _timeline_wait_seconds(actions)
    result = bridge.call_with_timeout(_batch_timeout(count, wait_seconds), "rpc.batch", calls=calls,
                                      stopOnError=stop_on_error)
    if _err(result):
        error = result["error"]
        message = error.get("message", "") if isinstance(error, dict) else error
        method_missing = (isinstance(error, dict) and error.get("code") == -32601
                          or "method not found" in str(message).lower())
        if method_missing:
            raise BridgeError("rpc.batch is not supported by the loaded SpliceKit dylib. "
                              "Update SpliceKit and restart Final Cut Pro.")
        raise BridgeError(_batch_interruption(error))
    return result


def _batch_entry(method: str, **params) -> dict:
    # These internal callers supply literals rather than result references.
    return {"method": method, "params": {
        key: "$" + value if isinstance(value, str) and value.startswith("$") else value
        for key, value in params.items()
    }}


@server.tool(annotations=_tool_annotations("bridge_batch"))
@bridge_tool
def bridge_batch(calls: list[dict], stop_on_error: bool = True) -> str:
    """Run up to 1000 SpliceKit RPC calls in order, in one round trip.

    Each call is {"method": "<RPC method>", "params": {...}, "as": "<optional alias>"}.
    A whole parameter string "$alias.path" or "$0.path" refers to an earlier result;
    use numeric path parts for arrays, or prefix "$$" to send a literal leading "$".
    Results hold one result or error per executed call. With stop_on_error=True,
    the batch stops at the first error and reports stoppedAt (zero-based).
    Changes made by earlier calls are not rolled back. Nested batches,
    events.*, debug.breakpoint, and async calls are not allowed.

    Example: find the first clip, select it, add a correction, and verify the effect:
    [
      {"method": "timeline.getDetailedState", "params": {"limit": 1, "fields": ["startTime"], "compact": true}, "as": "clip"},
      {"method": "playback.seekToTime", "params": {"seconds": "$clip.items.0.startTime"}},
      {"method": "timeline.action", "params": {"action": "selectClipAtPlayhead"}},
      {"method": "timeline.action", "params": {"action": "addColorBoard"}},
      {"method": "effects.getClipEffects"}
    ]
    """
    response = _rpc_batch(calls, stop_on_error)
    if any(_batch_item_timed_out(entry.get("error")) for entry in response["results"]):
        response["warning"] = _BATCH_OUTCOME_UNKNOWN
    return _fmt(response)


@server.tool(annotations=_tool_annotations("batch_timeline_actions"))
def batch_timeline_actions(actions: str) -> str:
    """Execute multiple timeline/playback actions in sequence.
    Much more efficient than calling individual tools. Long lists are sent in
    chunks; completed results are reported if a later chunk is interrupted.

    actions: JSON array of action objects. Each action:
      {"type": "timeline", "action": "blade"}
      {"type": "playback", "action": "nextFrame"}
      {"type": "playback", "action": "nextFrame", "repeat": 30}
      {"type": "seek", "seconds": 3.5}
      {"type": "wait", "seconds": 0.5}

    Example: blade at 3 positions:
      batch_timeline_actions('[
        {"type":"playback","action":"goToStart"},
        {"type":"playback","action":"nextFrame","repeat":48},
        {"type":"timeline","action":"blade"},
        {"type":"playback","action":"nextFrame","repeat":48},
        {"type":"timeline","action":"blade"},
        {"type":"playback","action":"nextFrame","repeat":48},
        {"type":"timeline","action":"blade"}
      ]')
    """
    try:
        action_list = json.loads(actions)
    except json.JSONDecodeError as e:
        return f"Invalid JSON: {e}"

    if not isinstance(action_list, list) or not all(isinstance(action, dict) for action in action_list):
        return "Error: actions must be a JSON array of action objects"
    active = []
    indices = []
    results = [""] * len(action_list)
    for i, action in enumerate(action_list):
        action_type = action.get("type", "timeline")
        if action_type in ("timeline", "playback"):
            repeat = action.get("repeat", 1)
            if not isinstance(repeat, int):
                return f"Error: action {i} repeat must be an integer"
            if repeat <= 0:
                results[i] = f"[{i}] {action_type}.{action.get('action', '')} -> OK"
                continue
        elif action_type == "wait":
            seconds = action.get("seconds", 0.5)
            if not isinstance(seconds, (int, float)) or not 0 <= seconds < float("inf"):
                return f"Error: action {i} wait must use finite, non-negative seconds"
            if seconds == 0:
                results[i] = f"[{i}] wait 0s -> OK"
                continue
        active.append(action)
        indices.append(i)

    failed = 0
    interrupted = None
    for offset in range(0, len(active), _BATCH_CHUNK_SIZE):
        chunk = active[offset:offset + _BATCH_CHUNK_SIZE]
        timeout = _batch_timeout(len(chunk), _timeline_wait_seconds(chunk))
        response = bridge.call_with_timeout(timeout, "timeline.batchActions", actions=chunk)
        if _err(response):
            interrupted = _batch_interruption(response["error"])
            break

        errors = {entry["index"]: entry["error"] for entry in response.get("errors", [])}
        chunk_failed = 0
        for index, label in enumerate(response["results"]):
            if label.startswith("unknown type: "):
                outcome = "SKIPPED"
                chunk_failed += 1
            elif index in errors:
                error = errors[index]
                outcome = f"FAILED: {error}"
                chunk_failed += 1
                if _batch_item_timed_out(error):
                    interrupted = _BATCH_OUTCOME_UNKNOWN
            else:
                outcome = "OK"
            i = indices[offset + index]
            results[i] = f"[{i}] {label} -> {outcome}"
        failed += response.get("failed", chunk_failed)
        if interrupted:
            break

    known = [line for line in results if line]
    summary = f"Executed {len(known)} actions"
    if failed:
        summary += f" ({failed} failed)"
    if interrupted:
        known.append(f"Batch interrupted: {interrupted}")
    return summary + ":\n" + "\n".join(known)


# ============================================================
# Timeline Analysis
# ============================================================
# Computes statistics the AI can use to understand the timeline
# before suggesting edits (pacing, flash frames, etc).

@server.tool(annotations=_tool_annotations("analyze_timeline"))
def analyze_timeline() -> str:
    """Analyze the current timeline: duration, clip count, pacing stats,
    potential issues (short clips, gaps). Returns a structured report.
    """
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return f"Error: {r.get('error', r)}"

    items = r.get("items", [])
    total_dur = r.get("duration", {}).get("seconds", 0)
    playhead = r.get("playheadTime", {}).get("seconds", 0)

    # Split items into clips vs transitions for separate stats
    clips = [i for i in items if "Transition" not in i.get("class", "")]
    transitions = [i for i in items if "Transition" in i.get("class", "")]
    durations = [i.get("duration", {}).get("seconds", 0) for i in clips]

    # Flag potential problems: flash frames (<0.5s) and overly long shots (>30s)
    short_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) < 0.5]
    long_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) > 30]

    avg_dur = sum(durations) / len(durations) if durations else 0
    min_dur = min(durations) if durations else 0
    max_dur = max(durations) if durations else 0

    # Pacing: compare average clip length in the first vs last quarter
    # to detect if the edit is accelerating or decelerating over time
    pacing = ""
    if len(durations) >= 4:
        q = len(durations) // 4
        q1_avg = sum(durations[:q]) / q if q else 0
        q4_avg = sum(durations[-q:]) / q if q else 0
        if q4_avg < q1_avg * 0.7:
            pacing = "Accelerating (cuts getting faster)"
        elif q4_avg > q1_avg * 1.3:
            pacing = "Decelerating (cuts getting slower)"
        else:
            pacing = "Steady"

    lines = [
        f"=== Timeline Analysis ===",
        f"Sequence: {r.get('sequenceName', '?')}",
        f"Duration: {total_dur:.1f}s ({total_dur/60:.1f}min)",
        f"Playhead: {playhead:.1f}s",
        f"",
        f"Clips: {len(clips)}",
        f"Transitions: {len(transitions)}",
        f"Avg clip duration: {avg_dur:.2f}s",
        f"Shortest clip: {min_dur:.2f}s",
        f"Longest clip: {max_dur:.2f}s",
    ]

    if pacing:
        lines.append(f"Pacing: {pacing}")

    # Issues
    issues = []
    if short_clips:
        issues.append(f"Flash frames: {len(short_clips)} clips < 0.5s")
    if long_clips:
        issues.append(f"Long clips: {len(long_clips)} clips > 30s")

    if issues:
        lines.append(f"\nPotential issues:")
        for issue in issues:
            lines.append(f"  - {issue}")
    else:
        lines.append(f"\nNo issues detected")

    return "\n".join(lines)


# ============================================================
# SRT/Transcript to Markers
# ============================================================
# Bulk marker placement. The bridge handles seeking internally
# so we don't have to move the playhead for each marker.

@server.tool(annotations=_tool_annotations("add_markers_at_times"))
def add_markers_at_times(markers: str) -> str:
    """Add multiple markers at specific times in a single batch call.
    Much faster than seeking + adding markers one at a time.

    markers: JSON array of marker objects. Each marker:
      {"time": 5.0, "name": "Scene 1", "kind": "standard"}
      {"time": 15.5, "name": "Chapter 1", "kind": "chapter"}
      {"time": 30.0, "name": "Review", "kind": "todo"}

    kind: "standard" (default), "chapter", or "todo"

    Returns count of markers successfully added.
    """
    try:
        marker_list = json.loads(markers)
    except json.JSONDecodeError as e:
        return f"Invalid JSON: {e}"

    r = bridge.call("timeline.addMarkers", markers=marker_list)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Added {r.get('applied', 0)}/{r.get('count', 0)} markers"]
    for m in r.get("markers", []):
        status = "OK" if m.get("success") else f"FAILED: {m.get('error', '?')}"
        if m.get("nameError"):
            status += f" (name not set: {m['nameError']})"
        lines.append(f"  {m['time']:.2f}s -> {status}")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("blade_at_times"))
def blade_at_times(times: str) -> str:
    """Blade (cut) the timeline at multiple specific times in a single batch call.
    Much faster than seeking + blading one at a time.

    times: JSON array of times in seconds. Example:
      [3.0, 6.0, 9.0, 12.0, 15.0]

    For regular intervals, compute all times first:
      To cut every 3 seconds across a 30-second timeline:
      [3.0, 6.0, 9.0, 12.0, 15.0, 18.0, 21.0, 24.0, 27.0]

    Returns count of cuts successfully applied.
    """
    try:
        time_list = json.loads(times)
    except json.JSONDecodeError as e:
        return f"Invalid JSON: {e}"

    r = bridge.call("timeline.bladeAtTimes", times=time_list)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [f"Applied {r.get('applied', 0)}/{r.get('count', 0)} cuts"]
    for c in r.get("cuts", []):
        status = "OK" if c.get("success") else f"FAILED: {c.get('error', '?')}"
        lines.append(f"  {c['time']:.2f}s -> {status}")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("trim_clips_to_beats"))
def trim_clips_to_beats(
    grid: str = "beat",
    randomize: bool = False,
    random_min_step: int = 1,
    random_max_step: int = 4,
    random_seed: int = 1337,
    min_trim_seconds: float = 0.0,
    min_result_duration: float = 0.0,
    source_handle: str = "",
    target_handles: str = "",
    target_mode: str = "auto",
    dry_run: bool = False,
) -> str:
    """Trim video clips so they end on Apple beat-map boundaries from a music clip in the timeline.

    Uses Apple's timing metadata from a beat-detected audio clip already on the timeline.
    It preserves each target clip's start time and shortens the tail so the clip ends on:
      - the nearest valid beat before the current clip end (`grid="beat"`)
      - the nearest valid half-beat before the current clip end (`grid="half_beat"`)
      - the nearest valid bar before the current clip end (`grid="bar"`)

    If `randomize=True`, each clip picks a random valid boundary near its tail within the
    `random_min_step..random_max_step` window counted backward from the clip end.
    For example, with beat grid and `random_min_step=1`, `random_max_step=4`, each clip ends
    on one of the last 1-4 beat boundaries before its current end.

    Source selection:
      - If `source_handle` is provided, use that beat-detected clip.
      - Else prefer a selected beat-detected audio clip.
      - Else auto-discover the first beat-detected audio clip in the active timeline.

    Target selection:
      - If `target_handles` is provided, trim exactly those clips.
      - Else if non-source clips are selected, trim the selected video clips.
      - Else prefer connected/overlay video clips above the source lane.
      - Else trim all visible video clips except the source.

    Args:
        grid: "beat", "half_beat", "quarter_beat", "bar", "section", "random", "random_half_beat", or "random_quarter_beat"
        randomize: When true, pick a random tail-near grid point per clip
        random_min_step: Minimum step backward from the clip end when randomizing
        random_max_step: Maximum step backward from the clip end when randomizing
        random_seed: Seed for deterministic random trims
        min_trim_seconds: Skip trims smaller than this many seconds (0 = auto)
        min_result_duration: Skip trims that would leave a shorter clip than this (0 = auto)
        source_handle: Optional handle of the beat-detected audio clip in the active timeline
        target_handles: Optional JSON array of clip handles to trim
        target_mode: "auto", "selected", "overlay", or "all" when target_handles is omitted
        dry_run: When true, preview the trim plan without modifying the timeline

    Returns a preview or apply summary with the chosen source, grid preview, and per-clip plan.
    """
    parsed_target_handles = []
    if target_handles:
        try:
            parsed_target_handles = json.loads(target_handles)
        except json.JSONDecodeError as e:
            return f"Invalid target_handles JSON: {e}"
        if not isinstance(parsed_target_handles, list):
            return "target_handles must decode to a JSON array of clip handles"

    params = {
        "grid": grid,
        "randomize": randomize,
        "randomMinStep": random_min_step,
        "randomMaxStep": random_max_step,
        "randomSeed": random_seed,
        "dryRun": dry_run,
    }
    if target_mode:
        params["targetMode"] = target_mode
    if min_trim_seconds > 0:
        params["minTrimSeconds"] = min_trim_seconds
    if min_result_duration > 0:
        params["minResultDuration"] = min_result_duration
    if source_handle:
        params["sourceHandle"] = source_handle
    if parsed_target_handles:
        params["targetHandles"] = parsed_target_handles

    r = bridge.call("timeline.trimClipsToBeats", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    return _format_trim_to_beats_result(r, random_min_step, random_max_step, random_seed)


def _format_trim_to_beats_result(
    response: dict,
    random_min_step: int,
    random_max_step: int,
    random_seed: int,
) -> str:
    source = response.get("source", {})
    lines = [
        f"{'Previewing' if response.get('dryRun') else 'Applied'} {response.get('applied', 0)}/{response.get('planned', 0)} planned trims",
        f"Source: {source.get('name', '<unknown>')}  grid={response.get('grid')}  gridPoints={response.get('gridPointCount', 0)}",
    ]
    tempo = source.get("tempo")
    if tempo:
        lines[-1] += f"  tempo={tempo:.2f}"
    if response.get("targetMode"):
        lines[-1] += f"  targets={response.get('targetMode')}"
    if response.get("randomize"):
        lines.append(
            f"Random window: {random_min_step}-{random_max_step} steps  seed={response.get('randomSeed', random_seed)}"
        )

    preview = response.get("gridPreview", [])
    if preview:
        lines.append("Grid preview: " + ", ".join(f"{float(v):.2f}s" for v in preview))

    for entry in response.get("plan", []):
        status = entry.get("status", "?")
        name = entry.get("name", "")
        if status in {"planned", "applied"}:
            lines.append(
                f"  {name}: {entry['start']:.2f}s -> {entry['targetEnd']:.2f}s "
                f"(trim {entry['trimAmount']:.2f}s, new {entry['newDuration']:.2f}s) [{status}]"
            )
        else:
            lines.append(f"  {name}: {entry.get('reason', 'skipped')} [{status}]")

    return "\n".join(lines)


def _song_cut_preset(pace: str) -> dict | None:
    presets = {
        "natural": {
            "grid": "half_beat",
            "segment_min_step": 1,
            "segment_max_step": 4,
            "step_weights": {"1": 1, "2": 8, "4": 3},
            "label": "mostly whole-beat cuts, sometimes two beats, rarely paired half-beats",
        },
        "medium": {
            "grid": "half_beat",
            "segment_min_step": 2,
            "segment_max_step": 4,
            "label": "1-2 beat cuts on a half-beat grid",
        },
        "fast": {
            "grid": "half_beat",
            "segment_min_step": 1,
            "segment_max_step": 2,
            "step_weights": {"1": 1, "2": 4},
            "label": "half- to full-beat cuts, half-beats always paired",
        },
        "aggressive": {
            "grid": "quarter_beat",
            "segment_min_step": 1,
            "segment_max_step": 4,
            "label": "quarter- to full-beat cuts",
        },
    }
    return presets.get((pace or "").lower())


@server.tool(annotations=_tool_annotations("sync_clips_to_song_beats"))
def sync_clips_to_song_beats(
    mode: str = "beat",
    target_mode: str = "auto",
    overlay_only: bool = False,
    source_handle: str = "",
    dry_run: bool = False,
    random_min_step: int = 1,
    random_max_step: int = 4,
    random_seed: int = 1337,
    min_trim_seconds: float = 0.0,
    min_result_duration: float = 0.0,
) -> str:
    """Sync timeline clips to a selected song's Apple beat map with editor-friendly defaults.

    This is the simpler wrapper over `trim_clips_to_beats()`:
      - source clip: selected beat-detected song, or the first detected song in the timeline
      - targets: selected video clips, overlay clips, or all visible clips depending on `target_mode`

    Args:
        mode: "beat", "half_beat", "quarter_beat", "bar", "section", "random", "random_half_beat", or "random_quarter_beat"
        target_mode: "auto", "selected", "overlay", or "all"
        overlay_only: Shortcut for target_mode="overlay"
        source_handle: Optional handle of the beat-detected song clip
        dry_run: Preview the trim plan without changing the timeline
        random_min_step: Random tail-window minimum when mode is random
        random_max_step: Random tail-window maximum when mode is random
        random_seed: Seed for deterministic random trims
        min_trim_seconds: Skip trims below this size (0 = auto)
        min_result_duration: Skip trims that would leave a shorter result (0 = auto)
    """
    effective_target_mode = "overlay" if overlay_only else target_mode
    randomize = mode in {"random", "random_half", "random_half_beat", "random_quarter", "random_quarter_beat"}
    params = {
        "grid": mode,
        "targetMode": effective_target_mode,
        "randomize": randomize,
        "randomMinStep": random_min_step,
        "randomMaxStep": random_max_step,
        "randomSeed": random_seed,
        "dryRun": dry_run,
    }
    if source_handle:
        params["sourceHandle"] = source_handle
    if min_trim_seconds > 0:
        params["minTrimSeconds"] = min_trim_seconds
    if min_result_duration > 0:
        params["minResultDuration"] = min_result_duration

    r = bridge.call("timeline.trimClipsToBeats", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    return _format_trim_to_beats_result(r, random_min_step, random_max_step, random_seed)


@server.tool(annotations=_tool_annotations("build_song_cut"))
def build_song_cut(
    pace: str = "natural",
    project_name: str = "Song Beat Cut",
    event_name: str = "",
    clip_handles: str = "",
    source_handle: str = "",
    source_project_name: str = "",
    clip_source_project_name: str = "",
    max_segments: int = 0,
    random_seed: int = 1337,
    allow_clip_reuse: bool = True,
    include_audio: bool = True,
    build_mode: str = "native",
    target_current_timeline: bool = False,
    dry_run: bool = False,
) -> str:
    """Build a no-gap main-timeline cut against a selected song using simple pacing presets.

    This is the simplified wrapper over `assemble_random_clips_to_song_beats()`:
      - it always creates a contiguous primary-storyline cut
      - it keeps the selected song attached underneath as the timing bed
      - it chooses the beat subdivision and cut length spread from `pace`

    Pace presets:
      - `natural`: mostly whole-beat cuts, sometimes two beats, rarely half-beats
      - `medium`: half-beat grid, random cuts of 1-2 beats
      - `fast`: half-beat grid, random cuts of 0.5-1 beat
      - `aggressive`: quarter-beat grid, random cuts of 0.25-1 beat

    Args:
        pace: "natural", "medium", "fast", or "aggressive"
        project_name: Name of the generated project
        event_name: Optional browser event filter for the clip pool
        clip_handles: Optional JSON array of browser clip handles
        source_handle: Optional handle of the beat-detected song clip in the timeline
        source_project_name: Optional sequence name containing the beat-detected song clip
        clip_source_project_name: Optional sequence name whose timeline clips should form the reusable video pool
        max_segments: Optional hard limit on generated cuts (0 = full song)
        random_seed: Seed for deterministic assembly
        allow_clip_reuse: Reuse browser clips when the pool is smaller than the song
        include_audio: Include the selected song as the audio track in the generated sequence
        build_mode: "native" for direct in-app assembly, or "fcpxml" for the XML import variant
        target_current_timeline: For native builds only, append directly into the active empty timeline instead of creating a new project
        dry_run: Preview the assembly plan without creating the native sequence
    """
    preset = _song_cut_preset(pace)
    if not preset:
        return 'pace must be one of: "natural", "medium", "fast", "aggressive"'

    result = assemble_random_clips_to_song_beats(
        grid=preset["grid"],
        project_name=project_name,
        event_name=event_name,
        clip_handles=clip_handles,
        source_handle=source_handle,
        source_project_name=source_project_name,
        clip_source_project_name=clip_source_project_name,
        segment_min_step=preset["segment_min_step"],
        segment_max_step=preset["segment_max_step"],
        step_weights=json.dumps(preset["step_weights"]) if preset.get("step_weights") else "",
        max_segments=max_segments,
        random_seed=random_seed,
        allow_clip_reuse=allow_clip_reuse,
        include_audio=include_audio,
        build_mode=build_mode,
        target_current_timeline=target_current_timeline,
        dry_run=dry_run,
    )

    prefix = (
        f"Preset: {pace.lower()}  {preset['label']}\n"
        f"Build mode: {build_mode.lower()}\n"
        f"Song attached underneath generated primary storyline"
    )
    return f"{prefix}\n{result}"


@server.tool(annotations=_tool_annotations("assemble_random_clips_to_song_beats"))
def assemble_random_clips_to_song_beats(
    grid: str = "half_beat",
    project_name: str = "Beat Random Cut",
    event_name: str = "",
    clip_handles: str = "",
    source_handle: str = "",
    source_project_name: str = "",
    clip_source_project_name: str = "",
    segment_min_step: int = 1,
    segment_max_step: int = 4,
    step_weights: str = "",
    max_segments: int = 0,
    random_seed: int = 1337,
    allow_clip_reuse: bool = True,
    include_audio: bool = True,
    build_mode: str = "native",
    target_current_timeline: bool = False,
    dry_run: bool = False,
) -> str:
    """Build a new sequence by randomly assigning browser clips to a selected song's Apple beat map.

    Uses the Apple beat-detected song already on the active timeline as the timing source,
    or from `source_project_name` when the active timeline is just the target container.
    The generated video clips are placed contiguously on the primary storyline with no gaps;
    the song audio is attached underneath as the timing bed.
    The video pool comes from either:
      - timeline clips in `clip_source_project_name`, or
      - browser clips in the active library:
      - if `clip_handles` is provided, use exactly those browser clips
      - else if `event_name` is provided, pull clips from matching events
      - else use all browser video clips in the active library

    Segment timing:
      - `grid` chooses the beat map: beat, half_beat, quarter_beat, bar, or section
      - `segment_min_step..segment_max_step` controls how many grid intervals each cut spans
      - `step_weights` can bias specific step sizes, for example `{"1": 1, "2": 8, "4": 3}`
      - clips are chosen randomly for each segment, with optional reuse

    Args:
        grid: "beat", "half_beat", "quarter_beat", "bar", or "section"
        project_name: Name of the generated random-cut project
        event_name: Optional browser event filter for the clip pool
        clip_handles: Optional JSON array of browser clip handles
        source_handle: Optional handle of the beat-detected song clip in the timeline
        source_project_name: Optional sequence name containing the beat-detected song clip
        clip_source_project_name: Optional sequence name whose timeline clips form the reusable video pool
        segment_min_step: Minimum number of grid intervals per cut
        segment_max_step: Maximum number of grid intervals per cut
          For example, quarter_beat with 1..4 gives random quarter-, half-, three-quarter-, and full-beat cut lengths.
        step_weights: Optional JSON object mapping step size to relative weight
        max_segments: Optional hard limit on generated cuts (0 = full song)
        random_seed: Seed for deterministic assembly
        allow_clip_reuse: Reuse browser clips when the pool is smaller than the song
        include_audio: Include the selected song as the audio track in the generated sequence
        build_mode: "native" for direct in-app assembly, or "fcpxml" for the XML import variant
        target_current_timeline: For native builds only, append directly into the active empty timeline instead of creating a new project
        dry_run: Preview the assembly plan without creating the native sequence
    """
    parsed_clip_handles = []
    if clip_handles:
        try:
            parsed_clip_handles = json.loads(clip_handles)
        except json.JSONDecodeError as e:
            return f"Invalid clip_handles JSON: {e}"
        if not isinstance(parsed_clip_handles, list):
            return "clip_handles must decode to a JSON array of browser clip handles"

    parsed_step_weights = {}
    if step_weights:
        try:
            parsed_step_weights = json.loads(step_weights)
        except json.JSONDecodeError as e:
            return f"Invalid step_weights JSON: {e}"
        if not isinstance(parsed_step_weights, dict):
            return "step_weights must decode to a JSON object of step -> weight"

    params = {
        "grid": grid,
        "projectName": project_name,
        "segmentMinStep": segment_min_step,
        "segmentMaxStep": segment_max_step,
        "randomSeed": random_seed,
        "allowClipReuse": allow_clip_reuse,
        "includeAudio": include_audio,
        "buildMode": build_mode,
        "targetCurrentTimeline": target_current_timeline,
        "dryRun": dry_run,
    }
    if parsed_step_weights:
        params["stepWeights"] = parsed_step_weights
    if event_name:
        params["eventName"] = event_name
    if parsed_clip_handles:
        params["clipHandles"] = parsed_clip_handles
    if source_handle:
        params["sourceHandle"] = source_handle
    if source_project_name:
        params["sourceProjectName"] = source_project_name
    if clip_source_project_name:
        params["clipSourceProjectName"] = clip_source_project_name
    if max_segments > 0:
        params["maxSegments"] = max_segments

    r = bridge.call("timeline.assembleRandomClipsToBeats", params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    source = r.get("source", {})
    lines = [
        f"{'Previewing' if r.get('dryRun') else 'Built'} {r.get('assignedClipCount', 0)}/{r.get('segmentCount', 0)} beat segments",
        f"Source: {source.get('name', '<unknown>')}  grid={r.get('grid')}  tempo={source.get('tempo', 0):.2f}  pool={r.get('clipPoolCount', 0)}",
        f"Project: {r.get('projectName', project_name)}  build={r.get('buildMethod', 'native')}  gaps={r.get('gapCount', 0)}  seed={r.get('randomSeed', random_seed)}",
    ]
    if not r.get("dryRun"):
        lines.append(
            f"Song attached: {'yes' if r.get('songAudioInserted') else 'no'}"
        )
    for entry in r.get("plan", [])[:12]:
        if entry.get("status") == "gap":
            lines.append(
                f"  gap: {entry.get('timelineStartSeconds', 0):.2f}s +{entry.get('durationSeconds', 0):.2f}s"
            )
        else:
            lines.append(
                f"  {entry.get('clipName', 'Clip')}: {entry.get('timelineStartSeconds', 0):.2f}s "
                f"+{entry.get('durationSeconds', 0):.2f}s from {entry.get('clipEvent', '')}"
            )
    if len(r.get("plan", [])) > 12:
        lines.append(f"  ... {len(r['plan']) - 12} more")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("import_srt_as_markers"))
def import_srt_as_markers(srt_content: str) -> str:
    """Import SRT subtitle content as markers in the current timeline.
    Each subtitle becomes a standard marker at the corresponding timecode.

    srt_content: SRT file content as string. Example:
      1
      00:00:05,000 --> 00:00:10,000
      Hello world

      2
      00:01:30,500 --> 00:01:35,000
      Second subtitle
    """
    import re

    # Parse SRT format: sequential blocks of "index / timestamp / text"
    blocks = re.split(r'\n\n+', srt_content.strip())
    marker_list = []

    for block in blocks:
        lines = block.strip().split('\n')
        if len(lines) < 3:  # need at least: index line, timestamp line, text line
            continue

        # We only use the start time -- FCP markers are points, not ranges
        ts_match = re.match(r'(\d{2}):(\d{2}):(\d{2})[,.](\d{3})', lines[1])
        if not ts_match:
            continue

        h, m, s, ms = int(ts_match.group(1)), int(ts_match.group(2)), int(ts_match.group(3)), int(ts_match.group(4))
        total_seconds = h * 3600 + m * 60 + s + ms / 1000.0
        text = ' '.join(lines[2:]).strip()

        marker_list.append({"time": total_seconds, "name": text, "kind": "standard"})

    if not marker_list:
        return "No valid SRT entries found"

    # Single batch call to add all markers at once (no playhead movement needed)
    r = bridge.call("timeline.addMarkers", markers=marker_list)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    applied = r.get("applied", 0)
    result = f"Imported {applied}/{len(marker_list)} markers from SRT"
    failed = [m for m in r.get("markers", []) if not m.get("success")]
    if failed:
        result += f"\nFailed: {len(failed)}"
        for m in failed[:5]:
            result += f"\n  - {m['time']:.1f}s: {m.get('error', '?')}"
    unnamed = [m for m in r.get("markers", []) if m.get("nameError")]
    if unnamed:
        result += f"\nText not set: {len(unnamed)}"
        for m in unnamed[:5]:
            result += f"\n  - {m['time']:.1f}s: {m['nameError']}"
    return result
