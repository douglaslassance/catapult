#!/bin/bash
# Loads catapult.toml from the current working directory into CATAPULT_* env vars,
# and moves into the app root.
# Source this from any sibling script as:
#   source "$(dirname "$0")/config.sh"
#
# Derived identity strings (signing identities, derived bundle IDs, etc.)
# are computed here, after the python loader has run.

set -e

CATAPULT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# App repo root = current working directory. All paths in catapult.toml are
# resolved relative to it, or to the target's app.path when it has [targets].
CATAPULT_APP_ROOT="${CATAPULT_APP_ROOT:-$(pwd)}"
CATAPULT_CONFIG="${CATAPULT_CONFIG:-${CATAPULT_APP_ROOT}/catapult.toml}"

if [ ! -f "$CATAPULT_CONFIG" ]; then
    echo "❌ catapult: $CATAPULT_CONFIG not found" >&2
    exit 1
fi
CATAPULT_CONFIG="$(cd "$(dirname "$CATAPULT_CONFIG")" && pwd)/$(basename "$CATAPULT_CONFIG")"
CATAPULT_CONFIG_DIR="$(dirname "$CATAPULT_CONFIG")"

# Optional .env beside catapult.toml for local secrets. `set -a` auto-exports
# every assignment so subprocesses (notably python helpers like
# render_plist.py) see the values.
if [ -f "${CATAPULT_CONFIG_DIR}/.env" ]; then
    set -a
    # shellcheck source=/dev/null
    source "${CATAPULT_CONFIG_DIR}/.env"
    set +a
fi

# The OS this runs on. Desktop builds can only produce artifacts for it.
case "$(uname -s)" in
    Darwin) CATAPULT_HOST_OS=macos ;;
    Linux) CATAPULT_HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) CATAPULT_HOST_OS=windows ;;
    *) CATAPULT_HOST_OS=unknown ;;
esac
export CATAPULT_HOST_OS

# Windows runners may only have `python`, so every script uses the interpreter resolved here.
if [ -z "${CATAPULT_PYTHON:-}" ]; then
    if python3 --version >/dev/null 2>&1; then
        CATAPULT_PYTHON=python3
    else
        CATAPULT_PYTHON=python
    fi
fi
export CATAPULT_PYTHON

# Load TOML into env. CATAPULT_TARGET picks one of its [targets], if any.
CATAPULT_EXPORTS="$("$CATAPULT_PYTHON" "${CATAPULT_DIR}/parse_config.py" "$CATAPULT_CONFIG")" || exit 1
eval "$CATAPULT_EXPORTS"

if [ -n "${CATAPULT_APP_PATH:-}" ]; then
    CATAPULT_APP_ROOT="${CATAPULT_CONFIG_DIR}/${CATAPULT_APP_PATH}"
fi
cd "$CATAPULT_APP_ROOT"
export CATAPULT_APP_ROOT CATAPULT_CONFIG CATAPULT_TARGET

# Required for any config.
: "${CATAPULT_APP_NAME:?app.name required in catapult.toml}"
: "${CATAPULT_APP_SLUG:?app.slug required in catapult.toml}"

