"""Lazy offline MLX backend reusing existing ~/.cache/huggingface weights."""

from __future__ import annotations

import gc
import io
import os
import threading
from typing import Iterator, Protocol

from .protocol import DEFAULT_MODEL, MAX_PROMPT_TOKENS, WHISPER_MODEL

MEMORY_LIMIT_BYTES = 8 * 1024**3


class MLXBackend(Protocol):
    """Protocol enabling 100% mocked protocol tests with zero GPU weights."""

    @property
    def loaded_models(self) -> list[str]: ...

    def generate_stream(
        self,
        *,
        model_id: str,
        messages: list[dict[str, str]],
        image_bytes: bytes | None,
        max_tokens: int,
        temperature: float,
        cancel_event: threading.Event,
    ) -> Iterator[str]: ...

    def transcribe(
        self,
        *,
        pcm_frames: bytes,
        channels: int,
        sample_rate: int,
    ) -> str: ...

    def unload(self) -> list[str]: ...


class RealMLXBackend:
    """Offline-only MLX worker backend (zero downloads, trust_remote_code=False)."""

    def __init__(self, default_model: str = DEFAULT_MODEL, whisper_model: str = WHISPER_MODEL) -> None:
        self._default_model = default_model
        self._whisper_model = whisper_model
        self._vlm_id: str | None = None
        self._vlm: tuple[object, object] | None = None
        self._whisper_loaded = False
        os.environ.setdefault("HF_HUB_OFFLINE", "1")
        os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")

    @property
    def loaded_models(self) -> list[str]:
        out: list[str] = []
        if self._vlm is not None and self._vlm_id is not None:
            out.append(self._vlm_id)
        if self._whisper_loaded:
            out.append(self._whisper_model)
        return out

    def _snapshot(self, repo_id: str) -> str:
        from huggingface_hub import snapshot_download

        return snapshot_download(repo_id=repo_id, local_files_only=True)

    def _ensure_vlm(self, model_id: str):
        if self._vlm is not None and self._vlm_id == model_id:
            return self._vlm
        if self._vlm is not None:
            self._vlm = None
            self._vlm_id = None
            self._clear_metal_cache()
        from mlx_vlm import load

        self._vlm = load(self._snapshot(model_id), trust_remote_code=False)
        self._vlm_id = model_id
        return self._vlm

    def _clear_metal_cache(self) -> None:
        gc.collect()
        try:
            import mlx.core as mx

            mx.clear_cache()
        except Exception:
            pass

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
        if cancel_event.is_set():
            return
        import mlx.core as mx
        from mlx_vlm import apply_chat_template, stream_generate
        from PIL import Image

        mx.set_memory_limit(MEMORY_LIMIT_BYTES)
        mx.set_cache_limit(128 * 1024**2)

        if cancel_event.is_set():
            return
        images = []
        if image_bytes is not None:
            with Image.open(io.BytesIO(image_bytes), formats=["JPEG", "PNG"]) as img:
                if max(img.size) > 1280:
                    img = img.copy()
                    img.thumbnail((1280, 1280))
                images.append(img.convert("RGB"))

        if cancel_event.is_set():
            return
        model, processor = self._ensure_vlm(model_id)
        if cancel_event.is_set():
            return
        prompt = apply_chat_template(processor, model.config, messages, num_images=len(images))
        text_tokens = len(processor.tokenizer.encode(prompt))
        image_tokens = sum(max(4, ((p.width + 31) // 32) * ((p.height + 31) // 32)) for p in images)
        cfg = model.config.text_config
        kv_bytes = 2 * 2 * cfg.num_hidden_layers * cfg.num_key_value_heads * cfg.head_dim
        projected = (text_tokens + image_tokens + max_tokens + 256) * kv_bytes
        if text_tokens > MAX_PROMPT_TOKENS or mx.get_active_memory() + projected > MEMORY_LIMIT_BYTES:
            raise MemoryError("Prompt exceeds the 8 GiB local memory budget.")

        if cancel_event.is_set():
            return
        processor.tokenizer.stopping_criteria.reset(model.config.eos_token_id)
        try:
            for delta in stream_generate(
                model,
                processor,
                prompt,
                image=images or None,
                temperature=temperature,
                max_tokens=max_tokens,
                prefill_step_size=512,
            ):
                if cancel_event.is_set():
                    break
                if mx.get_active_memory() > MEMORY_LIMIT_BYTES:
                    raise MemoryError("MLX active memory exceeded 8 GiB budget.")
                text = getattr(delta, "text", "")
                if text:
                    yield text
        finally:
            self._clear_metal_cache()

    def transcribe(
        self,
        *,
        pcm_frames: bytes,
        channels: int,
        sample_rate: int,
    ) -> str:
        import mlx_whisper
        import numpy as np

        audio = np.frombuffer(pcm_frames, dtype="<i2").astype(np.float32) / 32768.0
        if channels == 2:
            audio = audio.reshape(-1, 2).mean(axis=1)
        if sample_rate != 16000:
            from scipy.signal import resample_poly

            audio = resample_poly(audio, 16000, sample_rate)

        self._whisper_loaded = True
        try:
            result = mlx_whisper.transcribe(audio, path_or_hf_repo=self._snapshot(self._whisper_model), verbose=None)
            return str(result.get("text", "")).strip()
        finally:
            self._clear_metal_cache()

    def unload(self) -> list[str]:
        unloaded = self.loaded_models
        self._vlm = None
        self._vlm_id = None
        self._whisper_loaded = False
        self._clear_metal_cache()
        return unloaded
