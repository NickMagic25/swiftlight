#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${CONFIGURATION:-debug}"
case "$configuration" in
  debug|release) ;;
  *) echo 'ERROR: CONFIGURATION must be debug or release' >&2; exit 1 ;;
esac

if [[ "${SIGNING_IDENTITY+x}" == x ]]; then
  signing_identity="$SIGNING_IDENTITY"
  if [[ -z "${signing_identity//[[:space:]]/}" ]]; then
    echo 'ERROR: SIGNING_IDENTITY is empty; use a certificate name/hash or - for an ad-hoc debug build' >&2
    exit 1
  fi
elif [[ "$configuration" == release ]]; then
  echo 'ERROR: Release builds require an explicit real SIGNING_IDENTITY; automatic or ad-hoc signing is only for debug builds' >&2
  exit 1
else
  if ! available_identities="$(security find-identity -v -p codesigning 2>&1)"; then
    echo 'ERROR: Cannot inspect code-signing identities. Set SIGNING_IDENTITY explicitly or check security find-identity -v -p codesigning' >&2
    exit 1
  fi
  signing_identities=()
  while IFS= read -r identity; do
    [[ -n "$identity" ]] && signing_identities+=("$identity")
  done < <(printf '%s\n' "$available_identities" | sed -En \
    's/^[[:space:]]*[0-9]+\)[[:space:]]+([[:xdigit:]]{40})[[:space:]]+"(Apple Development|Developer ID Application):[^"]+"[[:space:]]*$/\1/p' | sort -u)
  case "${#signing_identities[@]}" in
    0) signing_identity='-' ;;
    1) signing_identity="${signing_identities[0]}"
       printf 'Using the sole available Apple Development/Developer ID Application identity: %s\n' "$signing_identity" ;;
    *) echo 'ERROR: Multiple Apple Development/Developer ID Application identities are available; set SIGNING_IDENTITY explicitly' >&2
       exit 1 ;;
  esac
fi
if [[ "$signing_identity" == '-' ]]; then
  if [[ "$configuration" == release ]]; then
    echo 'ERROR: Release builds require a real SIGNING_IDENTITY; ad-hoc signing is not allowed' >&2
    exit 1
  fi
  echo 'NOTICE: This debug build uses ad-hoc signing. Rebuilding can trigger macOS Keychain authorization again; use a stable SIGNING_IDENTITY to retain the app signing identity across builds.' >&2
fi

export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
scripts/setup-project.sh --check
scripts/bootstrap-dependencies.sh
# Keep the secondary SwiftPM product distinct from Xcode's Swiftlight app target
# so UI test host lookup resolves the app bundle rather than a bare executable.
swift build --disable-sandbox --manifest-cache none -c "$configuration" --product swiftlight-desktop
bin_path="$(swift build --disable-sandbox --manifest-cache none -c "$configuration" --show-bin-path)"
app_path="$PWD/.build/Swiftlight.app"
stage_dir="$(mktemp -d "$PWD/.build/.Swiftlight-stage.XXXXXX")"
trap 'rm -rf "$stage_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
staged_app="$stage_dir/Swiftlight.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources/Licenses"
cp -f "$bin_path/swiftlight-desktop" "$staged_app/Contents/MacOS/Swiftlight"
cp -f App/Info.plist "$staged_app/Contents/Info.plist"
# SwiftPM does not expand Xcode build settings in the shared source plist.
python3 - "$staged_app/Contents/Info.plist" <<'PY'
import plistlib
import sys
from pathlib import Path

path = Path(sys.argv[1])
with path.open("rb") as source:
    info = plistlib.load(source)
if info.get("CFBundleIdentifier") == "$(PRODUCT_BUNDLE_IDENTIFIER)":
    info["CFBundleIdentifier"] = "net.edrisil.swiftlight"
    with path.open("wb") as destination:
        plistlib.dump(info, destination, sort_keys=False)
PY
cp -f App/AppIcon.icns "$staged_app/Contents/Resources/AppIcon.icns"
version_args=(--build-number "${BUILD_NUMBER:-1}" --plist "$staged_app/Contents/Info.plist")
if [[ -n "${RELEASE_TAG:-}" ]]; then
  version_args+=("$RELEASE_TAG")
fi
commit_sha="$(git rev-parse --verify HEAD 2>/dev/null || true)"
if [[ -n "$commit_sha" ]]; then
  version_args+=(--commit-sha "$commit_sha")
fi
python3 scripts/release-version.py "${version_args[@]}"
cp -f LICENSE "$staged_app/Contents/Resources/Licenses/Swiftlight.txt"
cp -f .build/dependencies/licenses/*.txt "$staged_app/Contents/Resources/Licenses/"
cp -f Sources/shared/CStreamBridge/vendor/common-c/LICENSE.txt "$staged_app/Contents/Resources/Licenses/moonlight-common-c.txt"
cp -f Packages/moonlight-apple-decoder/LICENSE "$staged_app/Contents/Resources/Licenses/MoonlightAppleVideo.txt"
cp -f "Dependencies/pyrowave/LICENSE" "$staged_app/Contents/Resources/Licenses/PyroWave.txt"
for entry in Sources/shared/CStreamBridge/vendor/common-c/enet/LICENSE Sources/shared/CStreamBridge/vendor/common-c/nanors/LICENSE; do
  if [[ -f "$entry" ]]; then cp -f "$entry" "$staged_app/Contents/Resources/Licenses/$(basename "$(dirname "$entry")").txt"; fi
done
signing_options=(--force --sign "$signing_identity")
if [[ "$configuration" == release ]]; then
  signing_options+=(--options runtime --timestamp)
fi
codesign "${signing_options[@]}" "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"
plutil -lint "$staged_app/Contents/Info.plist"
path_check="$(otool -L "$staged_app/Contents/MacOS/Swiftlight")"
if [[ "$path_check" == *'/opt/homebrew/'* ]]; then
  echo 'ERROR: application has a Homebrew dynamic-library dependency' >&2; exit 1
fi
# Exchange the complete directories atomically on the same volume. A failed swap
# leaves the old bundle intact; its executable is never opened for writing.
python3 - "$staged_app" "$app_path" <<'PY'
import ctypes
import os
import sys

staged, destination = sys.argv[1:]
if os.path.lexists(destination):
    if os.path.islink(destination) or not os.path.isdir(destination):
        raise SystemExit("ERROR: Existing app path must be a real directory; left unchanged")
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    renamex = libc.renamex_np
    renamex.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    renamex.restype = ctypes.c_int
    # RENAME_SWAP from the public macOS sys/stdio.h API.
    if renamex(os.fsencode(staged), os.fsencode(destination), 0x00000002):
        error = ctypes.get_errno()
        raise SystemExit(f"ERROR: Atomic app replacement failed: {os.strerror(error)}; old bundle unchanged")
else:
    os.rename(staged, destination)
PY
printf 'Built %s\n' "$app_path"
