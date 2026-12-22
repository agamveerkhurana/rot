#!/bin/bash
set -euo pipefail

# Every automated check that needs no permissions, windows or network. Builds once, then runs the suites side by side.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

Scripts/check-shell.sh Scripts/*.sh "Start Rot.command"
unset ROT_LIVE ROT_LIVE_RAW ROT_LIVE_OUTPUT
echo "Offline only. Live providers and interactive smoke are disabled."
SWIFT_FLAGS=(--disable-sandbox --scratch-path "$ROOT/.build/v2" --triple arm64-apple-macosx14.2)
PYTHON="${ROT_TEST_PYTHON:-python3}"
if [[ -z "${ROT_TEST_PYTHON:-}" && -x .venv/bin/python ]]; then
    PYTHON="$ROOT/.venv/bin/python"
fi
if ! "$PYTHON" -c 'import pytest' >/dev/null 2>&1; then
    echo "Missing pytest. Set ROT_TEST_PYTHON to a Python with pytest installed." >&2
    exit 1
fi

LOGS="$(mktemp -d "${TMPDIR:-/tmp}/rot-check.XXXXXX")"
trap 'rm -rf "$LOGS"' EXIT

printf 'echo valid\n' > "$LOGS/first.sh"
printf 'if then\n' > "$LOGS/second.sh"
if Scripts/check-shell.sh "$LOGS/first.sh" "$LOGS/second.sh" 2>/dev/null; then
    echo "Second invalid shell fixture escaped validation" >&2
    exit 1
fi
echo "Building..."
if ! swift build "${SWIFT_FLAGS[@]}" --build-tests > "$LOGS/build.log" 2>&1; then
    tail -40 "$LOGS/build.log"
    echo "Build FAILED" >&2
    exit 1
fi

swift_suite() {
    swift test --skip-build --ignore-lock "${SWIFT_FLAGS[@]}" --filter "$1"
}
evals_suite() { python3 evals/validate_evals.py; }
sidecar_suite() {
    PYTHONPATH=Sidecar "$PYTHON" -m pytest -q -p no:cacheprovider Sidecar/rot_mlx/tests
}

NAMES=()
PIDS=()
start() {
    local name="$1"
    shift
    "$@" > "$LOGS/$name.log" 2>&1 &
    NAMES+=("$name")
    PIDS+=("$!")
}

for suite in Core Brain Context Voice Vision Drive UI Runtime; do
    start "$suite" swift_suite "Rot${suite}Tests"
done
# Desktop control is off in tests unless asked for. Nothing here can click: every input goes to a recorder.
control_suite() { ROT_TEST_DRIVE=1 swift_suite "RotRuntimeTests.(DriveTests|LiveSessionTests)"; }
start control control_suite
start evals evals_suite
start sidecar sidecar_suite

STATUS=0
for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    if wait "${PIDS[$i]}"; then
        summary="$(grep -hE 'Test run with [1-9]|^PASS:|[0-9]+ passed' "$LOGS/$name.log" | tail -1 || true)"
        # A filter that matches nothing also exits 0, so a suite with no results is a failure.
        if [[ -z "$summary" ]]; then
            echo "FAIL $name: no tests ran"
            STATUS=1
        else
            echo "PASS $name: $summary"
        fi
    else
        STATUS=1
        echo "FAIL $name"
        grep -E '✘|error:|Error|FAIL|failed' "$LOGS/$name.log" | head -40 || tail -20 "$LOGS/$name.log"
    fi
done
exit "$STATUS"
