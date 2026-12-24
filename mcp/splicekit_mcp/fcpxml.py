"""FCPXML generation, import, and adapter compatibility helpers."""

import json

from .core import _err, _fmt, _tool_annotations, bridge, server


# ============================================================
# FCPXML Import & Generation
# ============================================================
# FCPXML is Apple's interchange format for FCP projects. We can
# generate it programmatically and import it to create complex
# timelines without clicking through FCP's UI.

@server.tool(annotations=_tool_annotations("import_fcpxml"))
def import_fcpxml(xml: str, internal: bool = True) -> str:
    """Import FCPXML into Final Cut Pro.

    Pass valid FCPXML as a string. If internal=True, use Final Cut Pro's pasteboard
    importer. Full project imports preserve the XML's volume and opacity adjustments.
    If internal=False, open the XML as a file instead.
    """
    r = bridge.call("fcpxml.import", xml=xml, internal=internal)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("import_url"))
def import_url(url: str, mode: str = "import_only", target_event: str = "",
               title: str = "", highest_quality: bool = False,
               wait_until_complete: bool = True) -> str:
    """Download a remote media URL, import it into Final Cut Pro, and optionally
    place it into the active timeline.

    Args:
        url: Direct media URL (.mp4, .mov, .m4v, .webm) or a supported provider URL
            like YouTube or Vimeo.
        mode: "import_only", "insert_at_playhead", or "append_to_timeline".
        target_event: Optional event name override.
        title: Optional clip title override.
        highest_quality: If True, fetch the highest available resolution from
            YouTube/Vimeo (1080p/1440p/4K via VP9/AV1 when needed). Default False
            downloads the best progressive mp4 (typically 720p) for faster imports.
        wait_until_complete: If False, returns immediately with a job_id that can
            be polled via import_url_status().

    Notes:
        Provider URLs rely on yt-dlp + ffmpeg being available to the modded app.
    """
    params = {"url": url, "mode": mode}
    if target_event:
        params["target_event"] = target_event
    if title:
        params["title"] = title
    if highest_quality:
        params["highest_quality"] = True

    method = "urlImport.import" if wait_until_complete else "urlImport.start"
    r = bridge.call(method, **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("import_url_status"))
def import_url_status(job_id: str) -> str:
    """Check the current status of a URL import job."""
    r = bridge.call("urlImport.status", job_id=job_id)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("cancel_import_url"))
def cancel_import_url(job_id: str) -> str:
    """Cancel an in-flight URL import job."""
    r = bridge.call("urlImport.cancel", job_id=job_id)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("generate_fcpxml"))
