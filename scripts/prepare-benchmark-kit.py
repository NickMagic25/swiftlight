#!/usr/bin/env python3
"""Prepare a relocatable Swiftlight benchmark kit from existing native builds.

Run in a source checkout with Xcode. Everything that compiles or copies happens
here, before any measurement window. The output directory is then self-contained:
frozen PyroWave probes with their build manifests, fixtures with provenance and
notices, the portable runner, an optional separately prepared pacing analyzer,
license notices, kit.json and SHA256SUMS. A partial kit is never left under the
requested name.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS))
from pyrowave_benchmark import canonical_digest, digest, verify_fixture  # noqa: E402

KIT_FORMAT = 1
ANALYZER_INTERFACE = "swiftlight.pacing-analyzer/1"
RUNTIME_TOOLS = ["swiftlight_kit.py", "pyrowave_benchmark.py", "compare-pyrowave.py", "pyrowave-benchmark-profiles.json"]
LICENSES = {"Swiftlight-LICENSE.txt": "LICENSE", "PyroWave-LICENSE.txt": "Dependencies/pyrowave/LICENSE",
            "MoonlightAppleDecoder-LICENSE.txt": "Packages/moonlight-apple-decoder/LICENSE"}
SYSTEM_LIBRARY_PREFIXES = ("/usr/lib/", "/System/Library/")
SHIM = """#!/bin/sh
# Swiftlight benchmark kit entry point. Needs Python 3.9 or newer on PATH.
here="$(cd "$(dirname "$0")" && pwd)"
if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
  echo "swiftlight-kit: Python 3.9 or newer is required as python3 (python.org, Homebrew or Command Line Tools)" >&2
  exit 1
