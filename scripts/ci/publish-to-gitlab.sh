#!/usr/bin/env bash

set -euo pipefail

# Upload release installers to GitLab
# Usage: publish-to-gitlab.sh <build_type> <version> <installer_base_name> <platforms>
#
# Arguments match publish-to-s3.sh:
#   build_type:          production or beta
#   version:             version string without the 'v' prefix
#   installer_base_name: base name WITHOUT build-type suffix (e.g., lantern-installer)
#   platforms:           comma-separated list or "all"
#
# Environment variables:
#   GITLAB_TOKEN:        project access token with api scope (required)
#   GITLAB_PROJECT:      numeric project id or URL-encoded path (required)
#   GITLAB_API:          API base URL (default: https://gitlab.com/api/v4)
#   GITLAB_RETRY_DELAY:  initial retry backoff in seconds (default: 2)
#   LINUX_ARCH:          amd64, arm64, or all (default: all)
#   GITLAB_KEEP_RELEASES: production versions to keep (default: 3)
#   GITHUB_REPOSITORY:   repository the release notes link to
#   RELEASED_AT:         ISO 8601 publication time for the GitLab release.
#                        Keeps a late re-run of an old release from becoming
#                        "latest".

BUILD_TYPE="${1:?Build type required}"
VERSION="${2:?Version required}"
INSTALLER_BASE_NAME="${3:?Installer base name required}"
PLATFORMS="${4:?Platforms required}"

# error and warning print GitHub Actions annotations,
# so failures surface on the run summary.
error() {
  echo "::error::$*" >&2
}

warning() {
  echo "::warning::$*" >&2
}

for variable in GITLAB_TOKEN GITLAB_PROJECT; do
  if [[ -z "${!variable:-}" ]]; then
    error "$variable environment variable required"
    exit 1
  fi
done
GITLAB_API="${GITLAB_API:-https://gitlab.com/api/v4}"
GITLAB_RETRY_DELAY="${GITLAB_RETRY_DELAY:-2}"
LINUX_ARCH="${LINUX_ARCH:-all}"
GITLAB_KEEP_RELEASES="${GITLAB_KEEP_RELEASES:-3}"

case "$BUILD_TYPE" in
  production) PACKAGE="lantern" ;;
  beta) PACKAGE="lantern-beta" ;;
  *)
    error "GitLab mirrors production and beta builds only, not '$BUILD_TYPE'."
    exit 1
    ;;
esac

case "$LINUX_ARCH" in
  amd64|arm64|all)
    ;;
  *)
    error "Invalid LINUX_ARCH value: '$LINUX_ARCH'. Expected 'amd64', 'arm64', or 'all'."
    exit 1
    ;;
esac

PROJECT_PATH="/projects/${GITLAB_PROJECT}"
PACKAGE_PATH="${PROJECT_PATH}/packages/generic/${PACKAGE}/${VERSION}"

# gitlab_api prints the body of a successful GitLab API call.
# It retries rate limits, server errors and dropped connections.
# A GET or DELETE that finds nothing returns 4 so callers can branch on it.
gitlab_api() {
  local method="$1" path="$2" response status attempt delay="$GITLAB_RETRY_DELAY"
  shift 2
  response="$(mktemp "${TMPDIR:-/tmp}/gitlab-response.XXXXXX")"
  for attempt in 1 2 3 4 5; do
    status="$(curl -sS -X "$method" -o "$response" -w '%{http_code}' \
      --connect-timeout 30 --max-time 1200 \
      --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" "$@" "${GITLAB_API}${path}")" || true
    case "$status" in
      2??)
        cat "$response"
        rm -f "$response"
        return 0
        ;;
      404)
        if [[ "$method" == "GET" || "$method" == "DELETE" ]]; then
          rm -f "$response"
          return 4
        fi
        break
        ;;
      000|429|5??)
        ;;
      *)
        break
        ;;
    esac
    [[ "$attempt" -eq 5 ]] && break
    warning "GitLab $method $path returned ${status:-000} (attempt $attempt); retrying in ${delay}s..."
    sleep "$delay"
    delay=$(( delay * 2 ))
    [[ "$delay" -gt 30 ]] && delay=30
  done
  error "GitLab $method $path failed with ${status:-000}: $(cat "$response")"
  rm -f "$response"
  return 1
}

should_upload() {
  local platform="$1"
  [[ "$PLATFORMS" == "all" || ",$PLATFORMS," == *",$platform,"* ]]
}

