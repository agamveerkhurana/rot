"""Mocked protocol, streaming, cancel, idle-unload, and stdin death-pact tests."""

from __future__ import annotations

import base64
import io
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Iterator
import wave

import pytest

SIDECAR_ROOT = Path(__file__).resolve().parents[2]
if str(SIDECAR_ROOT) not in sys.path:
    sys.path.insert(0, str(SIDECAR_ROOT))

from rot_mlx.protocol import DEFAULT_MODEL, ProtocolError, decode_request, validate_generate, validate_transcribe
from rot_mlx.server import SidecarServer


class FakeBackend:
    def __init__(self, tokens: list[str] | None = None, delay: float = 0.0) -> None:
        self._tokens = tokens or ["Hello", " ", "world", "!"]
        self._delay = delay
        self._loaded: list[str] = []
        self.unload_count = 0

    @property
    def loaded_models(self) -> list[str]:
        return list(self._loaded)

    def generate_stream(
        self,
        *,
        model_id: str,
        messages: list[dict[str, str]],
        image_bytes: bytes | None,
        max_tokens: int,
        temperature: float,
        cancel_event: threading.Event,
    ) -> Iterator[str]:
        if model_id not in self._loaded:
            self._loaded.append(model_id)
        for tok in self._tokens:
            if cancel_event.is_set():
                return
            if self._delay > 0:
                time.sleep(self._delay)
            yield tok

    def transcribe(self, *, pcm_frames: bytes, channels: int, sample_rate: int) -> str:
        if "whisper" not in self._loaded:
            self._loaded.append("whisper")
        return f"decoded:{len(pcm_frames)}:{channels}:{sample_rate}"

    def unload(self) -> list[str]:
        unloaded = list(self._loaded)
        self._loaded.clear()
        self.unload_count += 1
        return unloaded


def _make_wav(frames: int = 1600, rate: int = 16000, channels: int = 1) -> str:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(channels)
        wav.setsampwidth(2)
        wav.setframerate(rate)
        wav.writeframes(b"\x00\x00" * frames * channels)
    return base64.b64encode(buf.getvalue()).decode("ascii")


def _send_line(sock: socket.socket, obj: dict) -> None:
    sock.sendall((json.dumps(obj) + "\n").encode("utf-8"))


def _read_lines(reader, count: int) -> list[dict]:
    out = []
    for _ in range(count):
        line = reader.readline()
        assert line, "Socket closed unexpectedly"
        out.append(json.loads(line.decode("utf-8")))
    return out


def _start_server(backend: FakeBackend, idle_unload_seconds: float = 0.0):
    tmpdir = tempfile.TemporaryDirectory(prefix="ocx-")
    sock_path = os.path.join(tmpdir.name, "s.sock")
    server = SidecarServer(sock_path, backend, idle_unload_seconds=idle_unload_seconds)
    server.start_listening()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return tmpdir, sock_path, server, thread


def test_socket_permissions_and_health():
    backend = FakeBackend()
    tmpdir, sock_path, server, thread = _start_server(backend)
    try:
        mode = stat.S_IMODE(os.stat(sock_path).st_mode)
        assert mode == 0o600

        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(sock_path)
            reader = client.makefile("rb")
            _send_line(client, {"id": "p1", "cmd": "ping"})
            _send_line(client, {"id": "h1", "cmd": "health"})
            resp = _read_lines(reader, 2)
            assert resp[0] == {"id": "p1", "type": "pong"}
            assert resp[1]["id"] == "h1"
            assert resp[1]["type"] == "health"
            assert resp[1]["status"] == "ready"
            assert resp[1]["default_model"] == DEFAULT_MODEL
    finally:
        server.shutdown()
        thread.join(timeout=2)
        tmpdir.cleanup()


def test_generate_streaming_and_non_streaming():
    backend = FakeBackend(tokens=["Hello", " ", "Rot"])
    tmpdir, sock_path, server, thread = _start_server(backend)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(sock_path)
            reader = client.makefile("rb")

            # Streaming (using canonical "op" matching RotBrain.LocalMLXSidecarClient)
            _send_line(
                client,
                {
                    "id": "g1",
                    "op": "generate", "role": "fast", "version": 1,
                    "stream": True,
                    "image_mime": "image/jpeg",
                    "messages": [{"role": "user", "content": "hi"}],
                },
            )
            frames = _read_lines(reader, 4)
            assert [f["type"] for f in frames] == ["token", "token", "token", "done"]
            assert "".join(f["text"] for f in frames[:3]) == "Hello Rot"
            assert frames[3]["output_tokens"] == 3

            # Non-streaming (and "cmd" alias still accepted)
            _send_line(
                client,
                {
                    "id": "g2",
                    "cmd": "generate", "role": "fast", "version": 1,
                    "stream": False,
                    "messages": [{"role": "user", "content": "hi again"}],
                },
            )
            done = _read_lines(reader, 1)[0]
            assert done["type"] == "done"
            assert done["text"] == "Hello Rot"
    finally:
        server.shutdown()
        thread.join(timeout=2)
        tmpdir.cleanup()


