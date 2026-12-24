"""Project management, editor windows, screenshots, and export."""

from .core import _call_or_error, _err, _fmt, _tool_annotations, bridge, server


# ============================================================
# Share/Export
# ============================================================
# Triggers FCP's share destinations (Export File, YouTube, etc).

@server.tool(annotations=_tool_annotations("share_project"))
def share_project(destination: str = "") -> str:
    """Share/export the project using a specific or default destination.

    Args:
        destination: Share destination name (e.g. "Export File", "Apple Devices 1080p",
                     "YouTube & Facebook"). Leave empty for default destination.
                     Use list_menus(menu="File") to see available Share destinations.
    """
    params = {}
    if destination:
        params["destination"] = destination
    r = bridge.call("share.export", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Project/Library/Event Management
# ============================================================
# Create new projects, events, and libraries via FCP's internal APIs.

@server.tool(annotations=_tool_annotations("create_project"))
def create_project() -> str:
    """Open the New Project dialog in FCP."""
    r = bridge.call("project.create")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("create_event"))
def create_event() -> str:
    """Create a new event in the current library."""
    r = bridge.call("project.createEvent")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("create_library"))
def create_library() -> str:
    """Open the New Library dialog."""
    r = bridge.call("project.createLibrary")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Open Project by Name
# ============================================================
# Find a sequence by name (and optionally event) and load it
# into the editor — no manual handle navigation required.

