#!/bin/bash
set -euo pipefail

# Runs the built Rot.app in debug with a throwaway data folder. The interface probe briefly tests the real shortcut tap.
# Usage: ./Scripts/smoke-headless.sh [picture folder]   (build first with ./Scripts/build-app.sh)
#        ./Scripts/smoke-headless.sh --real   checks granted permissions, speech, a local-only screen capture,
#                                             and one harmless question to each connected assistant
#        ./Scripts/smoke-headless.sh --screen-timing   times each stage of looking at the screen
#        ./Scripts/smoke-headless.sh --ask-screen   asks Claude to point at controls on the real screen (sends pictures of it)
#        ./Scripts/smoke-headless.sh --control   lets Claude use the real mouse and keyboard on a throwaway practice window
#        ./Scripts/smoke-headless.sh --live   the same practice window, worked by one live session

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/.build/apps/debug/Rot.app/Contents/MacOS/Rot"
PICTURES="${1:-$ROOT/.build/smoke}"

if [[ ! -x "$APP" ]]; then
    echo "Build the app first: ./Scripts/build-app.sh" >&2
    exit 1
fi

STATE="$(mktemp -d "${TMPDIR:-/tmp}/rot-smoke.XXXXXX")"
trap 'rm -rf "$STATE"' EXIT

# `open` starts the app the way Finder does, so macOS applies the app's own permissions and not the terminal's.
if [[ "${1:-}" == "--real" || "${1:-}" == "--screen-timing" || "${1:-}" == "--ask-screen" || "${1:-}" == "--control" || "${1:-}" == "--live" ]]; then
    if [[ "$1" == "--control" || "$1" == "--live" ]]; then
        TARGET="$STATE/Rot Practice.app"
        mkdir -p "$TARGET/Contents/MacOS"
        swiftc -o "$TARGET/Contents/MacOS/practice" "$ROOT/Tests/ControlTarget/main.swift"
        plutil -create xml1 "$TARGET/Contents/Info.plist"
        plutil -insert CFBundleIdentifier -string com.example.rot-practice "$TARGET/Contents/Info.plist"
        plutil -insert CFBundleExecutable -string practice "$TARGET/Contents/Info.plist"
        : > "$STATE/received.txt"
        # This moves the real pointer, so it waits until nobody is using the Mac.
        idle() { ioreg -c IOHIDSystem -r -d 1 | awk '/"HIDIdleTime"/ { print int($NF / 1000000000); exit }'; }
        for ((waited = 0; $(idle) < 20; waited += 5)); do
            if ((waited >= ${ROT_IDLE_WAIT:-600})); then
                echo "The Mac stayed in use, so mouse and keyboard control was not tested." >&2
                exit 1
            fi
            sleep 5
        done
    fi
    open -n -W --env "ROT_STATE=$STATE/real" --env "ROT_CACHE=$STATE/real-cache" \
        --env "ROT_CONTROL_TARGET=$STATE/Rot Practice.app" --env "ROT_CONTROL_RECORD=$STATE/received.txt" \
        --env "ROT_SMOKE_SAVE_SCREEN=${ROT_SMOKE_SAVE_SCREEN:-}" --env "ROT_SMOKE_QUESTIONS=${ROT_SMOKE_QUESTIONS:-}" --stdout "$STATE/real.log" --stderr "$STATE/real.err" \
        "$ROOT/.build/apps/debug/Rot.app" --args --smoke-headless "$ROOT/.build/smoke" "${1#--}"
    cat "$STATE/real.log"
    grep -q '^SMOKE PASSED' "$STATE/real.log"
    exit
fi

ROT_STATE="$STATE/interface" ROT_CACHE="$STATE/interface-cache" \
    "$APP" --smoke-headless "$PICTURES" interface

