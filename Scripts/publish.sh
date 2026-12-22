#!/bin/bash
set -euo pipefail
# Commits the app, without the older companion, notes and audits around it, to the branch "rot" and pushes that to the remote "rot".
# The files, the index and the branch you are on stay as they are.
# Usage: ./Scripts/publish.sh "What changed" [--no-push]
cd "$(dirname "$0")/.."
MESSAGE="${1:?Say what changed}"
GIT_INDEX_FILE="$(mktemp -u "${TMPDIR:-/tmp}/rot-index.XXXXXX")"
export GIT_INDEX_FILE
trap 'rm -f "$GIT_INDEX_FILE"' EXIT
git add -- App Packages Scripts Tests Skills Sidecar evals Package.swift LICENSE .gitignore "Start Rot.command"
put() { git update-index --add --cacheinfo "100644,$(git hash-object -w "$1"),$2"; }
put public/README.md README.md
put public/CONTRIBUTING.md CONTRIBUTING.md
for image in public/images/*; do put "$image" "images/$(basename "$image")"; done
TREE="$(git write-tree)"
if PARENT="$(git rev-parse -q --verify refs/heads/rot)"; then
    COMMIT="$(git commit-tree "$TREE" -p "$PARENT" -m "$MESSAGE")"
else
    COMMIT="$(git commit-tree "$TREE" -m "$MESSAGE")"
fi
git update-ref refs/heads/rot "$COMMIT"
echo "Committed $COMMIT"
[[ "${2:-}" == "--no-push" ]] || git push rot refs/heads/rot:refs/heads/main
