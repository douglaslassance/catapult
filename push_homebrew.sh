#!/bin/bash
# push_homebrew.sh — Update a Homebrew cask in a tap and optionally open a PR.
# Requires [homebrew] section in catapult.toml and a cask.rb template in the app
# repo root (or pointed to via homebrew.cask_template).
#
# Usage: push_homebrew.sh [--pull-request] [version]

PULL_REQUEST=false
ARGS=()
for arg in "$@"; do
    case "$arg" in
        -h | --help)
            sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        --pull-request) PULL_REQUEST=true ;;
        *) ARGS+=("$arg") ;;
    esac
done

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config.sh"

if [ -z "${CATAPULT_HAS_HOMEBREW:-}" ]; then
    echo "❌ [homebrew] section missing from catapult.toml"
    exit 1
fi

cd "$CATAPULT_APP_ROOT"

export GH_TOKEN="${HOMEBREW_TAP_ACCESS_TOKEN:-${GH_TOKEN:-}}"

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

APP_NAME="$CATAPULT_APP_NAME"
SLUG="$CATAPULT_APP_SLUG"
TARGET="$CATAPULT_BUILD_TARGET_TRIPLE"
DIST_DIR="$CATAPULT_DIST_DIR"

BREW_NAME="${CATAPULT_HOMEBREW_CASK_NAME:-$SLUG}"
CASK_TEMPLATE="${CATAPULT_HOMEBREW_CASK_TEMPLATE:-${CATAPULT_APP_ROOT}/cask.rb}"
if [ ! -f "$CASK_TEMPLATE" ]; then
    echo "❌ Cask template not found: $CASK_TEMPLATE"
    exit 1
fi

HOMEBREW_TAP_URL="${HOMEBREW_TAP_URL:-https://github.com/Homebrew/homebrew-cask.git}"
HOMEBREW_REPO=$(echo "$HOMEBREW_TAP_URL" | sed 's|https://github.com/||' | sed 's|\.git$||')
TAP_NAME="${HOMEBREW_REPO/\/homebrew-//}"
CASK_FILE="Casks/${BREW_NAME:0:1}/${BREW_NAME}.rb"

VERSION="$(catapult_version "${ARGS[0]:-}")"
if [ -z "$VERSION" ]; then
    echo -e "${RED}❌ Version required${NC}"
    exit 1
fi

DMG_FILE="${SLUG}-${VERSION}-${TARGET}.dmg"
SHA_FILE="${DMG_FILE}.sha256"

if [ ! -f "${DIST_DIR}/${SHA_FILE}" ]; then
    echo -e "${RED}❌ ${DIST_DIR}/${SHA_FILE} not found — run build.sh ${VERSION} first${NC}"
    exit 1
fi

SHA256=$(awk '{print $1}' "${DIST_DIR}/${SHA_FILE}")

echo -e "${BLUE}🍺 Updating Homebrew cask for ${APP_NAME} v${VERSION}${NC}"
echo ""

# Clone/update tap in .tap inside the catapult checkout, where .gitignore keeps
# it from showing up as untracked content in the app repo's submodule.
cd "$SCRIPT_DIR"
if [ -d .tap ]; then
    cd .tap
else
    git clone "$HOMEBREW_TAP_URL" .tap
    cd .tap
fi

# The folder name doesn't follow the URL, so point both remotes at it every run
# or a changed HOMEBREW_TAP_URL would keep fetching from and pushing to the old tap.
git remote set-url origin "$HOMEBREW_TAP_URL"
if git remote get-url upstream >/dev/null 2>&1; then
    git remote set-url upstream "$HOMEBREW_TAP_URL"
else
    git remote add upstream "$HOMEBREW_TAP_URL"
fi

# A CI runner has no git identity, and GitHub credits its account as a co-author on merge.
if ! git config user.email >/dev/null && [ -n "${GITHUB_ACTOR:-}" ] && [ -n "${GITHUB_ACTOR_ID:-}" ]; then
    git config user.name "$GITHUB_ACTOR"
    git config user.email "${GITHUB_ACTOR_ID}+${GITHUB_ACTOR}@users.noreply.github.com"
fi

git fetch upstream
# Park HEAD on main before resetting so a parallel run's in-progress
# bump branch can't be silently moved out from under it.
git checkout main 2>/dev/null || git checkout -B main upstream/main
git reset --hard upstream/main
echo ""

BRANCH="bump-${BREW_NAME}-${VERSION}"
git checkout -B "$BRANCH" upstream/main
echo -e "${GREEN}✅ Created branch $BRANCH${NC}"
echo ""

echo "📝 Updating cask file..."
mkdir -p "$(dirname "$CASK_FILE")"
sed -e "s|{{VERSION}}|${VERSION}|g" \
    -e "s|{{SHA256}}|${SHA256}|g" \
    "$CASK_TEMPLATE" >"$CASK_FILE"
echo ""

git --no-pager diff "$CASK_FILE"
echo ""

git add "$CASK_FILE"
git commit -m "${BREW_NAME} ${VERSION}"
echo ""

