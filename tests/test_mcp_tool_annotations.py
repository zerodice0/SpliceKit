#!/usr/bin/env python3
import importlib.util
import json
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from mcp_endpoints.song_cut_annotations import SongCutAnnotationCases


class FakeFastMCP:
    def __init__(self, name, instructions=""):
        self.name = name
        self.instructions = instructions
        self.tools = []
        self.resources = []
        self.prompts = []

    def tool(self, annotations=None):
        def decorator(func):
            self.tools.append(
                {
                    "name": func.__name__,
                    "annotations": dict(annotations or {}),
                    "func": func,
                }
            )
            return func

        return decorator

    def resource(self, uri, **kwargs):
        def decorator(func):
            self.resources.append({"uri": uri, "func": func, **kwargs})
            return func
        return decorator

    def prompt(self, **kwargs):
        def decorator(func):
            self.prompts.append({"func": func, **kwargs})
            return func
        return decorator


def load_mcp_package():
    repo_root = Path(__file__).resolve().parents[1]
    module_path = repo_root / "mcp" / "server.py"

    fake_mcp = types.ModuleType("mcp")
    fake_mcp_server = types.ModuleType("mcp.server")
    fake_fastmcp = types.ModuleType("mcp.server.fastmcp")
    fake_fastmcp.FastMCP = FakeFastMCP

    injected_modules = {
        "mcp": fake_mcp,
        "mcp.server": fake_mcp_server,
        "mcp.server.fastmcp": fake_fastmcp,
    }

    def is_splicekit_module(name):
        return name == "splicekit_mcp" or name.startswith("splicekit_mcp.")

    with (
        patch.dict(sys.modules, injected_modules),
        patch.object(sys, "path", [str(module_path.parent), *sys.path]),
        patch("socket.create_connection", side_effect=ConnectionRefusedError),
    ):
        for name in tuple(sys.modules):
            if is_splicekit_module(name):
                del sys.modules[name]

        spec = importlib.util.spec_from_file_location("splicekit_mcp_server_under_test", module_path)
        module = importlib.util.module_from_spec(spec)
        assert spec.loader is not None
        spec.loader.exec_module(module)
        return sys.modules["splicekit_mcp"]


