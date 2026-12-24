"""Application lifecycle, playhead monitoring, dialogs, and settings."""

from .core import _err, _fmt, _tool_annotations, bridge, server


# ============================================================
# Deploy & Restart FCP
# ============================================================
# One-shot command to build, deploy, re-sign, kill FCP, relaunch,
# and wait for the bridge to come back online.

@server.tool(annotations=_tool_annotations("deploy_and_restart"))
def deploy_and_restart(skip_build: bool = False) -> str:
    """Build SpliceKit, deploy to the modded FCP app, and restart FCP.

    This automates the entire deploy cycle:
    1. Run `make deploy` (builds dylib + copies to framework path + re-signs)
    2. Kill any running FCP process
    3. Relaunch the modded FCP
    4. Wait for the SpliceKit bridge to come online (up to 30 seconds)

    Args:
        skip_build: If True, skip `make deploy` and just restart FCP.
                    Useful when you've already built and just need to relaunch.

    Returns success/failure status and bridge connection state.
    """
    import subprocess, os, time as _time

    project_dir = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    results = []

    # Step 1: Build and deploy
    if not skip_build:
        try:
            proc = subprocess.run(
                ["make", "deploy"],
                cwd=project_dir, capture_output=True, text=True, timeout=120
            )
            if proc.returncode != 0:
                return f"Build failed (exit {proc.returncode}):\n{proc.stderr}\n{proc.stdout}"
            results.append("Build + deploy: OK")
        except subprocess.TimeoutExpired:
            return "Error: build timed out after 120s"
        except Exception as e:
            return f"Error running make deploy: {e}"

    # Step 2: Kill FCP
    try:
        subprocess.run(["pkill", "-x", "Final Cut Pro"], capture_output=True, timeout=5)
        results.append("Killed FCP")
        _time.sleep(2)  # wait for process to fully exit
    except Exception:
        results.append("FCP was not running")

    # Step 3: Relaunch
    # Find the modded app
    modded_standard = os.path.expanduser("~/Applications/SpliceKit/Final Cut Pro.app")
    modded_creator = os.path.expanduser("~/Applications/SpliceKit/Final Cut Pro Creator Studio.app")
    modded_app = modded_standard if os.path.isdir(modded_standard) else modded_creator

    if not os.path.isdir(modded_app):
        return f"Error: modded FCP not found at {modded_standard} or {modded_creator}"

    try:
        subprocess.Popen(["open", modded_app])
        results.append(f"Launched: {os.path.basename(modded_app)}")
    except Exception as e:
        return f"Error launching FCP: {e}"

    # Step 4: Wait for bridge
    bridge.close()

    max_wait = 30
    start = _time.time()
    connected = False
    while _time.time() - start < max_wait:
        _time.sleep(2)
        try:
            r = bridge.call("system.version")
            if not _err(r):
                connected = True
                break
        except Exception:
            pass
        bridge.close()

    if connected:
        results.append(f"Bridge connected ({_time.time() - start:.1f}s)")
        return "\n".join(results)
    else:
        results.append(f"Bridge NOT connected after {max_wait}s — FCP may still be loading")
        return "\n".join(results)


# ============================================================
# Playhead Position & Monitoring
# ============================================================
# Query current playhead position, frame rate, and play state.

@server.tool(annotations=_tool_annotations("get_playhead_position"))
def get_playhead_position() -> str:
    """Get the current playhead position, timeline duration, frame rate, and playing state.

    Returns:
        seconds: Current playhead position in seconds
        duration: Total timeline duration
        frameRate: Timeline frame rate (e.g. 23.976, 29.97, 59.94)
        isPlaying: Whether playback is currently active

    Use this to monitor playhead position during playback or to know
    exact position before performing edits.
    """
    r = bridge.call("playback.getPosition")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Dialog Detection & Interaction
# ============================================================
# FCP pops up modal dialogs for various operations (project settings,
# export, missing media, etc). These tools detect and interact with
# them so the AI can handle dialogs without human intervention.

@server.tool(annotations=_tool_annotations("detect_dialog"))
def detect_dialog() -> str:
    """Detect if any dialog, sheet, alert, or popup is currently showing in FCP.

    Returns details about all visible dialogs including:
    - Dialog type (modal, sheet, alert, panel, progress, share)
    - Title and all text labels
    - Available buttons with enabled/disabled status
    - Text fields (editable) with current values
    - Checkboxes with checked/unchecked state
    - Popup menus with available options and current selection

    Call this before/after any action that might trigger a dialog,
    or to check if a dialog needs to be handled before proceeding.
    """
    r = bridge.call("dialog.detect")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("click_dialog_button"))
def click_dialog_button(button: str = "", index: int = -1) -> str:
    """Click a button in the currently showing dialog/sheet/alert.

    Args:
        button: Button title to click (case-insensitive, partial match).
                e.g. "OK", "Cancel", "Share", "Don't Save", "Use Freeze Frames"
        index: Button index (0-based) if title is ambiguous. Use -1 to use title.

    Finds the active dialog (modal window, sheet, or alert panel) and clicks
    the specified button. Use detect_dialog() first to see available buttons.
    """
    params = {}
    if button:
        params["button"] = button
    if index >= 0:
        params["index"] = index
    r = bridge.call("dialog.click", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("fill_dialog_field"))
