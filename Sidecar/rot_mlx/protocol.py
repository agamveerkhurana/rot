"""Line-delimited JSON protocol codec and validation for Sidecar/rot_mlx."""

from __future__ import annotations

import base64
import binascii
from dataclasses import dataclass
import io
import json
from typing import Any
import wave

DEFAULT_MODEL = "mlx-community/Qwen3-VL-8B-Instruct-4bit"
SUPPORTED_MODELS = (
    "mlx-community/Qwen3-VL-8B-Instruct-4bit",
    "mlx-community/Qwen3-VL-4B-Instruct-4bit",
    "mlx-community/Qwen3-VL-4B-Instruct-8bit",
    "mlx-community/Qwen3-VL-8B-Instruct-5bit",
)
WHISPER_MODEL = "mlx-community/whisper-base-mlx"

MAX_LINE_BYTES = 24 * 1024 * 1024  # accommodates base64 of up to 16 MB WAV or image
MAX_IMAGE_BYTES = 12 * 1024 * 1024
MAX_WAV_BYTES = 16 * 1024 * 1024
MAX_TEXT_CHARS = 100_000
MAX_TOKENS_CAP = 2048
MAX_PROMPT_TOKENS = 12288
MAX_MESSAGES = 32
MAX_IN_FLIGHT = 2
VERSION = 1
ROLES = ("fast", "vision_point", "research", "local_fallback")
CAPABILITIES = {
    "version": VERSION, "roles": ROLES, "models": SUPPORTED_MODELS,
    "max_messages": MAX_MESSAGES, "max_text_chars": MAX_TEXT_CHARS,
    "max_image_bytes": MAX_IMAGE_BYTES, "max_prompt_tokens": MAX_PROMPT_TOKENS,
    "max_tokens": MAX_TOKENS_CAP, "max_in_flight": MAX_IN_FLIGHT,
}
VALID_COMMANDS = frozenset({"health", "ping", "generate", "transcribe", "cancel", "unload"})
VALID_SAMPLE_RATES = frozenset({8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000})


