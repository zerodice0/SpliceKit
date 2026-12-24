"""Timeline actions, state queries, and live object handles."""

import json
import time

from .core import _call_or_error, _err, _fmt, _tool_annotations, bridge, server


TIMELINE_NAVIGATION_ACTIONS = {
    "nextEdit", "previousEdit", "nextMarker", "previousMarker",
    "nextKeyframe", "previousKeyframe",
    "selectClipAtPlayhead", "selectToPlayhead", "selectAll", "deselectAll",
    "showVideoAnimation", "showAudioAnimation", "soloAnimation",
    "showTrackingEditor", "showCinematicEditor", "showMagneticMaskEditor",
    "enableBeatDetection",
    "showPrecisionEditor", "showAudioLanes", "expandSubroles",
    "showDuplicateRanges", "showKeywordEditor", "togglePrecisionEditor",
    "toggleSnapping", "toggleSkimming", "toggleClipSkimming",
    "toggleAudioSkimming", "toggleInspector", "toggleTimeline",
    "toggleTimelineIndex", "toggleInspectorHeight", "beatDetectionGrid",
    "timelineScrolling", "enterFullScreen", "timelineHistoryBack",
    "timelineHistoryForward", "zoomToFit", "zoomIn", "zoomOut",
    "verticalZoomToFit", "zoomToSamples", "goToInspector", "goToTimeline",
    "goToViewer", "goToColorBoard", "selectNextItem", "selectUpperItem",
}

TIMELINE_EDIT_ACTIONS = {
    "addMarker", "addTodoMarker", "addChapterMarker", "addTransition",
    "copy", "paste", "pasteAsConnected", "pasteEffects",
    "pasteAttributes", "removeAttributes", "copyAttributes", "copyTimecode",
    "connectToPrimaryStoryline", "insertEdit", "appendEdit", "insertGap",
    "insertPlaceholder", "addAdjustmentClip", "addColorBoard", "addColorWheels",
    "addColorCurves", "addColorAdjustment", "addHueSaturation",
    "addEnhanceLightAndColor", "balanceColor", "matchColor",
    "addMagneticMask", "smartConform", "adjustVolumeUp", "adjustVolumeDown",
    "expandAudio", "expandAudioComponents", "addChannelEQ", "enhanceAudio",
    "matchAudio", "detachAudio", "addBasicTitle", "addBasicLowerThird",
    "addKeyframe",
    "favorite", "reject", "unrate", "setRangeStart", "setRangeEnd",
    "clearRange", "setClipRange", "solo", "disable", "createCompoundClip",
    "autoReframe", "synchronizeClips", "openClip", "renameClip",
    "addToSoloedClips", "referenceNewParentClip", "changeDuration",
    "createStoryline", "liftFromPrimaryStoryline", "createAudition",
    "finalizeAudition", "nextAuditionPick", "previousAuditionPick",
    "addCaption", "createMulticamClip", "addKeywordGroup1", "addKeywordGroup2",
    "addKeywordGroup3", "addKeywordGroup4", "addKeywordGroup5",
    "addKeywordGroup6", "addKeywordGroup7", "nextColorEffect",
    "previousColorEffect", "resetColorBoard", "toggleAllColorOff",
    "alignAudioToVideo", "volumeMute", "addDefaultAudioEffect",
    "addDefaultVideoEffect", "applyAudioFades", "makeClipsUnique",
    "enableDisable", "transcodeMedia", "pasteAllAttributes", "duplicateProject", "snapshotProject",
    "projectProperties", "libraryProperties", "consolidateEventMedia",
    "mergeEvents", "renderSelection", "renderAll", "exportXML",
    "shareSelection", "find", "findAndReplaceTitle", "revealInBrowser",
    "revealProjectInBrowser", "revealInFinder", "analyzeAndFix",
    "backgroundTasks", "recordVoiceover", "editRoles", "addVideoGenerator",
}

