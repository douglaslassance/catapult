#!/bin/bash
# build_cargo.sh builds a Rust binary with cargo for the OS it runs on and
# packages it, as build.sh does for a Swift app:
#
#   macOS    the .app in a notarized .dmg, and in a .tar.gz for updaters
#   Windows  an .msi installing the .exe, both Authenticode signed when WINDOWS_CERTIFICATE is set
#   Linux    the binary in a .tar.gz
#
# cargo builds build.executable (from build.package, when set) for the target
# triple, with the release version in CATAPULT_VERSION for the app to stamp
# itself with. Windows and Linux need build.platform = "desktop". The MSI comes
# from wix/cargo.wxs and WiX 3.14, as tauri build makes one, with build.windows_icon
# as its icon. Artifacts land in dist/ as ${slug}-${version}-${target}.<ext>, each
# next to its .sha256.
#
# Usage: build_cargo.sh [version]

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh"

if [ "$CATAPULT_BUILD_KIND" != "cargo" ]; then
    echo "❌ build_cargo.sh requires [build] kind = \"cargo\" in catapult.toml"
    exit 1
fi
if [ "$CATAPULT_HOST_OS" != "macos" ] && [ "$CATAPULT_BUILD_PLATFORM" != "desktop" ]; then
    echo "❌ A macOS cargo app builds on a Mac. Set build.platform = \"desktop\" to build on Windows and Linux too."
    exit 1
fi

cd "$CATAPULT_APP_ROOT"

VERSION="$(catapult_version "${1:-}" 0.0.0)"
APP_NAME="$CATAPULT_APP_NAME"
SLUG="$CATAPULT_APP_SLUG"
TARGET="$CATAPULT_BUILD_TARGET_TRIPLE"
EXECUTABLE="$CATAPULT_BUILD_EXECUTABLE"
BUILD_DIR="$CATAPULT_BUILD_DIR"
DIST_DIR="$CATAPULT_DIST_DIR"
BASENAME="${SLUG}-${VERSION}-${TARGET}"

# Builds the executable for TARGET and prints where cargo put it.
cargo_build() {
    local args=(build --release --locked --target "$TARGET" --bin "$EXECUTABLE") target_dir suffix=""
    if [ -n "${CATAPULT_BUILD_PACKAGE:-}" ]; then
        args+=(--package "$CATAPULT_BUILD_PACKAGE")
    fi
    # A fresh runner lacks the toolchain a rust-toolchain.toml pins, and the target.
    if command -v rustup >/dev/null 2>&1; then
        echo "🦀 Installing the Rust toolchain and ${TARGET}..." >&2
        rustup toolchain install --no-self-update --no-update >&2
        rustup target add "$TARGET" >&2
        echo "" >&2
    fi
    echo "📦 Building ${EXECUTABLE}..." >&2
    if [ "$CATAPULT_HOST_OS" = "macos" ]; then
        CATAPULT_VERSION="$VERSION" MACOSX_DEPLOYMENT_TARGET="$CATAPULT_APP_MIN_MACOS" cargo "${args[@]}" >&2
    else
        CATAPULT_VERSION="$VERSION" cargo "${args[@]}" >&2
    fi
    echo "" >&2
    # The target folder may be moved by CARGO_TARGET_DIR or a cargo config, so cargo says where it is.
    target_dir=$(cargo metadata --format-version 1 --no-deps |
        "$CATAPULT_PYTHON" -c "import json,sys; print(json.load(sys.stdin)['target_directory'])" | tr -d '\r')
    if [ "$CATAPULT_HOST_OS" = "windows" ]; then
        target_dir="$(cygpath -u "$target_dir")"
        suffix=".exe"
    fi
    local binary="${target_dir}/${TARGET}/release/${EXECUTABLE}${suffix}"
    if [ ! -f "$binary" ]; then
        echo "❌ Binary not found: $binary" >&2
        exit 1
    fi
    printf '%s' "$binary"
}