class ProtocolError(ValueError):
    """Structured protocol error returned cleanly without crashing the server loop."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


@dataclass(frozen=True)
class RequestFrame:
    id: str
    cmd: str
    payload: dict[str, Any]


def decode_request(raw_line: bytes) -> RequestFrame:
    if len(raw_line) > MAX_LINE_BYTES:
        raise ProtocolError("payload_too_large", "Frame exceeds maximum allowed size.")
    if not raw_line.strip():
        raise ProtocolError("empty_frame", "Empty request frame.")
    try:
        data = json.loads(raw_line.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, RecursionError) as exc:
        raise ProtocolError("invalid_json", "Request must be valid UTF-8 JSON.") from exc
    if not isinstance(data, dict):
        raise ProtocolError("invalid_frame", "Request frame must be a JSON object.")

    req_id = data.get("id")
    cmd = data.get("op", data.get("cmd"))
    if not isinstance(req_id, str) or not req_id or len(req_id) > 128:
        raise ProtocolError("invalid_id", "Missing or invalid request id.")
    if not isinstance(cmd, str) or cmd not in VALID_COMMANDS:
        raise ProtocolError("unknown_command", f"Unsupported op: {cmd!r}")

    return RequestFrame(id=req_id, cmd=cmd, payload=data)


def encode_frame(obj: dict[str, Any]) -> bytes:
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def validate_generate(payload: dict[str, Any], default_model: str = DEFAULT_MODEL) -> dict[str, Any]:
    if type(payload.get("version")) is not int or payload["version"] != VERSION:
        raise ProtocolError("unsupported_version", "Incompatible local generation protocol.")
    if payload.get("role") not in ROLES:
        raise ProtocolError("unsupported_role", "Unsupported local generation role.")
    model = payload.get("model", default_model)
    if not isinstance(model, str) or model not in SUPPORTED_MODELS:
        raise ProtocolError("unsupported_model", f"Model not in allowlist: {model!r}")

    messages = payload.get("messages")
    if not isinstance(messages, list) or not (1 <= len(messages) <= MAX_MESSAGES):
        raise ProtocolError("invalid_messages", "messages must be a list of 1..32 objects.")

    cleaned_messages: list[dict[str, str]] = []
    total_chars = 0
    for msg in messages:
        if not isinstance(msg, dict):
            raise ProtocolError("invalid_messages", "Each message must be an object.")
        role = msg.get("role")
        content = msg.get("content")
        if role not in ("system", "user", "assistant") or not isinstance(content, str):
            raise ProtocolError("invalid_messages", "Invalid message role or content.")
        # Keep Qwen special tokens inert inside untrusted document/screen text.
        safe = content.replace("<|", "< |")
        total_chars += len(safe)
        cleaned_messages.append({"role": role, "content": safe})

    if total_chars > MAX_TEXT_CHARS:
        raise ProtocolError("input_too_large", "Prompt text exceeds 100,000 characters.")

    stream = payload.get("stream", True)
    if not isinstance(stream, bool):
        raise ProtocolError("invalid_param", "stream must be a boolean.")

    max_tokens = payload.get("max_tokens", 1024)
    if not isinstance(max_tokens, int) or isinstance(max_tokens, bool) or not (1 <= max_tokens <= MAX_TOKENS_CAP):
        raise ProtocolError("invalid_param", f"max_tokens must be 1..{MAX_TOKENS_CAP}.")

    temperature = payload.get("temperature", 0.1)
    if isinstance(temperature, bool) or not isinstance(temperature, (int, float)) or not (0.0 <= temperature <= 2.0):
        raise ProtocolError("invalid_param", "temperature must be 0.0..2.0.")

    image_bytes: bytes | None = None
    image_b64 = payload.get("image_b64")
    if image_b64 is not None:
        if not isinstance(image_b64, str):
            raise ProtocolError("invalid_image", "image_b64 must be a base64 string.")
        try:
            image_bytes = base64.b64decode(image_b64, validate=True)
        except (ValueError, binascii.Error) as exc:
            raise ProtocolError("invalid_image", "image_b64 is not valid base64.") from exc
        if len(image_bytes) == 0 or len(image_bytes) > MAX_IMAGE_BYTES:
            raise ProtocolError("invalid_image", "Decoded image exceeds size limit.")

    return {
        "model": model,
        "messages": cleaned_messages,
        "image_bytes": image_bytes,
        "stream": stream,
        "max_tokens": max_tokens,
        "temperature": float(temperature),
    }


def validate_transcribe(payload: dict[str, Any]) -> tuple[bytes, int, int]:
    audio_b64 = payload.get("audio_b64")
    if not isinstance(audio_b64, str) or not audio_b64:
        raise ProtocolError("invalid_audio", "Missing audio_b64.")
    try:
        raw = base64.b64decode(audio_b64, validate=True)
    except (ValueError, binascii.Error) as exc:
        raise ProtocolError("invalid_audio", "audio_b64 is not valid base64.") from exc
    if len(raw) > MAX_WAV_BYTES or not raw.startswith(b"RIFF"):
        raise ProtocolError("invalid_audio", "Expected 16-bit PCM WAV up to 16 MB.")

    try:
        with wave.open(io.BytesIO(raw)) as wav:
            channels = wav.getnchannels()
            rate = wav.getframerate()
            sample_width = wav.getsampwidth()
            count = wav.getnframes()
            if (
                channels not in (1, 2)
                or sample_width != 2
                or rate not in VALID_SAMPLE_RATES
                or not (0 < count <= rate * 120)
            ):
                raise ValueError("Unsupported WAV format")
            frames = wav.readframes(count)
            if len(frames) != count * 2 * channels:
                raise ValueError("Truncated WAV frames")
            return frames, channels, rate
    except (EOFError, wave.Error, ValueError) as exc:
        raise ProtocolError("invalid_audio", "Expected 16-bit PCM WAV (mono/stereo, up to 120s).") from exc
