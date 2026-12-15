#!/bin/bash
# Proves the GameStream host library stands alone: copies only its package directory
# outside this checkout, prepares its own native libcrypto there, then runs its tests
# and the standalone example client with fresh build and module caches. Nothing from
# Swiftlight, and no stored owner credential, Keychain item or external host, is used.
#
# By default the copy builds pinned OpenSSL from source (reusing this checkout's
# verified archive when present, still SHA-256 checked). Set
# HOST_PACKAGE_NATIVE_PREFIX=<prefix> to copy an existing build instead.
set -euo pipefail
cd "$(dirname "$0")/.."
source_dir="$PWD/Packages/moonlight-apple-host"
work="$(mktemp -d "${TMPDIR:-/tmp}/host-package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
package="$work/moonlight-apple-host"

rsync -a --exclude .build --exclude '.build-*' --exclude .swiftpm --exclude Package.resolved \
  "$source_dir/" "$package/"
export CLANG_MODULE_CACHE_PATH="$work/ModuleCache"

dependencies="$(cd "$package" && swift package --disable-sandbox --scratch-path "$work/manifest" dump-package |
  python3 -c 'import json, sys; print(len(json.load(sys.stdin)["dependencies"]))')"
if [[ "$dependencies" != 0 ]]; then
  echo "host package declares $dependencies dependencies; expected none" >&2
  exit 1
fi
if grep -rnE '^\s*(@testable )?import (Swiftlight|CStreamBridge|CPyrowave|MoonlightAppleVideo|MoonlightAppleDecoder|MoonlightControllerCore|MoonlightAppleControllers)' \
     "$package/Sources" "$package/Tests" "$package/examples"; then
  echo "host package imports a Swiftlight or unrelated module" >&2
  exit 1
fi

if [[ -n "${HOST_PACKAGE_NATIVE_PREFIX:-}" ]]; then
  "$package/scripts/prepare-native.sh" --macos-prefix "$HOST_PACKAGE_NATIVE_PREFIX"
else
  archive="$PWD/.build/dependency-sources/openssl-3.6.4.tar.gz"
  if [[ -f "$archive" ]]; then
    OPENSSL_ARCHIVE="$archive" "$package/scripts/prepare-native.sh"
  else
    "$package/scripts/prepare-native.sh"
  fi
fi

(cd "$package" && swift test --disable-sandbox --scratch-path "$work/package-build")
(cd "$package/examples/StandaloneHostClient" &&
  swift run --disable-sandbox --scratch-path "$work/example-build" StandaloneHostClient)
echo "Host package: standalone tests and relocated example client passed"
