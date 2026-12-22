#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

if [[ $# != 1 || ! -f $1 || -L $1 ]]; then
  echo 'Usage: bash scripts/sign-macos.sh <Mach-O executable>' >&2
  exit 2
fi
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || ${RUNNER_OS:-} != macOS ]]; then
  echo 'Signing requires an ephemeral GitHub-hosted macOS runner.' >&2
  exit 1
fi
binary=$1
: "${MACOS_CERTIFICATE_BASE64:?Missing base64-encoded Developer ID Application PKCS#12}"
: "${MACOS_CERTIFICATE_PASSWORD:?Missing PKCS#12 password}"
: "${MACOS_SIGNING_IDENTITY:?Missing full Developer ID Application identity}"
: "${APPLE_ID:?Missing Apple ID}"
: "${APPLE_TEAM_ID:?Missing Apple team ID}"
: "${APPLE_APP_SPECIFIC_PASSWORD:?Missing app-specific password}"
export -n MACOS_CERTIFICATE_BASE64 MACOS_CERTIFICATE_PASSWORD MACOS_SIGNING_IDENTITY \
  APPLE_ID APPLE_TEAM_ID APPLE_APP_SPECIFIC_PASSWORD
if [[ ! $APPLE_TEAM_ID =~ ^[A-Z0-9]{10}$ || $MACOS_SIGNING_IDENTITY != "Developer ID Application: "*" ($APPLE_TEAM_ID)" ]]; then
  echo 'Use a Developer ID Application identity for the specified Apple team.' >&2
  exit 1
fi

work=$(mktemp -d "${RUNNER_TEMP:?}/sign-macos.XXXXXXXX")
keychain="$work/signing.keychain-db"
cleanup() {
  local status=$?
  if [[ -f $keychain ]]; then
    security delete-keychain "$keychain" || status=1
  fi
  rm -rf "$work" || status=1
  exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Never change the default keychain or replace the user's search list.
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security unlock-keychain -p "$password" "$keychain"
printf '%s' "$MACOS_CERTIFICATE_BASE64" | base64 -D > "$work/cert.p12"
security import "$work/cert.p12" -k "$keychain" -P "$MACOS_CERTIFICATE_PASSWORD" -T /usr/bin/codesign >/dev/null
rm "$work/cert.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
unset password MACOS_CERTIFICATE_BASE64 MACOS_CERTIFICATE_PASSWORD

codesign --force --keychain "$keychain" --sign "$MACOS_SIGNING_IDENTITY" \
  --identifier computer-decisions --options runtime --timestamp "$binary"
codesign --verify --strict --verbose=2 \
  -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\"" \
  "$binary"
security delete-keychain "$keychain"

# Apple accepts ZIP submissions, but cannot staple tickets to a bare Mach-O.
ditto -c -k --keepParent "$binary" "$work/submission.zip"
xcrun notarytool submit "$work/submission.zip" --wait --timeout 25m \
  --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD" \
  --output-format json > "$work/notary.json"
status=$(plutil -extract status raw -o - "$work/notary.json")
if [[ $status != Accepted ]]; then
  echo "Apple notarization was not accepted: $status" >&2
  exit 1
fi
