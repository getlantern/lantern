#!/usr/bin/env bash
# Sign sideload APKs for the in-app updater.
#
#   sign_android_update.sh sign <output-dir> <apk>...   (PEM key in ANDROID_UPDATE_SIGNING_KEY)
#   sign_android_update.sh keygen <new-private-key.pem>
#
# "sign" writes <output-dir>/<apk>.update-signature: base64 of an ECDSA P-256
# signature over the whole APK. It refuses a key the app doesn't pin in
# android/sideload-update.properties, since installed apps would reject the update.
set -euo pipefail

properties="${SIDELOAD_UPDATE_PROPERTIES:-$(dirname "$0")/../../android/sideload-update.properties}"

public_key() { openssl pkey -in "$1" -pubout -outform DER | openssl base64 -A; }

case "${1:-}" in
keygen)
  key="$2"
  [[ ! -e "$key" ]] || { echo "$key already exists" >&2; exit 1; }
  (umask 077 && openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$key")
  echo "Private key: $key"
  echo "Public key for update.public-keys: $(public_key "$key")"
  ;;
sign)
  output_dir="$2"
  shift 2
  [[ $# -gt 0 ]] || { echo "no APKs to sign" >&2; exit 2; }
  if [[ -z "${ANDROID_UPDATE_SIGNING_KEY:-}" ]]; then
    echo "::error::ANDROID_UPDATE_SIGNING_KEY is not set" >&2
    exit 1
  fi
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  (umask 077 && printf '%s\n' "$ANDROID_UPDATE_SIGNING_KEY" >"$work/key.pem")
  key="$(public_key "$work/key.pem")"
  pinned="$(sed -n 's/^update\.public-keys=//p' "$properties" | tr -d '[:space:]')"
  if [[ -z "$key" || ",$pinned," != *",$key,"* ]]; then
    echo "::error::ANDROID_UPDATE_SIGNING_KEY does not match a key in $(basename "$properties")" >&2
    exit 1
  fi
  openssl pkey -in "$work/key.pem" -pubout -out "$work/public.pem"
  mkdir -p "$output_dir"
  for apk in "$@"; do
    openssl dgst -sha256 -sign "$work/key.pem" -out "$work/signature" "$apk"
    openssl dgst -sha256 -verify "$work/public.pem" -signature "$work/signature" "$apk" >/dev/null
    openssl base64 -A -in "$work/signature" -out "$output_dir/$(basename "$apk").update-signature"
    echo "signed $(basename "$apk")"
  done
  ;;
*)
  echo "usage: $0 sign <output-dir> <apk>... | keygen <new-private-key.pem>" >&2
  exit 2
  ;;
esac
