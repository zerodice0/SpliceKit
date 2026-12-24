"""OpenTimelineIO conversion, timeline inspection, and interchange tools."""

from .core import BridgeError, _err, _fmt, _tool_annotations, bridge, bridge_tool, server
from .timeline_edits import (
    _BATCH_OUTCOME_UNKNOWN,
    _batch_entry,
    _batch_interruption,
    _batch_item_timed_out,
    _batch_timeout,
    _rpc_batch,
)
from .fcpxml import (
    _otio_fcpxml_clean_for_paste,
    _otio_read_fcpx_document,
    _otio_read_fcpx_string,
    _otio_write_fcpx_string,
)
from . import timeline_edits


# ============================================================
# OpenTimelineIO Import & Export
# ============================================================
# Universal timeline interchange via OpenTimelineIO. Handles all
# OTIO-supported formats (.otio, .otioz, .otiod) AND .fcpxml via
# the otio-fcpx-xml-adapter. Replaces import_fcpxml / export_xml
# as the primary format tools.

def _otio_prepare_for_fcp(timeline):
    """Prepare an OTIO timeline for FCP import.

    - Converts non-title GeneratorReference clips to gaps
    - Preserves title generators (the adapter writes them as <title> elements)
    - Returns the modified timeline (in-place)
    """
    import opentimelineio as otio
    if not isinstance(timeline, otio.schema.Timeline):
        return timeline
    for track in timeline.tracks:
        for i, item in enumerate(list(track)):
            if (isinstance(item, otio.schema.Clip) and
                    isinstance(item.media_reference, otio.schema.GeneratorReference)):
                if not _otio_is_title_generator_reference(item.media_reference):
                    track[i] = otio.schema.Gap(source_range=item.source_range)
    return timeline


def _otio_is_title_generator_reference(media_reference):
    """Detect title-like GeneratorReference metadata across adapter variants."""
    title_generator_kinds = {"Title", "title", "fcpx.title"}
    gen_kind = getattr(media_reference, "generator_kind", "")
    if gen_kind in title_generator_kinds:
        return True

    parameters = getattr(media_reference, "parameters", {}) or {}
    if not isinstance(parameters, dict):
        return False
    return bool(parameters.get("text_xml") or parameters.get("text_style_def_xml"))


def _otio_first_timeline(result):
    """Extract the first Timeline from an OTIO read result."""
    timelines = _otio_all_timelines(result, collection_fallback=False)
    if timelines:
        return timelines[0]
    return result

def _otio_all_timelines(result, collection_fallback=True):
    """Extract all Timelines from an OTIO read result."""
    import opentimelineio as otio
    if isinstance(result, otio.schema.Timeline):
        return [result]
    if isinstance(result, otio.schema.SerializableCollection):
        timelines = []
        if hasattr(result, "find_children"):
            timelines = list(result.find_children(descended_from_type=otio.schema.Timeline))
        if not timelines:
            timelines = [
                child
                for item in result
                for child in _otio_all_timelines(item, collection_fallback=False)
            ]
        if timelines:
            return timelines
        return list(result) if collection_fallback else []
    return [result] if collection_fallback else []

def _otio_timeline_summary(timeline):
    """Build a summary dict for an OTIO timeline."""
    import opentimelineio as otio
    info = {"name": getattr(timeline, "name", "unknown")}
    if isinstance(timeline, otio.schema.Timeline):
        info["tracks"] = len(timeline.tracks)
        info["clips"] = len(list(timeline.find_clips()))
        total_dur = timeline.duration()
        if total_dur and total_dur.value > 0 and total_dur.rate > 0:
            info["duration_seconds"] = round(total_dur.value / total_dur.rate, 3)
    return info


def _otio_detect_rate(timeline):
    """Auto-detect frame rate from an OTIO timeline. Returns 24 as default."""
    import opentimelineio as otio
    raw_rate = 24
    if isinstance(timeline, otio.schema.Timeline):
        for clip in timeline.find_clips():
            if clip.source_range and clip.source_range.duration.rate > 1:
                raw_rate = clip.source_range.duration.rate
                break
        else:
            dur = timeline.duration()
            if dur and dur.rate > 1:
                raw_rate = dur.rate
    return _otio_normalize_rate(raw_rate)