TIMELINE_DESTRUCTIVE_ACTIONS = {
    "blade", "bladeAll", "deleteMarker", "deleteMarkersInSelection",
    "delete", "cut", "replaceWithGap", "overwriteEdit", "trimToPlayhead",
    "extendEditToPlayhead", "trimStart", "trimEnd", "joinClips", "nudgeLeft",
    "nudgeRight", "nudgeUp", "nudgeDown", "retimeNormal", "retimeFast2x",
    "retimeFast4x", "retimeFast8x", "retimeFast20x", "retimeSlow50",
    "retimeSlow25", "retimeSlow10", "retimeReverse", "retimeHold",
    "freezeFrame", "retimeBladeSpeed", "retimeSpeedRampToZero",
    "retimeSpeedRampFromZero", "deleteKeyframes", "removeAllKeyframesFromClip",
    "breakApartClipItems",
    "removeEffects", "overwriteToPrimaryStoryline", "collapseToConnectedStoryline",
    "splitCaption", "resolveOverlaps", "toggleSelectedEffectsOff",
    "toggleDuplicateDetection", "insertEditAudio", "insertEditVideo",
    "appendEditAudio", "appendEditVideo", "overwriteEditAudio",
    "overwriteEditVideo", "connectEditAudio", "connectEditVideo",
    "connectEditBacktimed", "avEditModeAudio", "avEditModeVideo",
    "avEditModeBoth", "replaceFromStart", "replaceFromEnd", "replaceWhole",
    "retimeCustomSpeed", "retimeInstantReplayHalf", "retimeInstantReplayQuarter",
    "retimeReset", "retimeOpticalFlow", "retimeFrameBlending",
    "retimeFloorFrame", "removeAllKeywords", "removeAnalysisKeywords",
    "closeLibrary", "deleteGeneratedFiles", "moveToTrash", "hideClip",
}

TIMELINE_HISTORY_ACTIONS = {
    "undo", "redo",
}


def _handle_management_response(action: str, handle: str = "") -> str:
    if action == "list":
        r = bridge.call("object.list")
    elif action == "inspect" and handle:
        r = bridge.call("object.get", handle=handle)
    elif action == "release" and handle:
        r = bridge.call("object.release", handle=handle)
    elif action == "release_all":
        r = bridge.call("object.release", all=True)
    else:
        return "Usage: manage_handles(action='list|inspect|release|release_all', handle='obj_N')"

    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Timeline Actions
# ============================================================
# These map directly to FCP's IBAction methods on the timeline module.
# Most require a clip to be selected first (selectClipAtPlayhead).

