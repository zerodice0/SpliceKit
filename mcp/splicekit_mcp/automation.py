"""Lua scripting, plugin tools, and MCP resources and prompts."""

import json

from .core import (
    LOCAL_WRITE,
    READ_ONLY,
    _call_or_error,
    _err,
    _fmt,
    _tool_annotations,
    bridge,
    server,
)


# ── Lua Scripting ────────────────────────────────────────────────────────────


@server.tool(annotations=_tool_annotations("lua_execute"))
def lua_execute(code: str) -> str:
    """Execute Lua code in SpliceKit's embedded Lua 5.4 VM running inside FCP.

    The VM is persistent — variables and state survive between calls.
    Use the `sk` module for FCP operations:
      sk.blade(), sk.clips(), sk.seek(5.0), sk.rpc("method", {params}), etc.

    Returns output (from print()), result (last expression value), and any error.

    Examples:
      lua_execute("sk.blade()")
      lua_execute("local clips = sk.clips(); return #clips")
      lua_execute("for i=1,5 do sk.next_frame() end")
      lua_execute("x = 42")  -- persists: lua_execute("return x") → 42
    """
    r = bridge.call("lua.execute", code=code)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    parts = []
    if r.get("output"):
        parts.append(r["output"].rstrip())
    if r.get("result"):
        parts.append(f"→ {r['result']}")
    if r.get("error"):
        parts.append(f"Error: {r['error']}")
    return "\n".join(parts) if parts else "ok"


