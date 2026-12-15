#!/usr/bin/env python3
"""Freeze a probe against existing production objects, then optionally replay."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import re

from pyrowave_benchmark import (add_workload_arguments, canonical_digest, digest,
                                run_probe, verify_fixture, workload_options)


def file_identity(path):
    path = Path(path).resolve()
    return {"path": str(path), "sha256": digest(path), "bytes": path.stat().st_size}


def select_objects(video_command, link_list):
    # Neither a stale object left by an incremental build nor a different product
    # archive may silently become an input to this executable.
    native_targets = {"MoonlightAppleVideo.build", "CPyrowaveBridge.build", "CMetalPyrowave.build", "CNativeVideoABI.build"}
    objects = list(map(Path, video_command["objects"]))
    objects += [Path(line) for line in Path(link_list).read_text().splitlines()
                if any(part in native_targets for part in Path(line).parts)]
    if not objects or not any("CPyrowaveBridge.build" in path.parts for path in objects):
        raise ValueError("production link list has no direct PyroWave bridge objects")
    return list(dict.fromkeys(objects))


def module_headers(modulemaps):
    """Observe declared module headers; not an SDK/transitive-header audit."""
    result = []
    for modulemap in modulemaps:
        for relative in re.findall(r'(?:umbrella(?:\s+header)?|header)\s+"([^"]+)"', modulemap.read_text()):
            path = (modulemap.parent / relative).resolve()
            if path.is_dir():
                result += sorted(value for value in path.rglob("*") if value.suffix in (".h", ".hpp"))
            elif path.is_file():
                result.append(path)
    return list(dict.fromkeys(result))


def git_observation(directory):
    def output(arguments):
        result = subprocess.run(["git", "-C", str(directory), *arguments], capture_output=True)
        return result.stdout if result.returncode == 0 else None
    head, changes = output(["rev-parse", "HEAD"]), output(["diff", "--binary", "HEAD"])
    if head is None:
        return {"available": False}
    import hashlib
    return {"head": head.decode().strip(), "tracked_diff_sha256": hashlib.sha256(changes or b"").hexdigest(),
            "scope": "current tracked-source observation; not historical object compilation provenance; untracked files recorded only in explicit input hashes"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=Path(".build/debug"))
    parser.add_argument("--fixture", type=Path, required=True)
    add_workload_arguments(parser)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--compile-only", action="store_true")
    parser.add_argument("--optimize", action="store_true",
                        help="compile the harness with -O; required for an optimized benchmark-kit lane")
    args = parser.parse_args()
    try:
        profile = workload_options(args)
        fixture = verify_fixture(args.fixture, profile)
        root = Path(__file__).resolve().parent.parent
        build = args.build_dir.resolve()
        description_path = build / "description.json"
        if not description_path.is_file():
            raise ValueError("use a native SwiftPM build: swift build --build-system native --product swiftlight-replay")
        description = json.loads(description_path.read_text())
        video = next(value for key, value in description["swiftCommands"].items() if key.startswith("C.SwiftlightVideo-"))
        arguments = video["otherArguments"]
        target = arguments[arguments.index("-target") + 1]
        sdk = arguments[arguments.index("-sdk") + 1]
        swiftc = video["executable"]
        args.output.parent.mkdir(parents=True, exist_ok=True)
        directory = args.output.resolve().parent / (args.output.stem + "-build")
        directory.mkdir(parents=True, exist_ok=True)
        source = root / "scripts/pyrowave-benchmark-harness.swift"
        executable = directory / "pyrowave-benchmark"
        link_list = next((path for path in [build / "swiftlight-replay.product/Objects.LinkFileList",
                         build / "SwiftlightPackageTests.product/Objects.LinkFileList"] if path.is_file()), None)
        if link_list is None:
            raise ValueError("build swiftlight-replay or SwiftPM tests to create the production link list")
        objects = select_objects(video, link_list)
        modulemaps = []
        for index, argument in enumerate(arguments[:-1]):
            if argument == "-Xcc" and arguments[index + 1].startswith("-fmodule-map-file="):
                modulemaps.append(Path(arguments[index + 1].split("=", 1)[1]))
        # Harness optimization is explicit and recorded; comparisons require it to match.
        harness_flags = ["-O"] if args.optimize else []
        command = [swiftc, "-swift-version", "6", "-parse-as-library", *harness_flags, "-target", target, "-sdk", sdk,
                   "-module-cache-path", str(directory / "module-cache"), "-I", str(build / "Modules")]
        # Preserve exact Clang module/header search flags, including upstream
        # header directories outside the generated module-map directory.
        for index, argument in enumerate(arguments[:-1]):
            if argument == "-Xcc":
                command += ["-Xcc", arguments[index + 1]]
        command += [str(source), *map(str, objects), "-lc++", "-o", str(executable)]
        for framework in ["Foundation", "QuartzCore", "Metal", "CoreVideo", "CoreMedia", "VideoToolbox", "IOSurface"]:
            command += ["-framework", framework]
        # Module and object hashes describe actual compiler/linker inputs. The
        # current source bytes are explicitly only an observation, not proof that
        # an earlier build used them. Preserve that build's own provenance too.
        inputs = list(dict.fromkeys([source, description_path, link_list, *objects, *modulemaps, *module_headers(modulemaps),
                                    Path(video["moduleOutputPath"])]))
        before = [file_identity(path) for path in inputs]
        observed_sources = [file_identity(path) for path in video["sources"]]
        manifest = {"manifest_version": 1, "created_utc": datetime.now(timezone.utc).isoformat(),
                    "compiler_argv": command, "compiler_version": subprocess.check_output([swiftc, "--version"], text=True).strip(),
                    "production_swift_arguments": arguments, "build_directory": str(build),
                    "compiler_inputs": before, "compiler_inputs_sha256": canonical_digest(before),
                    "harness_sha256": digest(source), "harness_flags": harness_flags, "harness_repository_observation": git_observation(root),
                    "description_source_observations": observed_sources,
                    "header_scope": "module-declared headers only; system SDK and undeclared transitive headers are not hashed",
                    "source_attribution_limit": "current description-listed source hashes do not establish historical object inputs; no native-source provenance is inferred from object names",
                    "fixture": fixture, "profile_id": args.profile, "profile": profile,
                    "profile_sha256": canonical_digest(profile) if profile else None}
        compiled = subprocess.run(command, capture_output=True, text=True, timeout=120)
        (directory / "compile.stdout.log").write_text(compiled.stdout)
        (directory / "compile.stderr.log").write_text(compiled.stderr)
        manifest["compile_exit_code"] = compiled.returncode
        after = [file_identity(path) for path in inputs]
        manifest["compiler_inputs_unchanged"] = before == after
        if compiled.returncode == 0:
            manifest["executable_sha256"] = digest(executable)
        manifest_path = executable.with_suffix(".build.json")
        manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        if compiled.returncode:
            raise ValueError(f"probe compilation failed ({compiled.returncode}); see {directory / 'compile.stderr.log'}")
        if before != after:
            raise ValueError("compiler inputs changed while compiling; preserve attempt and rebuild in a quiet window")
        print(executable)
        if not args.compile_only:
            run_probe(executable, args.fixture, args.output, args, profile, manifest)
        return 0
    except (ValueError, StopIteration, KeyError, OSError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
