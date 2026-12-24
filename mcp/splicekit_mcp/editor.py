"""Effects, transitions, command palette, and AI editing commands."""

from .core import BridgeError, _err, _fmt, _tool_annotations, bridge, bridge_tool, server
from .timeline_edits import _BATCH_OUTCOME_UNKNOWN, _batch_entry, _batch_item_timed_out, _rpc_batch
from . import timeline_edits


# ============================================================
# Effects (video filters, generators, titles, audio)
# ============================================================
# Enumerate FCP's installed effects and apply them to clips.
# FCP organizes effects by type (filter, generator, title, audio).

@server.tool(annotations=_tool_annotations("list_effects"))
def list_effects(type: str = "filter", filter: str = "") -> str:
    """List available effects in FCP by type.

    Args:
        type: "filter" (video effects), "generator", "title", "audio", or "all"
        filter: Optional search string to filter by name or category.

    Returns effect name, effectID, category, and type for each.
    Use apply_effect() for video filters and audio effects, or insert_title()
    for titles and generators.
    """
    params = {"type": type}
    if filter:
        params["filter"] = filter
    r = bridge.call("effects.listAvailable", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    effects = r.get("effects", [])
    lines = [f"Available {type} effects: {r.get('count', len(effects))}"]
    lines.append("")

    if effects:
        lines.append(f"{'Name':<30} {'Category':<25} {'Type':<12} {'Effect ID'}")
        lines.append("-" * 100)
        for e in effects:
            lines.append(
                f"{e['name']:<30} {e.get('category', ''):<25} "
                f"{e.get('type', ''):<12} {e['effectID'][:40]}"
            )
    else:
        lines.append("No effects found.")

    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("apply_effect"))
def apply_effect(name: str = "", effectID: str = "") -> str:
    """Apply a video filter or audio effect to the selected clip(s).

    Select a clip first with timeline_action("selectClipAtPlayhead").
    Use list_effects() to see available effects or insert_title() for titles and generators.

    Args:
        name: Display name of the effect (e.g. "Gaussian Blur", "Vignette")
        effectID: The effect ID string

    Supports undo via timeline_action("undo").
    """
    if not name and not effectID:
        return "Error: provide either name or effectID"

    params = {}
    if effectID:
        params["effectID"] = effectID
    if name:
        params["name"] = name

    r = bridge.call("effects.apply", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    return f"Applied effect: {r.get('effect', '?')} ({r.get('effectID', '')})"


# ============================================================
# Transitions
# ============================================================
# FCP has 376+ built-in transitions. These tools enumerate them
# and apply them at edit points (between adjacent clips).

@server.tool(annotations=_tool_annotations("list_transitions"))
def list_transitions(filter: str = "") -> str:
    """List all available video transitions installed in FCP.

    Returns transition name, effectID, and category for each.
    Use the effectID or name with apply_transition() to add one.

    Args:
        filter: Optional search string to filter by name or category.
    """
    params = {}
    if filter:
        params["filter"] = filter
    r = bridge.call("transitions.list", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    transitions = r.get("transitions", [])
    default = r.get("defaultTransition", {})

    lines = [f"Available transitions: {r.get('count', len(transitions))}"]
    lines.append(f"Default: {default.get('name', '?')} ({default.get('effectID', '?')})")
    lines.append("")

    if transitions:
        lines.append(f"{'Name':<30} {'Category':<30} {'Effect ID'}")
        lines.append("-" * 90)
        for t in transitions:
            lines.append(
                f"{t['name']:<30} {t.get('category', ''):<30} {t['effectID'][:50]}"
            )
    else:
        lines.append("No transitions found.")

    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("apply_transition"))
def apply_transition(name: str = "", effectID: str = "", freeze_extend: bool = True) -> str:
    """Apply a specific transition at the current edit point.

    You can specify the transition by display name or effectID.
    Use list_transitions() to see available transitions.

    Args:
        name: Display name of the transition (e.g. "Cross Dissolve", "Flow")
        effectID: The effect ID (e.g. "FxPlug:4731E73A-...")
        freeze_extend: If True, automatically resolve missing-media transitions with freeze frames
            when there isn't enough media for the transition. This avoids the
            "not enough extra media" dialog and prevents ripple trimming.

    The transition is applied at the selected edit point (between clips).
    Select an edit point first with timeline_action("nextEdit") or
    timeline_action("previousEdit").
    """
    if not name and not effectID:
        return "Error: provide either name or effectID"

    params = {}
    if effectID:
        params["effectID"] = effectID
    if name:
        params["name"] = name
    params["freezeExtend"] = freeze_extend

    r = bridge.call("transitions.apply", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    msg = f"Applied transition: {r.get('transition', '?')} ({r.get('effectID', '')})"
    if r.get("freezeExtended"):
        msg += " (missing-media fixed with freeze frames)"
    return msg


@server.tool(annotations=_tool_annotations("apply_transition_to_all_clips"))
def apply_transition_to_all_clips() -> str:
    """Apply the default transition (Cross Dissolve) between every clip on the timeline.

    This selects all clips and adds the default transition at every edit point
    in a single operation. Much faster than applying transitions one at a time.
    Clips without enough extra media get freeze frames, so the project keeps its length.

    Use list_transitions() to see which transition is currently set as default.
    """
    r = bridge.call("command.execute", action="addTransitionToAll", type="timeline")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Command Palette
# ============================================================
# A floating search palette (like VS Code's Cmd+Shift+P) that
# can also pipe queries through Apple Intelligence for natural
# language editing commands.

@server.tool(annotations=_tool_annotations("show_command_palette"))
def show_command_palette() -> str:
    """Open the command palette inside FCP.
    The palette provides quick access to all FCP actions via fuzzy search,
    and supports natural language commands via Apple Intelligence.
    Shortcut: Cmd+Shift+P
    """
    r = bridge.call("command.show")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Command palette opened."


@server.tool(annotations=_tool_annotations("hide_command_palette"))
def hide_command_palette() -> str:
    """Close the command palette."""
    r = bridge.call("command.hide")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Command palette closed."


@server.tool(annotations=_tool_annotations("open_livecam"))
def open_livecam() -> str:
    """Open the LiveCam panel inside Final Cut Pro."""
    r = bridge.call("liveCam.show")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("close_livecam"))
def close_livecam() -> str:
    """Close the LiveCam panel."""
    r = bridge.call("liveCam.hide")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("get_livecam_status"))
