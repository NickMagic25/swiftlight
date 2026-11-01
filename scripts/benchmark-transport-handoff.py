#!/usr/bin/env python3
"""Compile/run a Release microbenchmark of both production frame-handoff paths.

Prepare native Release objects separately, after any live capture has finished:
  swift build --build-system native -c release --target SwiftlightTransport
The script never starts an app, socket, audio renderer, decoder, or streaming host.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import shlex
import shutil
import subprocess


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--trials", type=int, default=10)
    parser.add_argument("--samples-per-trial", type=int, default=100)
    parser.add_argument("--warmup", type=int, default=100)
    parser.add_argument("--raw-samples", action="store_true")
    parser.add_argument("--compile-only", action="store_true")
    args = parser.parse_args()
    if not 2 <= args.trials <= 100 or not 1 <= args.samples_per_trial <= 10_000 or not 0 <= args.warmup <= 10_000:
        parser.error("Require 2...100 trials, 1...10000 samples and 0...10000 warmup")
    root = Path(__file__).resolve().parent.parent
    build = (args.build_dir or root / f".build/{platform.machine()}-apple-macosx/release").resolve()
    if not (build / "description.json").is_file():
        parser.error("Require native Release objects: swift build --build-system native -c release --target SwiftlightTransport")
    description = json.loads((build / "description.json").read_text())
    commands = description["swiftCommands"]
    try:
        transport = next(value for key, value in commands.items() if key.startswith("C.SwiftlightTransport-"))
        core = next(value for key, value in commands.items() if key.startswith("C.SwiftlightCore-"))
    except StopIteration:
        parser.error("Build SwiftlightTransport and its SwiftlightCore dependency first")
    arguments = transport["otherArguments"]
    if "-O" not in arguments or any(argument.startswith("-sanitize") for argument in arguments):
        parser.error("Use optimized Release objects without sanitizers for timing")
    target = arguments[arguments.index("-target") + 1]
    if "-apple-macos" not in target:
        parser.error("This no-host CPU benchmark requires macOS native objects")
    swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()
    clang = subprocess.check_output(["xcrun", "--find", "clang"], text=True).strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    directory = args.output.resolve().parent / (args.output.stem + "-build")
    directory.mkdir(parents=True, exist_ok=True)
    bridge = root / "Sources/shared/CStreamBridge"
    common = bridge / "vendor/common-c"
    fixture = root / "Tests/NativeTransport/handoff_benchmark.c"
    fixture_header = fixture.with_suffix(".h")
    fixture_object = directory / "handoff_benchmark.o"
    fixture_module = directory / "HandoffBenchmarkFixture.modulemap"
    fixture_module.write_text('module HandoffBenchmarkFixture {\n  header ' + json.dumps(str(fixture_header)) + '\n  export *\n}\n')
    source = root / "scripts/transport-handoff-benchmark.swift"
    swift_sources = [root / "Sources/shared/SwiftlightTransport/StreamTransport.swift",
                     root / "Sources/shared/SwiftlightTransport/NativeVideoFrameAssembler.swift", source]
    executable = directory / "transport-handoff-benchmark"

    # The benchmark fixture includes the production owner in its own translation
    # unit; link all current CStreamBridge outputs except its ordinary object.
    native_objects = sorted((build / "CStreamBridge.build").rglob("*.o"))
    native_objects = [path for path in native_objects if path.name != "StreamBridge.c.o"]
    core_objects = [Path(path) for path in core.get("objects", [])]
    if not core_objects:
        core_objects = sorted((build / "SwiftlightCore.build").glob("*.swift.o"))
    if not native_objects or not core_objects:
        parser.error("Missing Release native or SwiftlightCore object files")
    for path in [*native_objects, *core_objects]:
        if not path.is_file():
            parser.error(f"Missing build object {path}")
    modulemap = build / "CStreamBridge.build/module.modulemap"
    if not modulemap.is_file():
        parser.error("Missing SwiftPM CStreamBridge module map")

    c_command = [clang, "-std=gnu11", "-O2", "-DNDEBUG", "-fblocks", "-fno-objc-arc",
                 "-target", target, "-isysroot", sdk,
                 "-D__APPLE_USE_RFC_3542", "-DHAS_SOCKLEN_T", "-DHAS_FCNTL", "-DHAS_POLL",
                 "-DHAS_GETADDRINFO", "-DHAS_GETNAMEINFO", "-DHAS_INET_PTON", "-DHAS_INET_NTOP", "-DHAS_MSGHDR_FLAGS"]
    for include in [bridge / "include", common / "src", common / "enet/include", common / "nanors",
                    common / "nanors/deps", common / "nanors/deps/obl", root / ".build/dependencies/include"]:
        c_command += ["-I", str(include)]
    c_command += ["-c", str(fixture), "-o", str(fixture_object)]
    command = [swiftc, "-O", "-whole-module-optimization", "-swift-version", "6", "-parse-as-library",
               "-module-name", "SwiftlightTransportHandoffBenchmark", "-target", target, "-sdk", sdk,
               "-module-cache-path", str(directory / "module-cache"), "-I", str(build / "Modules"),
               "-Xcc", f"-fmodule-map-file={modulemap}", "-Xcc", f"-fmodule-map-file={fixture_module}",
               "-Xcc", "-I", "-Xcc", str(bridge / "include")]
    command += list(map(str, [*swift_sources, fixture_object, *core_objects, *native_objects]))
    command += [str(root / ".build/dependencies/lib/libcrypto.a"), str(root / ".build/dependencies/lib/libopus.a")]
    for framework in ["Foundation", "AudioToolbox", "CoreAudio", "CoreMedia", "AVFoundation"]:
        command += ["-framework", framework]
    command += ["-o", str(executable)]
    subprocess.run(c_command, check=True, timeout=120)
    subprocess.run(command, check=True, timeout=120)
    metadata = {
        "swift_compile_command": shlex.join(command), "c_compile_command": shlex.join(c_command),
        "build_directory": str(build), "target": target,
        "swift_version": subprocess.check_output([swiftc, "--version"], text=True).strip(),
        "source_sha256": {str(path.relative_to(root)): sha256(path) for path in
                          [*swift_sources, Path(__file__).resolve(), fixture, fixture_header,
                           bridge / "StreamBridge.c", bridge / "include/StreamBridge.h"]},
        "linked_release_objects_sha256": {str(path): sha256(path) for path in [*core_objects, *native_objects]},
        "native_static_libraries_sha256": {str(path): sha256(path) for path in
            [root / ".build/dependencies/lib/libcrypto.a", root / ".build/dependencies/lib/libopus.a"]},
        "build_description_sha256": sha256(build / "description.json"),
        "executable_sha256": sha256(executable),
    }
    for relative in metadata["source_sha256"]:
        destination = directory / "source-snapshot" / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / relative, destination)
    metadata_path = directory / "build-metadata.json"
    metadata_path.write_text(json.dumps(metadata, indent=2, sort_keys=True) + "\n")
    print(executable, flush=True)
    if args.compile_only:
        return 0
    subprocess.run([str(executable), str(args.output.resolve()), str(args.trials), str(args.samples_per_trial),
                    str(args.warmup), "1" if args.raw_samples else "0", "release"], check=True, timeout=180)
    report = json.loads(args.output.read_text())
    report["build"] = metadata
    args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