artifact_path() {
  local platform="$1"
  local extension="$2"
  local arch="${3:-}"

  local base_name="${INSTALLER_BASE_NAME}"
  [[ "$BUILD_TYPE" != "production" ]] && base_name="${base_name}-${BUILD_TYPE}"

  # Map compound extensions to short artifact directory names
  local dir_ext="$extension"
  case "$extension" in
    pkg.tar.zst) dir_ext="pkg" ;;
  esac

  local filename
  local -a candidate_dirs=()
  if [[ "$arch" == "arm64" ]]; then
    filename="${base_name}-arm64.${extension}"
    candidate_dirs=("lantern-installer-${dir_ext}-arm64")
  elif [[ "$arch" == "armv7" ]]; then
    filename="${base_name}-armv7.${extension}"
    candidate_dirs=("lantern-installer-${dir_ext}")
  elif [[ "$arch" == "amd64" ]]; then
    filename="${base_name}.${extension}"
    candidate_dirs=("lantern-installer-${dir_ext}-amd64" "lantern-installer-${dir_ext}")
  else
    filename="${base_name}.${extension}"
    candidate_dirs=("lantern-installer-${dir_ext}")
  fi

  local dir candidate
  for dir in "${candidate_dirs[@]}"; do
    candidate="${dir}/${filename}"
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  error "Required $platform release artifact is missing: $filename"
  return 1
}

# gitlab_pages prints every page of a GitLab list as one JSON array.
# A list that does not exist returns 4, like gitlab_api.
gitlab_pages() {
  local path="$1" separator="?" page=1 body status
  [[ "$path" == *\?* ]] && separator="&"
  {
    while true; do
      status=0
      body="$(gitlab_api GET "${path}${separator}per_page=100&page=${page}")" || status=$?
      [[ "$status" -ne 0 ]] && exit "$status"
      printf '%s\n' "$body"
      [[ "$(jq length <<<"$body")" -lt 100 ]] && break
      page=$(( page + 1 ))
    done
  } | jq -s 'add // []'
}

# existing_files prints "<name> <sha256>" for the file GitLab serves under
# each name: the newest upload, since rebuilds add duplicates.
existing_files() {
  local packages id status=0
  packages="$(gitlab_api GET "${PROJECT_PATH}/packages?package_type=generic&package_name=${PACKAGE}&package_version=${VERSION}")" ||
    status=$?
  [[ "$status" -eq 4 ]] && return 0
  [[ "$status" -ne 0 ]] && return "$status"
  for id in $(jq -r '.[].id' <<<"$packages"); do
    gitlab_pages "${PROJECT_PATH}/packages/${id}/package_files" |
      jq -r '[.[] | select((.status // "default") == "default")]
        | group_by(.file_name)[] | max_by(.id) | "\(.file_name) \(.file_sha256)"' ||
      return 1
  done
}

# platform:extension:arch(optional)
declare -a artifacts=(
  "macos:dmg:"
  "windows:exe:"
  "android:apk:"
  "android:apk:armv7"
  "ios:ipa:"
)

if [[ "$LINUX_ARCH" == "all" || "$LINUX_ARCH" == "amd64" ]]; then
  artifacts+=("linux:deb:amd64" "linux:rpm:amd64" "linux:pkg.tar.zst:amd64")
fi
if [[ "$LINUX_ARCH" == "all" || "$LINUX_ARCH" == "arm64" ]]; then
  artifacts+=("linux:deb:arm64" "linux:rpm:arm64" "linux:pkg.tar.zst:arm64")
fi

# Check the whole candidate set before uploading anything.
files=()
for artifact in "${artifacts[@]}"; do
  IFS=':' read -r platform extension arch <<<"$artifact"
  if ! should_upload "$platform"; then
    continue
  fi
  files+=("$(artifact_path "$platform" "$extension" "$arch")")
done