fi
"""


class PrepareError(Exception):
    pass


def named(values, label):
    result = {}
    for value in values or []:
        name, separator, path = value.partition("=")
        if not separator or not name or not path:
            raise PrepareError(f"{label} must be NAME=PATH, got {value!r}")
        if not name.replace("-", "").replace("_", "").isalnum() or len(name) > 40:
            raise PrepareError(f"{label} name {name!r} must be short letters/digits/-/_")
        if name in result:
            raise PrepareError(f"duplicate {label} name {name}")
        result[name] = Path(path)
    return result


def lane_problems(manifest):
    """Why a frozen probe is not an optimized, uninstrumented measurement build."""
    problems = []
    production = manifest.get("production_swift_arguments", [])
    if "-Onone" in production or "-O" not in production:
        problems.append("production modules were not built with -O (use swift build -c release --build-system native)")
    if any(argument.startswith("-sanitize") for argument in production + manifest.get("compiler_argv", [])):
        problems.append("sanitizer instrumentation is present")
    if manifest.get("harness_flags") != ["-O"]:
        problems.append("harness was not compiled with --optimize")
    return problems


def dynamic_libraries(executable):
    output = subprocess.run(["otool", "-L", str(executable)], capture_output=True, text=True, check=True).stdout
    return [line.strip().split(" (")[0] for line in output.splitlines()[1:] if line.strip()]


def compile_variant(name, build_dir, fixture, staging, lane):
    output = staging / "bin" / "pyrowave" / f"{name}.json"
    command = [sys.executable, str(SCRIPTS / "benchmark-pyrowave.py"), "--build-dir", str(build_dir),
               "--fixture", str(fixture), "--compile-only", "--output", str(output)]
    if lane == "optimized":
        command.append("--optimize")
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode:
        raise PrepareError(f"probe compilation for {name} failed:\n{result.stderr.strip()}")
    directory = output.with_name(f"{name}-build")
    executable = directory / "pyrowave-benchmark"
    manifest = json.loads(executable.with_suffix(".build.json").read_text())
    if lane == "optimized" and lane_problems(manifest):
        raise PrepareError(f"variant {name} is not an optimized measurement build: " + "; ".join(lane_problems(manifest)))
    foreign = [library for library in dynamic_libraries(executable) if not library.startswith(SYSTEM_LIBRARY_PREFIXES)]
    if foreign:
        raise PrepareError(f"variant {name} links non-system libraries and would not relocate: {foreign}")
    # The module cache is a compiler by-product and is not used at run time.
    shutil.rmtree(directory / "module-cache", ignore_errors=True)
    return {"executable": str(executable.relative_to(staging)), "executable_sha256": digest(executable),
            "build_manifest": str(executable.with_suffix(".build.json").relative_to(staging)),
            "build_manifest_sha256": digest(executable.with_suffix(".build.json")),
            "compiler_version": manifest["compiler_version"], "harness_sha256": manifest["harness_sha256"],
            "harness_flags": manifest.get("harness_flags", []),
            "production_optimization": [a for a in manifest["production_swift_arguments"] if a.startswith("-O")],
            "lane_problems": lane_problems(manifest), "dynamic_libraries": dynamic_libraries(executable),
            "target": manifest["production_swift_arguments"][manifest["production_swift_arguments"].index("-target") + 1],
            "repository_observation": manifest.get("harness_repository_observation")}


def add_fixture(name, source, provenance, notice, staging, profiles):
    identity = verify_fixture(source, None)
    directory = staging / "fixtures"
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / f"{name}.bin"
    shutil.copyfile(source, target)
    if digest(target) != identity["sha256"]:
        raise PrepareError(f"fixture {name} changed while copying")
    provenance_target = directory / f"{name}.provenance{provenance.suffix or '.txt'}"
    shutil.copyfile(provenance, provenance_target)
    entry = {"file": str(target.relative_to(staging)), **identity,
             "provenance": str(provenance_target.relative_to(staging)), "provenance_sha256": digest(provenance_target),
             "notice": None, "notice_sha256": None}
    if notice:
        notice_target = directory / f"{name}.notice.txt"
        shutil.copyfile(notice, notice_target)
        entry.update(notice=str(notice_target.relative_to(staging)), notice_sha256=digest(notice_target))
    # Qualification follows the actual bytes, never the file name or a declaration.
    entry["qualifies_profiles"] = sorted(key for key, profile in profiles.items()
                                         if profile["fixture_sha256"] == identity["sha256"]
                                         and profile["fixture_bytes"] == identity["bytes"]
                                         and all(profile[k] == identity[k] for k in ("width", "height", "chroma")))
    return entry


def add_analyzer(source, staging):
    manifest_path = source / "analyzer.json"
    if not manifest_path.is_file():
        raise PrepareError(f"{source} has no analyzer.json; prepare it with the pacing analyzer's own preparation command")
    manifest = json.loads(manifest_path.read_text())
    if manifest.get("interface") != ANALYZER_INTERFACE:
        raise PrepareError(f"pacing analyzer interface {manifest.get('interface')!r} is not {ANALYZER_INTERFACE}")
    executable = source / manifest["executable"]
    if digest(executable) != manifest.get("executable_sha256"):
        raise PrepareError("pacing analyzer executable does not match its analyzer.json")
    target = staging / "pacing-analyzer"
    shutil.copytree(source, target, symlinks=False)
    reported = subprocess.run([str(target / manifest["executable"]), "--interface"], capture_output=True, text=True, timeout=30)
    if reported.returncode:
        raise PrepareError(f"pacing analyzer --interface failed: {reported.stderr.strip()}")
    interface = json.loads(reported.stdout)
    if interface.get("interface") != ANALYZER_INTERFACE or interface.get("executable_sha256") != manifest["executable_sha256"]:
        raise PrepareError("pacing analyzer --interface disagrees with analyzer.json")
    # Optional additive features of interface /1 (for example format-capture, the typed sharing copy).
    capabilities = manifest.get("capabilities", [])
    if sorted(interface.get("capabilities", [])) != sorted(capabilities):
        raise PrepareError("pacing analyzer --interface capabilities disagree with analyzer.json")
    return {"directory": "pacing-analyzer", "executable": manifest["executable"], "interface": ANALYZER_INTERFACE,
            "capabilities": sorted(capabilities), "max_input_bytes": manifest.get("max_input_bytes"),
            "executable_sha256": manifest["executable_sha256"], "analyzer_json_sha256": digest(target / "analyzer.json"),
            "source_revision": manifest.get("source_revision"), "source_manifest_sha256": manifest.get("source_manifest_sha256"),
            "build_configuration": manifest.get("build_configuration"), "minimum_macos": manifest.get("minimum_macos"),
            "architectures": manifest.get("architectures")}


def write_sums(staging):
    lines = []
    for path in sorted(p for p in staging.rglob("*") if p.is_file() and p.name != "SHA256SUMS"):
        lines.append(f"{digest(path)}  {path.relative_to(staging)}")
    (staging / "SHA256SUMS").write_text("\n".join(lines) + "\n")
    return digest(staging / "SHA256SUMS")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", type=Path, required=True, help="new kit directory (must not exist)")
    parser.add_argument("--lane", choices=["optimized", "correctness"], required=True,
                        help="optimized: Release production modules and -O harness, required for performance evidence; "
                             "correctness: any build, timings never count as performance evidence")
    parser.add_argument("--variant", action="append", required=True, metavar="NAME=BUILD_DIR",
                        help="native SwiftPM build directory (e.g. .build/release) per probe variant")
    parser.add_argument("--fixture", action="append", required=True, metavar="NAME=FILE")
    parser.add_argument("--fixture-provenance", action="append", required=True, metavar="NAME=FILE",
                        help="retained encoder/source provenance for each fixture (required)")
    parser.add_argument("--fixture-notice", action="append", metavar="NAME=FILE",
                        help="license/redistribution notice that applies to a fixture")
    parser.add_argument("--pacing-analyzer", type=Path, help="separately prepared pacing-analyzer directory")
    parser.add_argument("--label", default="swiftlight-benchmark-kit")
    args = parser.parse_args()
    output = args.output.resolve()
    staging = output.with_name(output.name + ".partial")
    try:
        if output.exists() or staging.exists():
            raise PrepareError(f"{output} (or its .partial staging directory) already exists; kits are never overwritten")
        variants = named(args.variant, "--variant")
        if any("-" in name for name in variants):
            raise PrepareError("variant names use letters, digits and _ only (they are part of run file names)")
        fixtures = named(args.fixture, "--fixture")
        provenance = named(args.fixture_provenance, "--fixture-provenance")
        notices = named(args.fixture_notice, "--fixture-notice")
        if set(provenance) != set(fixtures) or not set(notices) <= set(fixtures):
            raise PrepareError("every --fixture needs exactly one --fixture-provenance; notices must name an existing fixture")
        profiles = json.loads((SCRIPTS / "pyrowave-benchmark-profiles.json").read_text())
        staging.mkdir(parents=True)
        first_fixture = next(iter(fixtures.values()))
        built = {name: compile_variant(name, path, first_fixture, staging, args.lane) for name, path in variants.items()}
        identities = {(v["compiler_version"], v["harness_sha256"], tuple(v["harness_flags"])) for v in built.values()}
        if len(identities) != 1:
            raise PrepareError("variants differ in compiler, harness source or harness flags; they cannot be compared")
        kit_fixtures = {name: add_fixture(name, path, provenance[name], notices.get(name), staging, profiles)
                        for name, path in fixtures.items()}
        tools = staging / "tools"
        tools.mkdir()
        for name in RUNTIME_TOOLS:
            shutil.copyfile(SCRIPTS / name, tools / name)
        shim = staging / "swiftlight-kit"
        shim.write_text(SHIM + 'exec python3 "$here/tools/swiftlight_kit.py" "$@"\n')
        shim.chmod(0o755)
        licenses = staging / "licenses"
        licenses.mkdir()
        for target, source in LICENSES.items():
            shutil.copyfile(ROOT / source, licenses / target)
        analyzer = add_analyzer(args.pacing_analyzer.resolve(), staging) if args.pacing_analyzer else None
        minimum = sorted({v["target"] for v in built.values()})
        kit = {"kit_format": KIT_FORMAT, "label": args.label, "created_utc": datetime.now(timezone.utc).isoformat(),
               "lane": args.lane,
               "lane_meaning": ("optimized Release production modules and -O harness; eligible for descriptive performance reports"
                                if args.lane == "optimized" else "correctness only: timings are never performance evidence"),
               "prerequisites": {"macos_targets": minimum, "architecture": "arm64 (Apple silicon) unless a variant target says otherwise",
                                 "python": ">= 3.9 on PATH as python3", "not_required_at_measurement": ["source checkout", "Xcode", "Swift toolchain", "OpenRig"]},
               "prepare_tool_sha256": digest(Path(__file__)), "runtime_tools_sha256": {name: digest(tools / name) for name in RUNTIME_TOOLS},
               "variants": built, "fixtures": kit_fixtures, "pacing_analyzer": analyzer,
               "licenses": {name: digest(licenses / name) for name in LICENSES},
               "fixture_scope": "fixtures are supplied by the preparer with their own provenance/notice; a profile is qualified only by exact bytes"}
        (staging / "kit.json").write_text(json.dumps(kit, indent=2, sort_keys=True) + "\n")
        sums = write_sums(staging)
        staging.rename(output)
        print(f"{output}\nSHA256SUMS {sums}")
        return 0
    except (PrepareError, ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        # Leave the staging directory for inspection: it is clearly named .partial and never verifies.
        print(f"prepare-benchmark-kit: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