def get_livecam_status() -> str:
    """Get the current LiveCam panel state, selected devices, recording flags, and destination."""
    r = bridge.call("liveCam.status")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("search_commands"))
def search_commands(query: str, limit: int = 20) -> str:
    """Search available FCP commands by name, keyword, or category.

    Returns matching commands sorted by relevance. Each result includes:
    name, action, type (timeline/playback/transcript), category, detail, shortcut.

    Use execute_command() to run one of the results.
    """
    r = bridge.call("command.search", query=query, limit=limit)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    commands = r.get("commands", [])
    if not commands:
        return f"No commands match '{query}'"

    lines = [f"Found {r.get('total', len(commands))} matches:"]
    for cmd in commands:
        shortcut = f"  [{cmd['shortcut']}]" if cmd.get("shortcut") else ""
        lines.append(f"  {cmd['name']:<30} {cmd['category']:<12} {cmd['type']}/{cmd['action']}{shortcut}")
        if cmd.get("detail"):
            lines.append(f"    {cmd['detail']}")

    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("execute_command"))
def execute_command(action: str, type: str = "timeline") -> str:
    """Execute a command from the palette by action name.

    Args:
        action: The action ID (e.g. "blade", "addColorBoard", "retimeSlow50")
        type: "timeline", "playback", or "transcript"

    This is equivalent to selecting a command in the palette and pressing Enter.
    """
    r = bridge.call("command.execute", action=action, type=type)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("ai_command"))
