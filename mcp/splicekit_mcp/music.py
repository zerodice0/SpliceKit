"""Audio analysis and beat-synced cutting."""

import json
import hashlib
import os
import subprocess
import tempfile
from pathlib import Path

from .core import _err, _tool_annotations, bridge, server


# ============================================================
# Beat Detection (Any Audio File)
# ============================================================
# Runs an external Swift tool (not in-process, because AVFoundation
# deadlocks inside FCP's hardened runtime). Returns beat/bar/section
# timestamps for syncing video cuts to music.

_ANALYSIS_CACHE_VERSION = 1
_ANALYSIS_CACHE_MAX_BYTES = 64 * 1024 * 1024


def _analysis_cache_key(kind: str, tool: str, file_path: str, args: tuple[str, ...]) -> str | None:
    try:
        tool_path = os.path.realpath(tool, strict=True)
        media_path = os.path.realpath(file_path, strict=True)
        tool_stat = os.stat(tool_path)
        media_stat = os.stat(media_path)
    except (OSError, ValueError):
        return None

    # Both tools echo the original filePath, so aliases cannot reuse each other's stdout.
    identity = (
        _ANALYSIS_CACHE_VERSION, kind, tool_path, tool_stat.st_size, tool_stat.st_mtime_ns,
        media_path, media_stat.st_dev, media_stat.st_ino, media_stat.st_size, media_stat.st_mtime_ns,
        file_path, args,
    )
    return hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode("utf-8")).hexdigest()


def _reject_analysis_json_constant(value: str):
    raise ValueError(f"invalid JSON constant: {value}")


def _parse_analysis_output(stdout: str) -> dict:
    data = json.loads(stdout, parse_constant=_reject_analysis_json_constant)
    if not isinstance(data, dict):
        raise ValueError("expected a JSON object")
    return data


def _store_analysis_cache(entry: Path, stdout: str):
    try:
        entry.parent.mkdir(parents=True, exist_ok=True)
        pending = None
        try:
            with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=entry.parent, delete=False) as stream:
                pending = Path(stream.name)
                stream.write(stdout)
            os.replace(pending, entry)
        finally:
            if pending is not None:
                pending.unlink(missing_ok=True)

        entries = []
        total = 0
        for path in entry.parent.glob("*.json"):
            try:
                info = path.stat()
            except FileNotFoundError:
                continue
            entries.append((info.st_mtime_ns, info.st_size, path))
            total += info.st_size
        if total > _ANALYSIS_CACHE_MAX_BYTES:
            for _, size, path in sorted(entries):
                path.unlink(missing_ok=True)
                total -= size
                if total <= _ANALYSIS_CACHE_MAX_BYTES:
                    break
    except (OSError, UnicodeError):
        pass


def _run_audio_analyzer(kind: str, tool: str, file_path: str, sensitivity: float,
                        min_bpm: float, max_bpm: float) -> tuple[str | None, dict]:
    args = tuple(str(float(value)) for value in (sensitivity, min_bpm, max_bpm))
    key = _analysis_cache_key(kind, tool, file_path, args)
    entry = None
    if key is not None:
        try:
            entry = Path.home() / "Library/Caches/SpliceKit/analysis-mcp" / f"{key}.json"
            stdout = entry.read_text(encoding="utf-8")
            data = _parse_analysis_output(stdout)
        except (OSError, ValueError, RuntimeError):
            pass
        else:
            if "error" not in data:
                try:
                    os.utime(entry, None)
                except OSError:
                    pass
                return stdout, data

    try:
        result = subprocess.run(
            [tool, file_path, *args], capture_output=True, text=True, timeout=60
        )
    except subprocess.TimeoutExpired:
        return None, {"error": f"{kind} timed out"}
    except (OSError, ValueError) as e:
        return None, {"error": str(e)}

    if result.returncode != 0:
        return None, {"error": f"{kind} failed: {result.stderr}"}
    try:
        data = _parse_analysis_output(result.stdout)
    except (ValueError, RecursionError) as e:
        return result.stdout, {"error": f"{kind} returned invalid JSON: {e}"}

    if entry is not None and "error" not in data and key == _analysis_cache_key(kind, tool, file_path, args):
        _store_analysis_cache(entry, result.stdout)
    return result.stdout, data


