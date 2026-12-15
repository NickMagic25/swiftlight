#!/usr/bin/env python3
"""Prepare a new optimized, unsigned primary app build; never launch or install it."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import uuid

from fixture_source import source_files

ROOT = Path(__file__).resolve().parents[1]
INTERFACE = "swiftlight.pacing-capture-app/1"
SDK_PLATFORMS = {"macosx": "macos", "iphonesimulator": "ios-simulator", "iphoneos": "ios"}
DESTINATIONS = {"macosx": "platform=macOS", "iphonesimulator": "generic/platform=iOS Simulator", "iphoneos": "generic/platform=iOS"}


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def write_json(path, value):
    with path.open("x") as target:
        json.dump(value, target, indent=2, sort_keys=True)
        target.write("\n")


def execute(command, *, log=None, root=ROOT):
    result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if log is not None:
        log.write_text(result.stdout + result.stderr)
    if result.returncode:
        raise subprocess.CalledProcessError(result.returncode, command)
    return result.stdout.strip()


def within(path, parent):
    try:
        path.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def source_manifest(root, output):
    files = set(source_files(root))
    # Bootstrap's actual generated transport sources are build inputs too.
    generated = root / "Sources/shared/CStreamBridge/vendor/common-c"
    if generated.is_dir():
        files.update(path for path in generated.rglob("*") if path.is_file())
    entries = {path.relative_to(root).as_posix(): digest(path) for path in sorted(files)
               if path.is_file() and not within(path, output)}
    if not entries:
        raise ValueError("emptySourceManifest")
    return entries


def native_inputs(root, sdk):
    prefix = root / ".build/dependencies"
    directories = [prefix / ("lib" if sdk == "macosx" else SDK_PLATFORMS[sdk] + "/lib"),
                   prefix / ("include" if sdk == "macosx" else "mobile/include")]
    entries = {path.relative_to(root).as_posix(): digest(path) for directory in directories
               for path in sorted(directory.rglob("*")) if path.is_file()}
    if not any(path.endswith("/libcrypto.a") for path in entries) or not any(path.endswith("/libopus.a") for path in entries):
        raise ValueError("missingPreparedNativeLibraries")
    return entries


def build_command(output, sdk, architecture, capture_support=True):
    conditions = "$(inherited) SWIFTLIGHT_BENCHMARK_CAPTURE" if capture_support else "$(inherited)"
    return ["xcodebuild", "-project", "Swiftlight.xcodeproj", "-scheme", "Swiftlight",
            "-configuration", "Release", "-sdk", sdk, "-destination", DESTINATIONS[sdk],
            "ARCHS=" + architecture, "-derivedDataPath", str(output / "derived-data"),
            "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM=",
            "ONLY_ACTIVE_ARCH=YES", "SWIFT_OPTIMIZATION_LEVEL=-O", "SWIFT_COMPILATION_MODE=wholemodule",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS=" + conditions]


def validate_settings(settings, capture_support):
    conditions = str(settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")).split()
    if "DEBUG" in conditions or ("SWIFTLIGHT_BENCHMARK_CAPTURE" in conditions) != capture_support:
        raise ValueError("unexpectedCaptureCompilationConditions")
    if (settings.get("CONFIGURATION") != "Release" or settings.get("SWIFT_COMPILATION_MODE") != "wholemodule"
            or settings.get("SWIFT_OPTIMIZATION_LEVEL") != "-O" or settings.get("CODE_SIGNING_ALLOWED") != "NO"):
        raise ValueError("unexpectedOptimizationOrSigning")


def prepare(output, sdk, ordinary_release=False, skip_bootstrap=False, *, root=ROOT):
    # Existing files, directories and symlinks are refused before any build action.
    output.mkdir(parents=True, exist_ok=False)
    private = root / ".build/pacing-capture-preparation" / uuid.uuid4().hex
    private.mkdir(parents=True, exist_ok=False)
    stage = "bootstrap"
    try:
        if not skip_bootstrap:
            execute(["bash", "scripts/bootstrap-dependencies.sh", "--platform", SDK_PLATFORMS[sdk]],
                    log=private / "bootstrap.log", root=root)
        architecture = "arm64" if sdk == "iphoneos" else platform.machine()
        if architecture not in ("arm64", "x86_64"):
            raise ValueError("unsupportedBuildArchitecture")
        command = build_command(private, sdk, architecture, not ordinary_release)
        stage = "settings"
        raw = execute(command + ["-showBuildSettings", "-json"], log=private / "build-settings.json", root=root)
        targets = json.loads(raw)
        settings = next(item["buildSettings"] for item in targets if item.get("target") == "Swiftlight")
        validate_settings(settings, not ordinary_release)
        stage = "sourceIdentity"
        source = source_manifest(root, output)
        native = native_inputs(root, sdk)
        write_json(output / "source-manifest.json", source)
        write_json(output / "native-inputs.json", native)
        revision = execute(["git", "rev-parse", "HEAD"], root=root)
        submodules = execute(["git", "submodule", "status", "--recursive"], root=root).splitlines()
        compiler = execute(["xcrun", "swiftc", "--version"], root=root)
        xcode = execute(["xcodebuild", "-version"], root=root)
        sdk_version = execute(["xcrun", "--sdk", sdk, "--show-sdk-version"], root=root)
        stage = "build"
        write_json(private / "invocation.json", {"command": command + ["build"], "working_directory": str(root)})
        execute(command + ["build"], log=private / "build.log", root=root)
        if source_manifest(root, output) != source or native_inputs(root, sdk) != native:
            raise ValueError("buildInputsChangedDuringPreparation")
        stage = "artifact"
        app_source = Path(settings["TARGET_BUILD_DIR"]) / settings["FULL_PRODUCT_NAME"]
        app = output / "Swiftlight.app"
        shutil.copytree(app_source, app)
        relative_executable = Path(settings["EXECUTABLE_PATH"])
        if relative_executable.parts[0] != "Swiftlight.app" or ".." in relative_executable.parts:
            raise ValueError("unexpectedExecutablePath")
        executable = output / relative_executable
        if not executable.is_file():
            raise ValueError("missingBuiltExecutable")
        architectures = execute(["xcrun", "lipo", "-archs", str(executable)], root=root).split()
        if architecture not in architectures:
            raise ValueError("builtArchitectureMismatch")
        dependencies = execute(["xcrun", "otool", "-L", str(executable)], root=root)
        load_paths = [line.strip().split(" (", 1)[0] for line in dependencies.splitlines()[1:] if line.strip()]
        if any(not name.startswith(("/System/Library/", "/usr/lib/", "@rpath/", "@executable_path/", "@loader_path/")) for name in load_paths):
            raise ValueError("nonportableDynamicDependency")
        (output / "executable-dependencies.txt").write_text(relative_executable.as_posix() + ":\n" + "\n".join(load_paths) + "\n")
        bundle_files = {path.relative_to(app).as_posix(): digest(path) for path in sorted(app.rglob("*")) if path.is_file()}
        write_json(output / "app-files.json", bundle_files)
        manifest = {
            "interface": INTERFACE, "status": "prepared-compile-only", "app": "Swiftlight.app",
            "executable": relative_executable.as_posix(), "executable_sha256": digest(executable),
            "app_files": "app-files.json", "app_files_sha256": digest(output / "app-files.json"),
            "source_revision": revision, "source_manifest": "source-manifest.json",
            "source_manifest_sha256": digest(output / "source-manifest.json"),
            "native_inputs": "native-inputs.json", "native_inputs_sha256": digest(output / "native-inputs.json"),
            "submodules": submodules, "compiler_version": compiler, "xcode_version": xcode,
            "sdk": sdk, "sdk_version": sdk_version, "architectures": architectures,
            "build_configuration": settings["CONFIGURATION"],
            "swift_optimization_level": settings["SWIFT_OPTIMIZATION_LEVEL"],
            "swift_compilation_mode": settings["SWIFT_COMPILATION_MODE"],
            "compilation_conditions": str(settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")).split(),
            "capture_support_compiled": not ordinary_release, "signing_requested": False,
            # Local paths/tool output remain in the checkout's ignored build space,
            # outside the portable output even when that entire directory is copied.
            "build_command_template": ["<private-build>/derived-data" if value == str(private / "derived-data") else value for value in command + ["build"]],
            "bootstrap_skipped": skip_bootstrap,
            "deployment_target": settings.get("MACOSX_DEPLOYMENT_TARGET") if sdk == "macosx" else settings.get("IPHONEOS_DEPLOYMENT_TARGET"),
            "runtime_opt_in": {"SWIFTLIGHT_PACING_CAPTURE": "1", "SWIFTLIGHT_PACING_PROFILE": "benchmark240-v1"} if not ordinary_release else None,
            "launched": False, "installed": False, "physical_acceptance_established": False,
            "capture_overhead_measured": False,
        }
        write_json(output / "capture.json", manifest)
        return manifest
    except Exception as error:
        failure = {"interface": INTERFACE, "status": "failed", "stage": stage,
                   "failure_type": type(error).__name__, "exit_code": getattr(error, "returncode", None),
                   "launched": False, "installed": False}
        write_json(output / "failure.json", failure)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory; an existing destination is never overwritten")
    parser.add_argument("--sdk", choices=SDK_PLATFORMS, default="macosx")
    parser.add_argument("--ordinary-release", action="store_true", help="Build an optimized control without capture support")
    parser.add_argument("--skip-bootstrap", action="store_true", help="Use already prepared, verified native dependencies")
    args = parser.parse_args()
    try:
        manifest = prepare(args.output.expanduser().absolute(), args.sdk, args.ordinary_release, args.skip_bootstrap)
    except FileExistsError:
        parser.error("output already exists; choose a new directory")
    except (ValueError, OSError, subprocess.CalledProcessError, json.JSONDecodeError, StopIteration) as error:
        print(f"Capture preparation failed ({type(error).__name__}); inspect failure.json. Private logs remain under .build/pacing-capture-preparation/ in the checkout.", file=sys.stderr)
        return 1
    print(json.dumps({"output": str(args.output), "executable_sha256": manifest["executable_sha256"],
                      "capture_support_compiled": manifest["capture_support_compiled"], "scope": "unsigned compile-only; no launch/install"}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
