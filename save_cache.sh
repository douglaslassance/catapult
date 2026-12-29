#!/bin/bash
# save_cache.sh - Upload the crates a release compiled, so the next one reuses them.
# Only a version tag on a commit of the default branch uploads, any other build leaves the shared cache as it is.
# Needs RUSTC_WRAPPER to name kache, DEFAULT_BRANCH the branch and GH_TOKEN to read the repository.
#
# Usage: save_cache.sh

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -euo pipefail

skip() {
    echo "$1, so the build cache is left as it is"
    exit 0
}

[ "${GITHUB_REF_TYPE:-}" = tag ] || skip "Not a tag"
[[ "${GITHUB_REF_NAME:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || skip "$GITHUB_REF_NAME is not a version"

# "behind" and "identical" are the commits the branch already holds.
status=$(gh api "repos/$GITHUB_REPOSITORY/compare/$DEFAULT_BRANCH...$GITHUB_SHA" --jq .status)
[[ "$status" == behind || "$status" == identical ]] || skip "$GITHUB_REF_NAME is not on $DEFAULT_BRANCH"

# Inside a project kache sends only that project's own crates.
cd "$(mktemp -d)"
# kache takes no upload from a tag's build, whichever commit it is on, unless it does not see GitHub Actions.
env -u GITHUB_ACTIONS "$RUSTC_WRAPPER" sync --push
