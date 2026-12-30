#!/usr/bin/env bash
# Sign sideload APKs for the in-app updater.
#
#   sign_android_update.sh sign <output-dir> <apk>...   (PEM key in ANDROID_UPDATE_SIGNING_KEY)
#   sign_android_update.sh keygen <new-private-key.pem>
#   sign_android_update.sh verify <signature-dir> <apk>...
#   sign_android_update.sh check-keys
#
# "sign" writes <output-dir>/<apk>.update-signature: base64 of an ECDSA P-256
# signature over the whole APK. It refuses a key the app doesn't pin in
# android/sideload-update.properties, since installed apps would reject the update,
# and any malformed key there, since one breaks verification in the app.
set -euo pipefail

properties="${SIDELOAD_UPDATE_PROPERTIES:-$(dirname "$0")/../../android/sideload-update.properties}"

public_key() { openssl pkey -in "$1" -pubout -outform DER | openssl base64 -A; }

pinned_keys() { sed -n 's/^update\.public-keys=//p' "$properties"; }

check_keys() {
  local settings keys key canonical
  # Gradle reads this file too, with a parser that has escapes, continuations and
  # duplicate keys. Allow only lines that both read the same way.
  if LC_ALL=C grep -qvE '^(#[ -~]*|signing\.certificates=[0-9a-f]{64}(,[0-9a-f]{64})*|update\.public-keys=[A-Za-z0-9+/=,]+)?$' "$properties"; then
    echo "::error::unexpected characters or settings in $(basename "$properties")" >&2
    return 1
  fi
  settings="$(grep -oE '^[a-z.-]+=' "$properties" | sort)"
  if [[ "$settings" != $'signing.certificates=\nupdate.public-keys=' ]]; then
    echo "::error::$(basename "$properties") must set signing.certificates= and update.public-keys= exactly once" >&2
    return 1
  fi
  IFS=, read -ra keys <<<"$(pinned_keys)"
  for key in "${keys[@]}"; do
    # Re-encoding catches stray characters that openssl skips and Android rejects.
    canonical="$(printf '%s' "$key" | openssl base64 -d -A 2>/dev/null |
      openssl pkey -pubin -inform DER -pubout -outform DER 2>/dev/null | openssl base64 -A)" || canonical=""
    # Every P-256 public key starts with this X.509 header.
    if [[ "$canonical" != "$key" || "$key" != MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE* ]]; then
      echo "::error::not a base64 P-256 public key in $(basename "$properties"): $key" >&2
      return 1
    fi
  done
}

case "${1:-}" in
check-keys)
  check_keys
  ;;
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
  check_keys
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  (umask 077 && printf '%s\n' "$ANDROID_UPDATE_SIGNING_KEY" >"$work/key.pem")
  key="$(public_key "$work/key.pem")"
  if [[ -z "$key" || ",$(pinned_keys)," != *",$key,"* ]]; then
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
verify)
  signature_dir="$2"
  shift 2
  [[ $# -gt 0 ]] || { echo "no APKs to verify" >&2; exit 2; }
  check_keys
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  IFS=, read -ra keys <<<"$(pinned_keys)"
  for apk in "$@"; do
    name="$(basename "$apk")"
    openssl base64 -d -A -in "$signature_dir/$name.update-signature" -out "$work/signature"
    verified=
    for key in "${keys[@]}"; do
      printf '%s' "$key" | openssl base64 -d -A >"$work/public.der"
      if openssl dgst -sha256 -keyform DER -verify "$work/public.der" \
        -signature "$work/signature" "$apk" >/dev/null 2>&1; then
        verified=1
        break
      fi
    done
    [[ -n "$verified" ]] || { echo "::error::update signature does not match $name" >&2; exit 1; }
    echo "verified $name"
  done
  ;;
*)
  echo "usage: $0 sign <output-dir> <apk>... | verify <signature-dir> <apk>... | keygen <new-private-key.pem> | check-keys" >&2
  exit 2
  ;;
esac
