#!/bin/bash
set -euo pipefail
# Build, install to /Applications, then replace the running Rot. Run after every change to the app.
cd "$(dirname "$0")/.."
APP="/Applications/Rot.app"
BUILT="$PWD/.build/apps/debug/Rot.app"
OLD="$PWD/.build/apps/previous-installed.app"
NEW="/Applications/.Rot.new.app"

if [[ -e "$APP" && "$(defaults read "$APP/Contents/Info" CFBundleIdentifier)" != "io.github.agamveerkhurana.rot" ]]; then
    echo "$APP is a different app. Nothing was changed." >&2
    exit 1
fi
./Scripts/build-app.sh debug
rm -rf "$NEW"
trap 'rm -rf "$NEW"' EXIT
ditto "$BUILT" "$NEW"
codesign --verify --deep --strict "$NEW"

# Ask it to quit normally, so it can save its work and close the microphone and local model.
osascript -l JavaScript -e '
ObjC.import("AppKit");
const running = () => $.NSRunningApplication.runningApplicationsWithBundleIdentifier("io.github.agamveerkhurana.rot");
const apps = running();
for (let i = 0; i < apps.count; i++) apps.objectAtIndex(i).terminate;
for (let i = 0; i < 80 && running().count > 0; i++) $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.25));
if (running().count > 0) throw new Error("Rot did not quit. The installed app was not changed.");
' >/dev/null

rm -rf "$OLD"
if [[ -e "$APP" ]]; then mv "$APP" "$OLD"; fi
if ! mv "$NEW" "$APP"; then
    if [[ -e "$OLD" ]]; then mv "$OLD" "$APP"; fi
    exit 1
fi
open "$APP" --args --quiet
echo "Installed and opened $APP"