if [[ ${#files[@]} -eq 0 ]]; then
  error "No release artifacts selected for: $PLATFORMS"
  exit 1
fi

echo "Publishing artifacts to GitLab:"
echo "  Build type:    $BUILD_TYPE"
echo "  Version:       $VERSION"
echo "  Package:       $PACKAGE"
echo "  Platforms:     $PLATFORMS"
echo ""

existing="$(existing_files)"

for file in "${files[@]}"; do
  filename="$(basename "$file")"
  checksum="$(sha256sum "$file" | awk '{print $1}')"
  # Re-runs skip identical files; a rebuilt file is uploaded again.
  if grep -Fxq "$filename $checksum" <<<"$existing"; then
    echo "= $filename already uploaded"
    continue
  fi
  echo "↑ Uploading $filename"
  gitlab_api PUT "${PACKAGE_PATH}/${filename}" --upload-file "$file" >/dev/null
  echo "✓ ${GITLAB_API}${PACKAGE_PATH}/${filename}"
done

TAG="v${VERSION}"
RELEASE_PATH="${PROJECT_PATH}/releases/${TAG}"

link_json() {
  local filename="$1"
  jq -n --arg name "$filename" --arg url "${GITLAB_API}${PACKAGE_PATH}/${filename}" \
    '{name: $name, url: $url, direct_asset_path: ("/" + $name), link_type: "package"}'
}

# publish_release creates the GitLab release for this version,
# or fills in links an earlier run missed.
publish_release() {
  local status=0 branch links payload linked filename file
  gitlab_api GET "$RELEASE_PATH" >/dev/null || status=$?
  if [[ "$status" -eq 4 ]]; then
    # The GitLab project doesn't hold our commits, so tag its default branch.
    branch="$(gitlab_api GET "$PROJECT_PATH" | jq -r '.default_branch // empty')" || true
    if [[ -z "$branch" ]]; then
      error "Cannot read GitLab project ${GITLAB_PROJECT}, or it has no default branch to tag."
      exit 1
    fi
    links="$(for file in "${files[@]}"; do link_json "$(basename "$file")"; done | jq -s .)"
    payload="$(jq -n --arg tag "$TAG" --arg ref "$branch" --argjson links "$links" \
      --arg notes "https://github.com/${GITHUB_REPOSITORY:-getlantern/lantern}/releases/tag/${TAG}" \
      --arg released_at "${RELEASED_AT:-}" \
      '{tag_name: $tag, ref: $ref, name: ("Lantern " + $tag),
        description: ("Release notes: " + $notes), assets: {links: $links}}
        + (if $released_at == "" then {} else {released_at: $released_at} end)')"
    gitlab_api POST "${PROJECT_PATH}/releases" \
      --header "Content-Type: application/json" --data "$payload" >/dev/null
    echo "✓ Created GitLab release $TAG"
  elif [[ "$status" -ne 0 ]]; then
    exit "$status"
  else
    # A re-run keeps the release and fills in links an earlier run missed.
    linked="$(gitlab_api GET "${RELEASE_PATH}/assets/links?per_page=100" | jq -r '.[].name')"
    for file in "${files[@]}"; do
      filename="$(basename "$file")"
      if grep -Fxq "$filename" <<<"$linked"; then
        continue
      fi
      gitlab_api POST "${RELEASE_PATH}/assets/links" \
        --header "Content-Type: application/json" --data "$(link_json "$filename")" >/dev/null
      echo "✓ Linked $filename to GitLab release $TAG"
    done
  fi
}

# package_versions prints "<id> <version>" for every version of a package.
# GitLab matches package_name loosely, so filter on the exact name.
package_versions() {
  local name="$1" packages status=0
  packages="$(gitlab_pages "${PROJECT_PATH}/packages?package_type=generic&package_name=${name}")" ||
    status=$?
  [[ "$status" -eq 4 ]] && return 0
  [[ "$status" -ne 0 ]] && return "$status"
  jq -r --arg name "$name" '.[] | select(.name == $name) | "\(.id) \(.version)"' <<<"$packages"
}

# newer reports whether version $1 sorts after version $2.
newer() {
  [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

delete_package() {
  local id="$1" version="$2" status=0
  gitlab_api DELETE "${PROJECT_PATH}/packages/${id}" >/dev/null || status=$?
  [[ "$status" -ne 0 && "$status" -ne 4 ]] && return "$status"
  echo "- Pruned ${version} (package ${id})"
}

# prune keeps the newest GITLAB_KEEP_RELEASES production versions and only
# betas whose base version is newer than the newest production version.
prune() {
  local production betas current latest id version status
  production="$(package_versions lantern | sort -k2 -V -r)"
  [[ -z "$production" ]] && return 0
  current="$(head -1 <<<"$production" | cut -d' ' -f2)"
  # Partial releases still use retention slots, so never prune the
  # release that the permalink/latest downloads resolve through.
  status=0
  latest="$(gitlab_api GET "${PROJECT_PATH}/releases?per_page=1")" || status=$?
  [[ "$status" -ne 0 && "$status" -ne 4 ]] && return "$status"
  latest="$(jq -r '.[0].tag_name // empty' <<<"${latest:-[]}")"

  while read -r id version; do
    [[ "v${version}" == "$latest" ]] && continue
    # Partial releases never got a GitLab release, and GitLab answers a
    # DELETE of a missing release with 403, so check that it exists first.
    status=0
    gitlab_api GET "${PROJECT_PATH}/releases/v${version}" >/dev/null || status=$?
    if [[ "$status" -eq 0 ]]; then
      gitlab_api DELETE "${PROJECT_PATH}/releases/v${version}" >/dev/null || status=$?
    fi
    [[ "$status" -ne 0 && "$status" -ne 4 ]] && return "$status"
    delete_package "$id" "$version"
  done < <(tail -n +"$(( GITLAB_KEEP_RELEASES + 1 ))" <<<"$production")

  betas="$(package_versions lantern-beta)"
  while read -r id version; do
    [[ -z "$id" ]] && continue
    newer "${version%%-*}" "$current" && continue
    delete_package "$id" "$version"
  done <<<"$betas"
}

# Only a full production release may become "latest": the permalink serves
# files by name, so a partial or beta release would break other downloads.
if [[ "$BUILD_TYPE" == "production" && "$PLATFORMS" == "all" && "$LINUX_ARCH" == "all" ]]; then
  publish_release
else
  echo "Skipping GitLab release for $BUILD_TYPE/$PLATFORMS/$LINUX_ARCH"
fi

prune