# A config without [build] only publishes (release notes, GitHub releases), so nothing below applies to it.
if [ -n "${CATAPULT_HAS_BUILD:-}" ]; then
    # On Android, bundle_id is the applicationId.
    : "${CATAPULT_APP_BUNDLE_ID:?app.bundle_id required in catapult.toml}"

    # Build kind: "swift" (default), "tauri", "cargo", "xcodeproj", "gradle", or "compose"
    CATAPULT_BUILD_KIND="${CATAPULT_BUILD_KIND:-swift}"
    case "$CATAPULT_BUILD_KIND" in
        swift | tauri | cargo | xcodeproj | gradle | compose) ;;
        *)
            echo "❌ catapult: build.kind must be 'swift', 'tauri', 'cargo', 'xcodeproj', 'gradle', or 'compose' (got '$CATAPULT_BUILD_KIND')" >&2
            exit 1
            ;;
    esac

    # Compose apps build on macOS, Windows and Linux alike, so their platform is "desktop".
    if [ "$CATAPULT_BUILD_KIND" = "compose" ] && [ -z "${CATAPULT_BUILD_PLATFORMS:-}" ]; then
        CATAPULT_BUILD_PLATFORM="${CATAPULT_BUILD_PLATFORM:-desktop}"
    fi

    # Platforms: "macos" (default), "ios", or "android". `platform` names one;
    # `platforms` lists several that release together under one version, such as a
    # Tauri mobile app on iOS and Android. A script that serves one platform sets
    # CATAPULT_PLATFORM before sourcing this file, which selects it from the list.
    CATAPULT_BUILD_PLATFORMS="${CATAPULT_BUILD_PLATFORMS:-${CATAPULT_BUILD_PLATFORM:-macos}}"
    for p in $CATAPULT_BUILD_PLATFORMS; do
        case "$p" in
            macos | ios | android | desktop) ;;
            *)
                echo "❌ catapult: build.platform must be 'macos', 'ios', 'android', or 'desktop' (got '$p')" >&2
                exit 1
                ;;
        esac
    done
    if [ -n "${CATAPULT_PLATFORM:-}" ]; then
        case " $CATAPULT_BUILD_PLATFORMS " in
            *" $CATAPULT_PLATFORM "*) CATAPULT_BUILD_PLATFORM="$CATAPULT_PLATFORM" ;;
            *)
                echo "❌ catapult: this app does not ship on '$CATAPULT_PLATFORM' (build.platforms: $CATAPULT_BUILD_PLATFORMS)" >&2
                exit 1
                ;;
        esac
    else
        CATAPULT_BUILD_PLATFORM="${CATAPULT_BUILD_PLATFORMS%% *}"
    fi

    # iOS builds go through Xcode, either a project of the app's own or the one
    # Tauri generates, and ship only via the appstore channel. Android builds go
    # through Gradle, the same way, and ship only via the play channel.
    if [ "$CATAPULT_BUILD_PLATFORM" = "ios" ] && [ "$CATAPULT_BUILD_KIND" != "xcodeproj" ] && [ "$CATAPULT_BUILD_KIND" != "tauri" ]; then
        echo "❌ catapult: build.platform = 'ios' requires build.kind = 'xcodeproj' or 'tauri'" >&2
        exit 1
    fi
    if [ "$CATAPULT_BUILD_PLATFORM" = "android" ] && [ "$CATAPULT_BUILD_KIND" != "gradle" ] && [ "$CATAPULT_BUILD_KIND" != "tauri" ]; then
        echo "❌ catapult: build.platform = 'android' requires build.kind = 'gradle' or 'tauri'" >&2
        exit 1
    fi
    if [ "$CATAPULT_BUILD_KIND" = "gradle" ] && [ "$CATAPULT_BUILD_PLATFORM" != "android" ]; then
        echo "❌ catapult: build.kind = 'gradle' requires build.platform = 'android'" >&2
        exit 1
    fi
    # Desktop builds run once per host (macOS, Windows and Linux). Compose always does, Tauri and Cargo opt in.
    case "$CATAPULT_BUILD_PLATFORM/$CATAPULT_BUILD_KIND" in
        desktop/compose | desktop/tauri | desktop/cargo) ;;
        desktop/*)
            echo "❌ catapult: build.platform = 'desktop' requires build.kind = 'compose', 'tauri' or 'cargo'" >&2
            exit 1
            ;;
    esac
    if [ "$CATAPULT_BUILD_KIND" = "compose" ] && [ "$CATAPULT_BUILD_PLATFORM" != "desktop" ]; then
        echo "❌ catapult: build.kind = 'compose' requires build.platform = 'desktop'" >&2
        exit 1
    fi
    if [ "$CATAPULT_BUILD_KIND" = "cargo" ] && [ "$CATAPULT_BUILD_PLATFORM" != "macos" ] && [ "$CATAPULT_BUILD_PLATFORM" != "desktop" ]; then
        echo "❌ catapult: build.kind = 'cargo' requires build.platform = 'macos' or 'desktop'" >&2
        exit 1
    fi

    # Apple signing identities are derived from these, so only Apple targets need them (a desktop build is one on a Mac).
    if [ "$CATAPULT_BUILD_PLATFORM" != "android" ] && { [ "$CATAPULT_BUILD_PLATFORM" != "desktop" ] || [ "$CATAPULT_HOST_OS" = "macos" ]; }; then
        : "${CATAPULT_APP_TEAM_ID:?app.team_id required in catapult.toml}"
        : "${CATAPULT_APP_DEVELOPER:?app.developer required in catapult.toml}"
    fi

    # macOS SPM/Tauri required fields. The Xcode project supplies these itself for
    # xcodeproj builds and Tauri mobile builds, so they're only required for the
    # hand-assembled macOS kinds.
    if [ "$CATAPULT_BUILD_PLATFORM" = "macos" ] && { [ "$CATAPULT_BUILD_KIND" = "swift" ] || [ "$CATAPULT_BUILD_KIND" = "tauri" ]; }; then
        : "${CATAPULT_APP_MIN_MACOS:?app.min_macos required in catapult.toml}"
        : "${CATAPULT_BUILD_ARCH:?build.arch required in catapult.toml}"
        : "${CATAPULT_BUILD_TARGET_TRIPLE:?build.target_triple required in catapult.toml}"
    fi

    # Cargo builds for the target triple alone, so it needs no arch. A desktop build derives it from the host below.
    if [ "$CATAPULT_BUILD_KIND" = "cargo" ] && [ "$CATAPULT_BUILD_PLATFORM" = "macos" ]; then
        : "${CATAPULT_APP_MIN_MACOS:?app.min_macos required in catapult.toml}"
        : "${CATAPULT_BUILD_TARGET_TRIPLE:?build.target_triple required in catapult.toml}"
    fi

    # Swift-only required fields
    if [ "$CATAPULT_BUILD_KIND" = "swift" ]; then
        : "${CATAPULT_BUILD_SWIFT_TARGET:?build.swift_target required for swift builds}"
    fi

    # Tauri-only fields
    if [ "$CATAPULT_BUILD_KIND" = "tauri" ]; then
        CATAPULT_BUILD_PACKAGE_MANAGER="${CATAPULT_BUILD_PACKAGE_MANAGER:-npm}"
        CATAPULT_BUILD_TAURI_DIR="${CATAPULT_BUILD_TAURI_DIR:-src-tauri}"
        CATAPULT_BUILD_FRONTEND_BUILD="${CATAPULT_BUILD_FRONTEND_BUILD:-${CATAPULT_BUILD_PACKAGE_MANAGER} run build}"
        case "$CATAPULT_BUILD_PACKAGE_MANAGER" in
            npm | pnpm | bun | yarn) ;;
            *)
                echo "❌ catapult: build.package_manager must be npm/pnpm/bun/yarn" >&2
                exit 1
                ;;
        esac
        # The Gradle project `tauri android init` generates writes a universal bundle here.
        if [ "$CATAPULT_BUILD_PLATFORM" = "android" ]; then
            CATAPULT_BUILD_BUNDLE="${CATAPULT_BUILD_BUNDLE:-${CATAPULT_BUILD_TAURI_DIR}/gen/android/app/build/outputs/bundle/universalRelease/app-universal-release.aab}"
            export CATAPULT_BUILD_BUNDLE
        fi
    fi

    # xcodeproj fields (iOS today). Drives `xcodebuild archive` / `-exportArchive`.
    if [ "$CATAPULT_BUILD_KIND" = "xcodeproj" ]; then
        : "${CATAPULT_BUILD_SCHEME:?build.scheme required for xcodeproj builds}"
        if [ -z "${CATAPULT_BUILD_PROJECT:-}" ] && [ -z "${CATAPULT_BUILD_WORKSPACE:-}" ]; then
            echo "❌ catapult: build.project or build.workspace required for xcodeproj builds" >&2
            exit 1
        fi
        CATAPULT_BUILD_CONFIGURATION="${CATAPULT_BUILD_CONFIGURATION:-Release}"
    fi

    # gradle fields (Android). Drives `./gradlew :<module>:<task>`; the app's own
    # Gradle config owns signing, so a release build must come out signed.
    if [ "$CATAPULT_BUILD_KIND" = "gradle" ]; then
        CATAPULT_BUILD_MODULE="${CATAPULT_BUILD_MODULE:-app}"
        CATAPULT_BUILD_TASK="${CATAPULT_BUILD_TASK:-bundleRelease}"
        CATAPULT_BUILD_BUNDLE="${CATAPULT_BUILD_BUNDLE:-${CATAPULT_BUILD_MODULE}/build/outputs/bundle/release/${CATAPULT_BUILD_MODULE}-release.aab}"
        export CATAPULT_BUILD_MODULE CATAPULT_BUILD_TASK CATAPULT_BUILD_BUNDLE
    fi

    # Desktop fields. Neither jpackage nor a Tauri bundle cross-builds, so the target triple names the host unless set.
    if [ "$CATAPULT_BUILD_PLATFORM" = "desktop" ]; then
        if [ "$CATAPULT_HOST_OS" = "macos" ]; then
            : "${CATAPULT_APP_MIN_MACOS:?app.min_macos required in catapult.toml}"
        fi
        if [ -z "${CATAPULT_BUILD_TARGET_TRIPLE:-}" ]; then
            case "${CATAPULT_HOST_OS}/$(uname -m)" in
                macos/arm64) CATAPULT_BUILD_TARGET_TRIPLE="aarch64-apple-darwin" ;;
                macos/x86_64) CATAPULT_BUILD_TARGET_TRIPLE="x86_64-apple-darwin" ;;
                linux/x86_64) CATAPULT_BUILD_TARGET_TRIPLE="x86_64-unknown-linux-gnu" ;;
                linux/aarch64) CATAPULT_BUILD_TARGET_TRIPLE="aarch64-unknown-linux-gnu" ;;
                windows/x86_64) CATAPULT_BUILD_TARGET_TRIPLE="x86_64-pc-windows-msvc" ;;
                *)
                    echo "❌ catapult: cannot derive build.target_triple on $(uname -s) $(uname -m); set it in catapult.toml" >&2
                    exit 1
                    ;;
            esac
        fi
        export CATAPULT_BUILD_TARGET_TRIPLE
    fi
fi

# compose fields
if [ "$CATAPULT_BUILD_KIND" = "compose" ]; then
    CATAPULT_BUILD_GRADLE_MODULE="${CATAPULT_BUILD_GRADLE_MODULE:-composeApp}"
    CATAPULT_BUILD_LINUX_ICON="${CATAPULT_BUILD_LINUX_ICON:-${CATAPULT_BUILD_GRADLE_MODULE}/icons/icon.png}"
    export CATAPULT_BUILD_GRADLE_MODULE CATAPULT_BUILD_LINUX_ICON CATAPULT_BUILD_ICON_ASSETS
fi

# Defaults
CATAPULT_BUILD_ICON="${CATAPULT_BUILD_ICON:-Sources/App/Resources/AppIcon.png}"
CATAPULT_BUILD_ASSETS="${CATAPULT_BUILD_ASSETS:-Sources/App/Resources/Assets.xcassets}"
CATAPULT_BUILD_ENTITLEMENTS_DIRECT="${CATAPULT_BUILD_ENTITLEMENTS_DIRECT:-${CATAPULT_APP_NAME}.entitlements}"
CATAPULT_BUILD_ENTITLEMENTS_APPSTORE="${CATAPULT_BUILD_ENTITLEMENTS_APPSTORE:-${CATAPULT_APP_NAME}-appstore.entitlements}"
CATAPULT_BUILD_PROVISIONING_PROFILE="${CATAPULT_BUILD_PROVISIONING_PROFILE:-${CATAPULT_APP_NAME}.provisionprofile}"
# Executable name inside the .app — defaults to app.name. Override when the
# compiled binary name differs (e.g. trotter has APP_NAME=Trotter but the
# binary in .build/release is "trotter").
CATAPULT_BUILD_EXECUTABLE="${CATAPULT_BUILD_EXECUTABLE:-${CATAPULT_APP_NAME}}"
# Release tags are "<tag_prefix><version>", so several apps can release from one
# repo (e.g. "desktop-1.2.0" and "mobile-1.0.0"). Empty means bare version tags.
CATAPULT_APP_TAG_PREFIX="${CATAPULT_APP_TAG_PREFIX:-}"

# Derived identities
export CATAPULT_APP_SIGNING_IDENTITY_APPSTORE="Apple Distribution: ${CATAPULT_APP_DEVELOPER} (${CATAPULT_APP_TEAM_ID})"
export CATAPULT_APP_SIGNING_IDENTITY_INSTALLER="3rd Party Mac Developer Installer: ${CATAPULT_APP_DEVELOPER} (${CATAPULT_APP_TEAM_ID})"
export CATAPULT_APP_BUNDLE_ID_RESOURCES="${CATAPULT_APP_BUNDLE_ID}.resources"

if [ "$CATAPULT_BUILD_KIND" = "swift" ]; then
    export CATAPULT_APP_RESOURCE_BUNDLE_NAME="${CATAPULT_APP_NAME}_${CATAPULT_BUILD_SWIFT_TARGET}.bundle"
fi

# Paths
export CATAPULT_DIST_DIR="${CATAPULT_APP_ROOT}/dist"
export CATAPULT_BUILD_DIR="${CATAPULT_APP_ROOT}/build"
export CATAPULT_BUILD_DIR_APPSTORE="${CATAPULT_APP_ROOT}/build-appstore"

# Provisioning profile full path
case "$CATAPULT_BUILD_PROVISIONING_PROFILE" in
    /*) ;;
    ~*) CATAPULT_BUILD_PROVISIONING_PROFILE="${CATAPULT_BUILD_PROVISIONING_PROFILE/#\~/$HOME}" ;;
    *) CATAPULT_BUILD_PROVISIONING_PROFILE="${HOME}/Library/MobileDevice/Provisioning Profiles/${CATAPULT_BUILD_PROVISIONING_PROFILE}" ;;
esac
export CATAPULT_BUILD_PROVISIONING_PROFILE

export CATAPULT_BUILD_KIND CATAPULT_BUILD_EXECUTABLE CATAPULT_APP_TAG_PREFIX
export CATAPULT_BUILD_PLATFORM CATAPULT_BUILD_PLATFORMS CATAPULT_BUILD_CONFIGURATION
export CATAPULT_BUILD_ICON CATAPULT_BUILD_ASSETS
export CATAPULT_BUILD_ICON_COMMAND
export CATAPULT_BUILD_ENTITLEMENTS_DIRECT CATAPULT_BUILD_ENTITLEMENTS_APPSTORE
export CATAPULT_BUILD_PACKAGE_MANAGER CATAPULT_BUILD_TAURI_DIR CATAPULT_BUILD_FRONTEND_BUILD
export CATAPULT_BUILD_PACKAGE

# Runs the app's Tauri CLI through its package manager.
catapult_tauri() {
    case "$CATAPULT_BUILD_PACKAGE_MANAGER" in
        bun) bun run tauri "$@" ;;
        pnpm) pnpm tauri "$@" ;;
        yarn) yarn tauri "$@" ;;
        npm) npm run tauri -- "$@" ;;
    esac
}

catapult_install_dependencies() {
    case "$CATAPULT_BUILD_PACKAGE_MANAGER" in
        bun) bun install ;;
        pnpm) pnpm install ;;
        yarn) yarn install ;;
        npm) npm install ;;
    esac
}

# Writes <file>.sha256 naming the file alone, so `shasum -c` checks it beside its download.
catapult_checksum() {
    local file="$1" sum=(sha256sum)
    command -v shasum >/dev/null 2>&1 && sum=(shasum -a 256)
    (cd "$(dirname "$file")" && "${sum[@]}" "$(basename "$file")") >"${file}.sha256"
    cat "${file}.sha256"
}

# Builds a compressed DMG holding the app and an /Applications link, signed with Developer ID when there is one.
catapult_make_dmg() {
    local app="$1" dmg="$2" volname mount temp size_mb
    echo "💿 Creating DMG..."
    rm -f "$dmg"
    volname="${CATAPULT_DMG_VOLUME_NAME:-$CATAPULT_APP_NAME}"
    mount="/tmp/${CATAPULT_APP_SLUG}-dmg-$$"
    temp="/tmp/${CATAPULT_APP_SLUG}-temp-$$.dmg"
    # A bundled runtime can run to hundreds of MB, so the image is sized from the app plus HFS+ headroom.
    size_mb=$(($(du -sm "$app" | cut -f1) * 6 / 5 + 50))
    mkdir -p "$mount"
    hdiutil create -size "${size_mb}m" -fs HFS+ -volname "$volname" "$temp" -quiet
    hdiutil attach "$temp" -nobrowse -noverify -noautoopen -mountpoint "$mount" -quiet
    ditto "$app" "${mount}/${CATAPULT_APP_NAME}.app"
    ln -sf /Applications "${mount}/Applications"
    hdiutil detach "$mount" -quiet
    hdiutil convert "$temp" -format UDZO -imagekey zlib-level=9 -o "$dmg" -quiet
    rm -f "$temp"
    rmdir "$mount"
    echo "✅ DMG created"
    echo ""

    if [ -n "${APPLE_SIGNING_IDENTITY:-}" ]; then
        echo "🔏 Signing DMG..."
        codesign --force --sign "$APPLE_SIGNING_IDENTITY" "$dmg"
        echo ""
    fi
}

# Notarizes and staples a DMG with the App Store Connect API key, or skips it when the key is not set.
catapult_notarize() {
    local dmg="$1" key_file submit_output submission_id wait_output status
    if [ -z "${NOTARIZATION_KEY_ID:-}" ] || [ -z "${NOTARIZATION_ISSUER_ID:-}" ] || [ -z "${NOTARIZATION_KEY:-}" ]; then
        echo "⚠️  Notarization skipped (credentials not set)"
        echo ""
        return
    fi

    echo "📝 Submitting for notarization..."
    key_file=$(mktemp /tmp/notarization_XXXXXX)
    echo "$NOTARIZATION_KEY" | base64 --decode >"$key_file"

    submit_output=$(xcrun notarytool submit "$dmg" \
        --key "$key_file" \
        --key-id "$NOTARIZATION_KEY_ID" \
        --issuer "$NOTARIZATION_ISSUER_ID" 2>&1)
    echo "$submit_output"

    submission_id=$(echo "$submit_output" | grep -E '^\s*id:' | head -1 | awk '{print $2}')
    if [ -z "$submission_id" ]; then
        echo "❌ Failed to get submission ID"
        rm -f "$key_file"
        exit 1
    fi
    echo "Submission ID: $submission_id"
    echo ""

    echo "⏳ Waiting for notarization result..."
    wait_output=$(xcrun notarytool wait "$submission_id" \
        --key "$key_file" \
        --key-id "$NOTARIZATION_KEY_ID" \
        --issuer "$NOTARIZATION_ISSUER_ID" 2>&1)
    echo "$wait_output"

    status=$(echo "$wait_output" | grep -E 'status:' | tail -1 | awk '{print $2}')
    if [ "$status" != "Accepted" ]; then
        echo "❌ Notarization failed: ${status}"
        xcrun notarytool log "$submission_id" \
            --key "$key_file" \
            --key-id "$NOTARIZATION_KEY_ID" \
            --issuer "$NOTARIZATION_ISSUER_ID" 2>&1 || true
        rm -f "$key_file"
        exit 1
    fi

    rm -f "$key_file"
    echo "✅ Notarized"
    echo ""

    echo "📎 Stapling..."
    xcrun stapler staple "$dmg"
    echo "✅ Stapled"
    echo ""
}

# signtool ships with the Windows SDK, which rarely puts it on PATH, so the newest x64 build is used.
catapult_find_signtool() {
    if command -v signtool >/dev/null 2>&1; then
        command -v signtool
    else
        ls "/c/Program Files (x86)/Windows Kits/10/bin/"*/x64/signtool.exe 2>/dev/null | sort -V | tail -1
    fi
}

