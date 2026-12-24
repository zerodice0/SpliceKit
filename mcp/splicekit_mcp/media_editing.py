"""Direct timeline actions and media browser, import, and editing tools."""

from .core import _call_or_error, _err, _fmt, _tool_annotations, bridge, server


# ---------------------------------------------------------------------------
# Direct Timeline Actions (parameterized Flexo methods)
# ---------------------------------------------------------------------------
# Unlike timeline_action() which dispatches through the responder chain
# with no arguments, these call Flexo's action* methods directly with
# real parameters (rates, durations, flags, etc). More powerful but
# requires knowing which parameters each action needs.

@server.tool(annotations=_tool_annotations("direct_timeline_action"))
def direct_timeline_action(action: str = "", selector: str = "",
                           rate: float = 0, ripple: bool = False,
                           allow_variable_speed: bool = True,
                           to_zero: bool = False, from_zero: bool = False,
                           frames_to_jump: int = 0, speed: float = 0,
                           name: str = "", marker: str = "",
                           type_: str = "", completed: bool = False,
                           amount: float = 0, relative: bool = True,
                           fade_in: bool = True, duration: float = 0,
                           enabled: bool = True, effect_id: str = "",
                           keywords: str = "", language: str = "",
                           format_: str = "", multicam: bool = False,
                           as_split: bool = False, is_delta: bool = False,
                           replace_with_gap: bool = False,
                           on_edges: bool = True, on_left: bool = True,
                           add_title: bool = True,
                           interpolation: str = "",
                           store_result: bool = False) -> str:
    """Call Flexo's parameterized action methods directly on FFAnchoredTimelineModule.

    More powerful than timeline_action() because these accept real parameters
    (rates, durations, flags) instead of just dispatching through the responder chain.

    Args:
        action: The action name. Available actions:

            Retiming/Speed:
              retimeSetRate (rate, ripple, allow_variable_speed)
              retimeHoldPreset, retimeReverse, retimeBladeSpeedPreset
              retimeSpeedRamp (to_zero, from_zero)
              retimeInstantReplay (rate, allow_variable_speed, add_title)
              retimeJumpCut (frames_to_jump, allow_variable_speed)
              retimeRewind (speed, allow_variable_speed)
              retimeSetInterpolation (interpolation)
              insertFreezeFrame

            Markers:
              changeMarkerType (type_: "chapter"/"todo"/"note")
              changeMarkerName (name, marker handle)
              markMarkerCompleted (completed, marker handle)
              removeMarker (marker handle)

            Audio:
              changeAudioVolume (amount, relative)
              applyAudioFadesDirect (fade_in, duration)
              setAudioPlayEnable (enabled)
              setBackgroundMusic (enabled)
              detachAudioDirect, alignAudioToVideoDirect

            Trim/Edit:
              splitAtTime, trimDuration (is_delta)
              extendOverNextClip, joinThroughEdits (on_edges, on_left)
              removeEdits (replace_with_gap), insertGapDirect

            Clips:
              breakApartClipItems, createCompoundClipDirect (multicam)
              liftAnchoredEdits, renameDirect (name)
              deleteItemsInArray, moveClipsToTrash

            Keywords/Roles:
              addKeywords (keywords: comma-separated), removeKeywords
              setRole

            Effects:
              removeEffectByID (effect_id), invertEffectMasks, toggleEnabled

            Multicam:
              deleteMultiAngle, renameAngle (name), audioSyncMultiAngle

            Variants:
              addVariants, removeVariants, finalizeVariant

            Captions:
              duplicateCaptions (language, format_)

            Music:
              alignToMusicMarkers, alignClipsAtMusicMarkers (as_split)

            Project:
              newProject (name), newEvent (name), validateAndRepair

            Other:
              autoReframeDirect, addTransitionsDirect
              analyzeAndOptimize, resolveLaneConflicts, resolveLaneGaps
              nudgeAnchoredItems, nudgeSpineItems

        selector: Raw ObjC selector for fallback (e.g. "actionValidateAndRepair:validateMode:error:")
    """
    # Only include params that were explicitly set -- the bridge uses their
    # presence/absence to determine which ObjC selector variant to call
    params = {}
    if action:
        params["action"] = action
    if selector:
        params["selector"] = selector
    if rate != 0:
        params["rate"] = rate
    if ripple:
        params["ripple"] = True
    if not allow_variable_speed:
        params["allowVariableSpeed"] = False
    if to_zero:
        params["toZero"] = True
    if from_zero:
        params["fromZero"] = True
    if frames_to_jump > 0:
        params["framesToJump"] = frames_to_jump
    if speed != 0:
        params["speed"] = speed
    if name:
        params["name"] = name
    if marker:
        params["marker"] = marker
    if type_:
        params["type"] = type_
    if completed:
        params["completed"] = True
    if amount != 0:
        params["amount"] = amount
    if not relative:
        params["relative"] = False
    if not fade_in:
        params["fadeIn"] = False
    if duration != 0:
        params["duration"] = duration
    if not enabled:
        params["enabled"] = False
    if effect_id:
        params["effectID"] = effect_id
    if keywords:
        params["keywords"] = [k.strip() for k in keywords.split(",")]
    if language:
        params["language"] = language
    if format_:
        params["format"] = format_
    if multicam:
        params["multicam"] = True
    if as_split:
        params["asSplit"] = True
    if is_delta:
        params["isDelta"] = True
    if replace_with_gap:
        params["replaceWithGap"] = True
    if not on_edges:
        params["onEdges"] = False
    if not on_left:
        params["onLeft"] = False
    if not add_title:
        params["addTitle"] = False
    if interpolation:
        params["interpolation"] = interpolation
    r = bridge.call("timeline.directAction", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Additional tools: browser, pasteboard import, seek, stabilize, titles,
# transcript engine selection
# ---------------------------------------------------------------------------


@server.tool(annotations=_tool_annotations("browser_list_clips"))
def browser_list_clips(event: str = "", fields: list[str] | None = None, limit: int | None = None,
                       offset: int | None = None, name: str | None = None) -> str:
    """List clips in the FCP browser (media library).

    Returns clips from the active library's events with name, duration,
    media type, and handle for further operations.

    Args:
        event: Optional event name to filter by.
        fields: Return only these per-clip fields, e.g. ["name", "handle"].
        limit: Maximum number of matching clips to return.
        offset: Skip this many matching clips before returning results.
        name: Filter clip names by a case-insensitive substring.
    """
    params = {"event": event or None, "fields": fields, "limit": limit, "offset": offset, "name": name}
    return _call_or_error("browser.listClips", **{key: value for key, value in params.items() if value is not None})


@server.tool(annotations=_tool_annotations("browser_append_clip"))
def browser_append_clip(handle: str = "", index: int = -1, name: str = "") -> str:
    """Append a clip from the browser to the timeline.

    Resolve the clip by handle (from browser_list_clips), index, or name.
    Use browser_place_clips to place several clips in one edit.

    Args:
        handle: Object handle of the clip (e.g. "obj_5")
        index: Index of the clip in the browser
        name: Name of the clip to find
    """
    params = {}
    if handle:
        params["handle"] = handle
    if index >= 0:
        params["index"] = index
    if name:
        params["name"] = name
    r = bridge.call("browser.appendClip", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("browser_place_clips"))
def browser_place_clips(clips: list[dict], placement: str = "append") -> str:
    """Place browser clips in order in one timeline edit and one undo step.

    This is much faster than repeated single-clip calls. If any clip is invalid,
    nothing is edited.

    Args:
        clips: Each entry identifies a clip by handle (from browser_list_clips),
            index, or name, and can include start and end in seconds from the
            beginning of that clip. Omit both to place the whole clip.
        placement: "append" at the end of the primary storyline, "insert" into
            the primary storyline at the playhead, or "connect" at the playhead.
    """
    if placement not in ("append", "insert", "connect"):
        return "Error: placement must be 'append', 'insert', or 'connect'"
    if not clips:
        return "Error: clips must contain at least one browser clip"
    return _call_or_error(f"browser.{placement}Clip", clips=clips)


@server.tool(annotations=_tool_annotations("import_media"))
def import_media(paths: list[str] | None = None,
                 path: str = "",
                 event: str = "",
                 library: str = "",
                 manage_file_type: int = 0) -> str:
    """Import local media files into an event's browser — the same landing
    place dragging a file into FCP puts it.

    Wraps -[FFMediaEventProject newClipFromURL:manageFileType:] + addOwnedClipsObject:
    which is FCP's native drop-import path. Works with any file type FCP can
    read (QuickTime, MP4, MXF, BRAW once the format reader is loaded, etc.).

    Args:
        paths: List of absolute paths to import
        path: Single absolute path (alternative to paths)
        event: Event name (case-insensitive). An exact match wins over a partial one.
            Empty = first event.
        library: Substring match for library display name. Empty = any library.
        manage_file_type: 0 = leave in place (default), 1 = copy into managed media.

    Returns imported clip handles plus any skipped paths with reasons.
    """
    all_paths: list[str] = []
    if paths:
        all_paths.extend(p for p in paths if p)
    if path:
        all_paths.append(path)
    if not all_paths:
        return "Error: provide `paths` (list) or `path` (single)"
    params: dict = {"paths": all_paths, "manageFileType": manage_file_type}
    if event:
        params["event"] = event
    if library:
        params["library"] = library
    r = bridge.call("media.importFile", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("braw_probe"))
def braw_probe(path: str = "",
               handle: str = "",
               decode_frame_index: int = -1,
               metadata_limit: int = 16,
               include_metadata: bool = False,
               include_processing: bool = False,
               include_audio: bool = False,
               selected: bool = False) -> str:
    """Probe `.braw` media through the Blackmagic RAW SDK without importing or transcoding.

    This validates the native Blackmagic SDK from inside the injected SpliceKit dylib.
    It can inspect an explicit file path, a browser/timeline clip handle, or the current
    selected timeline items when `selected=True` (or when no explicit input is supplied).

    Args:
        path: Absolute filesystem path to a `.braw` clip
        handle: Existing SpliceKit clip handle to resolve to media
        decode_frame_index: Optional frame index to read + decode for validation. Use -1 to skip decode.
        metadata_limit: Number of metadata entries to sample from the clip
        include_metadata: Include clip metadata/timecode/camera info sample
        include_processing: Include current clip processing attributes
        include_audio: Include embedded audio format/sample info
        selected: Probe the current selected timeline items
    """
    params = {
        "decodeFrameIndex": decode_frame_index,
        "metadataLimit": metadata_limit,
    }
    if path:
        params["path"] = path
    if handle:
        params["handle"] = handle
    if include_metadata:
        params["includeMetadata"] = True
    if include_processing:
        params["includeProcessing"] = True
    if include_audio:
        params["includeAudio"] = True
    if selected:
        params["selected"] = True
    r = bridge.call("braw.probe", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("paste_fcpxml"))
def paste_fcpxml(xml: str = "") -> str:
    """Import FCPXML content via the pasteboard (no file I/O, no dialogs).

    Uses Final Cut Pro's native XML importer. Full project imports preserve the XML's
    volume and opacity adjustments without editing the currently open timeline.

    Args:
        xml: FCPXML content string, or empty to import FCPXML already on the pasteboard.
    """
    params = {}
    if xml:
        params["xml"] = xml
    r = bridge.call("fcpxml.pasteImport", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("stabilize_subject"))
def stabilize_subject() -> str:
    """Stabilize the selected clip around a tracked subject.

    Uses the Vision framework to detect and track a subject at the current
    playhead position, then applies inverse position keyframes so the subject
    stays fixed on screen while the background moves.

    Requirements: a clip must be selected and the playhead should be on a frame
    where the subject is clearly visible.
    """
    r = bridge.call("stabilize.subject")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("insert_title"))
def insert_title(name: str = "", effect_id: str = "") -> str:
    """Insert a title or generator into the timeline.

    Resolves by display name or effect ID. If name is provided, searches
    all available title effects for a case-insensitive match.

    Args:
        name: Display name of the title (e.g. "Basic Title", "Lower Third")
        effect_id: Direct effect ID (e.g. "FFBasicTitleEffect")
    """
    params = {}
    if name:
        params["name"] = name
    if effect_id:
        params["effectID"] = effect_id
    r = bridge.call("titles.insert", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("set_transcript_engine"))
def set_transcript_engine(engine: str) -> str:
    """Set the speech recognition engine for transcript panel.

    Args:
        engine: One of:
            - "fcpNative": FCP's built-in AASpeechAnalyzer
            - "appleSpeech": Apple's SFSpeechRecognizer (slower, network-capable)
    """
    r = bridge.call("transcript.setEngine", engine=engine)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)
