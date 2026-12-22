"""CLI entry point for the optional lazy local MLX UDS sidecar."""

from __future__ import annotations

import argparse
import os
import signal

from .backend import RealMLXBackend
from .protocol import DEFAULT_MODEL, SUPPORTED_MODELS
from .server import SidecarServer


def main() -> None:
    parser = argparse.ArgumentParser(description="Rot optional local MLX UDS sidecar.")
    parser.add_argument(
        "--socket",
        default=os.environ.get("ROT_SIDECAR_SOCKET", ""),
        help="AF_UNIX socket path (0600). Required.",
    )
    parser.add_argument(
        "--model",
        default=os.environ.get("ROT_MODEL", DEFAULT_MODEL),
        choices=SUPPORTED_MODELS,
        help="Local VLM model ID (offline cache only; zero automatic downloads).",
    )
    parser.add_argument(
        "--idle-unload-seconds",
        type=float,
        default=float(os.environ.get("ROT_IDLE_UNLOAD_SECONDS", "300")),
        help="Unload Metal weights after N idle seconds (0 disables auto-unload).",
    )
    parser.add_argument(
        "--no-stdin-watch",
        action="store_true",
        help="Disable stdin-EOF death pact (for manual debugging only).",
    )
    parser.add_argument("--protocol-version", type=int, choices=[1])
    args = parser.parse_args()

    if not args.socket:
        parser.error("--socket or ROT_SIDECAR_SOCKET is required")

    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

    backend = RealMLXBackend(default_model=args.model)
    server = SidecarServer(
        socket_path=args.socket,
        backend=backend,
        default_model=args.model,
        legacy_client=args.protocol_version is None,
        idle_unload_seconds=args.idle_unload_seconds,
    )

    def _handle_signal(_sig, _frame) -> None:
        server.shutdown()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)
    server.serve_forever(watch_stdin=not args.no_stdin_watch)


if __name__ == "__main__":
    main()
