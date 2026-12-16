#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scope=full
result_name=results.json
if [[ "${1:-}" == --local-only && $# == 1 ]]; then
 scope=local-only
 result_name=local-only-results.json
 if [[ "${SWIFTLIGHT_AUDIO_SMOKE:-0}" != 0 ]]; then
  echo '--local-only excludes audio-device smoke; unset SWIFTLIGHT_AUDIO_SMOKE.' >&2
  exit 2
 fi
elif [[ $# != 0 ]]; then
 echo 'Usage: scripts/validate-transport-native.sh [--local-only]' >&2
 exit 2
fi
mkdir -p .build/native-transport-tests
run_dir="$(mktemp -d .build/native-transport-tests/run.XXXXXX)"
timeout="${SWIFTLIGHT_NATIVE_TIMEOUT_SECONDS:-180}"
# Preserve earlier compatibility outputs, but do not leave an old PASS at the
# selected current-result path if this invocation fails before producing one.
prior_results=("$result_name")
if [[ "$scope" == full ]]; then
 prior_results+=(network-frames-results.json audio-results.json audio-recovery-results.json)
fi
for prior in "${prior_results[@]}"; do
 if [[ -f ".build/native-transport-tests/$prior" ]]; then
  mv ".build/native-transport-tests/$prior" "$run_dir/previous-$prior"
 fi
done
runner=(python3 scripts/run-native-stage.py --timeout "$timeout"
 --source scripts/validate-transport-native.sh --source scripts/run-native-stage.py
 --source scripts/prepare-common-c.py --source Dependencies/versions.json
 --source Tests/NativeTransport/main.c --source Tests/NativeTransport/network_frames.c
 --source Tests/NativeTransport/audio.m --source Sources/shared/CStreamBridge/StreamBridge.c)
stage() {
 local name="$1" artifact="$2"
 shift 2
 "${runner[@]}" --stage "$name" --record "$run_dir/$name.json" --artifact "$artifact" -- "$@"
}
trap 'echo "Native validation incomplete; receipts/logs: $run_dir" >&2' ERR
stage prepare Sources/shared/CStreamBridge/vendor/common-c/.swiftlight-source.json python3 scripts/prepare-common-c.py
bridge=Sources/shared/CStreamBridge
common="$bridge/vendor/common-c"
files=("$bridge/StreamBridge.c" "$bridge/AudioRing.c" "$bridge/AudioOutput.c" "$bridge/AudioFormat.c" "$bridge/AudioSpatialOutput.m" "$common"/src/*.c
 "$common"/enet/{callbacks,compress,host,list,packet,peer,protocol,unix}.c
 "$common/nanors/rs.c" "$common/nanors/deps/obl/oblas_common.c" "$common/nanors/deps/obl/oblas_lite.c")
stage main-compile "$run_dir/validate" xcrun clang -std=gnu11 -fblocks -g -O1 -fsanitize="${SWIFTLIGHT_SANITIZERS:-address,undefined}" \
 -D__APPLE_USE_RFC_3542 -DHAS_SOCKLEN_T -DHAS_FCNTL -DHAS_POLL -DHAS_GETADDRINFO \
 -DHAS_GETNAMEINFO -DHAS_INET_PTON -DHAS_INET_NTOP -DHAS_MSGHDR_FLAGS -DNDEBUG -DLC_STEAM_CALLBACK_SELF_TEST -DLC_ROUTE_DIAGNOSTICS_SELF_TEST \
 -I"$bridge/include" -I"$common/src" -I"$common/enet/include" -I"$common/nanors" \
 -I"$common/nanors/deps" -I"$common/nanors/deps/obl" -I.build/dependencies/include \
 "${files[@]}" Tests/NativeTransport/main.c .build/dependencies/lib/libcrypto.a \
 .build/dependencies/lib/libopus.a -framework AudioToolbox -framework CoreAudio -framework CoreMedia -framework AVFoundation -framework Foundation \
 -o "$run_dir/validate"
if [[ "$scope" == local-only ]]; then
 stage main-run "$run_dir/validate" "$run_dir/validate" --local-only
else
 stage main-run "$run_dir/validate" "$run_dir/validate"
fi
if [[ "$scope" == local-only ]]; then
 cp "$run_dir/main-run.stdout.log" ".build/native-transport-tests/$result_name"
 printf '{"status":"PASS","scope":"local-only","connection_route_probe_network_audio_suites":"not_run"}\n' > "$run_dir/complete.json"
 cat "$run_dir/main-run.stdout.log"
 echo "Native validation completed (local-only); receipts/logs: $run_dir" >&2
 exit 0
fi
# Independently link the real RTP queue against no-host callbacks so packet-loss
# scenarios cannot mutate common-c's process-global live connection state.
stage network-compile "$run_dir/network-frames" xcrun clang -std=gnu11 -g -O1 -fsanitize="${SWIFTLIGHT_SANITIZERS:-address,undefined}" \
 -D__APPLE_USE_RFC_3542 -DNDEBUG -I"$common/src" -I"$common/enet/include" \
 -I"$common/nanors" -I"$common/nanors/deps" -I"$common/nanors/deps/obl" -I.build/dependencies/include \
 "$common/src/RtpVideoQueue.c" "$common/nanors/rs.c" \
 "$common/nanors/deps/obl/oblas_common.c" "$common/nanors/deps/obl/oblas_lite.c" \
 Tests/NativeTransport/network_frames.c -o "$run_dir/network-frames"
stage network-run "$run_dir/network-frames" "$run_dir/network-frames"
# Test speaker labels, downmix impulses, CoreMedia ownership/timestamps without
# opening a device. Set SWIFTLIGHT_AUDIO_SMOKE=1 for short, quiet local playback.
stage audio-compile "$run_dir/audio" xcrun clang -std=gnu11 -fblocks -g -O1 -fsanitize="${SWIFTLIGHT_SANITIZERS:-address,undefined}" \
 -I"$bridge" -I"$bridge/include" -I.build/dependencies/include \
 "$bridge/AudioOutput.c" "$bridge/AudioRing.c" "$bridge/AudioFormat.c" "$bridge/AudioSpatialOutput.m" \
 Tests/NativeTransport/audio.m .build/dependencies/lib/libopus.a \
 -framework AudioToolbox -framework CoreAudio -framework CoreMedia -framework AVFoundation -framework Foundation \
 -o "$run_dir/audio"
stage audio-run "$run_dir/audio" "$run_dir/audio"
# Exercise a real renderer replacement, stale notifications, and teardown with
# asynchronous removal pending. This test opens the current audio output and
# therefore only runs with the explicit quiet-playback smoke option.
if [[ "${SWIFTLIGHT_AUDIO_SMOKE:-0}" == "1" ]]; then
 stage audio-recovery-compile "$run_dir/audio-recovery" xcrun clang -std=gnu11 -fblocks -g -O1 -fsanitize="${SWIFTLIGHT_SANITIZERS:-address,undefined}" \
  -I"$bridge" -I"$bridge/include" -I.build/dependencies/include \
  "$bridge/AudioRing.c" "$bridge/AudioFormat.c" Tests/NativeTransport/audio_recovery.m \
  -framework AudioToolbox -framework CoreAudio -framework CoreMedia -framework AVFoundation -framework Foundation \
  -o "$run_dir/audio-recovery"
 stage audio-recovery-run "$run_dir/audio-recovery" "$run_dir/audio-recovery"
fi
# Only a fully completed selection publishes compatibility result files. Each run
# retains its own receipts and partial logs regardless of terminal outcome.
cp "$run_dir/main-run.stdout.log" ".build/native-transport-tests/$result_name"
cp "$run_dir/network-run.stdout.log" .build/native-transport-tests/network-frames-results.json
cp "$run_dir/audio-run.stdout.log" .build/native-transport-tests/audio-results.json
if [[ "${SWIFTLIGHT_AUDIO_SMOKE:-0}" == 1 ]]; then
 cp "$run_dir/audio-recovery-run.stdout.log" .build/native-transport-tests/audio-recovery-results.json
fi
printf '{"status":"PASS","scope":"%s"}\n' "$scope" > "$run_dir/complete.json"
cat "$run_dir/main-run.stdout.log" "$run_dir/network-run.stdout.log" "$run_dir/audio-run.stdout.log"
if [[ "${SWIFTLIGHT_AUDIO_SMOKE:-0}" == 1 ]]; then
 cat "$run_dir/audio-recovery-run.stdout.log"
fi
echo "Native validation completed ($scope); receipts/logs: $run_dir" >&2
