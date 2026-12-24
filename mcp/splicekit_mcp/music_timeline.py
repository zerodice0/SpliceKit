"""Song structure overlays, soundtracks, and montages."""

from .core import _err, _fmt, _tool_annotations, bridge, server
from .music import _run_structure_analyzer


# ============================================================
# Song Structure Blocks (Color-Coded Timeline Sections)
# ============================================================
# Places song structure labels in FCP's native caption lane — the
# thin dedicated area above the timeline clips.

@server.tool(annotations=_tool_annotations("song_structure_blocks"))
def song_structure_blocks(file_path: str, sensitivity: float = 0.5,
                          min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Analyze a song and place section labels in FCP's native caption lane.

    Creates native FCP caption objects showing the song structure (intro, verse,
    chorus, bridge, outro) in the thin dedicated caption area above the timeline.
    Each section appears as a labeled block in the caption lane.

    Args:
        file_path: Path to audio file to analyze for song structure.
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns summary of structure blocks placed in the caption lane.
    """
    import os
    # Run structure analysis
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    structure = data.get("structure", [])
    if not structure:
        return "Error: no song structure detected"

    r = bridge.call("structure.generateCaptions", sections=structure)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    caption_count = r.get("captionCount", 0)
    lines = [
        f"Structure Blocks: {os.path.basename(file_path)}",
        f"BPM: {data.get('bpm', '?')}  Sections: {len(structure)}  Captions placed: {caption_count}",
        f"Placed in caption lane (same area as subtitles)",
        "",
    ]
    for s in structure:
        lines.append(f"  {s['label'].upper():15s}  {s['start']:7.1f}s - {s['end']:7.1f}s  ({s['duration']:.1f}s)")

    lines.append(f"\nToggle visibility: View > Timeline Index > Captions tab")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("toggle_structure_blocks"))
def toggle_structure_blocks() -> str:
    """Toggle visibility of song structure blocks on the timeline.

    If structure blocks exist, removes them. If they don't exist,
    returns an error (use song_structure_blocks to create them first).
    """
    r = bridge.call("structure.toggle")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    removed = r.get("removed", 0)
    if removed > 0:
        return f"Removed {removed} structure block storyline(s)"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("remove_structure_blocks"))
def remove_structure_blocks() -> str:
    """Remove all song structure blocks from the timeline."""
    r = bridge.call("structure.remove")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    removed = r.get("removed", 0)
    return f"Removed {removed} structure block storyline(s)"


# ============================================================
# Sections Bar (Custom Timeline View)
# ============================================================
# A dedicated color-coded bar injected into FCP's timeline showing
# song structure sections. Each section has its own color and can be
# modified via right-click context menu or these MCP tools.

@server.tool(annotations=_tool_annotations("song_structure_sections"))
def song_structure_sections(file_path: str, sensitivity: float = 0.5,
                             min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Analyze a song and display color-coded sections in a dedicated bar above the timeline.

    Creates a thin, color-coded bar above the FCP timeline showing the song
    structure (intro, verse, chorus, bridge, outro). Each section type gets
    its own color. Right-click any section to change its color, rename it,
    or remove it. Right-click empty space to add new sections.

    The sections bar is a custom view — independent from captions, roles,
    or any other FCP system. Sections persist per-project.

    Args:
        file_path: Path to audio file to analyze.
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns summary of sections placed in the bar.
    """
    import os
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    structure = data.get("structure", [])
    if not structure:
        return "Error: no song structure detected"

    r = bridge.call("sections.show", sections=structure)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    lines = [
        f"Sections Bar: {os.path.basename(file_path)}",
        f"BPM: {data.get('bpm', '?')}  Sections: {r.get('sectionCount', len(structure))}",
        "",
    ]
    for s in structure:
        lines.append(f"  {s['label']:15s}  {s['start']:7.1f}s - {s['end']:7.1f}s  ({s['duration']:.1f}s)")
    lines.append(f"\nRight-click the sections bar to change colors, rename, add, or remove sections.")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("get_sections"))
def get_sections() -> str:
    """Get the current sections displayed in the timeline sections bar."""
    r = bridge.call("sections.get")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("hide_sections"))
def hide_sections() -> str:
    """Hide the sections bar from the timeline."""
    r = bridge.call("sections.hide")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Sections bar hidden"


# ============================================================
# FlexMusic (Dynamic Soundtrack)
# ============================================================
# FCP's built-in AI music engine. Songs can stretch/shrink to
# any duration by rearranging their musical sections dynamically.

@server.tool(annotations=_tool_annotations("flexmusic_list_songs"))
def flexmusic_list_songs(filter: str = "") -> str:
    """List available FlexMusic songs that can dynamically fit any project duration.

    Args:
        filter: Optional search filter for song name, mood, or genre.

    Returns list of songs with uid, name, artist, mood, pace, and genres.
    Songs dynamically adjust their arrangement to match any target duration.
    """
    r = bridge.call("flexmusic.listSongs", filter=filter)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("flexmusic_get_song"))
def flexmusic_get_song(song_uid: str) -> str:
    """Get detailed info about a specific FlexMusic song.

    Args:
        song_uid: The unique identifier of the song.

    Returns metadata (mood, pace, genres, arousal, valence),
    natural duration, minimum duration, and ideal durations.
    """
    r = bridge.call("flexmusic.getSong", songUID=song_uid)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("flexmusic_get_timing"))