@bridge_tool
def ai_command(query: str) -> str:
    """Use Apple Intelligence (on-device LLM) to interpret a natural language
    editing instruction and execute the appropriate FCP actions.

    Examples:
      "cut at 3 seconds"
      "slow this clip to half speed"
      "add color correction"
      "go to the beginning and play"
      "add a chapter marker"

    The LLM translates your description into a sequence of FCP actions and
    executes them automatically. Falls back to keyword matching if Apple
    Intelligence is not available on this Mac.
    """
    r = bridge.call("command.ai", query=query)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    # Apple Intelligence+ (agentic) returns a summary string, not actions
    if r.get("summary"):
        return r["summary"]

    actions = r.get("actions", [])
    if not actions:
        return "No actions determined from query."

    calls = []
    group_ends = []
    outcomes = {}

    def queue(act):
        act_type = act.get("type", "timeline")
        if act_type == "repeat_pattern":
            count = act.get("count", 1)
            inner = act.get("actions", [])
            render = [queue(sub) for _ in range(count) for sub in inner]

            def render_pattern():
                known = [message for show in render if (message := show()) is not None]
                if render and not known:
                    return None
                partial = f" (partial: {len(known)}/{len(render)} actions reported)" if len(known) < len(render) else ""
                return f"repeat_pattern x{count}{partial}: " + "; ".join(known)

            return render_pattern

        suffix = "ok"
        if act_type == "seek":
            seconds = act.get("seconds", 0)
            label = f"seek({seconds}s)"
            suffix = f"{seconds}s"
            calls.append(_batch_entry("playback.seekToTime", seconds=seconds))
        elif act_type == "effect":
            name = act.get("name", "")
            label = f"effect '{name}'"
            calls.append(_batch_entry("timeline.action", action="selectClipAtPlayhead"))
            calls.append(_batch_entry("effects.apply", name=name))
        elif act_type == "transition":
            name = act.get("name", "")
            label = f"transition '{name}'"
            calls.append(_batch_entry("transitions.apply", name=name, freezeExtend=True))
        elif act_type in {"scene_detect", "scene_markers"}:
            label = act_type
            mode = "detect" if act_type == "scene_detect" else "markers"
            suffix = "changes" if mode == "detect" else "markers"
            calls.append(_batch_entry("scene.detect", threshold=0.35, action=mode, sampleInterval=0.1))
        else:
            action = act.get("action", "")
            repeat = act.get("repeat", 1)
            label = f"{act_type}.{action}"
            if repeat <= 0:
                return lambda: f"{label} -> ok"
            if repeat > 1:
                suffix = f"x{repeat} -> ok"
            calls.extend([_batch_entry(f"{act_type}.action", action=action)] * repeat)

        end = len(calls)
        group_ends.append(end)

        def render():
            entry = outcomes.get(end)
            if entry is None:
                return None
            if _err(entry):
                return f"Error on {label}: {entry['error']}"
            if act_type == "seek":
                return f"seek -> {suffix}"
            if act_type in {"scene_detect", "scene_markers"}:
                return f"{label} -> {entry['result'].get('count', 0)} {suffix}"
            if suffix != "ok":
                return f"{label} {suffix}"
            return f"{label} -> ok"

        return render

    render_results = [queue(act) for act in actions]
    cursor = 0
    group = 0
    interrupted = None
    while cursor < len(calls) and interrupted is None:
        try:
            batch = _rpc_batch(calls[cursor:cursor + timeline_edits._BATCH_CHUNK_SIZE])
        except BridgeError as e:
            interrupted = str(e)
            break
        for entry in batch["results"]:
            cursor += 1
            if _err(entry) or cursor == group_ends[group]:
                # On an ordinary error skip the rest of this action, but
                # continue with the next one. A timed-out edit might still run.
                cursor = group_ends[group]
                outcomes[cursor] = entry
                group += 1
                if _batch_item_timed_out(entry.get("error")):
                    interrupted = _BATCH_OUTCOME_UNKNOWN
                    break

    known = [message for render in render_results if (message := render()) is not None]
    summary = f"AI executed {len(known)} action(s)"
    if interrupted:
        previous_end = group_ends[group - 1] if group else 0
        if cursor > previous_end:
            known.append(f"Confirmed {cursor - previous_end} RPC step(s) of the unfinished action.")
        known.append(f"Batch interrupted: {interrupted}")
    return summary + ":\n" + "\n".join(known)


@server.tool(annotations=_tool_annotations("ai_command_gemma"))
def ai_command_gemma(query: str, model: str = "unsloth/gemma-4-E4B-it-UD-MLX-4bit") -> str:
    """Use Gemma 4 (via MLX on Apple Silicon) for agentic natural language editing.
    Unlike ai_command which uses a fixed action schema, this runs a multi-turn
    tool-calling loop and can access all bridge methods.
    Requires mlx-lm server: python -m mlx_lm.server --model unsloth/gemma-4-E4B-it-UD-MLX-4bit

    Args:
        query: Natural language editing instruction
        model: HuggingFace model ID (default: unsloth/gemma-4-E4B-it-UD-MLX-4bit)
    """
    r = bridge.call("command.aiGemma", query=query, model=model)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return r.get("summary", "Done.")
