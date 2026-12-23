#!/bin/bash
# Builds, signs and notarizes "build/Old Hat.app" on your own Mac. Releases come from
# .github/workflows/release.yml; this is for trying a signed build without publishing one.
#
# Uses your own `gcloud` login. The private key stays in Cloud KMS: kms-codesign lends it to codesign as a
# temporary keychain identity, which is removed on exit. Takes the same VERSION, BUILD and REPOSITORY as build.sh.
#
#   KMS_CODESIGN   checkout of the kms-codesign action named in release.yml
#   SIGNING_CERT   the Developer ID certificate (.cer)
#   KMS_KEY        projects/…/cryptoKeys/…/cryptoKeyVersions/N
#   NOTARY_SECRET  projects/…/secrets/…/versions/N, holding the JSON notarize.sh expects
#
# APP_PROFILE and BLOCKER_PROFILE are optional: see sign.sh.
set -euo pipefail
: "${KMS_CODESIGN:?}" "${SIGNING_CERT:?}" "${KMS_KEY:?}" "${NOTARY_SECRET:?}"
cd "$(dirname "$0")/.."
APP="build/Old Hat.app"
./build.sh
umask 077
WORK="$(mktemp -d)"
# Node gives each address only 250 ms to connect by default, which fails on a slow connection.
export NODE_OPTIONS="${NODE_OPTIONS:-} --network-family-autoselection-attempt-timeout=5000"
export RUNNER_TEMP="$WORK" GITHUB_OUTPUT="$WORK/output" GITHUB_STATE="$WORK/state"
: > "$GITHUB_OUTPUT"; : > "$GITHUB_STATE"

remove_identity() {
  ( while IFS= read -r line; do
      case "$line" in *"<<"*) name="${line%%<<*}"; IFS= read -r value; export "STATE_${name}=${value}";; esac
    done < "$GITHUB_STATE"
    node "$KMS_CODESIGN/src/post.js" ) || true
  : > "$GITHUB_STATE"
}
trap 'remove_identity; rm -rf "$WORK"' EXIT

# Outside GitHub nothing masks "::add-mask::" lines, and one of them is the access token.
env "INPUT_CERTIFICATE-FILE=$SIGNING_CERT" "INPUT_GCP-KMS-KEY-VERSION=$KMS_KEY" "INPUT_GCP-ACCESS-TOKEN=$(gcloud auth print-access-token)" \
  node "$KMS_CODESIGN/src/main.js" | { grep -v '^::add-mask::' || true; }
IDENTITY="$(awk 'f{print;exit} /^identity<</{f=1}' "$GITHUB_OUTPUT")"
tools/sign.sh "$APP" "${IDENTITY:?No signing identity}"
remove_identity

printf 'Authorization: Bearer %s' "$(gcloud auth print-access-token)" \
  | curl -fsS -m 30 -H @- "https://secretmanager.googleapis.com/v1/$NOTARY_SECRET:access" \
  | jq -r .payload.data | base64 -d > "$WORK/notary.json"
tools/notarize.sh "$APP" "$WORK/notary.json"
