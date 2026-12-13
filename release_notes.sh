#!/bin/bash
# release_notes.sh - Print a release's notes as every channel publishes them: the GitHub release,
# TestFlight's "What to Test", Google Play, the Sparkle appcast and the Tauri updater manifest.
# They come from catapult_release_notes in config.sh, the one place to change them.
#
# Usage: release_notes.sh [version]

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh" >&2

cd "$CATAPULT_APP_ROOT"

catapult_release_notes "${1:-}"
