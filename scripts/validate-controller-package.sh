#!/bin/bash
# Proves the controller library stands alone: copies only its package directory
# outside this checkout, then runs its tests and the standalone example client
# there with fresh build and module caches. Nothing from Swiftlight is visible.
set -euo pipefail
cd "$(dirname "$0")/.."
source_dir="$PWD/Packages/moonlight-apple-controllers"
work="$(mktemp -d "${TMPDIR:-/tmp}/controller-package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
package="$work/moonlight-apple-controllers"

rsync -a --exclude .build --exclude '.build-*' --exclude .swiftpm --exclude Package.resolved \
  "$source_dir/" "$package/"
export CLANG_MODULE_CACHE_PATH="$work/ModuleCache"

# The library declares no package dependencies and imports no Swiftlight,
# transport, decoder or bootstrapped native module.
dependencies="$(cd "$package" && swift package --disable-sandbox --scratch-path "$work/manifest" dump-package |
  python3 -c 'import json, sys; print(len(json.load(sys.stdin)["dependencies"]))')"
if [[ "$dependencies" != 0 ]]; then
  echo "controller package declares $dependencies dependencies; expected none" >&2
  exit 1
fi
if grep -rnE '^\s*(@testable )?import (Swiftlight|CStreamBridge|CHostCrypto|CPyrowave|MoonlightAppleDecoder|MoonlightAppleVideo)' \
     "$package/Sources" "$package/Tests" "$package/examples"; then
  echo "controller package imports a Swiftlight module" >&2
  exit 1
fi

(cd "$package" && swift test --disable-sandbox --scratch-path "$work/package-build")
# GameController notifications are process-wide: in a parallel run another suite's connect
# refreshes every live manager. That can admit a waiting controller or offer owed ends again,
# so these suites' admission and exact retry-budget oracles also run alone.
(cd "$package" && CONTROLLER_TESTS_SERIAL=1 swift test --disable-sandbox --no-parallel \
  --scratch-path "$work/package-build" \
  --filter 'QARepair1DepartureOwnershipTests|QARepair2BoundedControls|R2Repair2BoundaryTests|FeedbackOwnershipTests|SessionOwnershipTests')
(cd "$package/examples/StandaloneSwiftClient" &&
  swift run --disable-sandbox --scratch-path "$work/example-build" StandaloneSwiftClient)
# The optional C interface: static library and shipped header (checked against the Swift-generated
# prototypes), linked with plain clang into the independent C scenario client, which replays the
# shared Swift/C parity corpus on its own main-thread run loop.
"$package/scripts/build-c-library.sh" --scratch-path "$work/c-build"
echo "Controller package: standalone tests, relocated example client and C client passed"