def generate_fcpxml(event_name: str = "SpliceKit Event", project_name: str = "SpliceKit Project",
                    frame_rate: str = "24", width: int = 1920, height: int = 1080,
                    items: str = "[]") -> str:
    """Generate valid FCPXML for import using OpenTimelineIO.

    Builds an OTIO Timeline from the provided items, then serializes to FCPXML
    via the otio-fcpx-xml-adapter. Title and transition items (which OTIO doesn't
    model natively) are injected as FCPXML-specific post-processing.

    items: JSON array of timeline items. Each item:
      {"type": "gap", "duration": 5.0}
      {"type": "gap", "duration": 5.0, "name": "My Gap"}
      {"type": "title", "text": "Hello World", "duration": 5.0}
      {"type": "title", "text": "Lower Third", "duration": 3.0, "position": "lower-third"}
      {"type": "marker", "time": 2.5, "name": "Review Here", "kind": "standard"}
      {"type": "marker", "time": 5.0, "name": "Chapter 1", "kind": "chapter"}
      {"type": "transition", "duration": 1.0}

    Returns the FCPXML string. Pass to import_fcpxml() or import_otio() to load into FCP.

    Example:
      xml = generate_fcpxml(project_name="Test", items='[
        {"type":"gap","duration":5},
        {"type":"transition","duration":1},
        {"type":"title","text":"Hello","duration":3},
        {"type":"gap","duration":5},
        {"type":"marker","time":2,"name":"Start","kind":"chapter"}
      ]')
      import_fcpxml(xml, internal=True)
    """
    try:
        item_list = json.loads(items)
    except json.JSONDecodeError:
        item_list = []

    # Frame rate string → numeric fps for OTIO RationalTime
    fps_map = {
        "23.976": 23.98, "24": 24, "25": 25, "29.97": 29.97,
        "30": 30, "48": 48, "50": 50, "59.94": 59.94, "60": 60,
    }
    fps = fps_map.get(frame_rate, 24)

    # Separate spine items, markers, titles, and transitions
    spine_items = [i for i in item_list if i.get("type") in ("gap", "title", "transition", None)]
    markers = [i for i in item_list if i.get("type") == "marker"]

    if not spine_items:
        spine_items = [{"type": "gap", "duration": 10.0}]

    # Keep the direct builder for title/transition synthesis. The custom `items`
    # input schema is intentionally tiny and relies on FCP-specific defaults.
    has_fcpxml_only_items = any(i.get("type") in ("title", "transition") for i in spine_items)

    if has_fcpxml_only_items:
        # Fall back to direct FCPXML construction for full feature support
        return _generate_fcpxml_direct(event_name, project_name, frame_rate, width, height, spine_items, markers)

    # Build OTIO Timeline from items
    try:
        import opentimelineio as otio
        from opentimelineio import opentime
    except ImportError:
        return _generate_fcpxml_direct(event_name, project_name, frame_rate, width, height, spine_items, markers)

    timeline = otio.schema.Timeline(name=project_name)
    track = otio.schema.Track(name="V1", kind=otio.schema.TrackKind.Video)

    for item in spine_items:
        itype = item.get("type", "gap")
        idur = item.get("duration", 5.0)
        frames = round(idur * fps)

        if itype == "gap":
            gap = otio.schema.Gap(
                source_range=opentime.TimeRange(
                    start_time=opentime.RationalTime(0, fps),
                    duration=opentime.RationalTime(frames, fps)
                )
            )
            track.append(gap)

    timeline.tracks.append(track)

    # Add markers to the first gap/clip (OTIO attaches markers to items, not the sequence)
    marker_color_map = {
        "standard": otio.schema.MarkerColor.PURPLE,
        "todo": otio.schema.MarkerColor.RED,
        "chapter": otio.schema.MarkerColor.GREEN,
    }
    if markers and len(track) > 0:
        for m in markers:
            mt = m.get("time", 0)
            mname = m.get("name", "Marker")
            mkind = m.get("kind", "standard")
            mdur = m.get("duration", 1.0 / fps)
            marker = otio.schema.Marker(
                name=mname,
                marked_range=opentime.TimeRange(
                    start_time=opentime.RationalTime(round(mt * fps), fps),
                    duration=opentime.RationalTime(max(1, round(mdur * fps)), fps)
                ),
                color=marker_color_map.get(mkind, otio.schema.MarkerColor.PURPLE)
            )
            track[0].markers.append(marker)

    # Serialize to FCPXML via the adapter
    try:
        xml = _otio_write_fcpx_string(timeline)
    except Exception as e:
        # Fall back to direct construction on adapter failure
        return _generate_fcpxml_direct(event_name, project_name, frame_rate, width, height, spine_items, markers)

    return xml


def _generate_fcpxml_direct(event_name, project_name, frame_rate, width, height, spine_items, markers):
    """Direct FCPXML string construction for items that OTIO can't model (titles, transitions)."""
    fr_map = {
        "23.976": (1001, 24000), "24": (100, 2400), "25": (100, 2500),
        "29.97": (1001, 30000), "30": (100, 3000), "48": (100, 4800),
        "50": (100, 5000), "59.94": (1001, 60000), "60": (100, 6000),
    }
    fd_num, fd_den = fr_map.get(frame_rate, (100, 2400))
    fd_str = f"{fd_num}/{fd_den}s"

    def dur_rational(seconds):
        frames = round(seconds * fd_den / fd_num)
        return f"{frames * fd_num}/{fd_den}s"

    spine_xml = ""
    offset_seconds = 0.0
    total_seconds = 0.0
    ts_counter = 1

    for item in spine_items:
        itype = item.get("type", "gap")
        idur = item.get("duration", 5.0)
        iname = item.get("name", "")
        dur_str = dur_rational(idur)
        off_str = dur_rational(offset_seconds)

        if itype == "gap":
            gap_name = iname or "Gap"
            spine_xml += f'            <gap name="{gap_name}" offset="{off_str}" duration="{dur_str}" start="3600s"/>\n'
        elif itype == "title":
            text = item.get("text", "Title")
            title_name = iname or text
            font_size = "63" if item.get("position") != "lower-third" else "42"
            ts_id = f"ts{ts_counter}"
            ts_counter += 1
            spine_xml += f'''            <title name="{title_name}" offset="{off_str}" duration="{dur_str}" start="3600s">
                <text><text-style ref="{ts_id}">{text}</text-style></text>
                <text-style-def id="{ts_id}"><text-style font="Helvetica" fontSize="{font_size}" fontColor="1 1 1 1"/></text-style-def>
            </title>\n'''
        elif itype == "transition":
            spine_xml += f'            <transition name="Cross Dissolve" offset="{off_str}" duration="{dur_str}"/>\n'

        offset_seconds += idur
        total_seconds += idur

    total_dur_str = dur_rational(total_seconds)

    markers_xml = ""
    for m in markers:
        mt = m.get("time", 0)
        mname = m.get("name", "Marker")
        mkind = m.get("kind", "standard")
        moff = dur_rational(mt)
        mdur = dur_rational(m.get("duration", 0) if m.get("duration") else fd_num / fd_den)
        if mkind == "chapter":
            markers_xml += f'            <chapter-marker start="{moff}" duration="{mdur}" value="{mname}" posterOffset="0s"/>\n'
        elif mkind == "todo":
            markers_xml += f'            <marker start="{moff}" duration="{mdur}" value="{mname}" completed="0"/>\n'
        else:
            markers_xml += f'            <marker start="{moff}" duration="{mdur}" value="{mname}"/>\n'

    return f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>