@server.tool(annotations=_tool_annotations("timeline_action"))
def timeline_action(action: str, dry_run: bool = False) -> str:
    """Use this legacy catch-all tool when a timeline action does not fit the narrower action tools.

    Actions:
      Blade: blade, bladeAll
      Markers: addMarker, addTodoMarker, addChapterMarker, deleteMarker, nextMarker,
               previousMarker, deleteMarkersInSelection
      Transitions: addTransition
      Navigation: nextEdit, previousEdit, selectClipAtPlayhead, selectToPlayhead
      Selection: selectAll, deselectAll
      Edit: delete, cut, copy, paste, undo, redo, pasteAsConnected, replaceWithGap,
            pasteEffects, pasteAttributes, removeAttributes, copyAttributes, copyTimecode
      Edit Modes: connectToPrimaryStoryline, insertEdit, appendEdit, overwriteEdit
      Insert: insertGap, insertPlaceholder, addAdjustmentClip
      Trim: trimToPlayhead, extendEditToPlayhead, trimStart, trimEnd, joinClips,
            nudgeLeft, nudgeRight, nudgeUp, nudgeDown
      Color: addColorBoard, addColorWheels, addColorCurves, addColorAdjustment,
             addHueSaturation, addEnhanceLightAndColor, balanceColor, matchColor,
             addMagneticMask, smartConform
      Volume: adjustVolumeUp, adjustVolumeDown
      Audio: expandAudio, expandAudioComponents, addChannelEQ, enhanceAudio,
             matchAudio, detachAudio
      Titles: addBasicTitle, addBasicLowerThird
      Speed: retimeNormal, retimeFast2x/4x/8x/20x, retimeSlow50/25/10,
             retimeReverse, retimeHold, freezeFrame, retimeBladeSpeed,
             retimeSpeedRampToZero, retimeSpeedRampFromZero
      Keyframes: addKeyframe, deleteKeyframes, removeAllKeyframesFromClip,
                 nextKeyframe, previousKeyframe
      Rating: favorite, reject, unrate
      Range: setRangeStart, setRangeEnd, clearRange, setClipRange
      Clip Ops: solo, disable, createCompoundClip, autoReframe, detachAudio,
                breakApartClipItems, removeEffects, synchronizeClips, openClip,
                renameClip, addToSoloedClips, referenceNewParentClip, changeDuration
      Storyline: createStoryline, liftFromPrimaryStoryline,
                 overwriteToPrimaryStoryline, collapseToConnectedStoryline
      Audition: createAudition, finalizeAudition, nextAuditionPick, previousAuditionPick
      Captions: addCaption, splitCaption, resolveOverlaps
      Multicam: createMulticamClip
      Show/Hide: showVideoAnimation, showAudioAnimation, soloAnimation,
                 showTrackingEditor, showCinematicEditor, showMagneticMaskEditor,
                 enableBeatDetection, showPrecisionEditor, showAudioLanes,
                 expandSubroles, showDuplicateRanges, showKeywordEditor,
                 togglePrecisionEditor, toggleSelectedEffectsOff, toggleDuplicateDetection
      Edit Modes AV: insertEditAudio, insertEditVideo, appendEditAudio, appendEditVideo,
                     overwriteEditAudio, overwriteEditVideo, connectEditAudio,
                     connectEditVideo, connectEditBacktimed, avEditModeAudio,
                     avEditModeVideo, avEditModeBoth
      Replace: replaceFromStart, replaceFromEnd, replaceWhole
      Speed Extra: retimeCustomSpeed, retimeInstantReplayHalf, retimeInstantReplayQuarter,
                   retimeReset, retimeOpticalFlow, retimeFrameBlending, retimeFloorFrame
      Keywords: addKeywordGroup1..7
      Color Nav: nextColorEffect, previousColorEffect, resetColorBoard, toggleAllColorOff
      Audio Extra: alignAudioToVideo, volumeMute, toggleMuteAudio, addDefaultAudioEffect,
                   addDefaultVideoEffect, applyAudioFades
      Clip Extra: makeClipsUnique, enableDisable, transcodeMedia, pasteAllAttributes
      Navigate: goToInspector, goToTimeline, goToViewer, goToColorBoard,
                selectNextItem, selectUpperItem
      View: zoomToFit, zoomIn, zoomOut, verticalZoomToFit, zoomToSamples,
            toggleSnapping, toggleSkimming, toggleClipSkimming, toggleAudioSkimming,
            toggleInspector, toggleTimeline, toggleTimelineIndex, toggleInspectorHeight,
            beatDetectionGrid, timelineScrolling, enterFullScreen,
            timelineHistoryBack, timelineHistoryForward
      Project: duplicateProject, snapshotProject, projectProperties
      Library: closeLibrary, libraryProperties, consolidateEventMedia, mergeEvents,
               deleteGeneratedFiles
      Render: renderSelection, renderAll
      Export: exportXML, shareSelection
      Find: find, findAndReplaceTitle
      Reveal: revealInBrowser, revealProjectInBrowser, revealInFinder, moveToTrash
      Other: analyzeAndFix, backgroundTasks, recordVoiceover, editRoles,
             hideClip, removeAllKeywords, removeAnalysisKeywords, addVideoGenerator

    You can also pass any raw ObjC selector name.

    Pass dry_run=True to see what would fire without firing it — useful when
    you want to verify a project is loaded and a clip is selected before a
    destructive action.
    """
    return _call_or_error("timeline.action", action=action, dry_run=dry_run)


@server.tool(annotations=_tool_annotations("timeline_navigation_action"))
def timeline_navigation_action(action: str) -> str:
    """Use this tool for non-destructive timeline navigation, selection, and view-state actions."""
    if action not in TIMELINE_NAVIGATION_ACTIONS:
        return (
            f"Error: '{action}' is not a supported navigation action. "
            "Use timeline_edit_action(), timeline_destructive_action(), history_action(), or legacy timeline_action()."
        )
    return _call_or_error("timeline.action", action=action)


@server.tool(annotations=_tool_annotations("timeline_edit_action"))
def timeline_edit_action(action: str) -> str:
    """Use this tool for non-destructive timeline edits like markers, effects, titles, and range changes."""
    if action not in TIMELINE_EDIT_ACTIONS:
        return (
            f"Error: '{action}' is not a supported non-destructive edit action. "
            "Use timeline_navigation_action(), timeline_destructive_action(), history_action(), or legacy timeline_action()."
        )
    return _call_or_error("timeline.action", action=action)