build_macos() {
    local binary dmg="${BASENAME}.dmg" archive="${BASENAME}.tar.gz" app_path="${BUILD_DIR}/${APP_NAME}.app" icon_name

    echo "🎨 Generating AppIcon.icns..."
    "${SCRIPT_DIR}/icon.sh"
    echo ""

    binary="$(cargo_build)"

    echo "📱 Creating app bundle..."
    mkdir -p "${app_path}/Contents/MacOS" "${app_path}/Contents/Resources"
    cp "$binary" "${app_path}/Contents/MacOS/${EXECUTABLE}"
    chmod +x "${app_path}/Contents/MacOS/${EXECUTABLE}"
    cp "${BUILD_DIR}/AppIcon.icns" "${app_path}/Contents/Resources/"
    # The compiled asset catalogue, where an adaptive icon keeps its light, dark and tinted appearances.
    [ -f "${BUILD_DIR}/Assets.car" ] && cp "${BUILD_DIR}/Assets.car" "${app_path}/Contents/Resources/"
    [ -f LICENSE ] && cp LICENSE "${app_path}/Contents/Resources/"
    [ -d Licenses ] && cp -R Licenses "${app_path}/Contents/Resources/"

    "$CATAPULT_PYTHON" "${SCRIPT_DIR}/render_plist.py" "$CATAPULT_CONFIG" \
        --kind direct --version "$VERSION" \
        --out "${app_path}/Contents/Info.plist"

    # Without Assets.car macOS falls back to CFBundleIconFile, and the icon never follows light and dark.
    icon_name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconName" \
        "${app_path}/Contents/Info.plist" 2>/dev/null || true)
    if [ -n "$icon_name" ] && [ ! -f "${app_path}/Contents/Resources/Assets.car" ]; then
        echo "❌ Info.plist declares CFBundleIconName=${icon_name}, but the bundle" >&2
        echo "   has no Contents/Resources/Assets.car to find it in." >&2
        echo "   Build the asset catalogue to ${BUILD_DIR}/Assets.car, or drop" >&2
        echo "   CFBundleIconName from [plist.extras] if the icon is only an .icns." >&2
        exit 1
    fi

    echo "APPL????" >"${app_path}/Contents/PkgInfo"

    # Extended attributes copied in with the icons make codesign refuse the bundle.
    xattr -cr "$app_path"

    if [ -n "${APPLE_SIGNING_IDENTITY:-}" ]; then
        echo "🔏 Code signing with Developer ID..."
        codesign --force --sign "$APPLE_SIGNING_IDENTITY" \
            --entitlements "$CATAPULT_BUILD_ENTITLEMENTS_DIRECT" \
            --options runtime --timestamp \
            "${app_path}"
    else
        echo "🔏 Code signing with ad-hoc identity (local build)..."
        codesign --force --sign - --entitlements "$CATAPULT_BUILD_ENTITLEMENTS_DIRECT" \
            "${app_path}" || echo "⚠️  Code signing skipped"
    fi
    echo "✅ App bundle created"
    echo ""

    catapult_make_dmg "$app_path" "${DIST_DIR}/${dmg}"
    catapult_notarize "${DIST_DIR}/${dmg}"

    # Notarizing the DMG notarized the app inside it, so the app takes its own ticket for updaters that unpack it offline.
    if [ -n "${NOTARIZATION_KEY:-}" ]; then
        xcrun stapler staple "$app_path" || echo "⚠️  Could not staple ${APP_NAME}.app, so Gatekeeper checks it online"
        echo ""
    fi

    echo "🗜️  Archiving ${APP_NAME}.app for updaters..."
    # COPYFILE_DISABLE keeps macOS tar from adding AppleDouble files beside the bundle's.
    COPYFILE_DISABLE=1 tar -czf "${DIST_DIR}/${archive}" -C "$BUILD_DIR" "${APP_NAME}.app"
    echo ""

    # After stapling, which modifies the DMG.
    echo "🔐 Generating checksums..."
    catapult_checksum "${DIST_DIR}/${dmg}"
    catapult_checksum "${DIST_DIR}/${archive}"
    echo ""
}

# The WiX tools tauri build fetches for a Tauri MSI, checked against the same digest.
WIX_URL="https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314-binaries.zip"
WIX_SHA256="6ac824e1642d6f7277d0ed7ea09411a508f6116ba6fae0aa5f2c7daa2ff43d31"

# Downloads WiX into the build folder, once, and prints where it is.
fetch_wix() {
    local dir="${BUILD_DIR}/wix" found
    if [ ! -f "${dir}/candle.exe" ]; then
        echo "⬇️  Downloading WiX 3.14..." >&2
        rm -rf "$dir"
        mkdir -p "$dir"
        curl -fsSL -o "${dir}/wix.zip" "$WIX_URL"
        found="$(sha256sum "${dir}/wix.zip" | cut -d' ' -f1)"
        if [ "$found" != "$WIX_SHA256" ]; then
            echo "❌ The WiX download does not match its checksum (got ${found})" >&2
            exit 1
        fi
        (cd "$dir" && "$CATAPULT_PYTHON" -m zipfile -e wix.zip .)
        echo "" >&2
    fi
    printf '%s' "$dir"
}

# The MSI architecture of TARGET.
msi_arch() {
    case "$TARGET" in
        x86_64-*) echo x64 ;;
        aarch64-*) echo arm64 ;;
        i686-*) echo x86 ;;
        *)
            echo "❌ No MSI architecture for ${TARGET}" >&2
            exit 1
            ;;
    esac
}