<fcpxml version="1.14">
    <resources>
        <format id="r1" name="FFVideoFormat{width}x{height}p{frame_rate}" frameDuration="{fd_str}" width="{width}" height="{height}"/>
    </resources>
    <library>
        <event name="{event_name}">
            <project name="{project_name}">
                <sequence format="r1" duration="{total_dur_str}" tcStart="0s" tcFormat="NDF">
                    <spine>
{spine_xml}                    </spine>
{markers_xml}                </sequence>
            </project>
        </event>
    </library>
</fcpxml>'''


def _otio_fcpx_adapter_candidates():
    """Return compatible FCPXML adapter names in preference order."""
    import opentimelineio as otio

    preferred = ("fcpxml", "fcpx_xml")
    try:
        available = set(otio.adapters.available_adapter_names())
    except Exception:
        available = set()

    ordered = [name for name in preferred if name in available]
    if ordered:
        return ordered
    return list(preferred)


def _otio_with_fcpx_adapter(operation):
    """Run an OTIO adapter operation against the supported FCPXML adapter names."""
    errors = []
    for adapter_name in _otio_fcpx_adapter_candidates():
        try:
            return operation(adapter_name)
        except Exception as exc:
            errors.append(f"{adapter_name}: {exc}")
    raise RuntimeError("No working FCPXML adapter found (" + "; ".join(errors) + ")")


def _otio_read_fcpx_string(fcpxml_str):
    """Read FCPXML using whichever adapter name is installed."""
    import opentimelineio as otio

    return _otio_with_fcpx_adapter(
        lambda adapter_name: otio.adapters.read_from_string(fcpxml_str, adapter_name)
    )


def _otio_write_fcpx_string(timeline, fcpxml_version=None):
    """Write FCPXML using whichever adapter name is installed.

    The modern PR #7 adapter accepts ``fcpxml_version`` for version-aware
    FCPXML 1.0-1.14 output. Older adapters reject that kwarg, so retry without
    it before moving to the next adapter name.
    """
    import opentimelineio as otio

    def write(adapter_name):
        if fcpxml_version:
            try:
                return otio.adapters.write_to_string(
                    timeline,
                    adapter_name,
                    fcpxml_version=fcpxml_version,
                )
            except TypeError as exc:
                if "fcpxml_version" not in str(exc):
                    raise
        return otio.adapters.write_to_string(timeline, adapter_name)

    return _otio_with_fcpx_adapter(write)


def _otio_fcpxmld_info_path(package_path):
    """Return the FCPXML document entrypoint for a `.fcpxmld` package."""
    from pathlib import Path

    package = Path(package_path)
    if not package.exists():
        raise FileNotFoundError(f"FCPXML package does not exist: '{package}'.")
    if not package.is_dir():
        raise NotADirectoryError(f"FCPXML package path is not a directory: '{package}'.")

    info_path = package / "Info.fcpxml"
    if not info_path.is_file():
        raise FileNotFoundError(f"FCPXML package is missing 'Info.fcpxml': '{package}'.")
    return info_path


def _otio_read_fcpx_document(path):
    """Read a `.fcpxml` document or `.fcpxmld` package entrypoint."""
    from pathlib import Path

    document_path = Path(path)
    if document_path.is_dir() or document_path.suffix.lower() == ".fcpxmld":
        document_path = _otio_fcpxmld_info_path(document_path)

    return document_path.read_text(encoding="utf-8")


def _otio_fcpxml_clean_for_paste(fcpxml_str):
    """Clean FCPXML for FCP's pasteboard import.

    - Strips <library> wrapper (pasteboard merges into active library)
    - Strips standalone <asset-clip> elements at event level (browser clutter)
    """
    lines = fcpxml_str.split("\n")
    clean = []
    for line in lines:
        s = line.strip()
        if s in ("<library>", "</library>"):
            continue
        if s.startswith("<asset-clip ") and s.endswith("/>"):
            if (len(line) - len(line.lstrip())) <= 16:
                continue
        clean.append(line)
    return "\n".join(clean)
