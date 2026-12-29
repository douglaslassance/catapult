#!/bin/bash
# wrap_rustc.sh - Have cargo compile through kache where Tauri runs it from Xcode and Gradle.
# Tauri hands those builds only a few variables, CARGO_ ones among them, so neither RUSTC_WRAPPER nor kache's
# own settings reach them. Runs after kache-action, and applies to the steps that follow.
#
# Usage: wrap_rustc.sh

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -euo pipefail

[ -n "${RUSTC_WRAPPER:-}" ] || { echo "No RUSTC_WRAPPER, so the build cache is off"; exit 0; }

# Named kache, since the cc crate knows its wrappers by name.
wrapper="$RUNNER_TEMP/wrap_rustc/kache"
mkdir -p "${wrapper%/*}"
(
    umask 077
    {
        echo '#!/bin/bash'
        while IFS= read -r name; do
            printf 'export %s=%q\n' "$name" "${!name}"
        done < <(compgen -e | grep -E '^(KACHE_|GITHUB_(ACTIONS|REF|EVENT_NAME|REPOSITORY))')
        printf 'exec %q "$@"\n' "$RUSTC_WRAPPER"
    } >"$wrapper"
)
chmod 700 "$wrapper"
echo "CARGO_BUILD_RUSTC_WRAPPER=$wrapper" >>"$GITHUB_ENV"
