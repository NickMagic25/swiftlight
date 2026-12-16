#!/bin/bash
# Host-independent release checks; real decoder/Metal acceptance remains in validate-offline.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p artifacts .build/ModuleCache
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
export SWIFTLIGHT_RUN_HARDWARE_TESTS=0
export SWIFTLIGHT_AUDIO_SMOKE=0
scripts/bootstrap-dependencies.sh
scripts/validate-decoder-native.sh
SWIFTLIGHT_PYROWAVE_CPU_ONLY=1 scripts/validate-pyrowave-native.sh address
swift test --build-system native --disable-sandbox --manifest-cache none
scripts/validate-controller-package.sh
# The relocated host copy reuses bootstrap's verified OpenSSL build here. Without the
# prefix, the script builds the same pinned OpenSSL from source inside the copy.
HOST_PACKAGE_NATIVE_PREFIX="$PWD/.build/dependencies" scripts/validate-host-package.sh
python3 docs/dev/host-otp-vectors.py
python3 -m unittest discover -s Tests/DependencyPreparation -v
python3 -m unittest discover -s Tests/Release -v
python3 -m unittest discover -s Tests/NativeRunner -v
python3 Tests/BuildPackaging/test_build_app.py --output artifacts/build-packaging.json
scripts/validate-transport-native.sh
cp .build/native-transport-tests/*results.json artifacts/
python3 scripts/validate-artwork-store.py
python3 scripts/validate-display-publication.py
python3 scripts/validate-stream-window-lifecycle.py
python3 scripts/audit-decoder.py