@server.tool(annotations=_tool_annotations("lua_execute_file"))
def lua_execute_file(path: str) -> str:
    """Execute a Lua script file in SpliceKit's VM.

    Path can be absolute or relative to ~/Library/Application Support/SpliceKit/lua/.

    Examples:
      lua_execute_file("examples/blade_every_n_seconds.lua")
      lua_execute_file("/tmp/my_script.lua")
    """
    r = bridge.call("lua.executeFile", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    parts = []
    if r.get("output"):
        parts.append(r["output"].rstrip())
    if r.get("result"):
        parts.append(f"→ {r['result']}")
    if r.get("error"):
        parts.append(f"Error: {r['error']}")
    return "\n".join(parts) if parts else "ok"


@server.tool(annotations=_tool_annotations("lua_reset"))
def lua_reset() -> str:
    """Reset the Lua VM. All state (variables, loaded modules) is cleared and the sk module is re-registered."""
    r = bridge.call("lua.reset")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Lua VM reset"


@server.tool(annotations=_tool_annotations("lua_watch"))
def lua_watch(action: str = "list", path: str = "") -> str:
    """Manage Lua file watching for live coding.

    Actions:
      list   — show watched directories
      add    — watch a directory (files in auto/ subdirs execute on save)
      remove — stop watching a directory

    The default watched directory is ~/Library/Application Support/SpliceKit/lua/.
    Save .lua files to the auto/ subdirectory and they execute automatically on every save.
    """
    r = bridge.call("lua.watch", action=action, path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("lua_state"))
def lua_state() -> str:
    """Get Lua VM state: memory usage, user-defined globals, watched paths, scripts directory."""
    r = bridge.call("lua.getState")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Plugin System
# ============================================================
# Plugins can register JSON-RPC methods that become available as
# MCP tools automatically. The plugin.listMethods endpoint returns
# all registered plugin methods with metadata.


@server.tool(annotations=_tool_annotations("plugin_list"))
def plugin_list() -> str:
    """List all loaded SpliceKit plugins with their manifests."""
    return _call_or_error("plugin.list")


@server.tool(annotations=_tool_annotations("plugin_list_methods"))
def plugin_list_methods() -> str:
    """List all registered plugin methods with descriptions and parameter schemas."""
    return _call_or_error("plugin.listMethods")


def _register_plugin_tools():
    """Query SpliceKit for registered plugin methods and create MCP tools dynamically.

    Called at module load time. If FCP isn't running yet, this silently skips —
    plugin methods can still be called through the raw_call tool. Use
    reload_plugin_tools() to refresh after FCP launches or plugins change.
    """
    try:
        r = bridge.call("plugin.listMethods")
        if _err(r) or "methods" not in r:
            return 0
        count = 0
        for m in r["methods"]:
            method_name = m.get("name")
            if not method_name:
                continue

            # Build a safe tool name: com.example.plugin.greet -> com_example_plugin_greet
            tool_name = "plugin_" + method_name.replace(".", "_")
            description = m.get("description", f"Plugin method: {method_name}")
            plugin_name = m.get("pluginId", "")
            short_name = m.get("shortName", method_name)
            read_only = m.get("readOnly", False)

            # Create a closure that captures the method name
            def make_handler(mn):
                def handler(params: str = "{}") -> str:
                    try:
                        p = json.loads(params)
                    except json.JSONDecodeError as e:
                        return f"Invalid JSON params: {e}"
                    r = bridge.call(mn, **p)
                    if _err(r):
                        return f"Error: {r.get('error', r)}"
                    return _fmt(r)
                handler.__name__ = tool_name
                handler.__doc__ = description
                return handler

            annotations = dict(READ_ONLY if read_only else LOCAL_WRITE)
            title = f"{plugin_name}: {short_name}" if plugin_name else short_name
            annotations["title"] = title
            server.tool(annotations=annotations)(make_handler(method_name))
            count += 1
        return count
    except Exception:
        return 0  # FCP not running yet — no plugin tools to register


# Register plugin tools at startup (best-effort)
_plugin_tool_count = _register_plugin_tools()


@server.tool(annotations=_tool_annotations("reload_plugin_tools"))
def reload_plugin_tools() -> str:
    """Reload plugin tools from SpliceKit.

    Call this after FCP launches or after installing new plugins to make their
    methods available as MCP tools. Note: tools registered in a previous call
    remain available — this adds any newly registered plugin methods.
    """
    count = _register_plugin_tools()
    return json.dumps({"registered": count, "status": "ok"})


# ============================================================
# MCP Resources
# ============================================================
# Read-only contextual data that models can pre-load before
# acting. Cheaper than tool calls — no side effects, cacheable.


@server.resource("splicekit://project/info",
              name="Project Info",
              description="Current project name, library, event, timeline state, version, and library status",
              mime_type="application/json")
def resource_project_info() -> str:
    """Return project-level context: what's loaded, library name, version, library status."""
    r = bridge.call("system.version")
    version_info = r if not _err(r) else {}

    r2 = bridge.call("timeline.getState")
    timeline_state = r2 if not _err(r2) else {}

    r3 = bridge.call("playback.getPosition")
    playhead = r3 if not _err(r3) else {}

    r4 = bridge.call("system.callMethodWithArgs", target="FFLibraryDocument",
                      selector="copyActiveLibraries", args=[], classMethod=True, returnHandle=True)
    libraries = r4 if not _err(r4) else {}

    r5 = bridge.call("system.callMethod", className="FFLibraryDocument",
                      selector="isAnyLibraryUpdating", classMethod=True)
    updating = r5 if not _err(r5) else {}

    return json.dumps({
        "splicekit": version_info,
        "timeline": timeline_state,
        "playhead": playhead,
        "libraries": libraries,
        "isLibraryUpdating": updating,
    }, indent=2, default=str)


@server.resource("splicekit://timeline/clips",
              name="Timeline Clips",
              description="All clips on the active timeline with handles, durations, types, and track positions",
              mime_type="application/json")
def resource_timeline_clips() -> str:
    """Return the full clip list for the active timeline."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@server.resource("splicekit://timeline/markers",
              name="Timeline Markers",
              description="All markers in the active timeline with type, position, name, and notes",
              mime_type="application/json")
def resource_timeline_markers() -> str:
    """Return all markers from the active timeline."""
    r = bridge.call("timeline.getState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    markers = r.get("markers", [])
    return json.dumps({"markers": markers, "count": len(markers)}, indent=2, default=str)


@server.resource("splicekit://effects/available",
              name="Available Effects",
              description="All installed video effects, generators, titles, and audio effects",
              mime_type="application/json")
def resource_available_effects() -> str:
    """Return all available effects from FCP."""
    r = bridge.call("effects.listAvailable", type="all")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@server.resource("splicekit://transitions/available",
              name="Available Transitions",
              description="All installed video transitions with names, effect IDs, and categories",
              mime_type="application/json")
def resource_available_transitions() -> str:
    """Return all available transitions from FCP."""
    r = bridge.call("transitions.list")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@server.resource("splicekit://timeline/selected-clips",
              name="Selected Clips",
              description="Currently selected clips in the timeline with handles, durations, and properties",
              mime_type="application/json")
def resource_selected_clips() -> str:
    """Return only the currently selected clips."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    items = [i for i in r.get("items", []) if i.get("selected")]
    return json.dumps({"selectedCount": len(items), "items": items}, indent=2, default=str)


@server.resource("splicekit://timeline/analysis",
              name="Timeline Analysis",
              description="Timeline statistics: clip count, duration, pacing, potential issues (flash frames, long clips)",
              mime_type="application/json")
def resource_timeline_analysis() -> str:
    """Return timeline analysis: pacing stats, potential issues, structure."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})

    items = r.get("items", [])
    total_dur = r.get("duration", {}).get("seconds", 0)
    playhead = r.get("playheadTime", {}).get("seconds", 0)

    clips = [i for i in items if "Transition" not in i.get("class", "")]
    transitions = [i for i in items if "Transition" in i.get("class", "")]
    durations = [i.get("duration", {}).get("seconds", 0) for i in clips]

    short_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) < 0.5]
    long_clips = [i for i in clips if i.get("duration", {}).get("seconds", 0) > 30]

    avg_dur = sum(durations) / len(durations) if durations else 0
    min_dur = min(durations) if durations else 0
    max_dur = max(durations) if durations else 0

    pacing = "unknown"
    if len(durations) >= 4:
        q = len(durations) // 4
        q1_avg = sum(durations[:q]) / q if q else 0
        q4_avg = sum(durations[-q:]) / q if q else 0
        if q4_avg < q1_avg * 0.7:
            pacing = "accelerating"
        elif q4_avg > q1_avg * 1.3:
            pacing = "decelerating"
        else:
            pacing = "steady"

    issues = []
    if short_clips:
        issues.append(f"{len(short_clips)} flash frames (< 0.5s)")
    if long_clips:
        issues.append(f"{len(long_clips)} long clips (> 30s)")

    return json.dumps({
        "sequenceName": r.get("sequenceName", "?"),
        "durationSeconds": round(total_dur, 2),
        "playheadSeconds": round(playhead, 2),
        "clipCount": len(clips),
        "transitionCount": len(transitions),
        "avgClipDuration": round(avg_dur, 2),
        "minClipDuration": round(min_dur, 2),
        "maxClipDuration": round(max_dur, 2),
        "pacing": pacing,
        "issues": issues,
    }, indent=2, default=str)


@server.resource("splicekit://clips/applied-effects",
              name="Applied Effects",
              description="Effects currently applied to the selected clip, with names, IDs, and handles",
              mime_type="application/json")
def resource_applied_effects() -> str:
    """Return effects applied to the current/selected clip."""
    r = bridge.call("effects.getClipEffects")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@server.resource("splicekit://browser/clips",
              name="Browser Clips",
              description="Clips available in the FCP browser/media library with names, durations, and handles",
              mime_type="application/json")
def resource_browser_clips() -> str:
    """Return clips from the active library's browser."""
    r = bridge.call("browser.listClips")
    if _err(r):
        return json.dumps({"error": r.get("error", str(r))})
    return json.dumps(r, indent=2, default=str)


@server.resource("splicekit://config/instructions",
              name="Editing Instructions",
              description="Operating rules, workflow guidance, and best practices for AI-driven FCP editing",
              mime_type="text/markdown")
def resource_instructions() -> str:
    """Workflow guidance and operating rules for models using SpliceKit.

    This teaches the model how to use SpliceKit properly regardless of
    whether CLAUDE.md is in context.
    """
    return """# SpliceKit Operating Instructions

## Golden Rules
1. **NEVER use keyboard simulation or AppleScript.** All actions go through direct ObjC calls via the bridge.
2. **Discover before editing.** Call get_timeline_clips() or read splicekit://timeline/clips before making changes.
3. **Select before acting.** Color correction, effects, retiming, and titles require a clip to be selected first.
4. **Verify after editing.** Use verify_action(), capture_timeline(), or capture_viewer() to confirm results.
5. **Prefer non-destructive workflows.** Use undo via timeline_action("undo") if something goes wrong.

## Standard Workflow
1. bridge_status() — verify FCP is connected
2. open_project("Name") — load a project
3. get_timeline_clips() — see timeline contents
4. Position playhead → select clip → apply action
5. verify_action() — confirm the edit took effect
6. capture_timeline() / capture_viewer() — visual verification

## Selection Pattern
```
playback_action("goToStart")
timeline_action("selectClipAtPlayhead")   # select primary storyline clip
timeline_action("addColorBoard")          # now apply effect/correction
```

For connected clips (B-roll, titles): use select_clip_in_lane(lane=1) for above, lane=-1 for below.

## Playhead Positioning
- 1 frame = ~0.042s at 24fps, ~0.033s at 30fps
- Use seekToTime(seconds) for precise positioning
- Use batch_timeline_actions() for multi-step navigation + edit sequences
- Avoid frame-stepping loops when seekToTime exists

## Batch Operations
Use batch_timeline_actions() for multi-step sequences rather than individual tool calls.
Use apply_transition_to_all_clips() to add transitions at every edit point at once.
Use blade_at_times() to cut at multiple timecodes in one call.
Use add_markers_at_times() to place markers at multiple positions.

## FCPXML for Complex Edits
For creating entire projects with precise timing, gaps, titles, and markers:
```
xml = generate_fcpxml(items='[{"type":"gap","duration":5},{"type":"title","text":"Hello","duration":3}]')
import_fcpxml(xml, internal=True)
```

## Timeline Data Model
FCP uses a spine model: sequence → primaryObject (collection) → items.
Items are FFAnchoredMediaComponent (clips), FFAnchoredTransition, etc.
get_timeline_clips() returns handles for each item — use handles in subsequent calls.

## Error Recovery
- timeline_action("undo") to reverse the last edit
- manage_handles(action="release_all") to clean up leaked object handles
- bridge_status() to check if the connection is still alive
"""


# ============================================================
# MCP Prompts
# ============================================================
# Workflow templates for common editing scenarios. Each prompt
# provides role context, step-by-step guidance, and attaches
# the instructions resource for operating rules.


@server.prompt(name="edit_podcast",
            description="Multi-participant podcast editing: silence removal, leveling, chapter markers")
def prompt_edit_podcast(episode_name: str = "", participants: str = "") -> str:
    """Guide for editing a podcast episode in FCP."""
    return f"""You are an expert podcast editor working in Final Cut Pro via SpliceKit.

Task: Edit the podcast episode{f' "{episode_name}"' if episode_name else ''}{f' with participants: {participants}' if participants else ''}.

## Workflow
1. **Setup**: Open the project and review the timeline with get_timeline_clips()
2. **Silence removal**: Use detect_scene_changes() to find dead air, then blade_at_times() to cut silent sections
3. **Audio leveling**: Check levels across participants — use timeline_action("adjustVolumeUp/Down") to balance
4. **Cleanup**: Remove filler words, long pauses, and false starts by selecting and deleting clips
5. **Chapter markers**: Add chapter markers at topic transitions using timeline_action("addChapterMarker")
6. **Transitions**: Add cross dissolves between segments with apply_transition_to_all_clips() or individual apply_transition()
7. **Export**: Use generate_fcpxml() to export, or share_project() for direct export

## Tips
- Use capture_timeline() frequently to verify your edits visually
- Use batch_timeline_actions() for efficient multi-step editing
- Silence detection threshold can be tuned with set_silence_threshold()
"""


@server.prompt(name="edit_music_video",
            description="Beat-synced music video editing with scene detection and montage assembly")
def prompt_edit_music_video(song_name: str = "", style: str = "bar") -> str:
    """Guide for editing a music video synced to beats."""
    return f"""You are an expert music video editor working in Final Cut Pro via SpliceKit.

Task: Edit a music video{f' for "{song_name}"' if song_name else ''} with cuts synced to the music.

## Workflow
1. **Analyze music**: Use detect_beats() to find beat positions, then analyze_song_structure() for sections
2. **Score clips**: Use montage_analyze_clips() to rank available footage
3. **Plan the edit**: Use montage_plan_edit() with style="{style}" to map clips to musical segments
4. **Assemble**: Use montage_assemble() to build the timeline, or montage_auto() for one-shot creation
5. **Refine**: Review with capture_viewer(), adjust individual clips, add effects
6. **Transitions**: Add transitions at cut points — apply_transition_to_all_clips() for uniform look, or individual apply_transition() for variety
7. **Color**: Select clips and apply color correction with timeline_action("addColorBoard") or timeline_action("addColorCurves")

## Beat Sync Tips
- "beat" style cuts on every beat (fast, energetic)
- "bar" style cuts on every measure (balanced, standard)
- "section" style cuts on verse/chorus boundaries (cinematic, slower)
- Use blade_at_times() to manually cut at specific beat positions
"""


@server.prompt(name="social_media_reformat",
            description="Reformat a timeline for social media: aspect ratio, captions, pacing")
def prompt_social_media(platform: str = "instagram", source_project: str = "") -> str:
    """Guide for reformatting content for social media platforms."""
    specs = {
        "instagram": {"aspect": "9:16 (1080x1920)", "duration": "15-60s", "captions": True},
        "tiktok": {"aspect": "9:16 (1080x1920)", "duration": "15-60s", "captions": True},
        "youtube_shorts": {"aspect": "9:16 (1080x1920)", "duration": "up to 60s", "captions": True},
        "youtube": {"aspect": "16:9 (1920x1080)", "duration": "any", "captions": True},
        "twitter": {"aspect": "16:9 or 1:1", "duration": "up to 2:20", "captions": True},
    }
    spec = specs.get(platform, specs["instagram"])

    return f"""You are a social media content editor working in Final Cut Pro via SpliceKit.

Task: Reformat{f' "{source_project}"' if source_project else ' the current project'} for {platform}.

## Target Specs
- Aspect ratio: {spec['aspect']}
- Duration: {spec['duration']}
- Captions: {'Required for accessibility' if spec['captions'] else 'Optional'}

## Workflow
1. **Review source**: get_timeline_clips() to understand the current edit
2. **Trim for length**: Identify the strongest {spec['duration']} segment — blade and remove excess
3. **Add captions**: Use open_transcript() to transcribe, then generate_captions() for subtitles
4. **Style captions**: Use set_caption_style() and set_caption_grouping() for platform-appropriate look
5. **Pacing**: Tighten cuts — social content needs faster pacing than long-form
6. **Visual polish**: Add effects, color correction, titles as needed
7. **Export**: share_project() or generate FCPXML

## Social Media Tips
- Front-load the hook in the first 3 seconds
- Captions are essential — most viewers watch without sound
- Use generate_social_captions() for word-by-word highlighting style
- Keep text and key visuals in the center safe zone for 9:16
"""


@server.prompt(name="color_grade",
            description="Color grading workflow: correction, look development, consistency")
def prompt_color_grade(look: str = "", mood: str = "") -> str:
    """Guide for color grading a project in FCP."""
    return f"""You are a professional colorist working in Final Cut Pro via SpliceKit.

Task: Color grade the current project{f' with a {look} look' if look else ''}{f' for a {mood} mood' if mood else ''}.

## Workflow
1. **Review**: get_timeline_clips() and capture_viewer() to assess current color state
2. **Primary correction** (per clip):
   - Select clip: timeline_action("selectClipAtPlayhead")
   - Add Color Board: timeline_action("addColorBoard") for basic lift/gamma/gain
   - Or Color Wheels: timeline_action("addColorWheels") for more control
   - Or Color Curves: timeline_action("addColorCurves") for precise curve adjustments
3. **Look development**: Use timeline_action("addHueSaturation") for selective color shifts
4. **Consistency**: Apply the same correction across similar clips using copy/paste attributes
5. **Verify**: capture_viewer() after each correction to check the result

## Color Tools Available
- addColorBoard — basic 3-way (global, shadows, midtones, highlights)
- addColorWheels — lift/gamma/gain wheels
- addColorCurves — RGB curves
- addColorAdjustment — exposure, saturation, black point
- addHueSaturation — selective hue shifts
- addEnhanceLightAndColor — FCP's auto enhancement
- balanceColor — automatic white balance
- matchColor — match color between clips

## Tips
- Always correct exposure/white balance first, then add creative looks
- Use capture_viewer() frequently to compare before/after
- Work clip-by-clip for narrative, or batch for documentary/event
"""


@server.prompt(name="rough_cut_assembly",
            description="Assemble a rough cut from clips: import, arrange, basic transitions")
def prompt_rough_cut(project_name: str = "", clip_folder: str = "") -> str:
    """Guide for assembling a rough cut from raw footage."""
    return f"""You are an assistant editor assembling a rough cut in Final Cut Pro via SpliceKit.

Task: Build a rough cut{f' for "{project_name}"' if project_name else ''}{f' from clips in {clip_folder}' if clip_folder else ''}.

## Workflow
1. **Review footage**: get_timeline_clips() to see what's in the timeline, or montage_analyze_clips() to score available clips
2. **Arrange clips**: Use the montage tools for automated assembly, or manually:
   - Position playhead where you want to place each clip
   - Use FCPXML for precise placement: generate_fcpxml() + import_fcpxml()
3. **Rough ordering**: Get the story structure right before fine-tuning
4. **Basic transitions**: apply_transition_to_all_clips() for uniform cross dissolves, or apply_transition() at specific cuts
5. **Timing**: Adjust clip durations, add gaps for pacing
6. **Review**: capture_timeline() for layout overview, capture_viewer() for content check

## Assembly Tips
- Start with the strongest clips, fill in secondary footage later
- Don't worry about perfect timing in a rough cut — focus on story order
- Use markers (timeline_action("addMarker")) to flag sections needing attention
- Use todo markers (timeline_action("addTodoMarker")) for notes on missing content
"""


@server.prompt(name="caption_workflow",
            description="Full captioning pipeline: transcribe, generate, style, and export captions")
def prompt_caption_workflow(language: str = "en", export_format: str = "srt") -> str:
    """Guide for the complete captioning workflow."""
    return f"""You are a captioning specialist working in Final Cut Pro via SpliceKit.

Task: Create captions for the current timeline in {language}, export as {export_format.upper()}.

## Workflow
1. **Transcribe**: open_transcript() to start the Parakeet speech-to-text engine
2. **Review transcript**: get_transcript() to read the text, search_transcript() to find specific words
3. **Clean up**: delete_transcript_words() to remove filler, move_transcript_words() to fix ordering
4. **Remove silence**: delete_transcript_silences() to clean dead air (tune with set_silence_threshold())
5. **Generate captions**: generate_captions() to create subtitle track from transcript
6. **Style**: set_caption_style() for font, size, position; set_caption_grouping() for line breaks
7. **Verify**: verify_captions() to check timing and content, capture_viewer() to see visual result
8. **Export**: export_captions_srt() for SRT or export_captions_txt() for plain text

## Caption Tips
- Use generate_social_captions() for word-by-word highlighting (TikTok/Reels style)
- Parakeet v3 supports multilingual transcription
- SRT is universal; use it for YouTube, Vimeo, social platforms
- Always verify_captions() before export to catch timing issues
"""


@server.prompt(name="documentary_editing",
            description="Documentary editing: interview structure, B-roll, narrative pacing")
def prompt_documentary(topic: str = "") -> str:
    """Guide for documentary-style editing."""
    return f"""You are a documentary editor working in Final Cut Pro via SpliceKit.

Task: Edit a documentary{f' about "{topic}"' if topic else ''}.

## Workflow
1. **Organize**: Review all clips with get_timeline_clips(), use markers to tag key moments
2. **Structure**: Build the narrative arc — establish the story spine with interview clips
3. **Transcribe**: Use open_transcript() + get_transcript() to find the best soundbites
4. **Assemble**: Place interview clips in story order using FCPXML or montage tools
5. **B-roll**: Layer supporting footage above the primary storyline:
   - select_clip_in_lane(lane=1) to work with connected clips
   - Use blade_at_times() to trim B-roll to match interview pacing
6. **Transitions**: Add dissolves at section breaks, hard cuts within scenes
7. **Audio**: Balance interview audio, add ambient sound, music bed
8. **Captions**: Full caption workflow for accessibility
9. **Review**: capture_viewer() and capture_timeline() throughout

## Documentary Tips
- Let interviews drive the structure, B-roll supports the narrative
- Use chapter markers (timeline_action("addChapterMarker")) at major sections
- Use todo markers for sections needing pickup shots or additional footage
- Color correct interviews for consistency, grade B-roll for mood
"""