@server.tool(annotations=_tool_annotations("timeline_destructive_action"))
def timeline_destructive_action(action: str) -> str:
    """Use this tool for destructive timeline edits such as delete, cut, blade, replace, trim, and retime."""
    if action not in TIMELINE_DESTRUCTIVE_ACTIONS:
        return (
            f"Error: '{action}' is not a supported destructive action. "
            "Use timeline_navigation_action(), timeline_edit_action(), history_action(), or legacy timeline_action()."
        )
    return _call_or_error("timeline.action", action=action)


@server.tool(annotations=_tool_annotations("history_action"))
def history_action(action: str) -> str:
    """Use this tool for timeline history operations that can undo or reapply prior edits."""
    if action not in TIMELINE_HISTORY_ACTIONS:
        return (
            f"Error: '{action}' is not a supported history action. "
            "Valid actions are: undo, redo."
        )
    return _call_or_error("timeline.action", action=action)


@server.tool(annotations=_tool_annotations("playback_action"))
def playback_action(action: str) -> str:
    """Use this tool to move playback state without changing timeline content.

    Actions: playPause, goToStart, goToEnd, nextFrame, prevFrame,
             nextFrame10, prevFrame10, playAroundCurrent, playFromStart,
             playInToOut, playReverse, stopPlaying, loop,
             fastForward, rewind,
             playRate1X, playRate2X, playRate4X, playRate8X,
             playRate16X, playRate32X, playRateHalf, playRateMinusHalf,
             playRateMinus1X, playRateMinus2X, playRateMinus32X

    For precise speed control, use set_playback_speed() instead.
    """
    return _call_or_error("playback.action", action=action)


@server.tool(annotations=_tool_annotations("set_playback_speed"))
def set_playback_speed(rate: float = None, action: str = None) -> str:
    """Set playback speed to an exact rate, or use shuttle actions.

    Args:
        rate: Exact playback rate as float. Examples:
              0.5 = half speed, 1.0 = normal, 1.5, 1.8,
              2.0 = double speed, -1.0 = reverse normal.
              Supports any float value.
        action: Named speed action. One of:
              "faster" - play forward at configured L speed
              "slower" - play reverse at configured J speed
              "stop" - stop playback

    L/J speed ladders are configurable via Enhancements > Playback Speed menu,
    or via set_bridge_option("lLadder", value=[1, 1.5, 2, 4, 8]).
    Default ladders: [1, 2, 4, 8, 16, 32].
    "faster"/"slower" trigger the swizzled fastForward/rewind which walk
    the configured ladder progressively (like pressing L/J on keyboard).

    Provide either rate OR action, not both.
    """
    if rate is not None and action is not None:
        return "Error: provide either rate or action, not both"

    if rate is not None:
        return _call_or_error("playback.setRate", rate=rate)

    if action is not None:
        if action in ("faster", "slower", "stop"):
            return _call_or_error("playback.shuttle", direction=action)
        return f"Error: unknown action '{action}'. Valid: faster, slower, stop"

    return "Error: provide either rate (float) or action (string)"


@server.tool(annotations=_tool_annotations("detect_scene_changes"))
def detect_scene_changes(threshold: float = 0.35, action: str = "detect", sample_interval: float = 0.1) -> str:
    """Use this read-only tool to inspect scene changes before deciding whether to mark or blade them.

    Args:
        threshold: Sensitivity (0.0-1.0). Lower = more sensitive. Default 0.35.
        action: Deprecated compatibility argument. Only "detect" is accepted here.
        sample_interval: Seconds between sampled frames. Default 0.1.

    Returns list of scene change timestamps with confidence scores.
    Uses GPU-style histogram comparison (same approach as FCP internally).
    """
    if action != "detect":
        return "Error: detect_scene_changes() is read-only. Use mark_scene_changes() or blade_scene_changes()."

    r = bridge.call("scene.detect", threshold=threshold, action=action, sampleInterval=sample_interval)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    changes = r.get("sceneChanges", [])
    lines = [f"Scene changes: {r.get('count', 0)} (threshold={r.get('threshold', 0)}, file={r.get('mediaFile', '?')})"]
    if r.get("action") != "detect":
        lines.append(f"Action: {r.get('action')} applied at each scene change")
    lines.append("")
    for sc in changes:
        lines.append(f"  {sc['time']:.2f}s  (score: {sc.get('score', 0):.3f})")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("mark_scene_changes"))
