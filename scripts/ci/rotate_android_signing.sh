#!/usr/bin/env bash
# Re-sign sideload APKs so Android 9 and later move to the next signing key.
#
#   rotate_android_signing.sh <lineage> <apk>...
#
# The current key comes from KEYSTORE (base64) and GRADLE_PROPERTIES, as in
# build-android.yml. The next one comes from ANDROID_NEXT_KEYSTORE (base64),
# ANDROID_NEXT_KEYSTORE_PWD, ANDROID_NEXT_KEY_ALIAS and ANDROID_NEXT_KEY_PWD.
# The current key still signs for Android 8.1 and earlier, which can't follow a
# lineage.
set -euo pipefail

lineage="$1"
shift
[[ $# -gt 0 ]] || { echo "no APKs to sign" >&2; exit 2; }
[[ -f "$lineage" ]] || { echo "::error::missing signing lineage: $lineage" >&2; exit 1; }

# Only rotate what build-android.yml signed with the current key.
for apk in "$@"; do
  bash "$(dirname "$0")/verify_android_signing.sh" apk "$apk"
done

property() {
  sed -nE "s/^$1[[:space:]]*[=:][[:space:]]*//p" <<<"${GRADLE_PROPERTIES:?}" | tr -d '\r' | head -n 1
}
export CURRENT_KEYSTORE_PWD CURRENT_KEY_PWD
CURRENT_KEYSTORE_PWD="$(property KEYSTORE_PWD)"
CURRENT_KEY_PWD="$(property KEY_PWD)"
current_alias="$(property KEY_ALIAS)"
if [[ -z "$CURRENT_KEYSTORE_PWD" || -z "$CURRENT_KEY_PWD" || -z "$current_alias" ]]; then
  echo "::error::GRADLE_PROPERTIES must set KEYSTORE_PWD, KEY_ALIAS and KEY_PWD" >&2
  exit 1
fi
: "${ANDROID_NEXT_KEYSTORE:?}" "${ANDROID_NEXT_KEYSTORE_PWD:?}" "${ANDROID_NEXT_KEY_ALIAS:?}" "${ANDROID_NEXT_KEY_PWD:?}"

apksigner="$(command -v apksigner || true)"
if [[ -z "$apksigner" ]]; then
  apksigner="$(find "${ANDROID_HOME:?}/build-tools" -name apksigner | sort -V | tail -n 1)"
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
(umask 077 && printf '%s' "${KEYSTORE:?}" | base64 --decode >"$work/current.jks")
(umask 077 && printf '%s' "$ANDROID_NEXT_KEYSTORE" | base64 --decode >"$work/next.jks")

for apk in "$@"; do
  "$apksigner" sign \
    --ks "$work/current.jks" --ks-key-alias "$current_alias" \
    --ks-pass env:CURRENT_KEYSTORE_PWD --key-pass env:CURRENT_KEY_PWD \
    --next-signer \
    --ks "$work/next.jks" --ks-key-alias "$ANDROID_NEXT_KEY_ALIAS" \
    --ks-pass env:ANDROID_NEXT_KEYSTORE_PWD --key-pass env:ANDROID_NEXT_KEY_PWD \
    --lineage "$lineage" --rotation-min-sdk-version 28 --v4-signing-enabled false \
    "$apk"
  bash "$(dirname "$0")/verify_android_signing.sh" rotated-apk "$apk"
done