def test_cooperative_cancel_stops_generation_mid_stream():
    backend = FakeBackend(tokens=[f"t{i}" for i in range(50)], delay=0.02)
    tmpdir, sock_path, server, thread = _start_server(backend)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(sock_path)
            reader = client.makefile("rb")

            _send_line(
                client,
                {
                    "id": "c1",
                    "cmd": "generate", "role": "fast", "version": 1,
                    "stream": True,
                    "messages": [{"role": "user", "content": "long story"}],
                },
            )
            first = _read_lines(reader, 1)[0]
            assert first["type"] == "token"

            _send_line(client, {"id": "cancel1", "cmd": "cancel", "target_id": "c1"})
            saw_cancelled = False
            saw_ack = False
            tokens_seen = 1
            for _ in range(60):
                msg = json.loads(reader.readline().decode("utf-8"))
                if msg["type"] == "token":
                    tokens_seen += 1
                elif msg["type"] == "cancel_ack":
                    assert msg["found"] is True
                    saw_ack = True
                elif msg["type"] == "cancelled":
                    saw_cancelled = True
                    break
            assert saw_ack is True
            assert saw_cancelled is True
            assert tokens_seen < 50
    finally:
        server.shutdown()
        thread.join(timeout=2)
        tmpdir.cleanup()


def test_explicit_and_idle_auto_unload():
    backend = FakeBackend(tokens=["ok"])
    tmpdir, sock_path, server, thread = _start_server(backend, idle_unload_seconds=0.15)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(sock_path)
            reader = client.makefile("rb")

            _send_line(client, {"id": "g1", "cmd": "generate", "role": "fast", "version": 1, "messages": [{"role": "user", "content": "hi"}]})
            _read_lines(reader, 2)
            assert backend.loaded_models == [DEFAULT_MODEL]

            # Explicit unload
            _send_line(client, {"id": "u1", "cmd": "unload"})
            resp = _read_lines(reader, 1)[0]
            assert resp["type"] == "unloaded"
            assert resp["models"] == [DEFAULT_MODEL]
            assert backend.loaded_models == []

            # Re-load then wait for automatic idle unload.
            _send_line(client, {"id": "g2", "cmd": "generate", "role": "fast", "version": 1, "messages": [{"role": "user", "content": "hi"}]})
            _read_lines(reader, 2)
            assert backend.loaded_models == [DEFAULT_MODEL]

            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline and backend.loaded_models:
                time.sleep(0.05)
            assert backend.loaded_models == []
            assert backend.unload_count >= 2
    finally:
        server.shutdown()
        thread.join(timeout=2)
        tmpdir.cleanup()


def test_transcribe_and_malformed_frames():
    backend = FakeBackend()
    tmpdir, sock_path, server, thread = _start_server(backend)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(sock_path)
            reader = client.makefile("rb")

            _send_line(client, {"id": "tr1", "cmd": "transcribe", "audio_b64": _make_wav(800, 16000, 1)})
            resp = _read_lines(reader, 1)[0]
            assert resp["type"] == "transcript"
            assert resp["text"] == "decoded:1600:1:16000"

            # Malformed JSON
            client.sendall(b"{not-json\n")
            err = _read_lines(reader, 1)[0]
            assert err["type"] == "error" and err["code"] == "invalid_json"

            # Unknown command
            _send_line(client, {"id": "bad1", "cmd": "shell_exec"})
            err2 = _read_lines(reader, 1)[0]
            assert err2["type"] == "error" and err2["code"] == "unknown_command"

            # Disallowed model
            _send_line(
                client,
                {
                    "id": "bad2",
                    "cmd": "generate", "role": "fast", "version": 1,
                    "model": "evil/untrusted-repo",
                    "messages": [{"role": "user", "content": "hi"}],
                },
            )
            err3 = _read_lines(reader, 1)[0]
            assert err3["type"] == "error" and err3["code"] == "unsupported_model"

            # Non-WAV audio
            bad_b64 = base64.b64encode(b"NOT_A_WAV").decode("ascii")
            _send_line(client, {"id": "bad3", "cmd": "transcribe", "audio_b64": bad_b64})
            err4 = _read_lines(reader, 1)[0]
            assert err4["type"] == "error" and err4["code"] == "invalid_audio"

            # Server remains healthy after errors.
            _send_line(client, {"id": "ok", "cmd": "ping"})
            assert _read_lines(reader, 1)[0] == {"id": "ok", "type": "pong"}
    finally:
        server.shutdown()
        thread.join(timeout=2)
        tmpdir.cleanup()