def mark_scene_changes(threshold: float = 0.35, sample_interval: float = 0.1) -> str:
    """Use this tool to add markers at detected scene changes without cutting the timeline."""
    return _call_or_error("scene.detect", threshold=threshold, action="markers", sampleInterval=sample_interval)


@server.tool(annotations=_tool_annotations("blade_scene_changes"))
def blade_scene_changes(threshold: float = 0.35, sample_interval: float = 0.1) -> str:
    """Use this tool to blade the timeline at detected scene changes."""
    return _call_or_error("scene.detect", threshold=threshold, action="blade", sampleInterval=sample_interval)


@server.tool(annotations=_tool_annotations("seek_to_time"))
def seek_to_time(seconds: float) -> str:
    """Use this tool to jump the playhead to an exact time before another operation.

    Args:
        seconds: Time in seconds (e.g. 3.5 = 3 seconds 500ms)

    This is much faster than stepping frames. Use this for all
    time-based positioning before blade, marker, or other operations.
    """
    return _call_or_error("playback.seekToTime", seconds=seconds)


# ============================================================
# Timeline State (structured)
# ============================================================
# Read the timeline's current contents as structured data.
# This is how the AI "sees" what's in the project.

@server.tool(annotations=_tool_annotations("get_timeline_clips"))
def get_timeline_clips(limit: int = 100, offset: int | None = None,
                       start_seconds: float | None = None, end_seconds: float | None = None,
                       fields: list[str] | None = None, compact: bool | None = None) -> str:
    """Get clips in the current timeline, with the sequence name, playhead and duration.

    Args:
        limit: Maximum number of clips to return.
        offset: Skip this many matching clips (default 0).
        start_seconds: Include only clips overlapping the range from this time.
        end_seconds: Include only clips overlapping the range up to this time.
        fields: Return only these per-item fields, e.g. ["index", "name", "startTime", "handle"].
        compact: Return times as numeric seconds instead of time objects.

    Requests with fields or compact=True return JSON; other requests return a table.
    Handles can be used with get_object_property() for deeper inspection.
    """
    params = {"offset": offset, "startSeconds": start_seconds, "endSeconds": end_seconds,
              "fields": fields, "compact": compact}
    r = bridge.call("timeline.getDetailedState", limit=limit,
                    **{key: value for key, value in params.items() if value is not None})
    if _err(r):
        return f"Error: {r.get('error', r)}"
    if fields is not None or compact:
        return _fmt(r)

    # Build a human-readable table -- the AI reads this to understand the timeline
    lines = []
    lines.append(f"Sequence: {r.get('sequenceName', '?')}")
    pt = r.get("playheadTime", {})
    lines.append(f"Playhead: {pt.get('seconds', 0):.3f}s")
    dur = r.get("duration", {})
    lines.append(f"Duration: {dur.get('seconds', 0):.3f}s")
    lines.append(f"Items: {r.get('itemCount', 0)}")
    lines.append(f"Selected: {r.get('selectedCount', 0)}")

    items = r.get("items", [])
    if items:
        # Two table formats: with start/end times if available, otherwise just duration + lane
        has_pos = any("startTime" in i for i in items)
        if has_pos:
            lines.append(f"\n{'Idx':<4} {'Class':<30} {'Name':<20} {'Start':>8} {'End':>8} {'Duration':>10} {'Sel':>4} {'Handle'}")
            lines.append("-" * 110)
        else:
            lines.append(f"\n{'Idx':<4} {'Class':<30} {'Name':<20} {'Duration':>10} {'Lane':>5} {'Sel':>4} {'Handle'}")
            lines.append("-" * 95)
        for item in items:
            dur_s = item.get("duration", {}).get("seconds", 0)
            if has_pos:
                start_s = item.get("startTime", {}).get("seconds", 0)
                end_s = item.get("endTime", {}).get("seconds", 0)
                lines.append(
                    f"{item.get('index', '?'):<4} "
                    f"{item.get('class', '?'):<30} "
                    f"{str(item.get('name', ''))[:20]:<20} "
                    f"{start_s:>7.2f}s "
                    f"{end_s:>7.2f}s "
                    f"{dur_s:>9.3f}s "
                    f"{'*' if item.get('selected') else ' ':>4} "
                    f"{item.get('handle', '')}"
                )
            else:
                lines.append(
                    f"{item.get('index', '?'):<4} "
                    f"{item.get('class', '?'):<30} "
                    f"{str(item.get('name', ''))[:20]:<20} "
                    f"{dur_s:>9.3f}s "
                    f"{item.get('lane', 0):>5} "
                    f"{'*' if item.get('selected') else ' ':>4} "
                    f"{item.get('handle', '')}"
                )

    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("get_selected_clips"))
