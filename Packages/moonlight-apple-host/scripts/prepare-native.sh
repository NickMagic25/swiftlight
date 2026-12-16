#!/bin/bash
# Stage OpenSSL libcrypto for the package's private CHostCrypto bridge under
# .build/native, where Package.swift looks for it. Generated output only.
#
#   scripts/prepare-native.sh
#       Build pinned OpenSSL 3.6.4 for this Mac from its SHA-256-verified source
#       archive. Set OPENSSL_ARCHIVE=<path> to use an already-downloaded archive.
#   scripts/prepare-native.sh --macos-prefix DIR
#       Copy DIR/include/openssl and DIR/lib/libcrypto.a from an existing build of
#       the same pinned OpenSSL (Swiftlight's bootstrap uses this). No rebuild.
#   scripts/prepare-native.sh --ios-include DIR
#       Copy shared DIR/openssl headers for iOS/tvOS SDK builds. The consuming app supplies its
#       SDK-specific libcrypto search path; SwiftPM cannot select device/simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
native="$PWD/.build/native"
version=3.6.4
archive_sha=9bffaa1ad1e07b354c21bd3324ec02fa15579f45a7d0494b3e74bc449b7333ef
url="https://github.com/openssl/openssl/releases/download/openssl-$version/openssl-$version.tar.gz"

fail() { echo "prepare-native: $*" >&2; exit 1; }

# Replace one staged directory atomically enough for local builds.
stage_headers() {
  local source="$1" destination="$2"
  [[ -f "$source/openssl/evp.h" && -f "$source/openssl/opensslv.h" ]] || fail "no OpenSSL headers in $source"
  grep -q "OPENSSL_VERSION_TEXT.*\"OpenSSL $version " "$source/openssl/opensslv.h" ||
    fail "headers in $source are not OpenSSL $version"
  rm -rf "$destination.tmp"
  mkdir -p "$destination.tmp"
  cp -R "$source/openssl" "$destination.tmp/"
  rm -rf "$destination"
  mv "$destination.tmp" "$destination"
}

case "${1:-}" in
  --macos-prefix)
    [[ $# == 2 ]] || fail "usage: --macos-prefix DIR"
    prefix="$2"
    [[ -f "$prefix/lib/libcrypto.a" ]] || fail "no libcrypto.a in $prefix/lib"
    stage_headers "$prefix/include" "$native/macos/include"
    mkdir -p "$native/macos/lib"
    cp "$prefix/lib/libcrypto.a" "$native/macos/lib/libcrypto.a.tmp"
    mv -f "$native/macos/lib/libcrypto.a.tmp" "$native/macos/lib/libcrypto.a"
    printf 'OpenSSL %s; macos; copied from existing prefix\n' "$version" > "$native/macos/.moonlight-host-native"
    echo "Staged macOS libcrypto from existing prefix"
    ;;
  --ios-include)
    [[ $# == 2 ]] || fail "usage: --ios-include DIR"
    stage_headers "$2" "$native/ios/include"
    printf 'OpenSSL %s; ios/tvos shared headers; copied\n' "$version" > "$native/ios/.moonlight-host-native"
    echo "Staged iOS/tvOS OpenSSL headers; the app supplies its SDK libcrypto search path"
    ;;
  "")
    stamp="$native/macos/.moonlight-host-native"
    expected="OpenSSL $version; macos; built from source $archive_sha; $(uname -m); minimum 14.0"
    if [[ -f "$native/macos/lib/libcrypto.a" && -f "$stamp" && "$(cat "$stamp")" == "$expected" ]]; then
      echo "Native dependency verified: $expected"; exit 0
    fi
    sources="$native/sources"
    mkdir -p "$sources"
    archive="$sources/openssl-$version.tar.gz"
    if [[ -n "${OPENSSL_ARCHIVE:-}" ]]; then cp "$OPENSSL_ARCHIVE" "$archive"; fi
    [[ -f "$archive" ]] || curl --fail --location --retry 3 "$url" -o "$archive"
    echo "$archive_sha  $archive" | shasum -a 256 -c -
    case "$(uname -m)" in
      arm64) target=darwin64-arm64-cc ;;
      x86_64) target=darwin64-x86_64-cc ;;
      *) fail "unsupported macOS architecture" ;;
    esac
    rm -rf "$sources/openssl-$version" "$native/macos"
    tar -xzf "$archive" -C "$sources"
    (
      cd "$sources/openssl-$version"
      ./Configure "$target" no-shared no-tests no-apps \
        --prefix="$native/macos" --libdir=lib -mmacosx-version-min=14.0
      make -j "${MOONLIGHT_HOST_BUILD_JOBS:-8}"
      make install_sw
    )
    mkdir -p "$native/macos/licenses"
    tar -xOf "$archive" "openssl-$version/LICENSE.txt" > "$native/macos/licenses/OpenSSL.txt"
    printf '%s\n' "$expected" > "$stamp"
    echo "Built $expected"
    ;;
  *) fail "usage: scripts/prepare-native.sh [--macos-prefix DIR | --ios-include DIR]" ;;
esac
