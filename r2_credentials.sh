#!/bin/bash
# r2_credentials.sh - Write the R2 keys kache-action signs with to the step's outputs, or warn and leave them out.
# CLOUDFLARE_API_TOKEN needs R2 access and S3_ACCOUNT_ID names its account. The outputs are endpoint,
# access-key-id and secret-access-key, the token's id and the SHA-256 of its value.
#
# Usage: r2_credentials.sh

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

set -euo pipefail

api="https://api.cloudflare.com/client/v4"

off() {
    echo "::warning::$1, so the build cache is off"
    exit 0
}

[ -n "${CLOUDFLARE_API_TOKEN:-}" ] || off "No CLOUDFLARE_API_TOKEN"
[ -n "${S3_ACCOUNT_ID:-}" ] || off "No S3_ACCOUNT_ID"

verify() {
    local id
    id=$(curl -fsS -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" "$api/$1/tokens/verify" | jq -r '.result.id // empty')
    [ -n "$id" ] && echo "$id"
}
# A user's token verifies under the user, one the account owns under the account.
id=$(verify user 2>/dev/null || verify "accounts/$S3_ACCOUNT_ID" 2>/dev/null || true)
[ -n "$id" ] || off "CLOUDFLARE_API_TOKEN did not verify"

secret=$(printf '%s' "$CLOUDFLARE_API_TOKEN" | openssl dgst -sha256 -r | cut -d' ' -f1)
echo "::add-mask::$secret"
{
    echo "endpoint=https://$S3_ACCOUNT_ID.r2.cloudflarestorage.com"
    echo "access-key-id=$id"
    echo "secret-access-key=$secret"
} >>"$GITHUB_OUTPUT"
