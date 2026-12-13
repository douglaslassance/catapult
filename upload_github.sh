#!/bin/bash
# upload_github.sh - Attach a release's artifacts to its GitHub release, creating the release from its tag if needed,
# with the notes every channel publishes.
# Uploads the files given, or every artifact this host built in dist/. The repository is [github] repository,
# else GITHUB_REPOSITORY in Actions, else the one gh finds from the checkout. GH_TOKEN needs contents: write.
#
# Usage: upload_github.sh [version] [file...]

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh"

cd "$CATAPULT_APP_ROOT"

VERSION="$(catapult_version "${1:-}")"
if [ -z "$VERSION" ]; then
    echo "❌ Version required"
    exit 1
fi
shift || true
TAG="${CATAPULT_APP_TAG_PREFIX}${VERSION}"
REPOSITORY="${CATAPULT_GITHUB_REPOSITORY:-${GITHUB_REPOSITORY:-}}"
REPO_ARGS=()
[ -n "$REPOSITORY" ] && REPO_ARGS=(--repo "$REPOSITORY")

if [ $# -eq 0 ]; then
    shopt -s nullglob
    set -- "${CATAPULT_DIST_DIR}/${CATAPULT_APP_SLUG}-${VERSION}-"*
    shopt -u nullglob
fi
FILES=()
for FILE in "$@"; do
    # A Tauri leg's manifest fragment only feeds the merged manifest, and GitHub keeps every asset's SHA-256 itself.
    [[ "$FILE" == *.updater.json || "$FILE" == *.sha256 ]] && continue
    FILES+=("$FILE")
done
if [ ${#FILES[@]} -eq 0 ]; then
    echo "❌ Nothing to upload for ${VERSION} in ${CATAPULT_DIST_DIR}. Run build.sh first."
    exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
    echo "📦 Installing the GitHub CLI..."
    brew install gh
fi

echo "📤 Attaching ${#FILES[@]} files to the GitHub release ${TAG}${REPOSITORY:+ on ${REPOSITORY}}..."
echo ""

if gh release view "$TAG" "${REPO_ARGS[@]}" >/dev/null 2>&1; then
    gh release upload "$TAG" "${FILES[@]}" --clobber "${REPO_ARGS[@]}"
else
    NOTES_FILE="$(mktemp "${TMPDIR:-/tmp}/catapult-notes.XXXXXX")"
    trap 'rm -f "$NOTES_FILE"' EXIT
    catapult_release_notes "$VERSION" >"$NOTES_FILE"
    CREATE_ARGS=(--verify-tag --title "$VERSION" --notes-file "$NOTES_FILE")
    # A SemVer pre-release (1.2.0-rc.1) or a PEP 440 one (0.1.0.dev2, 1.0rc1).
    if [[ "$VERSION" == *-* ]] || echo "$VERSION" | grep -qiE '(alpha|beta|rc|pre|dev|a[0-9]|b[0-9])'; then
        CREATE_ARGS+=(--prerelease)
    fi
    # --verify-tag fails on a tag that is not pushed, rather than tagging the default branch.
    gh release create "$TAG" "${FILES[@]}" "${CREATE_ARGS[@]}" "${REPO_ARGS[@]}"
fi

echo "✅ GitHub release ${TAG} has:"
for FILE in "${FILES[@]}"; do
    echo "  ${FILE##*/}"
done
