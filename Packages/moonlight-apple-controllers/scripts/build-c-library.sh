#!/bin/bash
# Builds the optional C interface (static library MoonlightControllersC + the shipped header),
# checks the header against the Swift-generated prototypes, links the independent C scenario
# client with plain clang and runs the shared parity corpus through it, then prints the client's
# dependency closure.
#
#   scripts/build-c-library.sh [--scratch-path DIR] [--configuration debug|release] [--xcframework]
#
# --xcframework also builds the iOS device and simulator archives and packages all three with
# `xcodebuild -create-xcframework` (packaging only; nothing is signed or installed).
set -euo pipefail
cd "$(dirname "$0")/.."
package="$PWD"
scratch="$package/.build"
configuration=debug
xcframework=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scratch-path) scratch="$2"; shift 2 ;;
    --configuration) configuration="$2"; shift 2 ;;
    --xcframework) xcframework=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$scratch/ModuleCache}"
header_dir="$package/Sources/CMoonlightControllers/include"
mac_sdk="$(xcrun --sdk macosx --show-sdk-path)"

build() { # <scratch> [swift build options...]
  local path="$1"; shift
  swift build --disable-sandbox -c "$configuration" --product MoonlightControllersC --scratch-path "$path" "$@" >&2
  # One configuration per scratch path; the newest archive is this build's.
  ls -t $(find "$path" -name libMoonlightControllersC.a -path '*Products*') | head -1
}

mac_archive="$(build "$scratch/c-macos")"
echo "macOS archive: $mac_archive"

generated="$(find "$scratch/c-macos" -name MoonlightControllersC-Swift.h -path '*GeneratedModuleMaps*' -print -quit)"
python3 "$package/scripts/check-c-header.py" "$header_dir/moonlight_controllers.h" "$generated"

client="$scratch/c-client"
mkdir -p "$client"
# The link line a C client uses: its objects, the archive, and the SDK's Swift stub directory;
# the archive's autolink entries name the system frameworks and Swift runtime libraries.
clang -target arm64-apple-macos14.0 -std=c11 -Wall -Wextra -Werror -c "$package/examples/CScenarioClient/main.c" \
  -I "$header_dir" -o "$client/main.o"
link=(clang -target arm64-apple-macos14.0 "$client/main.o" "$mac_archive" -L"$mac_sdk/usr/lib/swift" -o "$client/CScenarioClient")
echo "link: ${link[*]}"
"${link[@]}"
MTL_HUD_ENABLED=0 "$client/CScenarioClient" --check "$package/Tests/ParityCorpus"
echo "dependency closure:"
otool -L "$client/CScenarioClient" | tail -n +2

if [[ "$xcframework" == 1 ]]; then
  ios_archive="$(build "$scratch/c-ios" --triple arm64-apple-ios17.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)")"
  sim_archive="$(build "$scratch/c-ios-sim" --triple arm64-apple-ios17.0-simulator --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)")"
  out="$scratch/MoonlightControllersC.xcframework"
  rm -rf "$out"
  xcodebuild -create-xcframework \
    -library "$mac_archive" -headers "$header_dir" \
    -library "$ios_archive" -headers "$header_dir" \
    -library "$sim_archive" -headers "$header_dir" \
    -output "$out"
  echo "xcframework: $out"
fi
