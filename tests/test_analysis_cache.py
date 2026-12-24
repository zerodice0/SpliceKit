import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from test_mcp_tool_annotations import load_mcp_package


ANALYZER_STUB = """
import json
import sys
from pathlib import Path

tool, supplied_path, *settings = sys.argv
name = Path(tool).name
with (Path.home() / 'runs').open('a', encoding='utf-8') as log:
    log.write(name + '\\n')
media = Path(supplied_path)
content = media.read_text(encoding='utf-8')
if content == 'nonzero':
    print('{}')
    sys.exit('analysis failed')
if content == 'invalid JSON':
    print('{"bpm": NaN}')
    sys.exit(0)
if content == 'reported error':
    print('{"error": "analysis failed"}')
    sys.exit(0)
if content == 'changes during analysis':
    media.write_text('new contents', encoding='utf-8')
print('  ' + json.dumps({'tool': name, 'filePath': supplied_path,
                         'settings': settings, 'beats': [1], 'media': content},
                        indent=2, ensure_ascii=False) + '  ')
"""


class AnalysisCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_mcp_package().music

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, {"HOME": str(self.home)}))
        self.enterContext(
            patch.object(self.module, "__file__", str(self.home / "mcp/splicekit_mcp/music.py"))
        )
        tools = self.home / "Applications/SpliceKit/tools"
        tools.mkdir(parents=True)
        self.beat_tool = tools / "beat-detector"
        for tool in (self.beat_tool, tools / "structure-analyzer"):
            tool.write_text(f"#!{sys.executable}\n{ANALYZER_STUB}", encoding="utf-8")
            tool.chmod(0o755)
        self.cache = self.home / "Library/Caches/SpliceKit/analysis-mcp"
        self.media = self.home / "sample.wav"
        self.media.write_text("원본", encoding="utf-8")

    def runs(self):
        return (self.home / "runs").read_text(encoding="utf-8").splitlines()

    def test_beat_hit_preserves_text_and_normalizes_numeric_parameters(self):
        fresh = self.module.detect_beats(str(self.media), min_bpm=60)
        hit = self.module.detect_beats(str(self.media), min_bpm=60.0)
        self.assertEqual(hit.encode(), fresh.encode())
        self.assertIn('\n  "media": "원본"\n', hit)
        self.assertEqual(self.runs(), ["beat-detector"])

    def test_structure_hit_returns_independent_data_and_does_not_reuse_beat_result(self):
        path = str(self.media)
        self.module.detect_beats(path)
        first = self.module._run_structure_analyzer(path)
        first["beats"].append(9)
        hit = self.module._run_structure_analyzer(path)
        self.assertEqual(hit["tool"], "structure-analyzer")
        self.assertEqual(hit["beats"], [1])
        self.assertEqual(self.runs(), ["beat-detector", "structure-analyzer"])

    def test_media_parameters_and_tool_metadata_invalidate_the_result(self):
        path = str(self.media)
        self.module.detect_beats(path)
        self.media.write_text("changed contents", encoding="utf-8")
        self.assertEqual(json.loads(self.module.detect_beats(path))["media"], "changed contents")
        self.assertEqual(json.loads(self.module.detect_beats(path, min_bpm=65))["settings"][1], "65.0")
        info = self.beat_tool.stat()
        os.utime(self.beat_tool, ns=(info.st_atime_ns, info.st_mtime_ns + 1_000_000_000))
        self.module.detect_beats(path, min_bpm=65)
        self.assertEqual(self.runs(), ["beat-detector"] * 4)

    def test_each_path_spelling_preserves_its_original_file_path(self):
        absolute = str(self.media)
        relative = os.path.relpath(self.media)
        self.module.detect_beats(absolute)
        fresh = self.module.detect_beats(relative)
        self.assertEqual(json.loads(fresh)["filePath"], relative)
        self.assertEqual(self.module.detect_beats(relative), fresh)
        self.assertEqual(self.runs(), ["beat-detector"] * 2)

    def test_nonzero_exit_invalid_json_and_reported_errors_are_not_cached(self):
        path = str(self.media)
        for content in ("nonzero", "invalid JSON", "reported error"):
            with self.subTest(content=content):
                self.media.write_text(content, encoding="utf-8")
                self.assertIn("error", self.module._run_structure_analyzer(path))
                self.assertIn("error", self.module._run_structure_analyzer(path))
        self.assertEqual(self.runs(), ["structure-analyzer"] * 6)

    def test_timeout_is_not_cached(self):
        path = str(self.media)
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired(self.beat_tool, 60)):
            self.assertIn("timed out", self.module.detect_beats(path))
        fresh = self.module.detect_beats(path)
        self.assertEqual(json.loads(fresh)["tool"], "beat-detector")
        self.assertEqual(self.module.detect_beats(path), fresh)
        self.assertEqual(self.runs(), ["beat-detector"])

    def test_corrupt_cache_entry_is_overwritten(self):
        path = str(self.media)
        fresh = self.module.detect_beats(path)
        entry, = self.cache.glob("*.json")
        entry.write_bytes(b"\xfftruncated")
        self.assertEqual(self.module.detect_beats(path), fresh)
        self.assertEqual(self.module.detect_beats(path), fresh)
        self.assertEqual(self.runs(), ["beat-detector"] * 2)

    def test_cache_unavailable_does_not_fail_the_tool(self):
        self.cache.parent.mkdir(parents=True)
        self.cache.write_text("not a directory", encoding="utf-8")
        output = self.module.detect_beats(str(self.media))
        self.assertEqual(json.loads(output)["tool"], "beat-detector")

    def test_result_is_not_stored_if_media_changes_during_analysis(self):
        self.media.write_text("changes during analysis", encoding="utf-8")
        output = self.module.detect_beats(str(self.media))
        self.assertEqual(json.loads(output)["media"], "changes during analysis")
        self.assertEqual(list(self.cache.glob("*.json")), [])
        self.assertEqual(json.loads(self.module.detect_beats(str(self.media)))["media"], "new contents")

    def test_size_limit_evicts_least_recently_used_entry(self):
        path = str(self.media)
        self.module.detect_beats(path, min_bpm=61)
        older, = self.cache.glob("*.json")
        os.utime(older, (1, 1))
        self.module.detect_beats(path, min_bpm=62)
        newer, = set(self.cache.glob("*.json")) - {older}
        os.utime(newer, (2, 2))
        with patch.object(self.module, "_ANALYSIS_CACHE_MAX_BYTES", 2 * older.stat().st_size):
            self.module.detect_beats(path, min_bpm=61)
            self.module.detect_beats(path, min_bpm=63)
            self.module.detect_beats(path, min_bpm=61)
            self.module.detect_beats(path, min_bpm=62)
        self.assertEqual(self.runs(), ["beat-detector"] * 4)


if __name__ == "__main__":
    unittest.main()
