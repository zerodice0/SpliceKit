"""Batched timeline edits, timeline analysis, and time-based edits."""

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
        if response.get("stopReason"):
            interrupted = f"{response['stopReason']}. The remaining actions did not run."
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
    if r.get("stopReason"):
        lines.append(f"{r['stopReason']}. The remaining cuts were not made.")
    for c in r.get("cuts", []):
        status = "OK" if c.get("success") else f"FAILED: {c.get('error', '?')}"
        lines.append(f"  {c['time']:.2f}s -> {status}")
    return "\n".join(lines)
