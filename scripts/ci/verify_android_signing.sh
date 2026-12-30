#!/usr/bin/env bash
# Check which certificate signs an Android artifact.
#
#   verify_android_signing.sh keystore <file> <alias> <sha1>   (password in STORE_PWD)
#   verify_android_signing.sh aab <file> <sha1>
#   verify_android_signing.sh apk <file>
#
# APKs must carry the first certificate in android/sideload-update.properties,
# the one installed apps already trust.
set -euo pipefail

# keytool reports its errors on stdout, so show the output when it fails.
run() {
  local output
  if ! output="$("$@" 2>&1)"; then
    echo "::error::could not read the certificate of $(basename "$file")" >&2
    echo "$output" >&2
    return 1
  fi
  echo "$output"
}

normalize() { tr -d ':[:space:]' | tr '[:upper:]' '[:lower:]'; }

kind="$1" file="$2"
case "$kind" in
keystore)
  expected="$4"
  output="$(run keytool -list -v -keystore "$file" -alias "$3" -storepass:env STORE_PWD)"
  actual="$(sed -n 's/^[[:space:]]*SHA1:[[:space:]]*//p' <<<"$output" | head -n 1)"
  ;;
aab)
  expected="$3"
  output="$(run keytool -printcert -jarfile "$file")"
  actual="$(sed -n 's/^[[:space:]]*SHA1:[[:space:]]*//p' <<<"$output" | head -n 1)"
  ;;
apk)
  properties="${SIDELOAD_UPDATE_PROPERTIES:-$(dirname "$0")/../../android/sideload-update.properties}"
  expected="$(sed -nE 's/^signing\.certificates=([0-9a-f]{64})(,[0-9a-f]{64})*$/\1/p' "$properties")"
  apksigner="$(command -v apksigner || true)"
  if [[ -z "$apksigner" ]]; then
    apksigner="$(find "${ANDROID_HOME:?}/build-tools" -name apksigner | sort -V | tail -n 1)"
  fi
  output="$(run "$apksigner" verify --print-certs "$file")"
  actual="$(sed -n 's/^.*certificate SHA-256 digest: //p' <<<"$output" | head -n 1)"
  ;;
*)
  echo "unknown artifact kind: $kind" >&2
  exit 2
  ;;
esac

expected="$(normalize <<<"$expected")"
actual="$(normalize <<<"$actual")"
if [[ -z "$expected" || "$actual" != "$expected" ]]; then
  echo "::error::$(basename "$file") is signed by ${actual:-no certificate}, want ${expected:-an expected certificate}" >&2
  exit 1
fi
echo "$(basename "$file"): signed by $actual"