# Authenticode signs an MSI or an .exe with WINDOWS_CERTIFICATE (a base64 .pfx) and its password.
catapult_sign_windows() {
    local file="$1" signtool pfx_dir pfx
    echo "🔏 Signing ${file##*/} with Authenticode..."
    signtool="$(catapult_find_signtool)"
    if [ -z "$signtool" ]; then
        echo "❌ signtool not found. Install the Windows SDK or put signtool on PATH."
        exit 1
    fi
    pfx_dir="$(mktemp -d)"
    pfx="${pfx_dir}/certificate.pfx"
    echo "$WINDOWS_CERTIFICATE" | base64 --decode >"$pfx"
    # Git Bash would rewrite signtool's /flags as paths, so conversion is off and the paths are converted by hand.
    if ! MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$signtool" sign /fd sha256 \
        /f "$(cygpath -w "$pfx")" /p "$WINDOWS_CERTIFICATE_PASSWORD" \
        /tr http://timestamp.digicert.com /td sha256 \
        "$(cygpath -w "$file")"; then
        rm -rf "$pfx_dir"
        echo "❌ signtool could not sign ${file}"
        exit 1
    fi
    rm -rf "$pfx_dir"
    echo "✅ Signed"
    echo ""
}

# The latest of this app's release tags reachable from a revision (HEAD by
# default). Fails when there is none.
# shellcheck disable=SC2120 # catapult_release_notes passes a revision
catapult_latest_tag() {
    if [ -n "$CATAPULT_APP_TAG_PREFIX" ]; then
        git describe --tags --abbrev=0 --match "${CATAPULT_APP_TAG_PREFIX}[0-9]*" "$@" 2>/dev/null
    else
        git describe --tags --abbrev=0 "$@" 2>/dev/null
    fi
}

