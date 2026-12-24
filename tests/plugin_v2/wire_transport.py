#!/usr/bin/env python3
"""Exercise NDJSON framing and backpressure through the inherited-FD helper."""
from contextlib import contextmanager
import json
from pathlib import Path
import socket
import subprocess
import sys
import time
import traceback

MIB = 1024 * 1024
BIG = 5 * MIB
MAX_REPLY = 6 * MIB
CHUNK = 256 * 1024
TIMEOUT = 5
PREFIX = "wire.transport"
PATTERN = "0123456789abcdef"


@contextmanager
def connection(root):
    peer, child = socket.socketpair()
    with peer, child:
        peer.settimeout(TIMEOUT)
        fd = child.fileno()
        command = [str(root / "plugin-v2-helper"), str(fd)]
        helper = subprocess.Popen(command, pass_fds=(fd,), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            child.close()
            with peer.makefile("rb") as reader:
                yield peer, reader
        finally:
            peer.close()
            try:
                output, _ = helper.communicate(timeout=TIMEOUT)
            except subprocess.TimeoutExpired:
                helper.kill()
                output, _ = helper.communicate(timeout=TIMEOUT)
                raise AssertionError(f"helper did not exit: {output.decode(errors='replace')}")
            assert helper.returncode == 0, (helper.returncode, output.decode(errors="replace"))


def request(request_id, method, params=None):
    message = {"jsonrpc": "2.0", "id": request_id, "method": method}
    if params is not None:
        message["params"] = params
    return json.dumps(message).encode() + b"\n"


def receive(reader, request_id, *, slow=False):
    if slow:
        line = bytearray()
        while len(line) < MAX_REPLY:
            chunk = reader.readline(min(CHUNK, MAX_REPLY - len(line)))
            line.extend(chunk)
            if not chunk or chunk.endswith(b"\n"):
                break
            time.sleep(0.002)
    else:
        line = reader.readline(MAX_REPLY)
    assert line.endswith(b"\n"), f"incomplete response for {request_id!r}: {len(line)} bytes"
    message = json.loads(line)
    assert message.get("jsonrpc") == "2.0", f"wrong JSON-RPC version for {request_id!r}"
    assert "id" in message and message["id"] == request_id, (request_id, message.get("id"))
    return message


def success(response):
    assert set(response) == {"jsonrpc", "id", "result"}, response.get("error")
    return response["result"]


def error(response, code):
    assert set(response) == {"jsonrpc", "id", "error"}, (response["id"], code)
    assert response["error"]["code"] == code, response["error"]


def load_fixture(root, peer, reader):
    peer.sendall(request("load", "debug.loadPlugin", {
        "action": "load", "mode": "pinnedV2", "path": str(root / "legacy-method-fixture.dylib"),
        "pluginId": PREFIX, "dataPath": str(root),
    }))
    assert success(receive(reader, "load"))["abiVersion"] == 2


def probe_reply(reader, request_id):
    assert isinstance(success(receive(reader, request_id))["methods"], list)


def probe(peer, reader):
    peer.sendall(request("still-open", "plugin.listMethods"))
    probe_reply(reader, "still-open")


def payload_request(request_id, size):
    return request(request_id, PREFIX + ".transportPayload", {"size": size})


def payload_reply(reader, request_id, size, *, slow=False):
    payload = success(receive(reader, request_id, slow=slow))["payload"]
    assert len(payload) == size, (request_id, len(payload), size)
    assert payload == (PATTERN * (size // len(PATTERN)) + PATTERN[:size % len(PATTERN)]), (
        request_id, "payload content differs")


def fragmented_requests(root):
    with connection(root) as (peer, reader):
        load_fixture(root, peer, reader)
        total = 0
        for calls, size in enumerate((200 * 1024, 3 * MIB), start=1):
            line = memoryview(request(size, PREFIX + ".accumulate", {"padding": "x" * size, "value": calls}))
            for offset in range(0, len(line), 31 * 1024):
                peer.sendall(line[offset:offset + 31 * 1024])
            total += calls
            assert success(receive(reader, size)) == {
                "total": total, "calls": calls, "checksum": total * 3 + 37, "paramsCount": 2,
            }


def large_response(root):
    with connection(root) as (peer, reader):
        load_fixture(root, peer, reader)
        peer.sendall(payload_request("large", BIG))
        payload_reply(reader, "large", BIG)
        probe(peer, reader)


def backpressure(root):
    with connection(root) as (peer, reader):
        load_fixture(root, peer, reader)
        # Each frame exceeds the queue's byte limit. Send the full pipeline
        # before reading so the helper must wait for writable socket space.
        sizes = (BIG, BIG + 1, BIG + 2, BIG + 3)
        peer.sendall(b"".join(payload_request(i, size) for i, size in enumerate(sizes)))
        time.sleep(0.05)
        for i, size in enumerate(sizes):
            payload_reply(reader, i, size, slow=True)
        probe(peer, reader)


def half_close(root):
    failures = []
    for trial in range(36):
        mode = ("single", "batched", "large")[trial % 3]
        try:
            with connection(root) as (peer, reader):
                if mode == "large":
                    load_fixture(root, peer, reader)
                    peer.sendall(payload_request("first", BIG))
                else:
                    outgoing = request("first", "plugin.listMethods")
                    if mode == "batched":
                        outgoing += request("second", "plugin.listMethods")
                    peer.sendall(outgoing)
                peer.shutdown(socket.SHUT_WR)
                if mode == "large":
                    payload_reply(reader, "first", BIG)
                else:
                    probe_reply(reader, "first")
                    if mode == "batched":
                        probe_reply(reader, "second")
                assert reader.read(1) == b"", "unexpected data after the last response"
        except (AssertionError, ConnectionError) as exc:
            failures.append(f"trial {trial + 1} ({mode}): {exc}")
    assert not failures, f"{len(failures)} of 36 failed: " + "; ".join(failures)


def invalid_requests(root):
    with connection(root) as (peer, reader):
        cases = (
            (b'{"id":42,\n', None, -32700),
            (request(43, "plugin.listMethods").rstrip(b"\n") + b"\0\n", None, -32700),
            (b"[]\n", None, -32600),
            (b"1\n", None, -32600),
            (b"{}\n", None, -32600),
            (b'{"jsonrpc":"2.0","id":"missing-method"}\n', "missing-method", -32600),
        )
        for line, request_id, code in cases:
            peer.sendall(line)
            error(receive(reader, request_id), code)
        probe(peer, reader)


def oversized_line(root):
    with connection(root) as (peer, reader):
        # A valid JSON request if accepted, but stream the padding rather than
        # allocating another 65 MiB buffer on the client.
        padding = b"x" * MIB
        try:
            peer.sendall(b'{"jsonrpc":"2.0","id":"oversized","method":"plugin.listMethods","params":{"padding":"')
            for _ in range(65):
                peer.sendall(padding)
            peer.sendall(b'"}}\n')
        except (BrokenPipeError, ConnectionResetError):
            return  # The connection closed during transmission; finally checks exit status.
        error(receive(reader, None), -32700)
        assert reader.read(1) == b"", "helper kept an oversized connection open"


def unserializable_response(root):
    with connection(root) as (peer, reader):
        load_fixture(root, peer, reader)
        peer.sendall(request("unserializable", PREFIX + ".transportUnserializable"))
        error(receive(reader, "unserializable"), -32603)
        peer.sendall(b'{"jsonrpc":"2.0","id":-1e400,"method":"plugin.listMethods"}\n')
        probe_reply(reader, None)
        peer.sendall(request({"not": "a scalar"}, "events.status"))
        assert not success(receive(reader, None))["subscribed"]
        probe(peer, reader)


def unterminated_request(root):
    with connection(root) as (peer, reader):
        probe(peer, reader)
        # Helper.m aborts if this loader request reaches its legacy fallback.
        # Clean EOF and exit check that it did not run, not just that it did not reply.
        peer.sendall(request("no-newline", "debug.loadPlugin").rstrip(b"\n"))
        peer.shutdown(socket.SHUT_WR)
        assert reader.read(1) == b"", "unterminated request received a response"


def main(root):
    failed = False
    for check in (fragmented_requests, large_response, backpressure, half_close,
                  invalid_requests, oversized_line, unserializable_response, unterminated_request):
        start = time.monotonic()
        try:
            check(root)
        except Exception:
            failed = True
            print(check.__name__, "FAIL", flush=True)
            traceback.print_exc()
        else:
            print(check.__name__, f"PASS ({time.monotonic() - start:.2f}s)", flush=True)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1]).resolve()))