@server.tool(annotations=_tool_annotations("open_project"))
def open_project(name: str, event: str = "") -> str:
    """Open a project/sequence by name, loading it into the timeline editor.

    Searches all active libraries for a sequence matching the given name,
    and optionally filters by event name. Much faster than manually navigating
    the library -> sequences -> loadEditorForSequence: chain.

    Args:
        name: Project/sequence name to find (case-insensitive substring match).
              e.g. "My Project", "Edit v2", "Interview"
        event: Optional event name filter (case-insensitive substring match).
               e.g. "4-5-26", "Wedding", "Interview"

    Returns the matched project name, event, and library on success.
    If no match is found, returns a list of all available sequences.
    """
    params = {"name": name}
    if event:
        params["event"] = event
    r = bridge.call("project.open", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Dual Timeline
# ============================================================
# Floating secondary timeline window backed by a second
# PEEditorContainerModule. Commands route to the focused pane.

@server.tool(annotations=_tool_annotations("dual_timeline_status"))
def dual_timeline_status() -> str:
    """Inspect the primary/secondary timeline panes and current focused pane."""
    return _call_or_error("dualTimeline.status")


@server.tool(annotations=_tool_annotations("dual_timeline_open"))
def dual_timeline_open(source: str = "primary", focus: bool = False) -> str:
    """Open a floating secondary timeline window with a sequence loaded.

    Args:
        source: Which pane to copy the sequence from.
                "primary" (default), "focused", or "secondary"
        focus: When true, move keyboard focus to the secondary timeline after opening.
               When false, restore focus back to the primary timeline after loading.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.open", **params)


@server.tool(annotations=_tool_annotations("dual_timeline_sync_root"))
def dual_timeline_sync_root(source: str = "primary", focus: bool = False) -> str:
    """Clone the source pane's current root into the secondary timeline.

    Useful for matching a primary pane that has drilled into a compound clip
    or multicam angle while keeping the two playheads independent afterward.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.syncRoot", **params)


@server.tool(annotations=_tool_annotations("dual_timeline_open_selected_in_secondary"))
def dual_timeline_open_selected_in_secondary(source: str = "primary", focus: bool = True) -> str:
    """Open the selected compound clip / multicam item in the secondary timeline.

    The selection is taken from the source pane. This is the fastest way to keep
    the main timeline on one side while drilling into a nested item on the other.
    """
    params = {"source": source, "focus": focus}
    return _call_or_error("dualTimeline.openSelectedInSecondary", **params)


@server.tool(annotations=_tool_annotations("dual_timeline_focus"))
def dual_timeline_focus(pane: str) -> str:
    """Focus a specific timeline pane so subsequent commands target it.

    Args:
        pane: "primary" or "secondary"
    """
    return _call_or_error("dualTimeline.focus", pane=pane)


@server.tool(annotations=_tool_annotations("dual_timeline_close"))
def dual_timeline_close(focus_primary: bool = True) -> str:
    """Close the floating secondary timeline window.

    Args:
        focus_primary: When true, move focus back to the primary timeline after closing.
    """
    return _call_or_error("dualTimeline.close", focusPrimary=focus_primary)


@server.tool(annotations=_tool_annotations("dual_timeline_toggle_panel"))
def dual_timeline_toggle_panel(panel: str, pane: str = "secondary") -> str:
    """Toggle a container-local panel on a specific timeline pane.

    Supported panels:
        "browser", "timelineIndex", "audioMeters",
        "effectsBrowser", "transitionsBrowser"

    Args:
        panel: Panel identifier to toggle.
        pane: "primary" or "secondary". Defaults to "secondary".
    """
    return _call_or_error("dualTimeline.togglePanel", pane=pane, panel=panel)


# ============================================================
# Select Connected Clip at Playhead (Lane Selection)
# ============================================================
# The standard selectClipAtPlayhead only selects the primary
# storyline clip. This tool selects clips in any lane.

@server.tool(annotations=_tool_annotations("select_clip_in_lane"))
def select_clip_in_lane(lane: int = 1) -> str:
    """Select the clip at the playhead in a specific lane (connected storyline).

    The standard timeline_action("selectClipAtPlayhead") only selects clips in
    the primary storyline (lane 0). This tool can select connected clips in any
    lane — essential for inspecting or modifying connected titles, B-roll, etc.

    Args:
        lane: Lane number to select from.
              0 = primary storyline (same as selectClipAtPlayhead)
              1 = first connected lane above (captions, titles, B-roll)
              -1 = first connected lane below
              2, 3, etc. = higher connected lanes

    Returns the selected clip's name, class, and handle for further inspection.
    """
    r = bridge.call("timeline.selectClipInLane", lane=lane)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Capture Viewer Screenshot
# ============================================================
# Captures the viewer/canvas contents directly — no external
# screencapture tool needed, no other windows in the way.

@server.tool(annotations=_tool_annotations("capture_viewer"))
def capture_viewer(path: str = "/tmp/splicekit_viewer.png") -> str:
    """Capture the FCP viewer/canvas as a PNG screenshot.

    Screenshots the viewer area only (cropped from the FCP window, not the
    whole screen). Captures GPU/Metal content directly — FCP does not need
    to be in the foreground.

    Use after: applying effects, color correction, titles, captions, or
    any change visible in the canvas. Read the resulting PNG to visually
    verify text rendering, font/size, position, color, and compositing.

    Args:
        path: Output file path for the PNG image.
              Default: /tmp/splicekit_viewer.png

    Returns the file path, image dimensions, and file size.
    The saved PNG can be read by Claude to visually verify viewer output.
    """
    r = bridge.call("viewer.capture", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "ok":
        return (f"Viewer captured: {r.get('path')}\n"
                f"Size: {r.get('width')}x{r.get('height')} ({r.get('bytes', 0)} bytes)")
    return _fmt(r)


# ============================================================
# Capture Timeline Screenshot
# ============================================================

@server.tool(annotations=_tool_annotations("capture_timeline"))
def capture_timeline(path: str = "/tmp/splicekit_timeline.png") -> str:
    """Capture the FCP timeline as a PNG screenshot.

    Screenshots the timeline area only (cropped from the FCP window, not the
    whole screen). Captures GPU/Metal content directly — FCP does not need
    to be in the foreground.

    Use after: blade cuts, clip rearrangement, adding/removing markers,
    transitions, trim edits, or any structural timeline change. Read the
    resulting PNG to visually verify clip layout, edit points, gaps,
    markers, transitions, and overall timeline structure.

    Args:
        path: Output file path for the PNG image.
              Default: /tmp/splicekit_timeline.png

    Returns the file path, image dimensions, and file size.
    The saved PNG can be read by Claude to visually verify timeline state.
    """
    r = bridge.call("timeline.capture", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "ok":
        return (f"Timeline captured: {r.get('path')}\n"
                f"Size: {r.get('width')}x{r.get('height')} ({r.get('bytes', 0)} bytes)")
    return _fmt(r)


# ============================================================
# Capture Inspector Screenshot
# ============================================================

@server.tool(annotations=_tool_annotations("capture_inspector"))
def capture_inspector(path: str = "/tmp/splicekit_inspector.png", class_name: str = "") -> str:
    """Capture the FCP Inspector pane as a PNG screenshot.

    Crops the Inspector area from the FCP window. Searches the view hierarchy
    for one of FCP's known inspector root view classes (FFInspectorRootStackView,
    FFInspectorRootOutlineView, FFInspectorOutlineView, etc.) and captures the
    largest matching view.

    Use after applying or modifying an effect on the selected clip to visually
    verify what parameters appear, their values, and custom UI views (e.g.
    FxPlug 4 custom parameter views).

    Args:
        path: Output file path for the PNG image.
              Default: /tmp/splicekit_inspector.png
        class_name: Optional override — search for a specific NSView subclass
              instead of the default candidate list.

    Returns the file path, image dimensions, file size, and the matched class.
    The saved PNG can be read by Claude to visually verify Inspector contents.
    """
    kwargs = {"path": path}
    if class_name:
        kwargs["class_name"] = class_name
    r = bridge.call("inspector.capture", **kwargs)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "ok":
        matched = r.get("matchedClass", "(full window fallback)")
        return (f"Inspector captured: {r.get('path')}\n"
                f"Matched class: {matched}\n"
                f"Size: {r.get('width')}x{r.get('height')} ({r.get('bytes', 0)} bytes)")
    return _fmt(r)


# ============================================================
# Export FCPXML (Programmatic, No Dialog)
# ============================================================
# Export the current project to FCPXML without the save dialog.

@server.tool(annotations=_tool_annotations("export_xml"))
def export_xml(path: str = "/tmp/splicekit_export.fcpxml") -> str:
    """Export the current project/sequence as FCPXML to a file — no save dialog.

    Programmatically serializes the active timeline's sequence to FCPXML format
    and writes it to the specified path. Unlike timeline_action("exportXML")
    which opens FCP's save dialog, this writes directly.

    Args:
        path: Output file path for the FCPXML.
              Default: /tmp/splicekit_export.fcpxml

    The exported FCPXML contains the full project structure including clips,
    effects, titles, markers, and timing. Useful for:
    - Inspecting the project structure (e.g. finding Custom Speed keyframes)
    - Backing up before destructive edits
    - Transferring projects between systems
    """
    r = bridge.call("fcpxml.export", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)
