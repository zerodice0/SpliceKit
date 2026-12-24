"""Batch effects and color corrections, and Vision Pro preview tools."""

from .core import BridgeError, _call, _err, _fmt, _tool_annotations, bridge, bridge_tool, server
from .timeline_edits import (
    _BATCH_OUTCOME_UNKNOWN,
    _BATCH_TIMEOUT_MAX,
    _batch_entry,
    _batch_interruption,
    _batch_item_timed_out,
    _batch_timeout,
    _rpc_batch,
)
from . import timeline_edits


# ============================================================
# Batch Effect & Color Tools
# ============================================================
# Apply effects or corrections to multiple clips in one call,
# reducing round-trips for common bulk operations.


def _batch_native_clip_edit(clip_count: int, **params) -> str:
    if clip_count < 0:
        return "Error: clip_count must be non-negative"

    timeout = _batch_timeout(clip_count) if clip_count else _BATCH_TIMEOUT_MAX
    result = bridge.call_with_timeout(timeout, "timeline.batchClipEdit", clipCount=clip_count, **params)
    if _err(result) and (result.get("deliveryUnknown") or _batch_item_timed_out(result["error"])):
        result["error"] = _batch_interruption(result["error"])
    return _fmt(result)


def _batch_clip_edits(correction: str, clip_count: int) -> dict:
    edit = _batch_entry("timeline.action", action=correction)
    select = _batch_entry("timeline.action", action="selectClipAtPlayhead")
    advance = _batch_entry("timeline.action", action="nextEdit")
    position = _batch_entry("playback.getPosition")
    results = []
    applied = 0
    remaining = max(0, clip_count)
    until_end = clip_count == 0

    def summary(interrupted=None):
        result = {"applied": applied, "errors": len(results) - applied,
                  "total": len(results), "results": results, "correction": correction}
        if interrupted:
            result["interrupted"] = interrupted
        return result

    while True:
        if until_end:
            # Without an explicit count, finish when nextEdit stops advancing.
            # A successful nextEdit dispatch alone does not prove that it moved.
            calls = [position, select, edit, advance, position]
        else:
            count = min(remaining, (timeline_edits._BATCH_CHUNK_SIZE - 1) // 3)
            remaining -= count
            calls = [select, edit, advance] * count
            if not remaining:
                calls.append(select)  # Match the final selection of the individual tool calls.

        cursor = 0
        previous_position = None
        finished = False
        while cursor < len(calls) and not finished:
            try:
                batch = _rpc_batch(calls[cursor:])
            except BridgeError as e:
                return summary(str(e))
            for entry in batch["results"]:
                call = calls[cursor]
                cursor += 1
                if _batch_item_timed_out(entry.get("error")):
                    if call is edit:
                        results.append({"clip": len(results), "success": False, "status": "unconfirmed",
                                        "error": entry["error"]})
                    return summary(_BATCH_OUTCOME_UNKNOWN)
                if call is edit:
                    result = {"clip": len(results), "success": not _err(entry)}
                    if _err(entry):
                        result["error"] = entry["error"]
                    else:
                        applied += 1
                        result["correction"] = correction
                    results.append(result)
                elif _err(entry):
                    if not results:
                        operation = "selecting initial clip" if call is select else "reading playhead position"
                        raise BridgeError(f"{operation}: {entry['error']}")
                    finished = True
                elif call is position:
                    seconds = entry["result"]["seconds"]
                    finished = previous_position is not None and seconds <= previous_position
                    previous_position = seconds

        if finished or (not until_end and not remaining):
            return summary()


@server.tool(annotations=_tool_annotations("batch_apply_effect"))
@bridge_tool
def batch_apply_effect(name: str = "", effectID: str = "", clip_count: int = 0) -> str:
    """Apply the same effect to primary storyline clips in one edit and one undo step.

    Starts at the clip under the playhead. Gaps and transitions are skipped
    and do not count toward clip_count. Afterward the playhead moves to the
    start of the item after the last edited clip, or stays put if there is none.

    Args:
        name: Display name of the effect (e.g. "Gaussian Blur").
        effectID: The effect ID string. Takes precedence over name if both are supplied.
        clip_count: Number of clips to process (0 = all clips from playhead to end).
    """
    if effectID:
        return _batch_native_clip_edit(clip_count, effectID=effectID)
    if name:
        return _batch_native_clip_edit(clip_count, name=name)
    return "Error: provide either name or effectID"


@server.tool(annotations=_tool_annotations("batch_color_correct"))
@bridge_tool
def batch_color_correct(correction: str = "addColorBoard", clip_count: int = 0) -> str:
    """Add the same color correction to primary storyline clips in one edit and one undo step.

    Starts at the clip under the playhead. Gaps and transitions are skipped
    and do not count toward clip_count. Afterward the playhead moves to the
    start of the item after the last edited clip, or stays put if there is none.

    Exceptions: balanceColor toggles a setting and matchColor opens a panel.
    They still select and act on clips one at a time, moving to the next edit
    point after each clip, rather than making one undoable edit.

    Args:
        correction: The color correction action. One of:
            "addColorBoard", "addColorWheels", "addColorCurves",
            "addColorAdjustment", "addHueSaturation",
            "addEnhanceLightAndColor", "balanceColor", "matchColor"
        clip_count: Number of clips to process (0 = all clips from playhead to end).
    """
    valid_corrections = {
        "addColorBoard", "addColorWheels", "addColorCurves",
        "addColorAdjustment", "addHueSaturation",
        "addEnhanceLightAndColor", "balanceColor", "matchColor",
    }
    if correction not in valid_corrections:
        return f"Error: correction must be one of: {', '.join(sorted(valid_corrections))}"

    if correction in {"balanceColor", "matchColor"}:
        return _fmt(_batch_clip_edits(correction, clip_count))
    return _batch_native_clip_edit(clip_count, action=correction)


# ============================================================
# Vision Pro Live Preview (ImmersiveVideoToolbox)
# ============================================================
# Requires Apple Immersive Video Utility to be installed at
# /Applications/Apple Immersive Video Utility.app — SpliceKit dlopens
# `ImmersiveVideoToolbox.framework` from that bundle on demand.
#
# Workflow:
#   1. visionpro_open_panel()              — floating UI inside FCP
#   2. visionpro_start()                   — begin Bonjour discovery
#   3. visionpro_list_clients()            — see discovered Vision Pro peers
#   4. visionpro_connect(host="foo.local") — open the remote preview session
#   5. visionpro_load_aime(path="...aime") — set camera/lens metadata
#   6. visionpro_send_aime()               — push metadata to the headset
#   7. (frames then stream; monitor with visionpro_status)

@server.tool(annotations=_tool_annotations("visionpro_status"))
@bridge_tool
def visionpro_status() -> str:
    """Report Vision Pro session state.

    Includes: IVT framework availability, session running/streaming flags,
    discovered client names (Bonjour `_ivtpreviewclient._tcp`), active
    (connected) clients, current camera id, and last error message (if any).
    """
    r = _call("visionpro.status")
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_open_panel"))
@bridge_tool
def visionpro_open_panel() -> str:
    """Open the floating Vision Pro panel inside FCP."""
    r = _call("menu.execute", menuPath=["Splices", "Vision Pro Preview"])
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_close_panel"))
@bridge_tool
def visionpro_close_panel() -> str:
    """Close the Vision Pro panel (same menu toggles visibility)."""
    r = _call("menu.execute", menuPath=["Splices", "Vision Pro Preview"])
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_start"))
@bridge_tool
def visionpro_start(display_name: str = "SpliceKit") -> str:
    """Start the Vision Pro discovery + preview session.

    Creates an IVTMppRemotePreviewSession (Bonjour advertised as `_ivtpreviewclient._tcp`)
    plus a fresh IVTSession for metadata. Required before connecting to a headset.

    Args:
        display_name: Name broadcast to Vision Pros on the network. Default: SpliceKit.
    """
    r = _call("visionpro.start", displayName=display_name)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_stop"))
@bridge_tool
def visionpro_stop() -> str:
    """Stop the Vision Pro session and tear down Bonjour discovery."""
    r = _call("visionpro.stop")
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_list_clients"))
@bridge_tool
def visionpro_list_clients() -> str:
    """List Bonjour-discovered Vision Pros and actively-connected peers."""
    r = _call("visionpro.listClients")
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_connect"))
@bridge_tool
def visionpro_connect(host: str = "", ip: str = "") -> str:
    """Connect to a Vision Pro by host name (e.g. `Vision-Pro.local`) or IP address.

    Provide exactly one of `host` or `ip`. Host name is preferred when the
    device was found via Bonjour (use visionpro_list_clients to see names).
    """
    params = {}
    if host:
        params["host"] = host
    if ip:
        params["ip"] = ip
    if not params:
        return "Error: provide host= or ip="
    r = _call("visionpro.addClient", **params)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_disconnect"))
@bridge_tool
def visionpro_disconnect(host: str = "", ip: str = "") -> str:
    """Disconnect a connected Vision Pro by host name or IP."""
    params = {}
    if host:
        params["host"] = host
    if ip:
        params["ip"] = ip
    if not params:
        return "Error: provide host= or ip="
    r = _call("visionpro.removeClient", **params)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_load_aime"))
@bridge_tool
def visionpro_load_aime(path: str) -> str:
    """Load an Apple Immersive Metadata Envelope (.aime) into the IVTSession.

    The .aime defines camera rig geometry, lens calibration, masks, and projection
    settings. Required before Vision Pro can render immersive video correctly.
    """
    r = _call("visionpro.loadAime", path=path)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_send_aime"))
@bridge_tool
def visionpro_send_aime(path: str = "") -> str:
    """Send the currently-loaded AIME (or a specified .aime path) to connected Vision Pros.

    Without `path`, round-trips the IVTSession's current static metadata to a temp
    file and sends that. Headsets use this to align their immersive rendering
    with the source rig.
    """
    params = {"path": path} if path else {}
    r = _call("visionpro.sendAime", **params)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_export_aime"))
@bridge_tool
def visionpro_export_aime(path: str) -> str:
    """Export the current IVTSession static metadata to an .aime file on disk."""
    r = _call("visionpro.exportAime", path=path)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_set_camera"))
@bridge_tool
def visionpro_set_camera(camera_id: str) -> str:
    """Set the session's current camera id. Must match a camera defined in the loaded AIME."""
    r = _call("visionpro.setCurrentCamera", cameraId=camera_id)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_set_camera_calibration"))
@bridge_tool
def visionpro_set_camera_calibration(
    camera_id: str,
    usdz_path: str = "",
    ilpd_path: str = "",
    json: str = "",
) -> str:
    """Install camera calibration data for a given camera id.

    Provide exactly one of:
      - usdz_path: path to a .usdz describing the camera/lens geometry.
      - ilpd_path: path to an Apple Immersive Lens Profile Data (ILPD) file.
      - json: inline JSON description (Apple's Camera Description schema).
    """
    params = {"cameraId": camera_id}
    if usdz_path:
        params["usdzPath"] = usdz_path
    elif ilpd_path:
        params["ilpdPath"] = ilpd_path
    elif json:
        params["json"] = json
    else:
        return "Error: provide one of usdz_path / ilpd_path / json"
    r = _call("visionpro.setCameraCalibration", **params)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_remove_camera"))
@bridge_tool
def visionpro_remove_camera(camera_id: str) -> str:
    """Remove a camera entry from the IVTSession by id."""
    r = _call("visionpro.removeCamera", cameraId=camera_id)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_send_mask"))
@bridge_tool
def visionpro_send_mask(path: str) -> str:
    """Send a camera mask (.usdz / .json) to connected Vision Pros."""
    r = _call("visionpro.sendMask", path=path)
    return _fmt(r)


@server.tool(annotations=_tool_annotations("visionpro_set_max_clients"))
@bridge_tool
def visionpro_set_max_clients(max: int) -> str:
    """Set the maximum number of Vision Pro clients that can connect simultaneously."""
    r = _call("visionpro.setMaxClients", max=max)
    return _fmt(r)