def _otio_normalize_rate(rate):
    """Map common approximate frame rates to exact SMPTE values.

    The FCPXML adapter returns integer rates (29 for 29.97fps) and user input
    may use approximate values (29.97). The EDL adapter needs exact fractional
    rates (30000/1001) for drop-frame timecode support.
    """
    rate_map = {
        23: 24000 / 1001,    # 23.976
        23.98: 24000 / 1001,
        23.976: 24000 / 1001,
        24: 24,
        25: 25,
        29: 30000 / 1001,    # 29.97 (FCPXML adapter returns 29)
        29.97: 30000 / 1001,
        30: 30,
        47: 48000 / 1001,
        47.95: 48000 / 1001,
        48: 48,
        50: 50,
        59: 60000 / 1001,    # 59.94
        59.94: 60000 / 1001,
        60: 60,
    }
    # Check exact match first, then closest integer
    if rate in rate_map:
        return rate_map[rate]
    rounded = round(rate)
    if rounded in rate_map:
        return rate_map[rounded]
    return rate


@server.tool(annotations=_tool_annotations("export_otio"))
def export_otio(path: str = "/tmp/splicekit_export.otio", rate: float = 0) -> str:
    """Export the current project/sequence via OpenTimelineIO.

    Universal export that handles all OTIO-supported formats including FCPXML.
    Enables timeline interchange with DaVinci Resolve, Premiere Pro, Avid Media
    Composer, and any NLE that supports OTIO or FCPXML.

    Supported output formats (determined by file extension):
      .otio   — OpenTimelineIO native JSON (default, most compatible for NLE exchange)
      .otioz  — OpenTimelineIO bundled with media references (zipped)
      .otiod  — OpenTimelineIO directory bundle
      .fcpxml — Final Cut Pro XML (uses FCP's native exporter for full fidelity,
                then round-trips through OTIO for normalization)
      .fcpxmld — Final Cut Pro XML package (writes native export to `Info.fcpxml`)
      .edl    — CMX 3600 EDL (Premiere, Resolve, Avid compatible)
      .aaf    — Advanced Authoring Format (Avid Media Composer)

    Args:
        path: Output file path. Extension determines format.
              Default: /tmp/splicekit_export.otio
        rate: Frame rate for EDL export (e.g. 23.98, 24, 29.97, 30).
              Required for .edl, ignored for other formats. If 0, auto-detected
              from timeline.

    Returns:
        JSON with status, output path, timeline name, track/clip counts, and duration.
    """
    try:
        import opentimelineio as otio
    except ImportError:
        return "Error: opentimelineio not installed. Run: pip install opentimelineio otio-fcpxml-adapter (or legacy otio-fcpx-xml-adapter)"

    import tempfile, os

    # For .fcpxml/.fcpxmld output, use FCP's native exporter directly for maximum fidelity.
    if path.lower().endswith((".fcpxml", ".fcpxmld")):
        export_path = path
        if path.lower().endswith(".fcpxmld"):
            os.makedirs(path, exist_ok=True)
            export_path = os.path.join(path, "Info.fcpxml")

        r = bridge.call("fcpxml.export", path=export_path)
        if _err(r):
            return f"Error exporting FCPXML: {r.get('error', r)}"
        # Also parse through OTIO for summary info
        try:
            with open(export_path, "r") as f:
                fcpxml_str = f.read()
            result = _otio_read_fcpx_string(fcpxml_str)
            timeline = _otio_first_timeline(result)
            summary = _otio_timeline_summary(timeline)
        except Exception:
            summary = {}
        summary.update({
            "status": "ok",
            "path": path,
            "bytes": os.path.getsize(export_path),
            "format": "fcpxmld" if path.lower().endswith(".fcpxmld") else "fcpxml",
        })
        return _fmt(summary)

    # For OTIO formats: export FCPXML from FCP, convert via adapter, write target format
    fcpxml_path = os.path.join(tempfile.gettempdir(), "splicekit_otio_export.fcpxml")
    r = bridge.call("fcpxml.export", path=fcpxml_path)
    if _err(r):
        return f"Error exporting FCPXML: {r.get('error', r)}"

    try:
        with open(fcpxml_path, "r") as f:
            fcpxml_str = f.read()
        result = _otio_read_fcpx_string(fcpxml_str)
    except Exception as e:
        return f"Error reading FCPXML into OTIO: {e}"

    timeline = _otio_first_timeline(result)

    # Format-specific write options
    ext = path.rsplit(".", 1)[-1].lower()
    try:
        if ext == "edl":
            # EDL needs a rate; auto-detect from timeline or use provided rate
            edl_rate = _otio_normalize_rate(rate) if rate > 0 else _otio_detect_rate(timeline)
            otio.adapters.write_to_file(timeline, path, rate=edl_rate)
        else:
            otio.adapters.write_to_file(timeline, path)
    except Exception as e:
        hint = ""
        if ext == "aaf" and "mob" in str(e).lower():
            hint = " (AAF requires Avid-specific metadata on clips — try .edl or .otio instead)"
        elif ext == "otioz" and ("NotAFileOnDisk" in type(e).__name__ or "not" in str(e).lower()):
            hint = " (.otioz bundles media files — referenced files must exist on disk)"
        return f"Error writing {ext.upper()} file: {e}{hint}"

    summary = _otio_timeline_summary(timeline)
    summary.update({"status": "ok", "path": path, "bytes": os.path.getsize(path), "format": ext})

    try:
        os.unlink(fcpxml_path)
    except OSError:
        pass

    return _fmt(summary)