@server.tool(annotations=_tool_annotations("detect_beats"))
def detect_beats(file_path: str, sensitivity: float = 0.5, min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Detect beats, bars, and sections in any audio file (MP3, WAV, M4A, etc.).

    Analyzes the audio using onset detection and tempo estimation.
    Returns precise timestamps for every beat, bar (4 beats), and section (16 beats),
    plus the detected BPM. These timestamps can be fed directly into montage_plan_edit()
    to cut video clips to the rhythm of any song.

    Args:
        file_path: Path to audio file (MP3, WAV, M4A, AAC, AIFF, etc.)
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
                     Higher = more beats detected, lower = only strong beats.
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns beat timestamps, bar timestamps, section timestamps, BPM, and duration.
    """
    tool = _find_audio_analyzer("beat-detector")
    if not tool:
        return "Error: beat-detector tool not found. Re-run the SpliceKit patcher to install tools, or build from source with: swiftc -O -o build/beat-detector tools/beat-detector.swift"

    stdout, data = _run_audio_analyzer("beat-detector", tool, file_path, sensitivity, min_bpm, max_bpm)
    return stdout.strip() if stdout is not None else f"Error: {data['error']}"


def _find_audio_analyzer(kind: str) -> str | None:
    tool_paths = [
        os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "build", kind),
        os.path.expanduser(f"~/Applications/SpliceKit/tools/{kind}"),
        os.path.expanduser(f"~/Library/Application Support/SpliceKit/tools/{kind}"),
        f"/usr/local/bin/{kind}",
    ]
    for p in tool_paths:
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


# ============================================================
# Song Structure Analysis
# ============================================================
# Extends beat detection with song structure labeling (verse,
# chorus, bridge, intro, outro) using energy contour + spectral
# features. Also returns drop points and per-bar energy.


def _run_structure_analyzer(file_path: str, sensitivity: float = 0.5,
                             min_bpm: float = 60.0, max_bpm: float = 200.0) -> dict:
    """Run structure-analyzer and return parsed JSON dict (or dict with 'error' key)."""
    tool = _find_audio_analyzer("structure-analyzer")
    if not tool:
        return {"error": "structure-analyzer tool not found. Build with: swiftc -O -o build/structure-analyzer tools/structure-analyzer/*.swift"}
    _, data = _run_audio_analyzer("structure-analyzer", tool, file_path, sensitivity, min_bpm, max_bpm)
    return data


@server.tool(annotations=_tool_annotations("analyze_song_structure"))
def analyze_song_structure(file_path: str, sensitivity: float = 0.5,
                           min_bpm: float = 60.0, max_bpm: float = 200.0) -> str:
    """Analyze a song's structure — detect verse, chorus, bridge, intro, outro sections.

    Goes beyond basic beat detection: segments the song by energy + spectral
    features, groups similar sections (repeated verses/choruses), detects
    "drop" points (sudden energy spikes), and returns per-bar energy contour.

    Args:
        file_path: Path to audio file (MP3, WAV, M4A, AAC, AIFF, etc.)
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).

    Returns labeled song structure, beats, bars, BPM, drops, and energy contour.
    """
    import os
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    lines = [
        f"Song Structure Analysis: {os.path.basename(file_path)}",
        f"Duration: {data['duration']:.1f}s  BPM: {data['bpm']}  Bars: {data['barCount']}  Beats: {data['beatCount']}",
        "",
        "Structure:",
    ]
    for s in data.get("structure", []):
        lines.append(f"  {s['label']:15s}  {s['start']:7.1f}s - {s['end']:7.1f}s  "
                     f"({s['bars']:2d} bars, energy={s['energy']:.2f}, {s['duration']:.1f}s)")

    drops = data.get("drops", [])
    if drops:
        lines.append(f"\nDrops ({len(drops)}): {', '.join(f'{d:.1f}s' for d in drops)}")

    lines.append(f"\nBeat interval: {data.get('beatInterval', 0):.4f}s")
    return "\n".join(lines)


@server.tool(annotations=_tool_annotations("beat_sync_blade"))
def beat_sync_blade(file_path: str, cut_on: str = "bar",
                    sensitivity: float = 0.5, min_bpm: float = 60.0,
                    max_bpm: float = 200.0,
                    range_start: float = -1, range_end: float = -1,
                    min_clip_duration: float = 0,
                    offset_frames: int = 0,
                    dry_run: bool = False) -> str:
    """Analyze a song's beats and blade the timeline at musical boundaries.

    Combines beat/structure analysis with blade_at_times in a single call.
    Detects beats in the audio file, then cuts the FCP timeline at the
    selected musical level (every beat, bar, section, etc.).

    Args:
        file_path: Path to audio file to analyze for beat timing.
        cut_on: What to cut on. Options:
            "beat"     — every beat (fast cuts, ~0.5s at 120 BPM)
            "bar"      — every bar/measure (natural pacing, ~2s at 120 BPM)
            "section"  — at structural section boundaries (verse/chorus/bridge)
            "downbeat" — only on beat 1 of each bar (same as "bar")
            "drop"     — only at detected drop points (dramatic energy spikes)
            "half_bar" — every 2 beats
        sensitivity: Beat detection sensitivity 0.0-1.0 (default 0.5).
        min_bpm: Minimum expected BPM (default 60).
        max_bpm: Maximum expected BPM (default 200).
        range_start: Only blade after this time in seconds (-1 = from start).
        range_end: Only blade before this time in seconds (-1 = to end).
        min_clip_duration: Skip cuts that would create clips shorter than this (seconds).
                           Prevents flash frames at fast tempos.
        offset_frames: Shift all cuts by N frames. Negative = cut before the beat
                       (anticipation feel), positive = cut after (laid-back feel).
                       Typical: -2 for music video anticipation.
        dry_run: If True, return the cut plan without actually blading.

    Returns summary of cuts applied (or planned if dry_run).
    """
    import os
    # Run structure analysis (includes beats, bars, structure, drops)
    data = _run_structure_analyzer(file_path, sensitivity, min_bpm, max_bpm)
    if "error" in data:
        return f"Error: {data['error']}"

    bpm = data.get("bpm", 120)
    beat_interval = data.get("beatInterval", 0.5)

    # Select timestamps based on cut_on mode
    if cut_on == "beat":
        times = data.get("beats", [])
        level_desc = "beat"
    elif cut_on in ("bar", "downbeat"):
        times = data.get("bars", [])
        level_desc = "bar"
    elif cut_on == "half_bar":
        # Every 2 beats
        beats = data.get("beats", [])
        times = [beats[i] for i in range(0, len(beats), 2)]
        level_desc = "half-bar (every 2 beats)"
    elif cut_on == "section":
        # Use structural section boundaries
        structure = data.get("structure", [])
        times = [s["start"] for s in structure]
        level_desc = "section boundary"
    elif cut_on == "drop":
        times = data.get("drops", [])
        level_desc = "drop"
    else:
        return f"Error: unknown cut_on value '{cut_on}'. Use: beat, bar, section, downbeat, drop, half_bar"

    if not times:
        return f"Error: no {level_desc} timestamps found in audio analysis"

    # Apply time range filter
    if range_start >= 0:
        times = [t for t in times if t >= range_start]
    if range_end >= 0:
        times = [t for t in times if t <= range_end]

    # Apply frame offset (convert frames to seconds using common frame rates)
    if offset_frames != 0:
        # Estimate frame rate from beat interval: use 24fps as default
        # (FCP projects are typically 23.976, 24, 25, 29.97, or 30 fps)
        frame_duration = 1.0 / 24.0  # ~0.0417s per frame
        offset_seconds = offset_frames * frame_duration
        times = [t + offset_seconds for t in times]
        # Remove any that went negative
        times = [t for t in times if t > 0]

    # Apply minimum clip duration filter
    if min_clip_duration > 0 and len(times) > 1:
        filtered = [times[0]]
        for t in times[1:]:
            if (t - filtered[-1]) >= min_clip_duration:
                filtered.append(t)
        times = filtered

    # Skip the first timestamp if it's at 0.0 (nothing to blade there)
    times = [t for t in times if t > 0.05]

    if not times:
        return "No cut points remain after filtering"

    # Build summary
    structure = data.get("structure", [])
    struct_summary = ""
    if structure:
        labels = [s["label"] for s in structure]
        struct_summary = f"\nSong structure: {' → '.join(labels)}"

    header = (
        f"Beat Sync Blade: {os.path.basename(file_path)}\n"
        f"BPM: {bpm}  Cut on: {level_desc}  Cuts: {len(times)}{struct_summary}\n"
    )

    if dry_run:
        lines = [header + "DRY RUN — no cuts applied\n"]
        lines.append("Planned cuts:")
        prev = 0.0
        for i, t in enumerate(times):
            clip_dur = t - prev
            lines.append(f"  {i+1:3d}. {t:7.2f}s  (clip: {clip_dur:.2f}s)")
            prev = t
        # Final clip to end
        duration = data.get("duration", 0)
        if duration > 0 and times:
            lines.append(f"  {len(times)+1:3d}. {duration:7.2f}s  (clip: {duration - times[-1]:.2f}s)  [end]")
        lines.append(f"\nShortest clip: {min(times[i] - (times[i-1] if i > 0 else 0) for i in range(len(times))):.2f}s")
        return "\n".join(lines)

    # Execute the blade
    r = bridge.call("timeline.bladeAtTimes", times=times)
    if _err(r):
        return f"Error: {r.get('error', r)}"

    applied = r.get("applied", 0)
    total = r.get("count", len(times))
    lines = [header + f"Applied {applied}/{total} cuts"]
    if r.get("stopReason"):
        lines.append(f"{r['stopReason']}. The remaining cuts were not made.")

    failures = [c for c in r.get("cuts", []) if not c.get("success")]
    if failures:
        lines.append(f"\nFailed cuts ({len(failures)}):")
        for c in failures[:10]:
            lines.append(f"  {c['time']:.2f}s: {c.get('error', '?')}")

    return "\n".join(lines)