def get_selected_clips() -> str:
    """Get only the currently selected clips in the timeline."""
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    items = [i for i in r.get("items", []) if i.get("selected")]
    if not items:
        return "No clips selected"
    return _fmt({"selectedCount": len(items), "items": items})


@server.tool(annotations=_tool_annotations("set_timeline_range"))
def set_timeline_range(start_seconds: float, end_seconds: float) -> str:
    """Set the timeline in/out range (mark in/out) to specific times in seconds.
    This positions the playhead and marks the range start and end points.
    Useful for defining export ranges or reviewing specific sections.
    """
    r = bridge.call("timeline.setRange", startSeconds=start_seconds, endSeconds=end_seconds)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return (
        f"Range set: {r.get('startSeconds', 0):.3f}s - {r.get('endSeconds', 0):.3f}s\n"
        f"Mark in: {'OK' if r.get('rangeStartSet') else 'FAILED'}\n"
        f"Mark out: {'OK' if r.get('rangeEndSet') else 'FAILED'}"
    )


@server.tool(annotations=_tool_annotations("batch_export"))
def batch_export(scope: str = "all", folder: str = "") -> str:
    """Batch export every clip from the active timeline as individual files.
    A folder picker appears once, then all clips are exported automatically
    with effects/color grading baked in. No further interaction needed.

    Args:
        scope: "all" exports every clip, "selected" exports only selected clips
        folder: Optional output folder path. If empty, a folder picker dialog appears.
    """
    params = {"scope": scope}
    if folder:
        params["folder"] = folder
    r = bridge.call("timeline.batchExport", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    if r.get("status") == "cancelled":
        return "Batch export cancelled by user."

    lines = [
        f"Batch export: {r.get('exported', 0)}/{r.get('total', 0)} clips queued",
        f"Folder: {r.get('folder', '?')}",
    ]
    clips = r.get("clips", [])
    for c in clips:
        start = c.get("startTime", {}).get("seconds", 0)
        end = c.get("endTime", {}).get("seconds", 0)
        lines.append(f"  [{c.get('status', '?')}] {c.get('name', '?')} ({start:.2f}s - {end:.2f}s)")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("verify_action"))
def verify_action(description: str = "") -> str:
    """Capture timeline state for before/after verification.
    Call before an action, then after, and compare the snapshots.
    Returns: playhead_seconds, item_count, selected_count, timestamp.
    """
    r = bridge.call("timeline.getDetailedState")
    if _err(r):
        # Fallback to basic state
        r = bridge.call("timeline.getState")
        if _err(r):
            return f"Error: {r.get('error', r)}"
    return _fmt({
        "playhead_seconds": r.get("playheadTime", {}).get("seconds", 0),
        "item_count": r.get("itemCount", 0),
        "selected_count": r.get("selectedCount", 0),
        "sequence_name": r.get("sequenceName", ""),
        "description": description,
        "timestamp": time.time()
    })


# ============================================================
# Advanced Method Calling (with arguments)
# ============================================================
# The swiss army knife — call any ObjC method on any object.
# Use this when a specific tool doesn't exist for what you need.

