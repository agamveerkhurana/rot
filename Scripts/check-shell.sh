#!/bin/bash
set -euo pipefail
# bash -n only parses its first file. Check each entry point separately.
for script in "$@"; do
    bash -n "$script"
done