def flexmusic_get_timing(song_uid: str, duration_seconds: float) -> str:
    """Get beat, bar, and section timing for a FlexMusic song fitted to a specific duration.

    The song's arrangement is dynamically computed to fit the requested duration.
    Returns precise timestamps for every beat, bar, and section boundary.
    These timestamps can be used to cut video clips to the rhythm.

    Args:
        song_uid: The unique identifier of the song.
        duration_seconds: Target duration in seconds to fit the song to.

    Returns arrays of beat timestamps, bar timestamps, section timestamps,
    and the actual fitted duration.
    """
    r = bridge.call("flexmusic.getTiming", songUID=song_uid, durationSeconds=duration_seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("flexmusic_render_to_file"))
def flexmusic_render_to_file(song_uid: str, duration_seconds: float, output_path: str, format: str = "m4a") -> str:
    """Render a FlexMusic song fitted to a specific duration as an audio file.

    The song arrangement is dynamically computed to perfectly fill the duration,
    then rendered to a standard audio file that can be imported into any project.

    Args:
        song_uid: The unique identifier of the song.
        duration_seconds: Target duration in seconds.
        output_path: Where to save the rendered audio file.
        format: Audio format - "m4a" (AAC, default) or "wav".
    """
    r = bridge.call("flexmusic.renderToFile", songUID=song_uid,
                     durationSeconds=duration_seconds, outputPath=output_path, format=format)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("flexmusic_add_to_timeline"))
def flexmusic_add_to_timeline(song_uid: str, duration_seconds: float = 0) -> str:
    """Add a FlexMusic song to the current timeline as background music.

    The song dynamically fits to the specified duration (or the timeline duration
    if not specified). It will automatically re-arrange if the project length changes.

    Args:
        song_uid: The unique identifier of the song.
        duration_seconds: Target duration (0 = use current timeline duration).
    """
    r = bridge.call("flexmusic.addToTimeline", songUID=song_uid,
                     durationSeconds=duration_seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Montage Maker (Auto-Edit to Beat)
# ============================================================
# End-to-end pipeline: analyze clips -> plan cuts to music beats
# -> assemble a montage timeline. Can run as individual steps
# or as a single montage_auto() call.

@server.tool(annotations=_tool_annotations("montage_analyze_clips"))
def montage_analyze_clips(event_name: str = "") -> str:
    """Analyze clips in the browser for montage creation.

    Scans clips in the specified event (or all events), scores them
    based on duration, type (video/photo), and available metadata.
    Returns a ranked list of clips suitable for montage assembly.

    Args:
        event_name: Event name to scan (empty = all events).
    """
    r = bridge.call("montage.analyzeClips", eventName=event_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("montage_plan_edit"))
def montage_plan_edit(beats: str, clips: str, style: str = "bar", total_duration: float = 0) -> str:
    """Create an edit decision list (EDL) that maps clips to musical beats.

    Takes beat/bar timing data and scored clips, then creates a plan
    that assigns the best clips to each musical segment.

    Args:
        beats: JSON array of beat timestamps in seconds (from flexmusic_get_timing).
        clips: JSON array of clip objects with handle, duration, score (from montage_analyze_clips).
        style: Cut rhythm - "beat" (every beat), "bar" (every bar/measure), "section" (at sections).
        total_duration: Total montage duration in seconds (0 = sum of available clips).

    Returns an edit decision list with clip assignments, in/out points, and timeline positions.
    """
    import json as _json
    beats_arr = _json.loads(beats) if isinstance(beats, str) else beats
    clips_arr = _json.loads(clips) if isinstance(clips, str) else clips
    r = bridge.call("montage.planEdit", beats=beats_arr, clips=clips_arr,
                     style=style, totalDuration=total_duration)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("montage_assemble"))
def montage_assemble(edit_plan: str, project_name: str = "Montage", song_file: str = "") -> str:
    """Assemble a montage on the timeline from an edit plan.

    Takes the edit decision list and creates the actual timeline:
    places clips at their assigned positions, adds transitions,
    and includes the background music track.

    Uses FCPXML import for reliable, atomic timeline construction.

    Args:
        edit_plan: JSON string of the edit decision list (from montage_plan_edit).
        project_name: Name for the new project.
        song_file: Path to rendered FlexMusic audio file (from flexmusic_render_to_file).
    """
    import json as _json
    plan = _json.loads(edit_plan) if isinstance(edit_plan, str) else edit_plan
    r = bridge.call("montage.assemble", editPlan=plan, projectName=project_name, songFile=song_file)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("montage_auto"))
def montage_auto(song_uid: str = "", event_name: str = "", style: str = "bar", project_name: str = "Montage") -> str:
    """One-shot automatic montage creation.

    Analyzes clips, selects a song, gets beat timing, plans the edit,
    renders the music, and assembles everything into a new timeline.

    This is the high-level convenience function that orchestrates the
    entire montage creation pipeline in a single call.

    Args:
        song_uid: FlexMusic song UID (empty = auto-select based on clip mood).
        event_name: Event to pull clips from (empty = all events).
        style: Cut rhythm - "beat", "bar" (default), or "section".
        project_name: Name for the new project.
    """
    r = bridge.call("montage.auto", songUID=song_uid, eventName=event_name,
                     style=style, projectName=project_name)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)
