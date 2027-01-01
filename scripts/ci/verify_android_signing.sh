#!/usr/bin/env bash
# Check which certificate signs an Android artifact.
#
#   verify_android_signing.sh keystore <file> <alias> <sha1>   (password in STORE_PWD)
#   verify_android_signing.sh aab <file> <sha1>
#   verify_android_signing.sh apk <file>
#   verify_android_signing.sh rotated-apk <file>
#
# APKs must carry the first certificate in android/sideload-update.properties,
# the one installed apps already trust. A rotated APK also hands over to the
# second one from Android 9 (scripts/ci/rotate_android_signing.sh).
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

# Reads apksigner's own digest lines only: a certificate's name can hold the same words.
digests() { sed -nE 's/^Signer [^:]+ certificate SHA-256 digest: ([0-9a-f]{64})$/\1/p' | sort -u; }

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
apk | rotated-apk)
  properties="${SIDELOAD_UPDATE_PROPERTIES:-$(dirname "$0")/../../android/sideload-update.properties}"
  expected="$(sed -nE 's/^signing\.certificates=([0-9a-f]{64})(,[0-9a-f]{64})*$/\1/p' "$properties")"
  apksigner="$(command -v apksigner || true)"
  if [[ -z "$apksigner" ]]; then
    apksigner="$(find "${ANDROID_HOME:?}/build-tools" -name apksigner | sort -V | tail -n 1)"
  fi
  if [[ "$kind" == apk ]]; then
    output="$(run "$apksigner" verify --print-certs "$file")"
  else
    # Android 8.1 and earlier can't follow a lineage and still read the first certificate.
    output="$(run "$apksigner" verify --print-certs --max-sdk-version 27 "$file")"
    legacy="$(digests <<<"$output")"
    if [[ -z "$expected" || "$(normalize <<<"$legacy")" != "$expected" ]]; then
      echo "::error::$(basename "$file") is signed by ${legacy:-no certificate} for Android 8.1 and earlier, want ${expected:-an expected certificate}" >&2
      exit 1
    fi
    expected="$(sed -nE 's/^signing\.certificates=[0-9a-f]{64},([0-9a-f]{64})(,[0-9a-f]{64})*$/\1/p' "$properties")"
    output="$(run "$apksigner" verify --print-certs --min-sdk-version 28 "$file")"
  fi
  actual="$(digests <<<"$output")"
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