build_windows() {
    local binary msi="${BASENAME}.msi" staged="${BUILD_DIR}/${EXECUTABLE}.exe" wix arch upgrade_code
    local manufacturer="${CATAPULT_APP_PUBLISHER:-}" icon="${CATAPULT_BUILD_WINDOWS_ICON:-}" defines=()
    local work="${BUILD_DIR}/msi" signing=""
    if [ -n "${WINDOWS_CERTIFICATE:-}" ] && [ -n "${WINDOWS_CERTIFICATE_PASSWORD:-}" ]; then
        signing=1
    fi

    binary="$(cargo_build)"
    cp "$binary" "$staged"
    if [ -n "$signing" ]; then
        catapult_sign_windows "$staged"
    else
        echo "⚠️  Authenticode signing skipped (WINDOWS_CERTIFICATE not set)"
        echo ""
    fi

    wix="$(fetch_wix)"
    arch="$(msi_arch)"
    # Named as tauri build names them, so an app moving from Tauri keeps its upgrades and its publisher.
    upgrade_code="$("$CATAPULT_PYTHON" -c 'import sys, uuid; print(uuid.uuid5(uuid.NAMESPACE_DNS, sys.argv[1] + ".exe.app.x64"))' "$APP_NAME" | tr -d '\r')"
    if [ -z "$manufacturer" ]; then
        manufacturer="$(echo "$CATAPULT_APP_BUNDLE_ID" | cut -d. -f2)"
    fi
    # An MSI version is numbers only, so a pre-release installs as its release would.
    defines=(
        "-dProductName=${APP_NAME}"
        "-dManufacturer=${manufacturer}"
        "-dVersion=${VERSION%%[-+]*}"
        "-dUpgradeCode=${upgrade_code}"
        "-dExecutable=$(cygpath -w "$staged")"
        "-dExecutableName=${EXECUTABLE}"
        "-dBundleId=${CATAPULT_APP_BUNDLE_ID}"
    )
    if [ -n "$icon" ]; then
        defines+=("-dIcon=$(cygpath -w "${CATAPULT_APP_ROOT}/${icon}")")
    else
        echo "⚠️  build.windows_icon is not set, so the installer and its shortcuts have no icon"
    fi
    if [ -n "${CATAPULT_APP_HOMEPAGE:-}" ]; then
        defines+=("-dHomepage=${CATAPULT_APP_HOMEPAGE}")
    fi

    echo "📦 Making ${msi}..."
    rm -rf "$work"
    mkdir -p "$work"
    # Git Bash would rewrite WiX's arguments as paths, so conversion is off and the paths are converted by hand.
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "${wix}/candle.exe" -nologo -arch "$arch" "${defines[@]}" \
        -out "$(cygpath -w "${work}/cargo.wixobj")" "$(cygpath -w "${SCRIPT_DIR}/wix/cargo.wxs")"
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "${wix}/light.exe" -nologo -spdb -ext WixUIExtension -cultures:en-us \
        -out "$(cygpath -w "${DIST_DIR}/${msi}")" "$(cygpath -w "${work}/cargo.wixobj")"
    echo ""

    if [ -n "$signing" ]; then
        catapult_sign_windows "${DIST_DIR}/${msi}"
    fi

    catapult_checksum "${DIST_DIR}/${msi}"
    echo ""
}

build_linux() {
    local binary archive="${BASENAME}.tar.gz"
    binary="$(cargo_build)"
    cp "$binary" "${BUILD_DIR}/${EXECUTABLE}"
    chmod +x "${BUILD_DIR}/${EXECUTABLE}"

    echo "🗜️  Archiving ${EXECUTABLE}..."
    tar -czf "${DIST_DIR}/${archive}" -C "$BUILD_DIR" "$EXECUTABLE"
    echo ""

    catapult_checksum "${DIST_DIR}/${archive}"
    echo ""
}

echo "🔨 Building ${APP_NAME} v${VERSION} (cargo, ${TARGET})"
echo ""

rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}" "${DIST_DIR}"
rm -f "${DIST_DIR}/${BASENAME}".*

case "$CATAPULT_HOST_OS" in
    macos) build_macos ;;
    windows) build_windows ;;
    linux) build_linux ;;
    *)
        echo "❌ Cargo builds run on macOS, Windows or Linux (got $(uname -s))"
        exit 1
        ;;
esac

echo "✅ Build complete!"
echo ""
echo "Files created in ${DIST_DIR}/:"
ls -lh "${DIST_DIR}/${BASENAME}".* | awk '{print "  " $9 " (" $5 ")"}'