class MCPToolAnnotationTests(SongCutAnnotationCases, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.modules = load_mcp_package()
        cls.tools = {tool["name"]: tool for tool in cls.modules.core.server.tools}

    def test_every_registered_tool_has_required_annotations(self):
        required = {"readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint", "title"}
        self.assertGreater(len(self.tools), 0)
        for name, tool in self.tools.items():
            self.assertTrue(required.issubset(tool["annotations"]), name)

    def test_split_tools_are_registered(self):
        expected = {
            "background_render_status",
            "background_render_control",
            "mark_scene_changes",
            "blade_scene_changes",
            "history_action",
            "list_handles",
            "inspect_handle",
            "release_handle",
            "release_all_handles",
            "timeline_navigation_action",
            "timeline_edit_action",
            "timeline_destructive_action",
            "mixer_set_solo",
            "mixer_set_mute",
            "mixer_apply_bus_effect",
            "mixer_open_bus_effect",
            "mixer_set_bus_effect_enabled",
            "mixer_remove_bus_effect",
            "open_livecam",
            "close_livecam",
            "get_livecam_status",
        }
        self.assertTrue(expected.issubset(self.tools.keys()))

    def test_key_annotation_profiles_match_expected_behavior(self):
        checks = {
            "detect_scene_changes": {"readOnlyHint": True, "destructiveHint": False},
            "background_render_status": {"readOnlyHint": True, "destructiveHint": False},
            "background_render_control": {"readOnlyHint": False, "destructiveHint": False},
            "bridge_batch": {"readOnlyHint": False, "destructiveHint": True, "idempotentHint": False},
            "mark_scene_changes": {"readOnlyHint": False, "destructiveHint": False},
            "blade_scene_changes": {"readOnlyHint": False, "destructiveHint": True},
            "timeline_action": {"readOnlyHint": False, "destructiveHint": True},
            "timeline_navigation_action": {"readOnlyHint": False, "destructiveHint": False},
            "timeline_destructive_action": {"readOnlyHint": False, "destructiveHint": True},
            "history_action": {"readOnlyHint": False, "destructiveHint": True},
            "call_method": {"readOnlyHint": False, "destructiveHint": True},
            "manage_handles": {"readOnlyHint": False, "destructiveHint": False},
            "list_handles": {"readOnlyHint": True, "destructiveHint": False},
            "open_livecam": {"readOnlyHint": False, "destructiveHint": False},
            "close_livecam": {"readOnlyHint": False, "destructiveHint": False},
            "get_livecam_status": {"readOnlyHint": True, "destructiveHint": False},
        }
        for name, expected in checks.items():
            annotations = self.tools[name]["annotations"]
            for key, value in expected.items():
                self.assertEqual(annotations[key], value, f"{name} {key}")
            self.assertFalse(annotations["openWorldHint"], name)

    def test_scene_split_wrappers_forward_expected_bridge_calls(self):
        calls = []

        def fake_call(method, **params):
            calls.append((method, params))
            return {"method": method, "params": params}

        self.modules.core.bridge.call = fake_call

        self.modules.timeline.mark_scene_changes(threshold=0.2, sample_interval=0.25)
        self.modules.timeline.blade_scene_changes(threshold=0.5, sample_interval=0.1)

        self.assertEqual(
            calls,
            [
                ("scene.detect", {"threshold": 0.2, "action": "markers", "sampleInterval": 0.25}),
                ("scene.detect", {"threshold": 0.5, "action": "blade", "sampleInterval": 0.1}),
            ],
        )

    def test_background_render_wrappers_forward_expected_bridge_calls(self):
        calls = []

        def fake_call(method, **params):
            calls.append((method, params))
            return {"method": method, "params": params}

        self.modules.core.bridge.call = fake_call

        self.modules.core.background_render_status()
        self.modules.core.background_render_control("hold_off", 2.5)

        self.assertEqual(
            calls,
            [
                ("backgroundRender.status", {}),
                ("backgroundRender.control", {"action": "hold_off", "seconds": 2.5}),
            ],
        )

    def test_mixer_solo_mute_wrappers_forward_expected_bridge_calls(self):
        calls = []

        def fake_call(method, **params):
            calls.append((method, params))
            if method == "mixer.setSolo":
                return {"ok": True, "role": "Dialogue", "soloed": True, "soloObjectCount": 2}
            if method == "mixer.setMute":
                return {"ok": True, "role": "Music", "muted": False, "roleUIDCount": 1}
            if method == "mixer.openBusEffect":
                return {"ok": True, "role": "Music", "effect": {"name": "Channel EQ"}, "effectIndex": 0}
            if method == "mixer.setBusEffectEnabled":
                return {"ok": True, "role": "Music", "enabled": False, "effectIndex": 0}
            if method == "mixer.removeBusEffect":
                return {"ok": True, "role": "Music", "effectIndex": 0, "busObjectCount": 1}
            return {"ok": True, "role": "Music", "effect": {"name": "Channel EQ"}, "busObjectCount": 1}

        self.modules.core.bridge.call = fake_call

        solo_result = self.modules.mixer.mixer_set_solo(index=0, mode="exclusive")
        mute_result = self.modules.mixer.mixer_set_mute(role="Music", mode="unmute")
        bus_result = self.modules.mixer.mixer_apply_bus_effect(name="Channel EQ", role="Music", dry_run=True)
        open_result = self.modules.mixer.mixer_open_bus_effect(effect_index=0, role="Music")
        disable_result = self.modules.mixer.mixer_set_bus_effect_enabled(effect_index=0, enabled=False, role="Music")
        remove_result = self.modules.mixer.mixer_remove_bus_effect(effect_index=0, role="Music")

        self.assertIn("Dialogue: soloed", solo_result)
        self.assertIn("Music: unmuted", mute_result)
        self.assertIn("Channel EQ -> Music", bus_result)
        self.assertIn("Opened Channel EQ editor", open_result)
        self.assertIn("Music: disabled", disable_result)
        self.assertIn("Removed mixer bus effect 0 from Music", remove_result)
        self.assertEqual(
            calls,
            [
                ("mixer.setSolo", {"mode": "exclusive", "index": 0}),
                ("mixer.setMute", {"mode": "unmute", "role": "Music"}),
                ("mixer.applyBusEffect", {
                    "dryRun": True,
                    "allowObjectFallback": False,
                    "name": "Channel EQ",
                    "role": "Music",
                }),
                ("mixer.openBusEffect", {
                    "effectIndex": 0,
                    "allowObjectFallback": False,
                    "role": "Music",
                }),
                ("mixer.setBusEffectEnabled", {
                    "effectIndex": 0,
                    "enabled": False,
                    "allowObjectFallback": False,
                    "role": "Music",
                }),
                ("mixer.removeBusEffect", {
                    "effectIndex": 0,
                    "allowObjectFallback": False,
                    "role": "Music",
                }),
            ],
        )

    def test_handle_split_wrappers_forward_expected_bridge_calls(self):
        calls = []

        def fake_call(method, **params):
            calls.append((method, params))
            return {"method": method, "params": params}

        self.modules.core.bridge.call = fake_call

        self.modules.timeline_objects.list_handles()
        self.modules.timeline_objects.inspect_handle("obj_7")
        self.modules.timeline_objects.release_handle("obj_7")
        self.modules.timeline_objects.release_all_handles()

        self.assertEqual(
            calls,
            [
                ("object.list", {}),
                ("object.get", {"handle": "obj_7"}),
                ("object.release", {"handle": "obj_7"}),
                ("object.release", {"all": True}),
            ],
        )

    def test_timeline_split_wrappers_forward_expected_bridge_calls(self):
        calls = []

        def fake_call(method, **params):
            calls.append((method, params))
            return {"ok": True}

        self.modules.core.bridge.call = fake_call

        self.modules.timeline.timeline_navigation_action("nextEdit")
        self.modules.timeline.timeline_edit_action("addMarker")
        self.modules.timeline.timeline_destructive_action("blade")
        self.modules.timeline.history_action("undo")

        self.assertEqual(
            calls,
            [
                ("timeline.action", {"action": "nextEdit"}),
                ("timeline.action", {"action": "addMarker"}),
                ("timeline.action", {"action": "blade"}),
                ("timeline.action", {"action": "undo"}),
            ],
        )

    def test_read_only_scene_tool_rejects_mutating_legacy_actions(self):
        result = self.modules.timeline.detect_scene_changes(action="markers")
        self.assertIn("read-only", result)

    def test_timeline_split_wrappers_accept_documented_actions(self):
        self.modules.core.bridge.call = lambda method, **params: {"ok": True, "action": params["action"]}

        self.assertIn("ok", self.modules.timeline.timeline_navigation_action("enableBeatDetection"))
        self.assertIn("ok", self.modules.timeline.timeline_navigation_action("nextKeyframe"))
        self.assertIn("ok", self.modules.timeline.timeline_edit_action("addKeyframe"))
        self.assertIn("ok", self.modules.timeline.timeline_destructive_action("removeAllKeyframesFromClip"))
        self.assertIn("ok", self.modules.timeline.timeline_edit_action("transcodeMedia"))

    def test_history_actions_are_rejected_by_non_destructive_split(self):
        result = self.modules.timeline.timeline_edit_action("undo")
        self.assertIn("history_action()", result)

    def test_background_render_control_rejects_invalid_inputs(self):
        self.assertIn("action must be", self.modules.core.background_render_control("pause", 1.0))
        self.assertIn("seconds must be > 0", self.modules.core.background_render_control("hold_off", 0))

    def test_livecam_wrappers_forward_expected_bridge_calls(self):
        calls = []

        def fake_call(method, **params):
            calls.append((method, params))
            return {"method": method, "params": params}

        self.modules.core.bridge.call = fake_call

        self.modules.editor.open_livecam()
        self.modules.editor.close_livecam()
        self.modules.editor.get_livecam_status()

        self.assertEqual(
            calls,
            [
                ("liveCam.show", {}),
                ("liveCam.hide", {}),
                ("liveCam.status", {}),
            ],
        )


if __name__ == "__main__":
    unittest.main()
