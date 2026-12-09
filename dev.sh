#!/bin/bash
# dev.sh builds a development copy of a Swift or Tauri macOS app with the same
# bundle steps as build.sh, signs it once in build/, installs it to
# /Applications and opens it.
#
# It signs with <SLUG>_SIGNING_IDENTITY (HOLSTER_SIGNING_IDENTITY for holster),
# else the first Apple Development identity in the keychain, else ad hoc, and
# always with the app's direct entitlements, so a sandboxed app runs sandboxed
# in the release's container. There is no DMG, notarization, updater bundle,
# timestamp or hardened runtime.
#
# Usage:  dev.sh [--target name] [--no-launch] [--no-install]
# CONFIG: the configuration to compile, debug (default) or release.

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

INSTALL=1
LAUNCH=1
while [ $# -gt 0 ]; do
    case "$1" in
        --target)
            export CATAPULT_TARGET="$2"
            shift 2
            ;;
        --target=*)
            export CATAPULT_TARGET="${1#*=}"
            shift
            ;;
        --no-launch)
            LAUNCH=0
            shift
            ;;
        --no-install)
            INSTALL=0
            LAUNCH=0
            shift
            ;;
        *)
            echo "❌ dev.sh: unknown argument '$1'" >&2
            exit 1
            ;;
    esac
done

export CATAPULT_DEV_CONFIG="${CONFIG:-debug}"
if [ "$CATAPULT_DEV_CONFIG" != "debug" ] && [ "$CATAPULT_DEV_CONFIG" != "release" ]; then
    echo "❌ dev.sh: CONFIG must be debug or release (got '$CATAPULT_DEV_CONFIG')" >&2
    exit 1
fi

source "${SCRIPT_DIR}/config.sh"

if [ "$CATAPULT_HOST_OS" != "macos" ] ||
    { [ "$CATAPULT_BUILD_KIND" != "swift" ] && [ "$CATAPULT_BUILD_KIND" != "tauri" ]; } ||
    { [ "$CATAPULT_BUILD_PLATFORM" != "macos" ] && [ "$CATAPULT_BUILD_PLATFORM" != "desktop" ]; }; then
    echo "❌ dev.sh builds Swift and Tauri macOS apps, on a Mac" >&2
    exit 1
fi

# A Swift bundle's CFBundleVersion says how far the working copy is from the release it reports.
CATAPULT_DEV_BUILD_NUMBER="$(git describe --tags --dirty --always --match "${CATAPULT_APP_TAG_PREFIX}[0-9]*" 2>/dev/null || echo dev)"
export CATAPULT_DEV_BUILD_NUMBER

"${SCRIPT_DIR}/build.sh"
echo ""

APP="${CATAPULT_BUILD_DIR}/${CATAPULT_APP_NAME}.app"
SIGNING_VARIABLE="$(echo "$CATAPULT_APP_SLUG" | tr '[:lower:]-' '[:upper:]_')_SIGNING_IDENTITY"
IDENTITY="${!SIGNING_VARIABLE:-$(security find-identity -v -p codesigning | awk -F'"' '/"Apple Development: / { print $2; exit }')}"
IDENTITY="${IDENTITY:--}"

echo "🔏 Code signing with ${IDENTITY}..."
sign() {
    codesign --force --sign "$IDENTITY" --timestamp=none "$@"
}
# Nested code first, deepest first, each keeping its own entitlements as in the release.
find "${APP}/Contents" -depth \( \( -type d \( -name "*.framework" -o -name "*.xpc" -o -name "*.app" \) \) \
    -o \( -type f \( -name "*.dylib" -o -name "Autoupdate" \) \) \) -print0 |
    while IFS= read -r -d '' nested; do
        sign --preserve-metadata=entitlements "$nested"
    done
sign --entitlements "$CATAPULT_BUILD_ENTITLEMENTS_DIRECT" "$APP"
codesign --verify --deep --strict "$APP"
echo "✅ Signed ${APP}"

if [ "$INSTALL" = "0" ]; then
    exit 0
fi

INSTALLED="/Applications/${CATAPULT_APP_NAME}.app"
# The bracket keeps the pattern from matching a command line that merely names the path.
RUNNING="/${CATAPULT_APP_NAME}[.]app/Contents/MacOS/"
if pkill -f "$RUNNING"; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -f "$RUNNING" >/dev/null || break
        sleep 0.5
    done
    pkill -KILL -f "$RUNNING" || true
fi
rm -rf "$INSTALLED"
ditto "$APP" "$INSTALLED"
echo "✅ Installed ${INSTALLED}"

if [ "$LAUNCH" = "1" ]; then
    open "$INSTALLED"
fi