@server.tool(annotations=_tool_annotations("call_method_with_args"))
def call_method_with_args(target: str, selector: str, args: str | list = "[]",
                          class_method: bool = True, return_handle: bool = False) -> str:
    """Call any ObjC method with typed arguments via NSInvocation.

    target: class name (e.g. "FFLibraryDocument") or handle ID (e.g. "obj_3")
    selector: method selector (e.g. "copyActiveLibraries" or "openProjectAtURL:")
    args: JSON array of typed arguments (as string or list). Each arg is {"type": "...", "value": ...}
      Types: string, int, double, float, bool, nil, sender, handle, cmtime, selector
      cmtime value: {"value": 30000, "timescale": 600}
    return_handle: if true, store the returned object and return its handle ID

    Warnings:
      - Selectors with out-parameters (error:, askedRetry:, etc.) are invoked with the raw pointer
        bytes you pass in args. Passing [{"type":"nil"}] only works when the selector explicitly
        tolerates a null out pointer.
      - FFAnchoredSequence actionTrimDuration:forEdits:isDelta:error: is known to crash Final Cut
        on a constrained trim if error: is null.
      - If you need an NSArray argument, build it first via NSArray arrayWithObject: and pass the
        returned handle into the real call.

    Examples:
      call_method_with_args("FFLibraryDocument", "copyActiveLibraries", return_handle=True)
      call_method_with_args("obj_3", "displayName", "[]", false)
      call_method_with_args("obj_1", "objectAtIndex:", [{"type":"int","value":0}], false, true)
    """
    # Accept args as either a JSON string or a direct list
    if isinstance(args, list):
        parsed_args = args
    else:
        try:
            parsed_args = json.loads(args)
        except json.JSONDecodeError as e:
            return f"Invalid args JSON: {e}"

    # Safety rail: these selectors crash FCP when the error: out-pointer is nil
    unsafe_nil_error_selectors = {
        "actionTrimDuration:forEdits:isDelta:error:",
        "operationTrimDuration:forEdits:isDelta:error:",
    }
    if selector in unsafe_nil_error_selectors and parsed_args:
        last_arg = parsed_args[-1] if isinstance(parsed_args[-1], dict) else {}
        last_arg_type = last_arg.get("type", "nil")
        if last_arg_type == "nil":
            return (
                f"Refusing {selector} with a nil error: pointer. "
                "This selector is known to crash Final Cut when the trim is constrained. "
                "Use a dedicated safe wrapper instead."
            )

    r = bridge.call("system.callMethodWithArgs",
                    target=target, selector=selector, args=parsed_args,
                    classMethod=class_method, returnHandle=return_handle)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Object Handles
# ============================================================
# The handle system lets you hold references to live ObjC objects
# across multiple tool calls. Think of handles as pointers that
# survive between requests. Always release_all when you're done.

@server.tool(annotations=_tool_annotations("manage_handles"))
def manage_handles(action: str = "list", handle: str = "") -> str:
    """Use this legacy handle-management tool when you need both inspection and release operations in one interface.

    Actions:
      list - show all active handles with class names
      inspect <handle> - get details about a handle
      release <handle> - release a specific handle
      release_all - release all handles
    """
    return _handle_management_response(action, handle)


@server.tool(annotations=_tool_annotations("list_handles"))
def list_handles() -> str:
    """Use this tool to inspect the currently retained bridge object handles."""
    return _handle_management_response("list")


@server.tool(annotations=_tool_annotations("inspect_handle"))
def inspect_handle(handle: str) -> str:
    """Use this tool to inspect one retained bridge object handle."""
    return _handle_management_response("inspect", handle)


@server.tool(annotations=_tool_annotations("release_handle"))
def release_handle(handle: str) -> str:
    """Use this tool to release one retained bridge object handle when it is no longer needed."""
    return _handle_management_response("release", handle)


@server.tool(annotations=_tool_annotations("release_all_handles"))
def release_all_handles() -> str:
    """Use this tool to release every retained bridge object handle."""
    return _handle_management_response("release_all")


@server.tool(annotations=_tool_annotations("get_object_property"))
def get_object_property(handle: str, key: str, return_handle: bool = False) -> str:
    """Use this tool to inspect one property on a retained Objective-C object handle.

    handle: object handle ID (e.g. "obj_3")
    key: property name (e.g. "displayName", "duration", "containedItems")
    return_handle: if true, store the returned value as a new handle

    Example: get_object_property("obj_3", "displayName")
    """
    r = bridge.call("object.getProperty", handle=handle, key=key, returnHandle=return_handle)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("set_object_property"))
def set_object_property(handle: str, key: str, value: str, value_type: str = "string") -> str:
    """Set a property on an object handle using Key-Value Coding.

    WARNING: Direct KVC bypasses undo. For undoable edits, use timeline_action() instead.

    handle: object handle ID
    key: property name
    value: the value to set (as string, will be converted based on value_type)
    value_type: string, int, double, bool, nil
    """
    # Convert the string value to the correct Python type before sending to the bridge
    val_spec = {"type": value_type, "value": value}
    if value_type == "int":
        val_spec["value"] = int(value)
    elif value_type == "double":
        val_spec["value"] = float(value)
    elif value_type == "bool":
        val_spec["value"] = value.lower() in ("true", "1", "yes")
    r = bridge.call("object.setProperty", handle=handle, key=key, value=val_spec)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)
