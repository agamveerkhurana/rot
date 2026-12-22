# Sidecar/rot_mlx

Optional, lazy, offline-only local MLX worker for **Rot**.

- **Zero new downloads:** Reuses the existing `.mlx-venv` and `~/.cache/huggingface/` snapshots (`Qwen3-VL-8B-Instruct-4bit`, `whisper-base-mlx`). Optionally supports `Qwen3-VL-4B-Instruct-4bit` if installed locally later.
- **Zero TCP ports:** Communicates strictly over an `AF_UNIX` socket (`chmod 0600`, max 103 bytes on Darwin) via line-delimited JSON.
- **Parent death pact:** Closing `stdin` (normal quit or parent `kill -9`) shuts down the sidecar and signals its own process group (`SIGTERM`) to reap any lingering `multiprocessing.resource_tracker`.
- **Real streaming + cooperative cancel:** `generate` streams `token` frames one by one and checks `cancel_event` at every token boundary so concurrent `cancel` frames abort immediately.
- **Idle auto-unload:** Unloads Metal weights after `300s` idle (configurable) via `gc.collect()` + `mx.clear_cache()`.

## Launch (managed by `RotPlatform.SidecarSupervisor`)

```sh
PYTHONPATH=Sidecar .mlx-venv/bin/python -m rot_mlx --protocol-version 1 \
  --socket "$HOME/Library/Application Support/Rot/sidecar.sock" \
  --idle-unload-seconds 300
```

## Protocol (line-delimited UTF-8 JSON)

| Request `op` | Key Fields | Response `type`(s) |
|---|---|---|
| `ping` | `id` | `pong` |
| `health` | `id` | `health` (`status`, `capabilities`, `default_model`, `loaded_models`, `idle_unload_seconds`) |
| `generate` | `id`, `version` (1), `role`, `messages`, `image_b64?`, `image_mime?`, `model?`, `stream?` (`true`), `max_tokens?`, `temperature?` | `token`* (`text`) → `done` (`output_tokens`, `text` if `stream: false`) / `cancelled` / `error` |
| `cancel` | `id`, `target_id` | `cancel_ack` (`found: bool`) |
| `transcribe` | `id`, `audio_b64` (16-bit PCM WAV, mono/stereo, ≤120s, ≤16 MB) | `transcript` (`text`) / `error` |
| `unload` | `id` | `unloaded` (`models`) |

Use a fresh operation ID for each request. Health reports roles, models, and limits. Generation supports fast, local fallback, vision pointing and research. The worker checks up to 32 messages, 100,000 Unicode scalars after escaping, one 12 MiB image and 2,048 output tokens. Tokenization can still reject a prompt over 12,288 tokens or the memory budget. Custom 3D authoring and Drive are unavailable locally.

One job runs and one can queue. Additional GPU work receives `busy`. A duplicate in-flight ID receives `duplicate_id`. Cancelling a waiting job prevents backend entry. Cancellation during native code takes effect at the next cooperative check. Launching without the version flag accepts unversioned requests from older development bundles using this checkout. They use the same size and admission limits.

## Tests (100% mocked, no GPU weights needed)

```sh
.venv/bin/python -m pytest Sidecar/rot_mlx/tests/ -q
```
