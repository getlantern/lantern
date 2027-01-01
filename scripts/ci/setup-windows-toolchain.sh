#!/usr/bin/env bash
# GitHub's Windows image already has a usable MinGW toolchain. Install only
# when it is missing, rather than downloading a second compiler onto PATH.
set -euo pipefail

# The Windows ARM64 image has no ARM64 MinGW; use a pinned llvm-mingw for cgo.
if [[ "${RUNNER_ARCH:-}" == ARM64 ]]; then
  version=20261202
  sha256=cd0f47fbc4ce22b9b584fc57e0b9a0107fca4230c462c26302415834fa880d0a
  name=llvm-mingw-$version-ucrt-aarch64
  curl -fsSL --retry 3 -o "$RUNNER_TEMP/$name.zip" \
    "https://github.com/mstorsjo/llvm-mingw/releases/download/$version/$name.zip"
  echo "$sha256  $RUNNER_TEMP/$name.zip" | sha256sum -c -
  unzip -q "$RUNNER_TEMP/$name.zip" -d "$RUNNER_TEMP"
  cygpath -w "$RUNNER_TEMP/$name/bin" >> "$GITHUB_PATH"
  echo "CC=aarch64-w64-mingw32-gcc" >> "$GITHUB_ENV"
  command -v make >/dev/null 2>&1 || bash "$(dirname "$0")/choco-retry.sh" make -y
  exit 0
fi

if command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1 &&
  target=$(gcc -dumpmachine 2>/dev/null); then
  if [[ "$target" == x86_64-*-mingw32 ]]; then
    echo "Using preinstalled MinGW ($target)"
    gcc --version
    make --version
    exit 0
  fi
fi

bash "$(dirname "$0")/choco-retry.sh" mingw -y
