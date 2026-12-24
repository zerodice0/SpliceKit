"""MCP tool contract cases for beat-synced editing."""


class SongCutAnnotationCases:
    def test_trim_clips_to_beats_forwards_expected_bridge_call(self):
        calls = []

        def fake_call(method, params_dict=None, **params):
            if params_dict is not None:
                params = {**params_dict, **params}
            calls.append((method, params))
            return {
                "status": "ok",
                "dryRun": True,
                "grid": "half_beat",
                "randomize": True,
                "randomSeed": 99,
                "gridPointCount": 3,
                "gridPreview": [1.0, 1.5, 2.0],
                "planned": 1,
                "applied": 0,
                "source": {"name": "Song", "tempo": 120.0},
                "plan": [
                    {
                        "name": "Clip A",
                        "start": 5.0,
                        "targetEnd": 6.5,
                        "trimAmount": 1.0,
                        "newDuration": 1.5,
                        "status": "planned",
                    }
                ],
            }

        self.modules.core.bridge.call = fake_call

        result = self.modules.timeline_cuts.trim_clips_to_beats(
            grid="half_beat",
            randomize=True,
            random_min_step=2,
            random_max_step=5,
            random_seed=99,
            min_trim_seconds=0.2,
            min_result_duration=0.5,
            source_handle="obj_10",
            target_handles='["obj_11","obj_12"]',
            dry_run=True,
        )

        self.assertIn("Previewing 0/1 planned trims", result)
        self.assertEqual(
            calls,
            [
                (
                    "timeline.trimClipsToBeats",
                    {
                        "grid": "half_beat",
                        "randomize": True,
                        "randomMinStep": 2,
                        "randomMaxStep": 5,
                        "randomSeed": 99,
                        "dryRun": True,
                        "minTrimSeconds": 0.2,
                        "minResultDuration": 0.5,
                        "sourceHandle": "obj_10",
                        "targetHandles": ["obj_11", "obj_12"],
                        "targetMode": "auto",
                    },
                )
            ],
        )

    def test_trim_clips_to_beats_rejects_invalid_target_handle_json(self):
        result = self.modules.timeline_cuts.trim_clips_to_beats(target_handles="{bad json")
        self.assertIn("Invalid target_handles JSON", result)

    def test_sync_clips_to_song_beats_uses_overlay_shortcut(self):
        calls = []

        def fake_call(method, params_dict=None, **params):
            if params_dict is not None:
                params = {**params_dict, **params}
            calls.append((method, params))
            return {
                "status": "ok",
                "dryRun": True,
                "grid": "random_half_beat",
                "targetMode": "overlay",
                "randomize": True,
                "randomSeed": 77,
                "gridPointCount": 4,
                "gridPreview": [0.5, 1.0, 1.5],
                "planned": 2,
                "applied": 0,
                "source": {"name": "Song", "tempo": 128.0},
                "plan": [],
            }

        self.modules.core.bridge.call = fake_call

        result = self.modules.timeline_cuts.sync_clips_to_song_beats(
            mode="random_half_beat",
            overlay_only=True,
            random_min_step=2,
            random_max_step=3,
            random_seed=77,
            dry_run=True,
        )

        self.assertIn("targets=overlay", result)
        self.assertEqual(
            calls,
            [
                (
                    "timeline.trimClipsToBeats",
                    {
                        "grid": "random_half_beat",
                        "targetMode": "overlay",
                        "randomize": True,
                        "randomMinStep": 2,
                        "randomMaxStep": 3,
                        "randomSeed": 77,
                        "dryRun": True,
                    },
                )
            ],
        )

    def test_assemble_random_clips_to_song_beats_forwards_expected_bridge_call(self):
        calls = []

        def fake_call(method, params_dict=None, **params):
            if params_dict is not None:
                params = {**params_dict, **params}
            calls.append((method, params))
            return {
                "status": "ok",
                "dryRun": True,
                "grid": "bar",
                "projectName": "Beat Cut",
                "randomSeed": 12,
                "segmentCount": 3,
                "assignedClipCount": 2,
                "gapCount": 1,
                "clipPoolCount": 9,
                "source": {"name": "Song", "tempo": 122.0},
                "plan": [
                    {"clipName": "Clip A", "timelineStartSeconds": 0.0, "durationSeconds": 1.0, "clipEvent": "Beat Tests", "status": "planned"},
                    {"segmentIndex": 1, "timelineStartSeconds": 1.0, "durationSeconds": 1.0, "status": "gap"},
                ],
            }

        self.modules.core.bridge.call = fake_call

        result = self.modules.timeline_cuts.assemble_random_clips_to_song_beats(
            grid="bar",
            project_name="Beat Cut",
            event_name="Beat Tests",
            clip_handles='["obj_20","obj_21"]',
            source_handle="obj_10",
            segment_min_step=1,
            segment_max_step=3,
            max_segments=12,
            random_seed=12,
            allow_clip_reuse=False,
            include_audio=True,
            dry_run=True,
        )

        self.assertIn("Previewing 2/3 beat segments", result)
        self.assertEqual(
            calls,
            [
                (
                    "timeline.assembleRandomClipsToBeats",
                    {
                        "grid": "bar",
                        "projectName": "Beat Cut",
                        "segmentMinStep": 1,
                        "segmentMaxStep": 3,
                        "randomSeed": 12,
                        "allowClipReuse": False,
                        "includeAudio": True,
                        "buildMode": "native",
                        "targetCurrentTimeline": False,
                        "dryRun": True,
                        "eventName": "Beat Tests",
                        "clipHandles": ["obj_20", "obj_21"],
                        "sourceHandle": "obj_10",
                        "maxSegments": 12,
                    },
                )
            ],
        )

    def test_assemble_random_clips_to_song_beats_rejects_invalid_clip_handle_json(self):
        result = self.modules.timeline_cuts.assemble_random_clips_to_song_beats(clip_handles="{bad json")
        self.assertIn("Invalid clip_handles JSON", result)

    def test_build_song_cut_maps_aggressive_preset(self):
        calls = []

        def fake_call(method, params_dict=None, **params):
            if params_dict is not None:
                params = {**params_dict, **params}
            calls.append((method, params))
            return {
                "status": "ok",
                "dryRun": True,
                "grid": "quarter_beat",
                "projectName": "Song Cut Demo",
                "randomSeed": 9,
                "segmentCount": 4,
                "assignedClipCount": 4,
                "gapCount": 0,
                "clipPoolCount": 12,
                "source": {"name": "Song", "tempo": 122.0},
                "plan": [],
            }

        self.modules.core.bridge.call = fake_call

        result = self.modules.timeline_cuts.build_song_cut(
            pace="aggressive",
            project_name="Song Cut Demo",
            event_name="Beat Tests",
            source_handle="obj_99",
            max_segments=20,
            random_seed=9,
            dry_run=True,
        )

        self.assertIn("Preset: aggressive", result)
        self.assertIn("Song attached underneath generated primary storyline", result)
        self.assertEqual(
            calls,
            [
                (
                    "timeline.assembleRandomClipsToBeats",
                    {
                        "grid": "quarter_beat",
                        "projectName": "Song Cut Demo",
                        "segmentMinStep": 1,
                        "segmentMaxStep": 4,
                        "randomSeed": 9,
                        "allowClipReuse": True,
                        "includeAudio": True,
                        "buildMode": "native",
                        "targetCurrentTimeline": False,
                        "dryRun": True,
                        "eventName": "Beat Tests",
                        "sourceHandle": "obj_99",
                        "maxSegments": 20,
                    },
                )
            ],
        )

    def test_build_song_cut_maps_natural_preset_with_weighted_steps(self):
        calls = []

        def fake_call(method, params_dict=None, **params):
            if params_dict is not None:
                params = {**params_dict, **params}
            calls.append((method, params))
            return {
                "status": "ok",
                "dryRun": True,
                "buildMethod": "fcpxml",
                "grid": "half_beat",
                "projectName": "Song Cut Natural",
                "randomSeed": 42,
                "segmentCount": 8,
                "assignedClipCount": 8,
                "gapCount": 0,
                "clipPoolCount": 6,
                "source": {"name": "Song", "tempo": 122.0},
                "plan": [],
            }

        self.modules.core.bridge.call = fake_call

        result = self.modules.timeline_cuts.build_song_cut(
            project_name="Song Cut Natural",
            build_mode="fcpxml",
            random_seed=42,
            dry_run=True,
        )

        self.assertIn("Preset: natural", result)
        self.assertIn("Build mode: fcpxml", result)
        self.assertEqual(
            calls,
            [
                (
                    "timeline.assembleRandomClipsToBeats",
                    {
                        "grid": "half_beat",
                        "projectName": "Song Cut Natural",
                        "segmentMinStep": 1,
                        "segmentMaxStep": 4,
                        "stepWeights": {"1": 1, "2": 8, "4": 3},
                        "randomSeed": 42,
                        "allowClipReuse": True,
                        "includeAudio": True,
                        "buildMode": "fcpxml",
                        "targetCurrentTimeline": False,
                        "dryRun": True,
                    },
                )
            ],
        )

    def test_build_song_cut_forwards_sequence_backed_source_and_current_timeline(self):
        calls = []

        def fake_call(method, params_dict=None, **params):
            if params_dict is not None:
                params = {**params_dict, **params}
            calls.append((method, params))
            return {
                "status": "ok",
                "dryRun": True,
                "buildMethod": "native",
                "grid": "half_beat",
                "projectName": "Test",
                "randomSeed": 7,
                "segmentCount": 10,
                "assignedClipCount": 10,
                "gapCount": 0,
                "clipPoolCount": 1,
                "source": {"name": "Here We Go", "tempo": 122.0},
                "plan": [],
            }

        self.modules.core.bridge.call = fake_call

        result = self.modules.timeline_cuts.build_song_cut(
            project_name="Ignored",
            source_project_name="Here We Go feat We Lepers - Instrumental by ivywild Song License",
            clip_source_project_name="THE LIONESS - A Kenyan Woman's Unexpected Journey to Photography",
            target_current_timeline=True,
            random_seed=7,
            dry_run=True,
        )

        self.assertIn("Preset: natural", result)
        self.assertEqual(
            calls,
            [
                (
                    "timeline.assembleRandomClipsToBeats",
                    {
                        "grid": "half_beat",
                        "projectName": "Ignored",
                        "segmentMinStep": 1,
                        "segmentMaxStep": 4,
                        "stepWeights": {"1": 1, "2": 8, "4": 3},
                        "randomSeed": 7,
                        "allowClipReuse": True,
                        "includeAudio": True,
                        "buildMode": "native",
                        "targetCurrentTimeline": True,
                        "dryRun": True,
                        "sourceProjectName": "Here We Go feat We Lepers - Instrumental by ivywild Song License",
                        "clipSourceProjectName": "THE LIONESS - A Kenyan Woman's Unexpected Journey to Photography",
                    },
                )
            ],
        )

    def test_build_song_cut_rejects_invalid_pace(self):
        result = self.modules.timeline_cuts.build_song_cut(pace="slow")
        self.assertIn('pace must be one of', result)