TAP_CASK="${TAP_NAME}/${BREW_NAME}"
# Testing points the tap at a temp clone, so put back whatever was there before,
# including nothing. Without this a release leaves the machine untapped.
cleanup() {
    brew untap --force "$TAP_NAME" 2>/dev/null || true
    if [ -n "${PREVIOUS_TAP_URL:-}" ]; then
        brew tap "$TAP_NAME" "$PREVIOUS_TAP_URL" 2>/dev/null || true
    fi
}
trap cleanup EXIT

echo "🧪 Testing cask..."
rm -f ~/Library/Caches/Homebrew/downloads/*"${APP_NAME}"*
# Remembered so cleanup can restore it; the tap is repointed at the temp clone so
# audit and fetch test the cask about to be proposed, not the published one.
PREVIOUS_TAP_URL=$(git -C "$(brew --repository "$TAP_NAME" 2>/dev/null)" remote get-url origin 2>/dev/null || echo "")
brew untap --force "$TAP_NAME" 2>/dev/null || true
brew tap "$TAP_NAME" "$(pwd)"
# Homebrew 7 refuses to load casks from a third-party tap until it is trusted.
brew trust --tap "$TAP_NAME"

brew style --fix "$CASK_FILE"
if ! git diff --quiet "$CASK_FILE"; then
    echo "📝 Style fixes applied, amending..."
    git add "$CASK_FILE"
    git commit --amend --no-edit
fi

# shellcheck disable=SC2086 # AUDIT_FLAGS holds several flags
brew audit ${AUDIT_FLAGS:-} "$TAP_CASK"
# fetch rather than install: this downloads the artifact and verifies its checksum,
# which is what varies per release, without replacing the app on the machine cutting
# it. What it gives up is proving the DMG mounts and holds the app the cask names.
HOMEBREW_NO_INSTALL_FROM_API=1 brew fetch --cask "$TAP_CASK"

cleanup
trap - EXIT
echo -e "${GREEN}✅ Tests passed${NC}"
echo ""

echo "🚀 Pushing to GitHub..."
# git does not read GH_TOKEN, so without this the push falls through to whatever
# the credential helper has cached, which is a 403 waiting to happen.
if [ -n "${GH_TOKEN:-}" ]; then
    PUSH_URL=$(git remote get-url origin | sed "s|https://|https://x-access-token:${GH_TOKEN}@|")
    git push --force "$PUSH_URL" "$BRANCH"
else
    git push --force origin "$BRANCH"
fi
echo ""

if [ "$PULL_REQUEST" = true ]; then
    REPO_INFO=$(gh repo view "$HOMEBREW_REPO" --json isFork,parent,defaultBranchRef 2>/dev/null)
    IS_FORK=$(echo "$REPO_INFO" | "$CATAPULT_PYTHON" -c "import json,sys; print(json.load(sys.stdin).get('isFork', False))")

    OWNER=$(echo "$HOMEBREW_REPO" | cut -d/ -f1)

    if [ "$IS_FORK" = "True" ]; then
        PARENT_SLUG=$(echo "$REPO_INFO" | "$CATAPULT_PYTHON" -c "import json,sys; print(json.load(sys.stdin)['parent']['nameWithOwner'])")
        PR_BASE=$(gh repo view "$PARENT_SLUG" --json defaultBranchRef -q '.defaultBranchRef.name')
        PR_REPO="$PARENT_SLUG"
        PR_HEAD="${OWNER}:${BRANCH}"
    else
        PR_BASE=$(echo "$REPO_INFO" | "$CATAPULT_PYTHON" -c "import json,sys; print(json.load(sys.stdin)['defaultBranchRef']['name'])")
        PR_REPO="$HOMEBREW_REPO"
        PR_HEAD="$BRANCH"
    fi

    DOWNLOAD_URL_TEMPLATE="${CATAPULT_S3_DOWNLOAD_URL_TEMPLATE:-}"
    if [ -n "$DOWNLOAD_URL_TEMPLATE" ]; then
        DMG_URL="${DOWNLOAD_URL_TEMPLATE//\{version\}/$VERSION}"
        DMG_URL="${DMG_URL//\{target\}/$TARGET}"
    else
        DMG_URL="(see cask)"
    fi

    PR_TITLE="${BREW_NAME} ${VERSION}"
    PR_BODY="Updates ${BREW_NAME} to version ${VERSION}.

- URL: ${DMG_URL}
- SHA256: ${SHA256}"

    # Releasing a version again force-pushed the branch above, so its open PR already shows the new cask.
    EXISTING_PR=$(gh pr list --repo "$PR_REPO" --head "$BRANCH" --state open \
        --json number,headRepositoryOwner \
        -q ".[] | select(.headRepositoryOwner.login == \"${OWNER}\") | .number" | head -n 1)

    if [ -n "$EXISTING_PR" ]; then
        echo "📬 Updating pull request #${EXISTING_PR}..."
        gh api --method PATCH "repos/${PR_REPO}/pulls/${EXISTING_PR}" \
            -f title="$PR_TITLE" \
            -f body="$PR_BODY" \
            --jq .html_url
    else
        echo "📬 Creating pull request..."
        gh pr create \
            --repo "$PR_REPO" \
            --head "$PR_HEAD" \
            --base "$PR_BASE" \
            --title "$PR_TITLE" \
            --body "$PR_BODY"
    fi
fi

echo -e "${GREEN}🎉 Done!${NC}"
