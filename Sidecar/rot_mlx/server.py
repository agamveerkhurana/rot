"""AF_UNIX (0600) line-delimited JSON server with streaming, cancel, idle unload & death pact."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import signal
import socket
import sys
import threading
import time
from typing import Any

from .backend import MLXBackend
from .protocol import (
    CAPABILITIES,
    MAX_IN_FLIGHT,
    DEFAULT_MODEL,
    MAX_LINE_BYTES,
    WHISPER_MODEL,
    ProtocolError,
    decode_request,
    encode_frame,
    validate_generate,
    validate_transcribe,
)

MAX_UNIX_PATH_BYTES = 103  # Darwin sockaddr_un.sun_path = 104 incl. NUL


class SidecarServer:
    """Single-process UDS server; zero TCP ports ever opened."""

    def __init__(
        self,
        socket_path: str,
        backend: MLXBackend,
        *,
        default_model: str = DEFAULT_MODEL,
        idle_unload_seconds: float = 300.0,
        legacy_client: bool = False,
    ) -> None:
        if len(socket_path.encode("utf-8")) > MAX_UNIX_PATH_BYTES:
            raise ValueError(f"Unix socket path exceeds {MAX_UNIX_PATH_BYTES} bytes: {socket_path!r}")
        self.socket_path = socket_path
        self.backend = backend
        self.default_model = default_model
        self.legacy_client = legacy_client
        self.idle_unload_seconds = max(0.0, float(idle_unload_seconds))

        # MLX streams are thread-local; serialize GPU operations on 1 worker thread.
        self._gpu_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="rot-mlx-gpu")
        self._stop_event = threading.Event()
        self._lock = threading.Lock()
        self._active_cancels: dict[str, threading.Event] = {}
        self._owners: dict[threading.Event, object] = {}
        self._connections = threading.BoundedSemaphore(8)
        self._last_activity = time.monotonic()
        self._server_sock: socket.socket | None = None
        self._idle_thread: threading.Thread | None = None

    def start_listening(self) -> None:
        parent = os.path.dirname(self.socket_path)
        if parent:
            os.makedirs(parent, mode=0o700, exist_ok=True)
        if os.path.exists(self.socket_path):
            os.unlink(self.socket_path)

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.socket_path)
        os.chmod(self.socket_path, 0o600)
        sock.listen(8)
        sock.settimeout(0.2)
        self._server_sock = sock

        if self.idle_unload_seconds > 0:
            self._idle_thread = threading.Thread(target=self._idle_watcher, name="mlx-idle-unload", daemon=True)
            self._idle_thread.start()

    def serve_forever(self, *, watch_stdin: bool = False) -> None:
        if self._server_sock is None:
            self.start_listening()
        if watch_stdin:
            self.start_stdin_death_pact()

        assert self._server_sock is not None
        try:
            while not self._stop_event.is_set():
                try:
                    conn, _ = self._server_sock.accept()
                except socket.timeout:
                    continue
                except OSError:
                    if self._stop_event.is_set():
                        break
                    raise
                if not self._connections.acquire(blocking=False):
                    conn.close()
                    continue
                threading.Thread(
                    target=self._handle_connection,
                    args=(conn,),
                    name="mlx-conn",
                    daemon=True,
                ).start()
        finally:
            self.shutdown()

    def start_stdin_death_pact(self) -> None:
        """If parent closes stdin (normal quit OR kill -9), terminate own PGID cleanly."""

        def _watch() -> None:
            try:
                while sys.stdin.buffer.read(1):
                    if self._stop_event.is_set():
                        return
            except Exception:
                pass
            self.shutdown()
            # Reap any helper children in our own process group (e.g. multiprocessing.resource_tracker).
            try:
                if os.getpgrp() == os.getpid():
                    signal.signal(signal.SIGTERM, signal.SIG_IGN)
                    os.killpg(os.getpgrp(), signal.SIGTERM)
            except Exception:
                pass
            os._exit(0)

        threading.Thread(target=_watch, name="mlx-stdin-death-pact", daemon=True).start()

    def shutdown(self) -> None:
        if self._stop_event.is_set():
            return
        self._stop_event.set()
        with self._lock:
            for ev in self._active_cancels.values():
                ev.set()
            self._active_cancels.clear()
            self._owners.clear()
        if self._server_sock is not None:
            try:
                self._server_sock.close()
            except OSError:
                pass
            self._server_sock = None
        if os.path.exists(self.socket_path):
            try:
                os.unlink(self.socket_path)
            except OSError:
                pass
        self._gpu_pool.shutdown(wait=False, cancel_futures=True)

    def _idle_watcher(self) -> None:
        poll_interval = min(1.0, max(0.05, self.idle_unload_seconds / 4.0))
        while not self._stop_event.wait(poll_interval):
            with self._lock:
                is_idle = (
                    not self._active_cancels
                    and (time.monotonic() - self._last_activity) >= self.idle_unload_seconds
                )
            if is_idle and self.backend.loaded_models:
                try:
                    self._gpu_pool.submit(self.backend.unload).result()
                except RuntimeError:
                    return

    def _handle_connection(self, conn: socket.socket) -> None:
        write_lock = threading.Lock()
        buf = bytearray()

        def send(frame: dict[str, Any]) -> bool:
            raw = encode_frame(frame)
            with write_lock:
                try:
                    conn.sendall(raw)
                    return True
                except OSError:
                    return False

        try:
            conn.settimeout(10)
            while not self._stop_event.is_set():
                try:
                    chunk = conn.recv(65536)
                except socket.timeout:
                    with self._lock:
                        if send in self._owners.values():
                            continue
                    break
                if not chunk:
                    break
                buf.extend(chunk)
                if len(buf) > MAX_LINE_BYTES and b"\n" not in buf:
                    send({"id": "", "type": "error", "code": "payload_too_large", "message": "Frame exceeds limit."})
                    break
                while True:
                    nl = buf.find(b"\n")
                    if nl < 0:
                        break
                    line = bytes(buf[:nl])
                    del buf[: nl + 1]
                    self._dispatch_line(line, send)
        except OSError:
            pass
        finally:
            with self._lock:
                for event, owner in self._owners.items():
                    if owner is send:
                        event.set()
            self._connections.release()
            try:
                conn.close()
            except OSError:
                pass

    def _dispatch_line(self, line: bytes, send) -> None:
        try:
            req = decode_request(line)
        except ProtocolError as exc:
            send({"id": "", "type": "error", "code": exc.code, "message": exc.message})
            return

        if req.cmd == "ping":
            send({"id": req.id, "type": "pong"})
            return

        if req.cmd == "health":
            with self._lock:
                busy = bool(self._active_cancels)
            send(
                {
                    "id": req.id,
                    "type": "health",
                    "capabilities": CAPABILITIES,
                    "status": "busy" if busy else "ready",
                    "default_model": self.default_model,
                    "whisper_model": WHISPER_MODEL,
                    "loaded_models": self.backend.loaded_models,
                    "idle_unload_seconds": self.idle_unload_seconds,
                }
            )
            return

        if req.cmd == "cancel":
            target_id = req.payload.get("target_id", req.id)
            if not isinstance(target_id, str) or not target_id:
                send({"id": req.id, "type": "error", "code": "invalid_id", "message": "target_id must be a string."})
                return
            with self._lock:
                ev = self._active_cancels.get(target_id)
                found = ev is not None
                if ev is not None:
                    ev.set()
            send({"id": req.id, "type": "cancel_ack", "target_id": target_id, "found": found})
            return

        # Reserve before decoding image/audio or queuing work. Never replace an
        # existing operation, even across commands or separate connections.
        event = threading.Event()
        with self._lock:
            if req.id in self._active_cancels:
                rejection = "duplicate_id"
            elif self._stop_event.is_set() or len(self._active_cancels) >= MAX_IN_FLIGHT:
                rejection = "busy"
            else:
                rejection = None
                self._active_cancels[req.id] = event
                if req.cmd != "unload":  # unload is fire-and-forget
                    self._owners[event] = send
        if rejection:
            send({"id": req.id, "type": "error", "code": rejection, "message": "Operation not admitted."})
            return

        def retire():
            with self._lock:
                if self._active_cancels.get(req.id) is event:
                    del self._active_cancels[req.id]
                    self._owners.pop(event, None)
                    self._last_activity = time.monotonic()

        def run():
            try:
                if event.is_set():
                    send({"id": req.id, "type": "cancelled"})
                elif req.cmd == "generate":
                    self._run_generate(req.id, params, event, send)
                elif req.cmd == "transcribe":
                    self._run_transcribe(req.id, *audio, event, send)
                else:
                    send({"id": req.id, "type": "unloaded", "models": self.backend.unload()})
            except ProtocolError as exc:
                send({"id": req.id, "type": "error", "code": exc.code, "message": exc.message})
            except Exception as exc:
                send({"id": req.id, "type": "error", "code": req.cmd + "_failed", "message": type(exc).__name__})
            finally:
                retire()

        try:
            if req.cmd == "generate":
                payload = req.payload
                # Existing development bundles point directly to this source checkout.
                if self.legacy_client and "version" not in payload and "role" not in payload:
                    payload = dict(payload, version=1, role="fast")
                params = validate_generate(payload, default_model=self.default_model)
            elif req.cmd == "transcribe":
                audio = validate_transcribe(req.payload)
            self._gpu_pool.submit(run)
        except ProtocolError as exc:
            retire()
            send({"id": req.id, "type": "error", "code": exc.code, "message": exc.message})
        except Exception:
            retire()
            send({"id": req.id, "type": "error", "code": "unavailable", "message": "Worker unavailable."})

    def _run_generate(self, req_id: str, params: dict[str, Any], cancel_event: threading.Event, send) -> None:
        chunks: list[str] = []
        tokens = 0
        try:
            for delta in self.backend.generate_stream(
                model_id=params["model"],
                messages=params["messages"],
                image_bytes=params["image_bytes"],
                max_tokens=params["max_tokens"],
                temperature=params["temperature"],
                cancel_event=cancel_event,
            ):
                if cancel_event.is_set():
                    break
                tokens += 1
                if params["stream"]:
                    if not send({"id": req_id, "type": "token", "text": delta}):
                        cancel_event.set()
                        break
                else:
                    chunks.append(delta)

            if cancel_event.is_set():
                send({"id": req_id, "type": "cancelled", "output_tokens": tokens})
            else:
                result: dict[str, Any] = {
                    "id": req_id,
                    "type": "done",
                    "model": params["model"],
                    "output_tokens": tokens,
                }
                if not params["stream"]:
                    result["text"] = "".join(chunks)
                send(result)
        except MemoryError as exc:
            send({"id": req_id, "type": "error", "code": "memory_limit", "message": str(exc)})
        except Exception as exc:
            send({"id": req_id, "type": "error", "code": "inference_failed", "message": type(exc).__name__})

    def _run_transcribe(self, req_id: str, pcm_frames: bytes, channels: int, rate: int,
                        event: threading.Event, send) -> None:
        text = self.backend.transcribe(pcm_frames=pcm_frames, channels=channels, sample_rate=rate)
        if event.is_set():
            send({"id": req_id, "type": "cancelled"})
        else:
            send({"id": req_id, "type": "transcript", "text": text, "model": WHISPER_MODEL})