@server.tool(annotations=_tool_annotations("import_otio"))
@bridge_tool
def import_otio(path: str = "", otio_json: str = "", rate: float = 0) -> str:
    """Import a timeline file into FCP via OpenTimelineIO.

    Universal import that handles all OTIO-supported formats including FCPXML.
    Enables importing timelines from DaVinci Resolve, Premiere Pro, Avid Media
    Composer, and any NLE that exports OTIO or FCPXML.

    Supported input formats (determined by file extension):
      .otio   — OpenTimelineIO native JSON (DaVinci Resolve, universal)
      .otioz  — OpenTimelineIO bundle (zipped)
      .otiod  — OpenTimelineIO directory bundle
      .fcpxml — Final Cut Pro XML (sent directly to FCP's native importer
                for full fidelity — effects, transitions, titles all preserved)
      .fcpxmld — Final Cut Pro XML package (loads `Info.fcpxml` for native import)
      .edl    — CMX 3600 EDL (Premiere, Resolve, Avid)
      .aaf    — Advanced Authoring Format (Avid Media Composer)

    Args:
        path:      Path to the file to import. Extension determines format.
        otio_json: Alternatively, pass raw OTIO JSON string directly (uses .otio adapter).
                   If both path and otio_json are provided, path takes priority.
        rate:      Frame rate for EDL import (e.g. 23.98, 24, 29.97, 30).
                   Required for .edl files with drop-frame timecodes. If 0, defaults to 24.

    Returns:
        JSON with import status, timeline name, track/clip counts.
    """
    try:
        import opentimelineio as otio
    except ImportError:
        return "Error: opentimelineio not installed. Run: pip install opentimelineio otio-fcpxml-adapter (or legacy otio-fcpx-xml-adapter)"

    # For .fcpxml/.fcpxmld input, send directly to FCP's native importer for full fidelity.
    if path and path.lower().endswith((".fcpxml", ".fcpxmld")):
        try:
            fcpxml_str = _otio_read_fcpx_document(path)
        except Exception as e:
            return f"Error reading file: {e}"

        r = bridge.call("fcpxml.import", xml=fcpxml_str, internal=True)

        # Also parse through OTIO for summary info
        summary = {"format": path.rsplit(".", 1)[-1].lower()}
        try:
            result = _otio_read_fcpx_string(fcpxml_str)
            timelines = _otio_all_timelines(result)
            summary["timelines_total"] = len(timelines)
            summary["details"] = [_otio_timeline_summary(tl) for tl in timelines]
        except Exception:
            pass

        if _err(r):
            summary["status"] = "error"
            summary["error"] = r.get("error", str(r))
        else:
            summary["status"] = "ok"
        return _fmt(summary)

    # For .otio files: prefer the native ObjC converter (correct transitions,
    # titles, connected clips, exact frame-rate math) over the Python adapter.
    ext = path.rsplit(".", 1)[-1].lower() if path else ""
    if ext == "otio" or (not path and otio_json):
        native_ok = False
        try:
            if path and ext == "otio":
                r = bridge.call("otio.toFCPXML", path=path)
            elif otio_json:
                r = bridge.call("otio.toFCPXML", path="/dev/null", otio_json=otio_json)
            else:
                r = {"error": "no input"}

            if not _err(r) and r.get("fcpxml"):
                fcpxml_str = r["fcpxml"]
                fcpxml_str = _otio_fcpxml_clean_for_paste(fcpxml_str)
                ir = bridge.call("fcpxml.import", xml=fcpxml_str, internal=True)
                # Parse through OTIO for summary
                summary = {"format": ext or "otio_json", "converter": "native"}
                try:
                    parsed = _otio_read_fcpx_string(fcpxml_str)
                    timelines = _otio_all_timelines(parsed)
                    summary["timelines_total"] = len(timelines)
                    summary["details"] = [_otio_timeline_summary(tl) for tl in timelines]
                except Exception:
                    pass
                if _err(ir):
                    summary["status"] = "error"
                    summary["error"] = ir.get("error", str(ir))
                else:
                    summary["status"] = "ok"
                return _fmt(summary)
        except Exception:
            pass  # Fall through to Python adapter path

    # Fallback: read via Python OTIO adapter, convert to FCPXML, import into FCP
    try:
        if path:
            if ext == "edl":
                edl_rate = _otio_normalize_rate(rate) if rate > 0 else 24
                result = otio.adapters.read_from_file(path, rate=edl_rate)
            else:
                result = otio.adapters.read_from_file(path)
        elif otio_json:
            result = otio.adapters.read_from_string(otio_json, "otio_json")
        else:
            return "Error: provide either 'path' (file path) or 'otio_json' (raw OTIO JSON string)"
    except Exception as e:
        hint = ""
        if path and path.lower().endswith(".edl") and "drop frame" in str(e).lower():
            hint = " (try setting rate=29.97 for drop-frame EDLs)"
        return f"Error reading file: {e}{hint}"

    timelines = _otio_all_timelines(result)
    if not timelines:
        return "Error: no timelines found in OTIO file"

    imported = []
    pending = []
    estimated_bytes = 0
    interrupted = None

    def import_pending():
        nonlocal interrupted
        cursor = 0
        requests = [call for call, _ in pending]
        while cursor < len(requests):
            try:
                if len(requests) == 1:
                    response = bridge.call_with_timeout(_batch_timeout(1), "fcpxml.import", requests[0]["params"])
                    if "deliveryUnknown" in response:
                        raise BridgeError(_batch_interruption(response["error"]))
                    responses = [response if _err(response) else {"result": response}]
                else:
                    responses = _rpc_batch(requests[cursor:])["results"]
            except BridgeError as e:
                interrupted = str(e)
                for _, entry in pending[cursor:]:
                    entry["status"] = "unconfirmed"
                break
            for response in responses:
                _, entry = pending[cursor]
                cursor += 1
                if _err(response):
                    entry["error"] = response["error"]
                    if _batch_item_timed_out(response["error"]):
                        entry["status"] = "unconfirmed"
                        interrupted = _BATCH_OUTCOME_UNKNOWN
                else:
                    entry["status"] = "ok"
            if interrupted:
                for _, entry in pending[cursor:]:
                    entry["status"] = "not_sent"
                break
        pending.clear()

    for tl in timelines:
        _otio_prepare_for_fcp(tl)
        try:
            fcpxml_str = _otio_write_fcpx_string(tl)
            fcpxml_str = _otio_fcpxml_clean_for_paste(fcpxml_str)
        except Exception as e:
            err_msg = f"FCPXML conversion failed: {e}"
            if "kind" in str(e):
                err_msg += " (nested compound clips may not convert — try flattening first)"
            elif "start_time" in str(e) or "NoneType" in str(e):
                err_msg += " (clip has missing source range — may need media references)"
            imported.append({"name": getattr(tl, "name", "unknown"), "error": err_msg})
            continue

        # JSON can take up to six bytes per input character. Keep bulk import
        # requests under the server's 64 MiB line limit without encoding twice.
        estimated_size = 6 * len(fcpxml_str) + 128
        if len(pending) == timeline_edits._BATCH_CHUNK_SIZE or estimated_bytes + estimated_size > 64 * 1024 * 1024:
            import_pending()
            if interrupted:
                break
            estimated_bytes = 0
        entry = _otio_timeline_summary(tl)
        entry["converter"] = "python_adapter"
        pending.append((_batch_entry("fcpxml.import", xml=fcpxml_str, internal=True), entry))
        estimated_bytes += estimated_size
        imported.append(entry)
    import_pending()

    summary = {
        "status": "ok" if any(i.get("status") == "ok" for i in imported) else "error",
        "format": path.rsplit(".", 1)[-1] if path else "otio_json",
        "timelines_imported": len([i for i in imported if i.get("status") == "ok"]),
        "timelines_total": len(timelines),
        "details": imported,
    }
    if interrupted:
        summary.update(status="partial" if summary["timelines_imported"] else "error",
                       interrupted=interrupted)
    return _fmt(summary)