# A release's notes, the one text every channel but GitHub publishes (TestFlight,
# Play, the Tauri updater and a Sparkle appcast with no release_notes_url): a "- subject" line per commit
# since the previous tag, else the release's last 20, leaving out merges,
# version bumps and the pull request number a squash merge ends its subject with. Only commits touching notes.paths count, else testflight.paths,
# else app.path, all relative to catapult.toml. Run it from the app root.
catapult_release_notes() {
    local version="${1:-}" tag prev paths path prefix
    local range=(-20) pathspecs=()
    tag="${CATAPULT_APP_TAG_PREFIX}${version}"
    if [ -n "$version" ] && git rev-parse -q --verify "refs/tags/${tag}" >/dev/null; then
        prev="$(catapult_latest_tag "${tag}^" || true)"
        if [ -n "$prev" ]; then range=("${prev}..${tag}"); else range=(-20 "$tag"); fi
    fi
    paths="$("$CATAPULT_PYTHON" "${CATAPULT_DIR}/parse_config.py" "$CATAPULT_CONFIG" --list notes.paths)"
    [ -z "$paths" ] && paths="$("$CATAPULT_PYTHON" "${CATAPULT_DIR}/parse_config.py" "$CATAPULT_CONFIG" --list testflight.paths)"
    [ -z "$paths" ] && paths="${CATAPULT_APP_PATH:-.}"
    prefix="$(git -C "$CATAPULT_CONFIG_DIR" rev-parse --show-prefix)"
    while IFS= read -r path; do
        path="${path#./}"
        path="${path%/}"
        [ "$path" = "." ] && path=""
        # :(top) anchors at the repository root, since we are in the app root; ":(top)." matches nothing.
        pathspecs+=(":(top)${prefix}${path}")
    done <<<"$paths"
    git log "${range[@]}" --no-merges --format='- %s' -- "${pathspecs[@]}" |
        grep -v -i -E '^- (Bump|Update) version' | sed -E 's/ \(#[0-9]+\)$//' || true
}

# The version to release: the one given (a version or a full tag), else the
# latest tag's, else the fallback. Always without the tag prefix.
#
#   VERSION="$(catapult_version "${1:-}" 0.0.0)"
catapult_version() {
    local version="${1:-}"
    if [ -z "$version" ]; then
        version="$(catapult_latest_tag || true)"
    fi
    version="${version#"$CATAPULT_APP_TAG_PREFIX"}"
    printf '%s' "${version:-${2:-}}"
}
