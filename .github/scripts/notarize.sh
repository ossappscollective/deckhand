#!/usr/bin/env bash
# Submits a .zip / .dmg / .pkg to Apple's notary service and waits for the verdict.
# Credentials come from the environment, either
#   an App Store Connect API key: APPLE_API_KEY (key id), APPLE_API_ISSUER, APPLE_API_KEY_PATH (the .p8 file), or
#   an Apple ID:                  APPLE_ID, APPLE_PASSWORD (app-specific), APPLE_TEAM_ID.
# The API key wins when both are set.
set -euo pipefail

file="${1:?usage: notarize.sh <file>}"

if [ -n "${APPLE_API_KEY:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ] && [ -f "${APPLE_API_KEY_PATH:-}" ]; then
  credentials=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY" --issuer "$APPLE_API_ISSUER")
else
  : "${APPLE_ID:?}" "${APPLE_PASSWORD:?}" "${APPLE_TEAM_ID:?}"
  credentials=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_PASSWORD")
fi

# The upload to Apple's storage can time out on a slow or busy connection ("HTTPClientError.deadlineExceeded", "abortedUpload"); a
# submission that did not finish uploading does not exist, so it is sent again. Anything else that fails (bad credentials, a
# verdict) is not retried.
errors=$(mktemp)
trap 'rm -f "$errors"' EXIT
attempt=1
until result=$(xcrun notarytool submit "$file" "${credentials[@]}" --wait --timeout 30m --output-format json 2> >(tee "$errors" >&2)); do
  if [ "$attempt" -ge 3 ] || ! grep -q -E 'abortedUpload|deadlineExceeded|HTTPClientError|NSURLErrorDomain|network connection|timed out' "$errors"; then
    echo "::error::notarytool failed after $attempt attempt(s)"
    exit 1
  fi
  echo "::warning::The upload of $(basename "$file") failed (attempt $attempt of 3); trying again"
  attempt=$((attempt + 1))
  sleep 20
done
echo "$result"

status=$(echo "$result" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')
id=$(echo "$result" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')

if [ "$status" != "Accepted" ]; then
  echo "::error::Notarization of $(basename "$file") finished with status '$status'"
  if [ -n "$id" ]; then
    xcrun notarytool log "$id" "${credentials[@]}" || true
  fi
  exit 1
fi
echo "Notarized $(basename "$file")"
