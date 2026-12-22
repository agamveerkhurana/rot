"""Optional lazy local MLX sidecar speaking line-delimited JSON over AF_UNIX (0600)."""

from .protocol import DEFAULT_MODEL, SUPPORTED_MODELS, WHISPER_MODEL
from .server import SidecarServer

__all__ = ["DEFAULT_MODEL", "SUPPORTED_MODELS", "WHISPER_MODEL", "SidecarServer"]
