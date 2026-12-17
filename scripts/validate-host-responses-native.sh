#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# No sockets, audio, controller APIs or live sessions are opened by this program.
# Preparation verifies immutable pins/patches; it is not dependency bootstrap.
python3 scripts/prepare-common-c.py
if [[ ! -f .build/dependencies/lib/libcrypto.a ]]; then
    echo 'Missing native dependencies: run scripts/bootstrap-dependencies.sh before this check.' >&2
    exit 1
fi
mkdir -p .build/native-host-response-tests
common=Sources/shared/CStreamBridge/vendor/common-c
files=("$common"/src/*.c
    "$common"/enet/{callbacks,compress,host,list,packet,peer,protocol,unix}.c
    "$common/nanors/rs.c" "$common/nanors/deps/obl/oblas_common.c" "$common/nanors/deps/obl/oblas_lite.c")
xcrun clang -std=gnu11 -g -O1 -fsanitize="${SWIFTLIGHT_SANITIZERS:-address,undefined}" \
    -D__APPLE_USE_RFC_3542 -DHAS_SOCKLEN_T -DHAS_FCNTL -DHAS_POLL -DHAS_GETADDRINFO \
    -DHAS_GETNAMEINFO -DHAS_INET_PTON -DHAS_INET_NTOP -DHAS_MSGHDR_FLAGS -DNDEBUG \
    -DLC_STEAM_CALLBACK_SELF_TEST \
    -I"$common/src" -I"$common/enet/include" -I"$common/nanors" \
    -I"$common/nanors/deps" -I"$common/nanors/deps/obl" -I.build/dependencies/include \
    "${files[@]}" Tests/NativeTransport/host_responses.c .build/dependencies/lib/libcrypto.a \
    -o .build/native-host-response-tests/validate
.build/native-host-response-tests/validate Tests/NativeTransport/Fixtures/HostResponses \
    | tee .build/native-host-response-tests/results.json
