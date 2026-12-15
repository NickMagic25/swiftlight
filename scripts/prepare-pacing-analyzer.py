#!/usr/bin/env python3
"""Prepare the optimized, relocatable pacing analyzer; never run a measurement."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
INTERFACE = "swiftlight.pacing-analyzer/1"
SOURCES = ["Sources/shared/SwiftlightCore/StreamPacingCapture.swift",
           "Sources/shared/SwiftlightCore/StreamPacingEvaluation.swift",
           "Tests/PacingAnalyzer/main.swift"]
PREPARER = "scripts/prepare-pacing-analyzer.py"


def command(arguments, cwd=None):
    result = subprocess.run(arguments, cwd=cwd, capture_output=True, text=True)
    if result.returncode:
        # Compiler and tool errors can contain personal build paths. Keep them
        # outside the public manifest and this command's safe error surface.
        logs = ROOT / ".build/pacing-analyzer-preparation"
        logs.mkdir(parents=True, exist_ok=True)
        descriptor, name = tempfile.mkstemp(prefix="tool-failure-", suffix=".log", dir=logs)
        with os.fdopen(descriptor, "w") as log:
            log.write(result.stdout + result.stderr)
        raise ValueError("preparation tool failed")
    return result.stdout.strip()


def hashes():
    return {name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
            for name in [*SOURCES, PREPARER]}


def verify_binary(binary, architecture):
    actual = command(["xcrun", "lipo", "-archs", str(binary)]).split()
    if actual != [architecture]:
        raise ValueError("unexpected analyzer architecture")
    load = command(["xcrun", "otool", "-l", str(binary)])
    minimum = re.findall(r"^\s*minos\s+(\S+)", load, re.MULTILINE)
    if len(minimum) != 1 or tuple(map(int, minimum[0].split("."))) not in [(14, 0), (14, 0, 0)]:
        raise ValueError("unexpected minimum macOS")
    rpaths = re.findall(r"cmd LC_RPATH\n.*?\n\s*path (.*?) \(offset", load, re.DOTALL)
    if any(path != "/usr/lib/swift" for path in rpaths):
        raise ValueError("non-system runtime search path")
    libraries = command(["xcrun", "otool", "-L", str(binary)]).splitlines()[1:]
    for line in libraries:
        library = line.strip().split(" (", 1)[0]
        system = library.startswith(("/usr/lib/", "/System/Library/"))
        swift = library.startswith("@rpath/libswift") and library.endswith(".dylib") and "/usr/lib/swift" in rpaths
        if not (system or swift):
            raise ValueError("non-system analyzer dependency")
    return actual


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True,
                        help="New analyzer directory itself, not its parent")
    args = parser.parse_args()
    output = args.output.absolute()
    if output.exists() or output.is_symlink():
        raise ValueError("output already exists")
    architecture = platform.machine()
    if architecture not in ("arm64", "x86_64"):
        raise ValueError("unsupported analyzer architecture")
    compiler = command(["xcrun", "--find", "swiftc"])
    version = command([compiler, "--version"])
    sdk = command(["xcrun", "--sdk", "macosx", "--show-sdk-path"])
    revision = command(["git", "-C", str(ROOT), "rev-parse", "HEAD"])
    if not re.fullmatch(r"[0-9a-f]{40,64}", revision):
        raise ValueError("unavailable source revision")
    source_hashes = hashes()
    canonical = json.dumps(source_hashes, sort_keys=True, separators=(",", ":")).encode()
    # ModuleCache is relative to the private preparation working directory. The
    # exact flags stay reproducible without embedding a workstation path.
    flags = ["-swift-version", "6", "-parse-as-library", "-O", "-target",
             architecture + "-apple-macosx14.0", "-sdk", "MacOSX.sdk", "-module-cache-path", "ModuleCache"]
    metadata = {"interface": INTERFACE, "executable": "pacing-analyzer",
                "source_revision": revision, "source_sha256": source_hashes,
                "source_manifest_sha256": hashlib.sha256(canonical).hexdigest(),
                "compiler_version": version, "flags": flags, "architectures": [architecture],
                "minimum_macos": "14.0", "build_configuration": "release-optimized",
                "max_input_bytes": 1_073_741_824, "capabilities": ["format-capture"]}
    scratch = ROOT / ".build/pacing-analyzer-preparation"
    scratch.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="prepare-", dir=scratch) as temporary:
        staging = Path(temporary)
        (staging / "MacOSX.sdk").symlink_to(sdk, target_is_directory=True)
        payload = json.dumps(metadata, sort_keys=True, separators=(",", ":"))
        literal = payload.replace("\\", "\\\\").replace('"', '\\"')
        generated = staging / "PacingAnalyzerBuild.swift"
        generated.write_text('enum PacingAnalyzerBuild { static let metadataJSON = "' + literal + '" }\n')
        binary = staging / "pacing-analyzer"
        command([compiler, *flags, *[str(ROOT / name) for name in SOURCES], str(generated), "-o", str(binary)], cwd=staging)
        verify_binary(binary, architecture)
        if hashes() != source_hashes:
            raise ValueError("source changed during preparation")
        manifest = dict(metadata, executable_sha256=hashlib.sha256(binary.read_bytes()).hexdigest())
        output.parent.mkdir(parents=True, exist_ok=True)
        output.mkdir()  # Exclusive claim. An existing output is never replaced.
        with (output / "pacing-analyzer").open("xb") as destination:
            destination.write(binary.read_bytes())
        (output / "pacing-analyzer").chmod(0o755)
        with (output / "analyzer.json").open("x") as destination:
            json.dump(manifest, destination, indent=2, sort_keys=True)
            destination.write("\n")
        checked = json.loads(command([str(output / "pacing-analyzer"), "--interface"]))
        if checked != manifest:
            raise ValueError("prepared analyzer identity mismatch")
    print(INTERFACE + " prepared; optimized CPU analyzer only, no physical acceptance")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError):
        print("Pacing analyzer preparation failed: invalid output, toolchain, inputs or runtime dependencies.", file=__import__("sys").stderr)
        raise SystemExit(1)