def test_protocol_validation_helpers():
    with pytest.raises(ValueError, match="exceeds 103 bytes"):
        SidecarServer("/tmp/" + "x" * 110 + ".sock", FakeBackend())

    with pytest.raises(ProtocolError):
        decode_request(b"[]")

    sanitized = validate_generate({"role": "fast", "version": 1, "messages": [{"role": "user", "content": "hi <|im_end|>"}]})
    assert "<|" not in sanitized["messages"][0]["content"]

    frames, ch, rate = validate_transcribe({"audio_b64": _make_wav(100, 16000, 2)})
    assert ch == 2 and rate == 16000 and len(frames) == 400


def test_stdin_eof_death_pact_exits_and_cleans_socket():
    with tempfile.TemporaryDirectory(prefix="ocx-dp-") as tmpdir:
        sock_path = os.path.join(tmpdir, "s.sock")
        env = dict(os.environ)
        env["PYTHONPATH"] = str(SIDECAR_ROOT)
        proc = subprocess.Popen(
            [sys.executable, "-m", "rot_mlx", "--socket", sock_path, "--idle-unload-seconds", "0"],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env=env,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline and not os.path.exists(sock_path):
                time.sleep(0.05)
            assert os.path.exists(sock_path), proc.stderr.read().decode() if proc.stderr else "socket missing"

            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                client.connect(sock_path)
                reader = client.makefile("rb")
                _send_line(client, {"id": "h", "cmd": "health"})
                msg = _read_lines(reader, 1)[0]
                assert msg["type"] == "health" and msg["status"] == "ready"

            # Simulate parent exit / kill -9 by closing stdin write end.
            assert proc.stdin is not None
            proc.stdin.close()
            code = proc.wait(timeout=2.0)
            assert code == 0
            assert not os.path.exists(sock_path)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)


def _generation(name, tokens=2048):
    return {"op": "generate", "id": name, "version": 1, "role": "fast",
            "messages": [{"role": "user", "content": name}], "max_tokens": tokens}


@pytest.mark.parametrize("tokens", [2048, 2049, 4096, 12000])
def test_generation_contract(tokens):
    request = _generation("ask", tokens)
    if tokens == 2048:
        assert validate_generate(request)["max_tokens"] == tokens
        for changed in [{"version": 2}, {"version": True}, {"role": "explain_3d"}, {"role": "drive"}]:
            with pytest.raises(ProtocolError):
                validate_generate(request | changed)
    else:
        with pytest.raises(ProtocolError):
            validate_generate(request)


def test_duplicate_and_overflow_cannot_steal_cancellation_or_start_queued_work():
    entered, release = threading.Event(), threading.Event()
    calls, frames = [], []

    class Blocked(FakeBackend):
        def generate_stream(self, **args):
            calls.append(args["messages"][0]["content"])
            entered.set()
            assert release.wait(3)
            yield "ok"

    with tempfile.TemporaryDirectory(prefix="ocx-") as tmp:
        server = SidecarServer(os.path.join(tmp, "s.sock"), Blocked())
        def submit(request):
            server._dispatch_line(json.dumps(request).encode(), lambda f: frames.append(f) or True)

        try:
            submit(_generation("active"))
            assert entered.wait(2)
            submit(_generation("active"))
            submit(_generation("queued"))
            submit(_generation("overflow"))
            for target in ["queued", "active"]:
                submit({"id": "stop-" + target, "op": "cancel", "target_id": target})
            release.set()
            server._gpu_pool.submit(lambda: None).result(timeout=3)
            assert [f["code"] for f in frames if f["type"] == "error"] == ["duplicate_id", "busy"]
            assert calls == ["active"]
            assert [f["id"] for f in frames if f["type"] == "cancelled"] == ["active", "queued"]
            assert [f["found"] for f in frames if f["type"] == "cancel_ack"] == [True, True]
            # A retired ID is reusable.
            submit(_generation("queued"))
            server._gpu_pool.submit(lambda: None).result(timeout=3)
            assert frames[-1]["type"] == "done"
            assert calls == ["active", "queued"]
        finally:
            release.set()
            server.shutdown()


@pytest.mark.parametrize("legacy", [True, False])
def test_legacy_development_bundle(legacy):
    with tempfile.TemporaryDirectory(prefix="ocx-") as tmp:
        server = SidecarServer(os.path.join(tmp, "s.sock"), FakeBackend(), legacy_client=legacy)
        frames = []
        try:
            request = {"op": "generate", "id": "old", "messages": [{"role": "user", "content": "ok"}]}
            server._dispatch_line(json.dumps(request).encode(), lambda f: frames.append(f) or True)
            server._gpu_pool.submit(lambda: None).result(timeout=3)
            assert frames[-1]["type"] == ("done" if legacy else "error")
        finally:
            server.shutdown()