def fill_dialog_field(value: str, index: int = 0) -> str:
    """Fill a text field in the currently showing dialog.

    Args:
        value: Text to enter in the field
        index: Field index (0-based) if there are multiple fields

    Use detect_dialog() first to see available text fields and their indices.
    """
    r = bridge.call("dialog.fill", value=value, index=index)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("toggle_dialog_checkbox"))
def toggle_dialog_checkbox(checkbox: str, checked: bool = None) -> str:
    """Toggle or set a checkbox in the currently showing dialog.

    Args:
        checkbox: Checkbox title (partial match, case-insensitive)
        checked: True to check, False to uncheck, None to toggle

    Use detect_dialog() first to see available checkboxes.
    """
    params = {"checkbox": checkbox}
    if checked is not None:
        params["checked"] = checked
    r = bridge.call("dialog.checkbox", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("select_dialog_popup"))
def select_dialog_popup(select: str, popup_index: int = 0) -> str:
    """Select an item from a popup menu in the currently showing dialog.

    Args:
        select: Item title to select
        popup_index: Which popup menu (0-based) if there are multiple

    Use detect_dialog() first to see available popup menus and their options.
    """
    r = bridge.call("dialog.popup", select=select, popupIndex=popup_index)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("dismiss_dialog"))
def dismiss_dialog(action: str = "default") -> str:
    """Dismiss the currently showing dialog.

    Args:
        action: How to dismiss:
                "default" - click the default button (usually OK/Share/Done)
                "cancel" - click Cancel or press Escape
                "ok" - explicitly look for OK/Done/Share button

    Automatically finds and clicks the appropriate button to dismiss
    the dialog, sheet, or alert.
    """
    r = bridge.call("dialog.dismiss", action=action)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Viewer Zoom
# ============================================================
# Get/set the canvas zoom level. 0.0 = fit-to-window.

@server.tool(annotations=_tool_annotations("get_viewer_zoom"))
def get_viewer_zoom() -> str:
    """Get the current viewer zoom level.

    Returns the zoom factor (0.0 = Fit, 1.0 = 100%, 2.0 = 200%, etc.),
    the reported zoom percentage, and whether the viewer is in Fit mode.
    """
    r = bridge.call("viewer.getZoom")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("set_viewer_zoom"))
def set_viewer_zoom(zoom: float) -> str:
    """Set the viewer zoom level to any value.

    Args:
        zoom: Zoom factor. 0.0 = Fit to window, 0.5 = 50%, 1.0 = 100%,
              1.5 = 150%, 2.0 = 200%, etc. Any float value is accepted
              (not limited to FCP's preset percentages).
    """
    r = bridge.call("viewer.setZoom", zoom=zoom)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# SpliceKit Options
# ============================================================
# Runtime configuration for SpliceKit's own behavioral tweaks.

@server.tool(annotations=_tool_annotations("get_bridge_options"))
def get_bridge_options() -> str:
    """Get the current SpliceKit option settings.

    Returns the state of all configurable options
    (e.g. effectDragAsAdjustmentClip, viewerPinchZoom, videoOnlyKeepsAudioDisabled,
    suppressAutoImport, defaultSpatialConformType).
    """
    r = bridge.call("options.get")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("set_bridge_option"))
def set_bridge_option(option: str, enabled: bool) -> str:
    """Toggle a boolean SpliceKit option.

    Args:
        option: Option name. Currently supported:
                "effectDragAsAdjustmentClip" - enable/disable dragging effects to empty timeline space to create adjustment clips
                "viewerPinchZoom" - enable/disable trackpad pinch-to-zoom on the viewer
                "videoOnlyKeepsAudioDisabled" - when Video-Only AV edit mode adds clips, keep audio+video but with audio disabled in inspector
                "suppressAutoImport" - stop FCP from auto-opening the Import Media window when a card, camera, or iOS device mounts
                "fastTimelineRefresh" - after an edit, update only the timeline clips it changed (on by default)
                "timelineOverviewBar" - show an inline miniature-timeline strip below the ruler that you can click/drag to jump
                "timelinePerformanceMode" - master toggle for all three timeline perf features below (atomic A/B switch)
                "timelineInteractionSuspend" - freeze filmstrip + anchored-clip updates during pinch/marquee/scrollbar drag
                "timelinePlayheadOverlay" - 120Hz cosmetic playhead overlay for smooth playback on ProMotion displays
                "tlkOptimizedReload" - enable Apple's hidden TLKOptimizedReload fast-path (A/B experiment)
                For "defaultSpatialConformType", use set_bridge_option_value() instead.
        enabled: True to enable, False to disable
    """
    r = bridge.call("options.set", option=option, enabled=enabled)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("set_bridge_option_value"))
def set_bridge_option_value(option: str, value: str) -> str:
    """Set a string-valued SpliceKit option.

    Args:
        option: Option name. Currently supported:
                "defaultSpatialConformType" - override the default spatial conform type for newly added clips
        value: The value to set. For "defaultSpatialConformType":
               "fit"  - Fit (letterbox/pillarbox, FCP default)
               "fill" - Fill (scale to fill frame, crops edges)
               "none" - None (native resolution, no scaling)
    """
    r = bridge.call("options.set", option=option, value=value)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)
