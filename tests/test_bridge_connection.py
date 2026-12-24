import json
import socket
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from threading import Event
from unittest.mock import call, patch

from test_mcp_tool_annotations import load_mcp_package


def frame(**payload):
    return (json.dumps({"jsonrpc": "2.0", **payload}) + "\n").encode()


class BridgeConnectionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.modules = load_mcp_package()

    @contextmanager
    def fake_server(self, *conversations):
        with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as worker:
            listener.settimeout(2)
            listener.bind(("127.0.0.1", 0))
            listener.listen()

            def serve():
                for conversation in conversations:
                    client, _ = listener.accept()
                    with client, client.makefile("rb") as reader:
                        client.settimeout(2)
                        conversation(client, reader)

            connection = self.modules.core.BridgeConnection(*listener.getsockname())
            server = worker.submit(serve)
            try:
                yield connection
            finally:
                connection.close()
                server.result(timeout=3)

    def test_large_fragmented_response(self):
        payload = "x" * (5 * 1024 * 1024) + "끝"

        def respond(sock, reader):
            request = json.loads(reader.readline())
            data = frame(id=request["id"], result={"xml": payload})
            for offset in range(0, len(data), 4093):
                sock.sendall(data[offset:offset + 4093])

        with self.fake_server(respond) as bridge:
            response = bridge.call("fcpxml.export")
            self.assertTrue(bridge.sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY))
        self.assertEqual(response, {"xml": payload})

    def test_notifications_and_stale_responses_do_not_complete_calls(self):
        event = frame(method="event", params={"type": "changed"})

        def respond(sock, reader):
            first = json.loads(reader.readline())
            sock.sendall(event + frame(id=0, result={"stale": True})
                         + frame(id=first["id"], result={"first": True}) + event)
            second = json.loads(reader.readline())
            sock.sendall(frame(id=second["id"], result={"second": True}))

        with self.fake_server(respond) as bridge:
            self.assertEqual(bridge.call("one"), {"first": True})
            self.assertEqual(bridge.call("two"), {"second": True})

    def test_parse_error_without_request_id_returns_while_peer_is_open(self):
        error = {"code": -32700, "message": "Parse error"}
        for no_id in ({}, {"id": None}):
            with self.subTest(no_id=no_id):
                def respond(sock, reader):
                    reader.readline()
                    sock.sendall(frame(error=error, **no_id))
                    # Keep this connection open and usable after the error.
                    next_call = json.loads(reader.readline())
                    sock.sendall(frame(id=next_call["id"], result={"alive": True}))

                with self.fake_server(respond) as bridge:
                    self.assertEqual(bridge.call("bad"), {"error": error})
                    self.assertEqual(bridge.call("next"), {"alive": True})

    def test_disconnect_reconnects_only_on_next_call(self):
        seen = []

        def disconnect(sock, reader):
            seen.append(json.loads(reader.readline())["method"])
            sock.sendall(b'{"jsonrpc":"2.0",')  # Drop out midway through the response.

        def respond(sock, reader):
            request = json.loads(reader.readline())
            seen.append(request["method"])
            sock.sendall(frame(id=request["id"], result={"reconnected": True}))

        with self.fake_server(disconnect, respond) as bridge:
            self.assertIn("error", bridge.call("timeline.action", action="blade"))
            self.assertEqual(bridge.call("bridge.alive"), {"reconnected": True})
        self.assertEqual(seen, ["timeline.action", "bridge.alive"])

    def test_late_reply_cannot_leak_into_the_reconnected_call(self):
        release_late_reply = Event()
        requests = []

        def respond_late(sock, reader):
            request = json.loads(reader.readline())
            requests.append(request)
            self.assertTrue(release_late_reply.wait(timeout=2))
            try:
                sock.sendall(frame(id=request["id"], result={"late": True}))
            except (BrokenPipeError, ConnectionResetError):
                pass

        def respond(sock, reader):
            request = json.loads(reader.readline())
            requests.append(request)
            sock.sendall(frame(id=request["id"], result={"fresh": True}))

        with self.fake_server(respond_late, respond) as bridge:
            try:
                failed = bridge.call_with_timeout(0.1, "timeline.action", action="blade", timeout=15)
                self.assertIn("timed out", failed.get("error", ""))
                self.assertTrue(failed["deliveryUnknown"])
                self.assertIsNone(bridge.sock)
            finally:
                release_late_reply.set()
            self.assertEqual(bridge.call("bridge.alive"), {"fresh": True})
        self.assertEqual([request["method"] for request in requests], ["timeline.action", "bridge.alive"])
        self.assertEqual(requests[0]["params"], {"action": "blade", "timeout": 15})

    def test_simultaneous_calls_get_their_own_response(self):
        def respond(sock, reader):
            for _ in range(2):
                request = json.loads(reader.readline())
                sock.sendall(frame(id=request["id"], result={"method": request["method"]}))

        with self.fake_server(respond) as bridge, ThreadPoolExecutor(max_workers=2) as worker:
            self.assertEqual(list(worker.map(bridge.call, ("one", "two"))),
                             [{"method": "one"}, {"method": "two"}])

    def test_timeline_action_batch_sends_one_rpc_to_old_and_new_servers(self):
        actions = [{"type": "playback", "action": "nextFrame", "repeat": 2}, {"action": "blade"}]
        labels = ["playback.nextFrame x2", "timeline.blade"]
        for report_failure in (False, True):
            with self.subTest(report_failure=report_failure):
                response = {"status": "ok", "executed": 2, "results": labels}
                if report_failure:
                    response.update(executed=1, failed=1, errors=[{
                        "index": 1, "type": "timeline", "action": "blade", "error": "no project",
                    }])
                with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=response) as rpc:
                    text = self.modules.timeline_edits.batch_timeline_actions(json.dumps(actions))
                rpc.assert_called_once_with(34, "timeline.batchActions", actions=actions)
                if report_failure:
                    self.assertEqual(text, "Executed 2 actions (1 failed):\n"
                                           "[0] playback.nextFrame x2 -> OK\n[1] timeline.blade -> FAILED: no project")
                else:
                    self.assertEqual(text, "Executed 2 actions:\n"
                                           "[0] playback.nextFrame x2 -> OK\n[1] timeline.blade -> OK")

    def test_zero_repeat_is_not_forwarded_as_a_mutating_action(self):
        actions = [{"action": "blade", "repeat": 0}, {"type": "wait", "seconds": 0}, {"action": "addMarker"}]
        response = {"status": "ok", "executed": 0, "results": ["timeline.addMarker"], "failed": 1,
                    "errors": [{"index": 0, "type": "timeline", "action": "addMarker", "error": "no project"}]}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=response) as rpc:
            text = self.modules.timeline_edits.batch_timeline_actions(json.dumps(actions))
        rpc.assert_called_once_with(32, "timeline.batchActions", actions=[actions[-1]])
        self.assertEqual(text, "Executed 3 actions (1 failed):\n"
                               "[0] timeline.blade -> OK\n[1] wait 0s -> OK\n"
                               "[2] timeline.addMarker -> FAILED: no project")

    def test_timeline_timeout_keeps_confirmed_results_and_sends_no_more_chunks(self):
        action = {"action": "addMarker"}
        requests = []

        def respond(sock, reader):
            first = json.loads(reader.readline())
            requests.append(first)
            count = len(first["params"]["actions"])
            sock.sendall(frame(id=first["id"], result={
                "status": "ok", "executed": count, "failed": 0, "results": ["timeline.addMarker"] * count,
            }))
            requests.append(json.loads(reader.readline()))
            self.assertEqual(reader.readline(), b"")

        with (
            self.fake_server(respond) as bridge,
            patch.object(self.modules.core.bridge, "call_with_timeout", bridge.call_with_timeout),
            patch.object(self.modules.timeline_edits, "_batch_timeout", return_value=0.1),
        ):
            text = self.modules.timeline_edits.batch_timeline_actions(json.dumps([action] * 101))
        self.assertEqual([(request["method"], len(request["params"]["actions"])) for request in requests],
                         [("timeline.batchActions", 50), ("timeline.batchActions", 50)])
        self.assertIn("Executed 50 actions:", text)
        self.assertIn("[49] timeline.addMarker -> OK", text)
        self.assertNotIn("[50]", text)
        self.assertIn("timed out", text)
        self.assertIn("Check the timeline before retrying.", text)

    def test_direct_batch_keeps_cross_item_references_in_one_request(self):
        calls = [
            {"method": "query", "as": "start"},
            *[{"method": "playback.seekToTime", "params": {"seconds": "$start.seconds"}}] * 49,
            {"method": "timeline.batchActions", "params": {"actions": [{"type": "wait", "seconds": 20}]}},
            {"method": "playback.seekToTime", "params": {"seconds": "$start.seconds"}},
        ]
        response = {"results": [{"result": {}}] * len(calls), "completed": len(calls), "failed": 0}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=response) as rpc:
            self.assertEqual(json.loads(self.modules.timeline_edits.bridge_batch(calls)), response)
        rpc.assert_called_once_with(156, "rpc.batch", calls=calls, stopOnError=True)

    def test_bridge_batch_passes_through_references_and_errors(self):
        calls = [
            {"method": "query", "as": "result"},
            {"method": "edit", "params": {"time": "$result.time", "text": "$$결과"}},
        ]
        response = {"results": [{"result": {"time": 1}}, {"error": {"code": -32000, "message": "편집 실패"}}],
                    "completed": 2, "failed": 1}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=response) as rpc:
            text = self.modules.timeline_edits.bridge_batch(calls, stop_on_error=False)
        rpc.assert_called_once_with(34, "rpc.batch", calls=calls, stopOnError=False)
        self.assertEqual(json.loads(text), response)
        self.assertIn("편집 실패", text)
        self.assertNotIn("\n", text)

        missing = {"error": {"code": -32601, "message": "Method not found: rpc.batch"}}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=missing) as rpc:
            text = self.modules.timeline_edits.bridge_batch(calls)
        rpc.assert_called_once_with(34, "rpc.batch", calls=calls, stopOnError=True)
        self.assertIn("Update SpliceKit and restart Final Cut Pro", text)

    def test_query_projections_return_requested_fields_and_numeric_times(self):
        timeline = {"playheadTime": 1.25, "items": [{"name": "장면", "startTime": 0.0}]}
        browser = {"clips": [{"name": "장면"}]}
        with patch.object(self.modules.core.bridge, "call", side_effect=[{}, timeline, {}, browser]) as rpc:
            text = self.modules.timeline.get_timeline_clips()
            projected = self.modules.timeline.get_timeline_clips(
                limit=2, offset=0, start_seconds=0.0, end_seconds=4.0, fields=["name", "startTime"], compact=True,
            )
            self.modules.media_editing.browser_list_clips()
            clips = self.modules.media_editing.browser_list_clips(event="Rushes", fields=["name"], limit=1, offset=0, name="장")
        self.assertIn("Playhead:", text)
        self.assertEqual(json.loads(projected), timeline)
        self.assertEqual(json.loads(clips), browser)
        self.assertEqual(rpc.call_args_list, [
            call("timeline.getDetailedState", limit=100),
            call("timeline.getDetailedState", limit=2, offset=0, startSeconds=0.0, endSeconds=4.0,
                 fields=["name", "startTime"], compact=True),
            call("browser.listClips"),
            call("browser.listClips", event="Rushes", fields=["name"], limit=1, offset=0, name="장"),
        ])

    def test_browser_place_clips_sends_one_edit_for_each_placement(self):
        clips = [{"handle": "obj_5", "start": 0.0, "end": 2.5}, {"index": 0}, {"name": "Rushes"}]
        for placement, method in (
            ("append", "browser.appendClip"),
            ("insert", "browser.insertClip"),
            ("connect", "browser.connectClip"),
        ):
            with self.subTest(placement=placement):
                response = {"status": "ok", "action": placement, "clip": "First",
                            "count": len(clips), "placementVerified": True}
                with patch.object(self.modules.core.bridge, "call", return_value=response) as rpc:
                    result = self.modules.media_editing.browser_place_clips(clips, placement=placement)
                rpc.assert_called_once_with(method, clips=clips)
                self.assertEqual(json.loads(result), response)

    def test_browser_place_clips_rejects_invalid_placement_and_empty_batches(self):
        with patch.object(self.modules.core.bridge, "call") as rpc:
            self.assertTrue(self.modules.media_editing.browser_place_clips([{"index": 0}], "replace").startswith("Error:"))
            self.assertTrue(self.modules.media_editing.browser_place_clips([]).startswith("Error:"))
        rpc.assert_not_called()

    def test_browser_place_clips_defaults_to_append_and_returns_clip_errors(self):
        clips = [{"name": "Missing"}]
        with patch.object(self.modules.core.bridge, "call", return_value={"error": "clips[0]: Clip not found"}) as rpc:
            result = self.modules.media_editing.browser_place_clips(clips)
        rpc.assert_called_once_with("browser.appendClip", clips=clips)
        self.assertEqual(result, "Error: clips[0]: Clip not found")

    def test_batch_effect_sends_one_native_edit_and_preserves_its_result(self):
        response = {"applied": 1, "errors": 0, "total": 1,
                    "results": [{"clip": 0, "success": True, "effect": "Blur"}],
                    "effect": "Blur", "effectID": "blur-id"}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=response) as rpc:
            result = json.loads(self.modules.finishing.batch_apply_effect(name="Blur", clip_count=1200))
        rpc.assert_called_once()
        self.assertGreaterEqual(rpc.call_args.args[0], 120)
        self.assertEqual(rpc.call_args.args[1:], ("timeline.batchClipEdit",))
        self.assertEqual(rpc.call_args.kwargs, {"clipCount": 1200, "name": "Blur"})
        self.assertEqual(result, response)

    def test_batch_effect_id_takes_precedence_and_zero_means_through_the_end(self):
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value={}) as rpc:
            self.modules.finishing.batch_apply_effect(name="Blur", effectID="blur-id")
        rpc.assert_called_once()
        self.assertEqual(rpc.call_args.args[1:], ("timeline.batchClipEdit",))
        self.assertEqual(rpc.call_args.kwargs, {"clipCount": 0, "effectID": "blur-id"})

    def test_batch_color_correction_sends_one_native_edit_and_preserves_its_result(self):
        response = {"applied": 1, "errors": 0, "total": 1,
                    "results": [{"clip": 0, "success": True, "correction": "addColorWheels"}],
                    "correction": "addColorWheels"}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=response) as rpc:
            result = json.loads(self.modules.finishing.batch_color_correct(correction="addColorWheels", clip_count=4))
        rpc.assert_called_once()
        self.assertEqual(rpc.call_args.args[1:], ("timeline.batchClipEdit",))
        self.assertEqual(rpc.call_args.kwargs, {"clipCount": 4, "action": "addColorWheels"})
        self.assertEqual(result, response)

    def test_native_clip_batch_does_not_retry_an_unconfirmed_edit(self):
        timeout = {"error": "Bridge call timed out", "deliveryUnknown": True}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value=timeout) as rpc:
            result = json.loads(self.modules.finishing.batch_apply_effect(name="Blur", clip_count=3))
        rpc.assert_called_once()
        self.assertIn("unknown", result["error"])
        self.assertIn("Check the timeline before retrying.", result["error"])

    def test_failed_clip_navigation_never_applies_more_balance_color_edits(self):
        error = {"code": -32000, "message": "no next edit"}
        with patch.object(self.modules.core.bridge, "call_with_timeout", return_value={
            "results": [{"result": {}}, {"result": {}}, {"error": error}], "stoppedAt": 2,
        }) as rpc:
            result = json.loads(self.modules.finishing.batch_color_correct(correction="balanceColor", clip_count=4))
        rpc.assert_called_once()
        self.assertEqual(rpc.call_args.args[1:], ("rpc.batch",))
        self.assertEqual(
            [entry["params"]["action"] for entry in rpc.call_args.kwargs["calls"][:3]],
            ["selectClipAtPlayhead", "balanceColor", "nextEdit"],
        )
        self.assertEqual(result["results"], [{"clip": 0, "success": True, "correction": "balanceColor"}])

    def test_match_color_returns_completed_clip_on_later_timeout(self):
        with (
            patch.object(self.modules.timeline_edits, "_BATCH_CHUNK_SIZE", 4),
            patch.object(self.modules.core.bridge, "call_with_timeout", side_effect=[
                {"results": [{"result": {}}, {"result": {}}, {"result": {}}]},
                {"error": "Bridge call timed out", "deliveryUnknown": True},
            ]) as rpc,
        ):
            result = json.loads(self.modules.finishing.batch_color_correct(correction="matchColor", clip_count=3))
        self.assertEqual(rpc.call_count, 2)
        self.assertEqual(rpc.call_args.args[1:], ("rpc.batch",))
        self.assertEqual(rpc.call_args.kwargs["calls"][1]["params"], {"action": "matchColor"})
        self.assertEqual(result["applied"], 1)
        self.assertEqual(result["results"], [{"clip": 0, "success": True, "correction": "matchColor"}])
        self.assertIn("Check the timeline before retrying.", result["interrupted"])

    def test_ai_command_skips_remaining_repeats_after_item_error(self):
        plan = {"actions": [{"type": "playback", "action": "nextFrame", "repeat": 3}, {"action": "addMarker"}]}
        error = {"code": -32000, "message": "unavailable"}
        with (
            patch.object(self.modules.core.bridge, "call", return_value=plan),
            patch.object(self.modules.core.bridge, "call_with_timeout", side_effect=[
                {"results": [{"error": error}], "stoppedAt": 0},
                {"results": [{"result": {}}]},
            ]) as rpc,
        ):
            result = self.modules.editor.ai_command("Go forward, then mark")
        self.assertEqual(rpc.call_count, 2)
        self.assertEqual(rpc.call_args.kwargs["calls"], [{"method": "timeline.action", "params": {"action": "addMarker"}}])
        self.assertIn("Error on playback.nextFrame", result)
        self.assertIn("timeline.addMarker -> ok", result)


if __name__ == "__main__":
    unittest.main()
