#!/usr/bin/env python3
"""Run, report and export measurements from a prepared, relocated Swiftlight benchmark kit.

This file is copied into a kit's tools/ directory by prepare-benchmark-kit.py. At
measurement time it needs only this kit directory, a compatible Mac and Python 3.9+:
no source checkout, Xcode, Swift toolchain or OpenRig. It orchestrates the existing
PyroWave probe/analysis (pyrowave_benchmark.py, compare-pyrowave.py) and a separately
prepared pacing analyzer; it has no decoder or scoring engine of its own.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import zipfile

KIT_FORMAT = 1
CAMPAIGN_FORMAT = 1
ANALYZER_INTERFACE = "swiftlight.pacing-analyzer/1"
PACING_CAMPAIGN_INTERFACE = "swiftlight.pacing-campaign/1"
TOOLS = Path(__file__).resolve().parent
KIT = TOOLS.parent
TOKEN = re.compile(r"[A-Za-z0-9_-]{1,64}")
SHA = re.compile(r"[0-9a-f]{64}")
# Declared conditions are free-form labels written by the person running the
# campaign. Keep them bounded and reject obvious network identifiers so exports
# cannot silently carry host addresses or links.
CONDITION_KEYS = {"power_source", "low_power_mode", "scene", "host_encoder", "client_settings",
                  "display_mode", "network", "quiet_window", "notes"}
FORBIDDEN_VALUE = re.compile(r"(\b\d{1,3}(\.\d{1,3}){3}\b|[0-9a-fA-F]{0,4}(:[0-9a-fA-F]{0,4}){2,7}|://|@)")


class KitError(Exception):
    pass


def now():
    return datetime.now(timezone.utc).isoformat()


def digest(path):
    result = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def canonical_digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def write_new(path, text):
    """Create a file that must not already exist (immutable campaign records)."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("x") as stream:
        stream.write(text)


def write_json_new(path, value):
    write_new(path, json.dumps(value, indent=2, sort_keys=True, allow_nan=False) + "\n")


def load_kit():
    path = KIT / "kit.json"
    if not path.is_file():
        raise KitError(f"not a prepared kit: {path} is missing")
    kit = json.loads(path.read_text())
    if kit.get("kit_format") != KIT_FORMAT:
        raise KitError(f"unsupported kit format {kit.get('kit_format')}; this tool reads format {KIT_FORMAT}")
    return kit


def verify_kit():
    """Every packaged file must match SHA256SUMS, and no unlisted file may appear."""
    sums = KIT / "SHA256SUMS"
    if not sums.is_file():
        raise KitError("SHA256SUMS is missing; the kit is incomplete")
    expected = {}
    for line in sums.read_text().splitlines():
        value, name = line.split("  ", 1)
        expected[name] = value
    actual = sorted(str(path.relative_to(KIT)) for path in KIT.rglob("*")
                    if path.is_file() and path.name != "SHA256SUMS" and "__pycache__" not in path.parts)
    problems = [f"unlisted file: {name}" for name in actual if name not in expected]
    for name, value in sorted(expected.items()):
        path = KIT / name
        if not path.is_file():
            problems.append(f"missing file: {name}")
        elif digest(path) != value:
            problems.append(f"checksum mismatch: {name}")
    if problems:
        raise KitError("kit verification failed:\n  " + "\n  ".join(problems))
    return {"files": len(expected), "sha256sums_sha256": digest(sums)}


def run_text(command, timeout=20):
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
        return result.stdout if result.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        return None


def environment():
    """Bounded machine/OS/display/power observations; no hostname, user, serial or path."""
    def sysctl(name):
        value = run_text(["/usr/sbin/sysctl", "-n", name])
        return value.strip() if value else None
    observed = {"observed_utc": now(), "scope": "selected fields only; no hostname, user name, serial number, UUID or path",
                "macos_version": (run_text(["/usr/bin/sw_vers", "-productVersion"]) or "").strip() or None,
                "macos_build": (run_text(["/usr/bin/sw_vers", "-buildVersion"]) or "").strip() or None,
                "architecture": platform.machine(), "hardware_model": sysctl("hw.model"),
                "cpu": sysctl("machdep.cpu.brand_string"), "logical_cpus": sysctl("hw.ncpu"),
                "memory_bytes": sysctl("hw.memsize"), "load_average": sysctl("vm.loadavg"),
                "python": platform.python_version()}
    battery = run_text(["/usr/bin/pmset", "-g", "batt"]) or ""
    source = re.search(r"drawing from '([^']+)'", battery)
    percent = re.search(r"(\d+)%", battery)
    observed["power_source"] = source.group(1) if source else None
    observed["battery_percent"] = int(percent.group(1)) if percent else None
    settings = run_text(["/usr/bin/pmset", "-g"]) or ""
    low_power = re.search(r"^\s*lowpowermode\s+(\d)", settings, re.M)
    observed["low_power_mode"] = bool(int(low_power.group(1))) if low_power else None
    thermal = run_text(["/usr/bin/pmset", "-g", "therm"]) or ""
    observed["thermal"] = {key: value for key, value in re.findall(r"^\s*([A-Za-z_]+)\s*=\s*(\d+)\s*$", thermal, re.M)}
    displays_raw = run_text(["/usr/sbin/system_profiler", "-json", "SPDisplaysDataType"], timeout=60)
    gpus, displays = [], []
    try:
        for gpu in json.loads(displays_raw or "{}").get("SPDisplaysDataType", []):
            gpus.append({"model": gpu.get("sppci_model"), "cores": gpu.get("sppci_cores")})
            for display in gpu.get("spdisplays_ndrvs", []):
                displays.append({key: display.get(source) for key, source in (
                    ("name", "_name"), ("resolution", "_spdisplays_resolution"), ("pixels", "_spdisplays_pixels"),
                    ("main", "spdisplays_main"), ("online", "spdisplays_online"),
                    ("connection", "spdisplays_connection_type"))})
    except (ValueError, AttributeError):
        pass
    observed["gpus"], observed["displays"] = gpus, displays
    return observed


def declared_conditions(path):
    if path is None:
        return {}
    value = json.loads(Path(path).read_text())
    if not isinstance(value, dict):
        raise KitError("conditions file must be a JSON object")
    unknown = sorted(set(value) - CONDITION_KEYS)
    if unknown:
        raise KitError(f"unknown condition keys {unknown}; allowed: {sorted(CONDITION_KEYS)}")
    for key, item in value.items():
        if not isinstance(item, (str, bool, int, float)) or (isinstance(item, str) and len(item) > 200):
            raise KitError(f"condition {key} must be a short string, number or boolean")
        if isinstance(item, str) and FORBIDDEN_VALUE.search(item):
            raise KitError(f"condition {key} looks like an address, link or account; use a neutral label")
    return value


def check_new_campaign_path(directory):
    directory = Path(directory).resolve()
    if directory.exists():
        raise KitError(f"campaign directory already exists: {directory}; campaigns are never reused or overwritten")
    if KIT in directory.parents or directory == KIT:
        raise KitError("keep campaigns outside the kit directory so the kit stays verifiable")
    return directory


def new_campaign(directory, kind, extra, observe_this_mac=True):
    """Create a campaign. PyroWave campaigns measure this Mac, so its environment is recorded;
    pacing campaigns import captures recorded elsewhere, so this Mac is deliberately not observed."""
    directory = check_new_campaign_path(directory)
    verification = verify_kit()
    kit = load_kit()
    directory.mkdir(parents=True)
    campaign = {"campaign_format": CAMPAIGN_FORMAT, "kind": kind, "created_utc": now(),
                "kit": {"label": kit.get("label"), "lane": kit["lane"], "sha256sums_sha256": verification["sha256sums_sha256"],
                        "kit_json_sha256": digest(KIT / "kit.json")},
                # Where the campaign and kit were when records were written, so export can replace
                # these paths even after either directory is moved. Never exported as written.
                "local_paths": {"campaign": str(directory), "kit": str(KIT)}}
    campaign.update(extra)
    write_json_new(directory / "campaign.json", campaign)
    if observe_this_mac:
        write_json_new(directory / "environment-before.json", environment())
    return directory, kit


INVENTORY = "inventory.json"
INVENTORY_SCOPE = ("local consistency record written by the kit when the campaign closed; it is not signed and is not a "
                   "tamper-proof attestation or performance proof")


def campaign_files(directory):
    """Every campaign file except generated reports and the inventory itself."""
    return {str(path.relative_to(directory)): path for path in sorted(directory.rglob("*"))
            if path.is_file() and path.relative_to(directory).parts[0] != "reports" and path.name != INVENTORY}


def seal(directory):
    """Record the hash of every campaign file once the campaign closes."""
    write_json_new(Path(directory) / INVENTORY, {"inventory_format": 1, "sealed_utc": now(), "scope": INVENTORY_SCOPE,
                                                  "files": {name: digest(path) for name, path in campaign_files(directory).items()}})


def inventory_problems(directory):
    path = Path(directory) / INVENTORY
    if not path.is_file():
        return ["the campaign has no sealed inventory (it never closed, or predates inventories)"]
    expected = json.loads(path.read_text())["files"]
    actual = campaign_files(directory)
    problems = [f"missing {name}" for name in sorted(set(expected) - set(actual))]
    problems += [f"added after the campaign closed: {name}" for name in sorted(set(actual) - set(expected))]
    problems += [f"changed after the campaign closed: {name}" for name in sorted(set(expected) & set(actual))
                 if digest(actual[name]) != expected[name]]
    return problems


def finish(directory, status, error=None):
    write_json_new(Path(directory) / "environment-after.json", environment())
    write_json_new(Path(directory) / "status.json", {"status": status, "finished_utc": now(), "error": error})
    seal(directory)


def kit_fixture(kit, name):
    try:
        entry = kit["fixtures"][name]
    except KeyError:
        raise KitError(f"unknown fixture {name}; this kit has: {', '.join(kit['fixtures']) or 'none'}")
    return KIT / entry["file"], entry


def kit_probe(kit, name):
    try:
        return KIT / kit["variants"][name]["executable"]
    except KeyError:
        raise KitError(f"unknown variant {name}; this kit has: {', '.join(kit['variants']) or 'none'}")


def workload_arguments(args):
    values = []
    for flag in ("profile", "fps", "frames", "warmup", "depth"):
        value = getattr(args, flag)
        if value is not None:
            values += [f"--{flag}", str(value)]
    return values + ["--cadence", args.cadence]


def check_profile(entry, profile):
    if profile and profile not in entry["qualifies_profiles"]:
        raise KitError(f"fixture does not qualify named profile {profile}; it qualifies {entry['qualifies_profiles'] or 'none'}. "
                       "Run without --profile for a descriptive, non-target measurement.")


def run_name(index, variant, args):
    """The run-file stem used by run_probe and compare-pyrowave.py."""
    return f"{index:02d}-{variant}-{args.cadence}-{args.fps:g}"


def benchmark_module():
    sys.path.insert(0, str(TOOLS))
    import pyrowave_benchmark
    return pyrowave_benchmark


def pyrowave_run(args):
    """Repeated runs of one frozen probe; descriptive variability only."""
    from_tools = benchmark_module()
    kit = load_kit()
    fixture, entry = kit_fixture(kit, args.fixture)
    check_profile(entry, args.profile)
    probe = kit_probe(kit, args.variant)
    if not 1 <= args.repetitions <= 20:
        raise KitError("repetitions must be in 1...20")
    profile = from_tools.workload_options(args)
    expected = [run_name(index + 1, args.variant, args) for index in range(args.repetitions)]
    directory, kit = new_campaign(args.campaign, "pyrowave-run", {
        "variant": args.variant, "fixture": args.fixture, "profile_id": args.profile, "repetitions": args.repetitions,
        "workload": {"fps": args.fps, "frames": args.frames, "warmup": args.warmup, "depth": args.depth, "cadence": args.cadence},
        "expected_runs": expected, "conditions": declared_conditions(args.conditions)})
    manifest = json.loads(probe.with_suffix(".build.json").read_text())
    try:
        for name in expected:
            from_tools.run_probe(probe, fixture, directory / "runs" / f"{name}.json", args, profile, manifest)
    except Exception as error:  # every failure stays recorded with its partial runs
        finish(directory, "failed", str(error))
        raise KitError(f"campaign failed and was kept as failed evidence: {error}")
    finish(directory, "complete")
    print(directory)


def pyrowave_compare(args):
    """A-B-B-A matched comparison through the existing compare-pyrowave.py."""
    kit = load_kit()
    fixture, entry = kit_fixture(kit, args.fixture)
    check_profile(entry, args.profile)
    baseline, candidate = kit_probe(kit, args.baseline), kit_probe(kit, args.candidate)
    if not 1 <= args.repetitions <= 20:
        raise KitError("repetitions must be in 1...20")
    benchmark_module().workload_options(args)  # resolves profile defaults so the expected run names are exact
    order = ["baseline", "candidate", "candidate", "baseline"] * args.repetitions
    expected = [run_name(index + 1, label, args) for index, label in enumerate(order)]
    directory, kit = new_campaign(args.campaign, "pyrowave-compare", {
        "baseline": args.baseline, "candidate": args.candidate, "fixture": args.fixture, "profile_id": args.profile,
        "repetitions": args.repetitions,
        "workload": {"fps": args.fps, "frames": args.frames, "warmup": args.warmup, "depth": args.depth, "cadence": args.cadence},
        "expected_runs": expected, "expected_order": order, "conditions": declared_conditions(args.conditions)})
    command = [sys.executable, str(TOOLS / "compare-pyrowave.py"), "--baseline", str(baseline), "--candidate", str(candidate),
               "--fixture", str(fixture), *workload_arguments(args), "--repetitions", str(args.repetitions),
               "--output-dir", str(directory / "runs")]
    result = subprocess.run(command, capture_output=True, text=True)
    write_new(directory / "compare.stdout.log", result.stdout)
    write_new(directory / "compare.stderr.log", result.stderr)
    write_json_new(directory / "compare.invocation.json", {"argv": command, "exit_code": result.returncode})
    if result.returncode:
        finish(directory, "failed", result.stderr.strip()[-2000:])
        raise KitError(f"comparison failed and was kept as failed evidence: {result.stderr.strip()}")
    finish(directory, "complete")
    print(directory)


def analyzer():
    kit = load_kit()
    entry = kit.get("pacing_analyzer")
    if not entry:
        raise KitError("this kit was prepared without a pacing analyzer; prepare one with --pacing-analyzer")
    executable = KIT / entry["directory"] / entry["executable"]
    if digest(executable) != entry["executable_sha256"]:
        raise KitError("pacing analyzer executable does not match the kit manifest")
    return executable, entry


def invoke(command, directory, stem):
    result = subprocess.run(command, capture_output=True, text=True)
    write_new(directory / f"{stem}.stdout.log", result.stdout)
    write_new(directory / f"{stem}.stderr.log", result.stderr)
    write_json_new(directory / f"{stem}.invocation.json",
                   {"argv": command, "exit_code": result.returncode, "finished_utc": now()})
    return result


def pacing_campaign(directory):
    path = Path(directory).resolve() / "campaign.json"
    if not path.is_file():
        return None
    value = json.loads(path.read_text())
    if value.get("kind") != "pacing":
        raise KitError(f"{directory} is a {value.get('kind')} campaign, not a pacing campaign")
    return value


def sha_or_unavailable(value, label):
    if value == "unavailable" or (value and SHA.fullmatch(value)):
        return value
    raise KitError(f"{label} must be a lowercase SHA-256 or 'unavailable'")


CLOSED_MESSAGE = ("this campaign's comparison was already attempted, so imports and analyses are closed; "
                  "start a new campaign for a different trial set")
TRIAL_KEYS = ("mode", "repetition", "display_case", "capture_path", "capture_sha256", "machine_token", "display_token",
              "conditions_sha256", "app_executable_sha256", "app_source_sha256")


INTERRUPTED_MESSAGE = ("an earlier import was interrupted and left {name}; this campaign was not changed. "
                       "Start a new campaign for this trial set and keep this one, unmodified, as evidence")


def comparison_attempted(directory):
    return any((Path(directory) / name).exists() for name in ("pacing-campaign.json", "comparison.json",
                                                               "comparison.invocation.json"))


def pacing_import(args):
    """Copy one app capture byte-for-byte with its declared trial metadata.

    Every argument is validated before anything is written, so a rejected import never
    creates a campaign, strands a capture or reserves the trial's retry slot."""
    executable, entry = analyzer()
    for label, value in (("machine token", args.machine_token), ("display token", args.display_token)):
        if not TOKEN.fullmatch(value):
            raise KitError(f"{label} must be 1-64 letters, digits, _ or - (an opaque label you choose, not a hardware ID)")
    if not 1 <= args.repetition <= 3:
        raise KitError("repetition must be 1, 2 or 3")
    app_executable = sha_or_unavailable(args.app_executable_sha256, "app executable SHA-256")
    app_source = sha_or_unavailable(args.app_source_sha256, "app source SHA-256")
    conditions = declared_conditions(args.conditions)
    source = Path(args.capture)
    if not source.is_file():
        raise KitError(f"capture not found: {source}")
    limit = entry.get("max_input_bytes")
    if limit and source.stat().st_size > limit:
        raise KitError(f"capture is larger than the analyzer's {limit}-byte input limit")
    directory = Path(args.campaign).resolve()
    stem = f"{args.mode}-{args.display_case}-r{args.repetition}"
    created = pacing_campaign(directory) is None
    if created:
        check_new_campaign_path(directory)
    else:
        if comparison_attempted(directory):
            raise KitError(CLOSED_MESSAGE)
        if any((directory / "captures" / f"{stem}{suffix}").exists() for suffix in (".json", ".trial.json")):
            raise KitError(f"a capture for {stem} is already imported; trials are never replaced")
        if (directory / "captures" / f".{stem}.partial").exists():
            raise KitError(INTERRUPTED_MESSAGE.format(name=f"captures/.{stem}.partial"))
    # Validation is complete; only now does the campaign change.
    capture = directory / "captures" / f"{stem}.json"
    partial = capture.with_name(f".{stem}.partial")
    written = []
    try:
        if created:
            new_campaign(directory, "pacing", {
                "analyzer_interface": entry["interface"], "analyzer_executable_sha256": entry["executable_sha256"],
                "collection": "captures are recorded on the device named by each trial's declared machine and display "
                              "tokens; the Mac that imports them is not observed"}, observe_this_mac=False)
        capture.parent.mkdir(parents=True, exist_ok=True)
        with source.open("rb") as reader, partial.open("xb") as writer:
            written.append(partial)
            shutil.copyfileobj(reader, writer)
        if digest(partial) != digest(source):
            raise KitError("copied capture bytes differ from the source file; import aborted")
        os.chmod(partial, 0o444)
        if capture.exists():
            raise KitError(f"a capture for {stem} is already imported; trials are never replaced")
        partial.rename(capture)
        written.remove(partial)
        written.append(capture)
        trial = {"mode": args.mode, "repetition": args.repetition, "display_case": args.display_case,
                 "capture_path": f"captures/{capture.name}", "capture_sha256": digest(capture),
                 "machine_token": args.machine_token, "display_token": args.display_token,
                 "conditions": conditions, "conditions_sha256": canonical_digest(conditions),
                 "app_executable_sha256": app_executable, "app_source_sha256": app_source, "imported_utc": now()}
        write_json_new(directory / "captures" / f"{stem}.trial.json", trial)
    except BaseException:
        for path in written:
            path.chmod(0o644)
            path.unlink()
        if created and directory.exists():
            shutil.rmtree(directory)
        raise
    print(capture)


def trials(directory):
    return [json.loads(path.read_text()) for path in sorted((Path(directory) / "captures").glob("*.trial.json"))]


def can_format(entry):
    return "format-capture" in (entry.get("capabilities") or [])


def pacing_analyze(args):
    executable, entry = analyzer()
    directory = Path(args.campaign).resolve()
    if pacing_campaign(directory) is None:
        raise KitError("no pacing campaign here; import a capture first")
    if comparison_attempted(directory):
        raise KitError(CLOSED_MESSAGE)
    failures = 0
    for trial in trials(directory):
        stem = Path(trial["capture_path"]).stem
        capture = directory / trial["capture_path"]
        if digest(capture) != trial["capture_sha256"]:
            raise KitError(f"imported capture changed after import: {capture.name}")
        analyses = directory / "analyses"
        output = analyses / f"{stem}.analysis.json"
        if not (output.exists() or (analyses / f"{stem}.invocation.json").exists()):
            analyses.mkdir(exist_ok=True)
            result = invoke([str(executable), "analyze", "--input", str(capture), "--output", str(output)], analyses, stem)
            failures += result.returncode != 0
            print(f"{stem}: {'analyzed' if result.returncode == 0 else 'INVALID (see analyses/' + stem + '.stderr.log)'}")
        # A sharing copy: the production snapshot re-encoded by the analyzer, without the
        # imported envelope or any field the production type does not define.
        shared = directory / "captures-shared" / f"{stem}.json"
        if can_format(entry) and output.exists() and not (analyses / f"{stem}.format.invocation.json").exists():
            shared.parent.mkdir(exist_ok=True)
            result = invoke([str(executable), "format-capture", "--input", str(capture), "--output", str(shared)],
                            analyses, f"{stem}.format")
            failures += result.returncode != 0
            if result.returncode:
                print(f"{stem}: sharing copy FAILED (see analyses/{stem}.format.stderr.log)")
    if failures:
        raise KitError(f"{failures} analyzer step(s) failed; their records are kept")


def pacing_compare(args):
    executable, entry = analyzer()
    directory = Path(args.campaign).resolve()
    if pacing_campaign(directory) is None:
        raise KitError("no pacing campaign here; import captures first")
    if comparison_attempted(directory):
        raise KitError("this campaign already has a comparison attempt; start a new campaign for a different trial set")
    rows = trials(directory)
    if not rows:
        raise KitError("no imported captures")
    for row in rows:
        if digest(directory / row["capture_path"]) != row["capture_sha256"]:
            raise KitError(f"imported capture changed after import: {row['capture_path']}")
    manifest = {"interface": PACING_CAMPAIGN_INTERFACE, "matched_conditions_verified": bool(args.attest_matched_conditions),
                "trials": [{key: row[key] for key in TRIAL_KEYS} for row in rows]}
    write_json_new(directory / "pacing-campaign.json", manifest)
    result = invoke([str(executable), "compare", "--campaign", str(directory / "pacing-campaign.json"),
                     "--output", str(directory / "comparison.json")], directory, "comparison")
    # The single comparison attempt closes the campaign, whatever its outcome.
    write_json_new(directory / "status.json", {"status": "compared" if result.returncode == 0 else "comparison-rejected",
                                               "finished_utc": now(),
                                               "error": result.stderr.strip()[-2000:] if result.returncode else None})
    seal(directory)
    if result.returncode:
        raise KitError(f"analyzer rejected the campaign (kept as evidence): {result.stderr.strip()}")
    print(directory / "comparison.json")


def same_json(left, right):
    return json.dumps(left, sort_keys=True) == json.dumps(right, sort_keys=True)


RUN_SUFFIXES = (".json", ".raw.json", ".invocation.json", ".stdout.log", ".stderr.log")


def describe_pyrowave(directory, campaign):
    """Reconcile the expected run inventory and derive every value from the retained raw reports.

    Saved analyses and comparison.json are checked against values recomputed from the raw
    bytes; reported numbers always come from the recomputation, never from derived files."""
    tools = benchmark_module()
    problems = []
    names = campaign.get("expected_runs")
    if names is None:  # campaign written before run inventories existed
        problems.append("the campaign predates expected-run inventories")
        names = sorted(path.name[:-len(".invocation.json")] for path in (directory / "runs").glob("*.invocation.json"))
    present = {path.name for path in (directory / "runs").glob("*")} if (directory / "runs").is_dir() else set()
    known = {f"{name}{suffix}" for name in names for suffix in RUN_SUFFIXES} | {"comparison.json"}
    problems += [f"unexpected file runs/{name}" for name in sorted(present - known)]
    inventory = directory / INVENTORY
    sealed = set(json.loads(inventory.read_text())["files"]) if inventory.is_file() else set()
    runs, recomputed = [], []
    for name in names:
        invocation_path = directory / "runs" / f"{name}.invocation.json"
        if not invocation_path.is_file():
            # "Not attempted" only when no record of the run exists anywhere, including the sealed inventory.
            leftovers = sorted(item for item in present if item.startswith(name + "."))
            recorded = any(item.startswith(f"runs/{name}.") for item in sealed)
            runs.append({"run": name, "result": "attempt records missing" if leftovers or recorded else "not attempted"})
            if leftovers or recorded:
                problems.append(f"run {name} was attempted but its invocation record is missing")
            continue
        invocation = json.loads(invocation_path.read_text())
        row = {"run": name, "exit_code": invocation.get("exit_code"), "failure": invocation.get("failure"),
               "validation": invocation.get("validation"), "validation_error": invocation.get("validation_error")}
        runs.append(row)
        if invocation.get("validation") != "valid":
            row["result"] = "failed or invalid"
            continue
        raw_path = directory / "runs" / f"{name}.raw.json"
        if not raw_path.is_file():
            problems.append(f"missing raw report runs/{name}.raw.json")
            row["result"] = "raw report missing"
            continue
        if digest(raw_path) != invocation.get("raw_report_sha256"):
            problems.append(f"raw report runs/{name}.raw.json differs from the hash recorded when it ran")
            row["result"] = "raw report changed"
            continue
        raw = json.loads(raw_path.read_text())
        analysis = json.loads(json.dumps(tools.analyze_report(raw, invocation.get("profile")), allow_nan=False))
        derived_path = directory / "runs" / f"{name}.json"
        derived = json.loads(derived_path.read_text()).get("analysis") if derived_path.is_file() else None
        if not same_json(derived, analysis):
            problems.append(f"derived analysis runs/{name}.json does not match its raw report (values below are recomputed)")
        metric = analysis["summaries_ms"]["admission_to_callback_ms"]
        row.update(result="valid", measured_frames=raw.get("measured_frames"),
                   admission_to_callback_ms={key: metric[key] for key in ("count", "missing_count", "coverage", "mean", "median", "p95", "p99", "maximum")},
                   completion_deadline_misses=analysis["completion_deadline_misses"], target=analysis["target"],
                   outputs_per_second=analysis["measured_work"]["outputs_per_second_including_submission_window"])
        recomputed.append(dict(raw, analysis=analysis, variant=name.split("-")[1]))
    valid = [row for row in runs if row.get("result") == "valid"]
    means = [row["admission_to_callback_ms"]["mean"] for row in valid if row["admission_to_callback_ms"]["mean"] is not None]
    p95s = [row["admission_to_callback_ms"]["p95"] for row in valid if row["admission_to_callback_ms"]["p95"] is not None]
    result = {"runs": runs, "expected_runs": len(names), "valid_runs": len(valid),
              "attempted_runs": sum(1 for row in runs if row.get("result") not in ("not attempted",)),
              "across_runs_admission_to_callback": {
                  "run_means_ms": means, "run_p95s_ms": p95s,
                  "median_run_mean_ms": statistics.median(means) if means else None,
                  "run_mean_range_ms": [min(means), max(means)] if means else None,
                  "run_p95_range_ms": [min(p95s), max(p95s)] if p95s else None}}
    comparison = directory / "runs" / "comparison.json"
    if campaign["kind"] == "pyrowave-compare" and len(valid) == len(names) and names:
        summary = json.loads(json.dumps(tools.comparison_summary(recomputed), allow_nan=False))
        result["abba"] = {"scope": summary["scope"], "order": [run["variant"] for run in recomputed],
                          "thermal_state_changed": summary["thermal_state_changed"],
                          "metrics": {key: summary["metrics"][key] for key in ("admission_to_callback_ms", "schedule_to_callback_ms", "gpu_execution_ms")}}
        if "expected_order" in campaign and result["abba"]["order"] != campaign["expected_order"]:
            problems.append("A-B-B-A order differs from the campaign's expected order")
        if not comparison.is_file():
            problems.append("missing runs/comparison.json")
        else:
            saved = json.loads(comparison.read_text())
            if saved.get("order") != result["abba"]["order"] or not same_json(saved.get("metrics"), summary["metrics"]):
                problems.append("runs/comparison.json does not match the comparison recomputed from the raw reports")
    result["integrity_problems"] = problems
    return result


MINIMUM_RUNS_PER_VARIANT = 3
DEFAULT_MINIMUM_FRAMES = 2400


def sample_reasons(directory, campaign, described):
    """Short smoke runs and single runs stay descriptive, never comparison evidence."""
    reasons = []
    frames = [row["measured_frames"] for row in described["runs"] if row.get("result") == "valid"]
    minimum = DEFAULT_MINIMUM_FRAMES
    profile_id = campaign.get("profile_id")
    if profile_id:
        profiles = json.loads((TOOLS / "pyrowave-benchmark-profiles.json").read_text())
        minimum = profiles[profile_id]["minimum_measured_frames"]
    if not frames or any(type(value) is not int or value < minimum for value in frames):
        reasons.append(f"runs measured {sorted(set(frames))} frames; at least {minimum} per run are required")
    counts = {}
    for row in described["runs"]:
        if row.get("result") == "valid":
            variant = row["run"].split("-")[1]
            counts[variant] = counts.get(variant, 0) + 1
    if not counts or min(counts.values()) < MINIMUM_RUNS_PER_VARIANT:
        reasons.append(f"valid runs per variant {counts}; at least {MINIMUM_RUNS_PER_VARIANT} each are required for run-to-run variability")
    return reasons


def pacing_integrity(directory, pacing):
    """Reconcile imported captures, sidecars, analyses and the exact compared trial set."""
    problems = []
    current = {}
    for trial in pacing["trials"]:
        stem = Path(trial.get("capture_path", "")).stem
        current[stem] = trial
        capture = directory / trial.get("capture_path", "")
        if trial.get("capture_path") != f"captures/{stem}.json" or not capture.is_file():
            problems.append(f"trial {stem} has no imported capture")
        elif digest(capture) != trial.get("capture_sha256"):
            problems.append(f"imported capture captures/{stem}.json changed after import")
    captures = directory / "captures"
    if captures.is_dir():
        for path in sorted(captures.glob("*.json")):
            if not path.name.endswith(".trial.json") and path.stem not in current:
                problems.append(f"capture captures/{path.name} has no trial record")
    for stem, analysis in pacing["analyses"].items():
        if stem not in current:
            problems.append(f"analysis analyses/{stem}.analysis.json has no imported trial")
        elif analysis.get("capture_sha256") not in (None, current[stem].get("capture_sha256")):
            problems.append(f"analysis analyses/{stem}.analysis.json is for different capture bytes")
    shared = directory / "captures-shared"
    if shared.is_dir():
        problems += [f"sharing copy captures-shared/{path.name} has no imported trial"
                     for path in sorted(shared.glob("*.json")) if path.stem not in current]
    manifest_path = directory / "pacing-campaign.json"
    if manifest_path.is_file():
        compared = {json.dumps(trial, sort_keys=True) for trial in json.loads(manifest_path.read_text())["trials"]}
        imported = {json.dumps({key: trial.get(key) for key in TRIAL_KEYS}, sort_keys=True) for trial in pacing["trials"]}
        for label, rows in (("imported but not compared", imported - compared), ("compared but no longer imported", compared - imported)):
            problems += [f"trial {Path(json.loads(row)['capture_path']).stem} {label}" for row in sorted(rows)]
        comparison = pacing.get("comparison")
        if comparison and "trials" in comparison:
            expected = sorted(json.loads(row)["capture_sha256"] for row in compared)
            if sorted(trial.get("capture_sha256") for trial in comparison["trials"]) != expected:
                problems.append("comparison.json covers different captures than pacing-campaign.json")
    return problems


def pacing_view(directory):
    analyses = {path.name.replace(".analysis.json", ""): json.loads(path.read_text())
                for path in sorted((directory / "analyses").glob("*.analysis.json"))}
    comparison = directory / "comparison.json"
    return {"trials": trials(directory), "analyses": analyses,
            "comparison": json.loads(comparison.read_text()) if comparison.is_file() else None}


def report(args):
    directory = Path(args.campaign).resolve()
    body = build_report(directory, json.loads((directory / "campaign.json").read_text()))
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    path = directory / "reports" / f"report-{stamp}.json"
    write_json_new(path, body)
    write_new(path.with_suffix(".md"), markdown(body))
    print(path.with_suffix(".md"))
    print(markdown(body))


def build_report(directory, campaign):
    """Recompute the report from the campaign's current evidence. Nothing is read from reports/."""
    status_path = directory / "status.json"
    status = json.loads(status_path.read_text())["status"] if status_path.is_file() else "incomplete"
    reasons = []
    if campaign["kit"]["lane"] != "optimized":
        reasons.append("kit lane is correctness-only (Debug/sanitized or unmatched); timings are not performance evidence")
    try:
        verification = verify_kit()
        if verification["sha256sums_sha256"] != campaign["kit"]["sha256sums_sha256"]:
            reasons.append("current kit differs from the kit that ran this campaign")
    except KitError as error:
        reasons.append(f"kit no longer verifies: {error}")
    def optional_json(name):
        path = directory / name
        return json.loads(path.read_text()) if path.is_file() else None
    body = {"report_format": 2, "created_utc": now(), "campaign_kind": campaign["kind"], "kit": campaign["kit"],
            "conditions_declared": campaign.get("conditions", {}),
            "environment_before": optional_json("environment-before.json"),
            "environment_after": optional_json("environment-after.json"),
            "integrity_scope": INVENTORY_SCOPE}
    integrity = []
    if campaign["kind"].startswith("pyrowave"):
        if status != "complete":
            reasons.append(f"campaign status is {status}")
        body["pyrowave"] = describe_pyrowave(directory, campaign)
        integrity += body["pyrowave"]["integrity_problems"]
        if status in ("complete", "failed"):
            integrity += inventory_problems(directory)
        described = body["pyrowave"]
        if described["valid_runs"] != described["expected_runs"] or not described["valid_runs"]:
            reasons.append(f"{described['valid_runs']} of {described['expected_runs']} expected runs produced a valid analysis")
        reasons += sample_reasons(directory, campaign, body["pyrowave"])
        quiet = campaign.get("conditions", {}).get("quiet_window")
        if quiet is not True and str(quiet).lower() not in ("yes", "true"):
            declared = "nothing" if quiet is None else json.dumps(quiet)
            reasons.append(f"no quiet measurement window: conditions declared quiet_window {declared}; "
                           'set "quiet_window": "yes" only when nothing else ran during the campaign')
        before, after = body["environment_before"], body["environment_after"] or {}
        for key in ("power_source", "low_power_mode", "thermal"):
            if before.get(key) != after.get(key):
                reasons.append(f"{key} changed during the campaign")
        body["scope"] = "offscreen decode only; descriptive multi-run statistics; ABBA order is descriptive, not equivalence or significance"
    else:
        body["pacing"] = pacing_view(directory)
        missing = sum(1 for trial in body["pacing"]["trials"]
                      if Path(trial.get("capture_path", "")).stem not in body["pacing"]["analyses"])
        if missing:
            reasons.append(f"{missing} imported capture(s) have no valid analysis")
        integrity += pacing_integrity(directory, body["pacing"])
        if comparison_attempted(directory):
            integrity += inventory_problems(directory)
        comparison_value = body["pacing"]["comparison"]
        if comparison_value is None:
            reasons.append("no analyzer comparison was run" if status != "comparison-rejected"
                           else "the analyzer rejected the campaign")
        elif comparison_value.get("disposition") not in ("build", "drop"):
            # The analyzer's disposition is authoritative; the kit never upgrades a Defer.
            reasons.append(f"analyzer disposition is {comparison_value.get('disposition')}: "
                           + ", ".join(map(str, comparison_value.get("reasons", []))))
        body["scope"] = ("pacing evaluation by the production analyzer of imported app captures; "
                         "no physical VRR, scanout, HDR or input-to-photon acceptance")
    reasons += [f"evidence integrity: {problem}" for problem in integrity]
    body["integrity_problems"] = integrity
    body["performance_comparison_eligible"] = not reasons
    body["eligibility_meaning"] = ("eligible means the runs are complete, matched and long enough to compare descriptively; "
                                   "it is never a speedup, equivalence or no-regression verdict")
    body["ineligibility_reasons"] = reasons
    return body


def number(value, digits=3):
    return "n/a" if value is None else f"{value:.{digits}f}"


def markdown(body):
    lines = [f"# Swiftlight benchmark report ({body['campaign_kind']})", "",
             f"- Kit: {body['kit'].get('label')} (lane {body['kit']['lane']}, SHA256SUMS {body['kit']['sha256sums_sha256'][:12]})",
             f"- Scope: {body['scope']}",
             f"- Eligible for a descriptive performance comparison: {'yes' if body['performance_comparison_eligible'] else 'NO'}"]
    lines += [f"  - {reason}" for reason in body["ineligibility_reasons"]]
    lines.append(f"- {body['eligibility_meaning']}")
    lines.append(f"- Integrity checks: {body['integrity_scope']}")
    if body.get("generated"):
        lines.append(f"- Generated: {body['generated']}")
    env = body["environment_before"]
    if env:
        lines.append(f"- Measuring Mac: {env.get('hardware_model')} / {env.get('cpu')}, macOS {env.get('macos_version')} "
                     f"({env.get('macos_build')}), power {env.get('power_source')}, Low Power {env.get('low_power_mode')}")
    else:
        lines.append("- Collection device: declared per trial by machine and display tokens (below); "
                     "the Mac that imported the captures is not recorded")
    if "pyrowave" in body:
        value = body["pyrowave"]
        lines += ["", f"## Runs ({value['valid_runs']} valid of {value['expected_runs']} expected, "
                  f"{value['attempted_runs']} attempted; values recomputed from raw reports)", "",
                  "| Run | Result | Count | Missing | Mean ms | p95 ms | p99 ms | Max ms | Deadline misses | Target |",
                  "|---|---|---|---|---|---|---|---|---|---|"]
        for row in value["runs"]:
            metric = row.get("admission_to_callback_ms")
            if metric:
                lines.append(f"| {row['run']} | valid | {metric['count']} | {metric['missing_count']} | {number(metric['mean'])} | "
                             f"{number(metric['p95'])} | {number(metric['p99'])} | {number(metric['maximum'])} | "
                             f"{row['completion_deadline_misses']} | {row['target']['status']} |")
            else:
                detail = row.get("failure") or row.get("validation_error") or row.get("result")
                if row.get("result") == "failed or invalid" and not (row.get("failure") or row.get("validation_error")):
                    detail = f"exit {row.get('exit_code')}"
                lines.append(f"| {row['run']} | UNAVAILABLE: {detail} | | | | | | | | |")
        across = value["across_runs_admission_to_callback"]
        lines += ["", f"Admission-to-callback across runs: median run mean {number(across['median_run_mean_ms'])} ms; "
                  f"run-mean range {across['run_mean_range_ms']}; run-p95 range {across['run_p95_range_ms']}."]
        if "abba" in value:
            metric = value["abba"]["metrics"]["admission_to_callback_ms"]
            lines += ["", "## A-B-B-A (descriptive)", "", f"Order: {' '.join(value['abba']['order'])}. "
                      f"Baseline median run mean {number(metric['baseline']['median_run_mean_ms'])} ms, candidate "
                      f"{number(metric['candidate']['median_run_mean_ms'])} ms, delta {number(metric['candidate_minus_baseline_ms'])} ms. "
                      f"Thermal state changed: {value['abba']['thermal_state_changed']}. {value['abba']['scope']}."]
    else:
        value = body["pacing"]
        lines += ["", f"## Imported trials ({len(value['trials'])})", "", "| Trial | Display case | Machine | Display | Analysis |", "|---|---|---|---|---|"]
        for trial in value["trials"]:
            stem = Path(trial["capture_path"]).stem
            lines.append(f"| {stem} | {trial['display_case']} | {trial['machine_token']} | {trial['display_token']} | "
                         f"{'present' if stem in value['analyses'] else 'MISSING/INVALID'} |")
        comparison = value["comparison"]
        lines += ["", "## Analyzer comparison (authoritative)", ""]
        if comparison is None:
            lines.append("No analyzer comparison was run.")
        else:
            lines += [f"- Disposition: **{comparison.get('disposition')}**; metadata status {comparison.get('metadata_status')}; "
                      f"physical acceptance established: {comparison.get('physical_acceptance_established')}",
                      f"- Reasons: {', '.join(map(str, comparison.get('reasons', []))) or 'none'}", "",
                      "| Trial | Complete | Cadence score | Eligible seconds | Reasons |", "|---|---|---|---|---|"]
            for trial in comparison.get("trials", []):
                evaluation = trial.get("evaluation", {})
                lines.append(f"| {trial.get('mode')} r{trial.get('repetition')} {trial.get('display_case')} | {evaluation.get('complete')} | "
                             f"{evaluation.get('cadenceScore')} | {number(evaluation.get('eligibleSeconds'), 1)} | "
                             f"{', '.join(map(str, evaluation.get('reasons', []))) or 'none'} |")
    return "\n".join(lines) + "\n"


COMMON_EXPORT = re.compile(r"(campaign|environment-before|environment-after|status|inventory)\.json")
SAVED_REPORT = re.compile(r"reports/report-[0-9TZ]+\.(json|md)")
PYROWAVE_EXPORT = re.compile(r"runs/[0-9]{2}-[A-Za-z0-9_]+-[a-z]+-[0-9.e+]+\.(json|raw\.json|invocation\.json|stdout\.log|stderr\.log)"
                             r"|runs/comparison\.json|compare\.(stdout\.log|stderr\.log|invocation\.json)")
PACING_EXPORT = re.compile(r"captures/[A-Za-z0-9-]+\.trial\.json"
                           r"|analyses/[A-Za-z0-9-]+(\.format)?\.(invocation\.json|stdout\.log|stderr\.log)"
                           r"|analyses/[A-Za-z0-9-]+\.analysis\.json"
                           r"|pacing-campaign\.json|comparison(\.invocation)?\.json|comparison\.(stdout|stderr)\.log")
PACING_ORIGINAL = re.compile(r"captures/[A-Za-z0-9-]+\.json")
LOCAL_SHARING_COPY = re.compile(r"captures-shared/[A-Za-z0-9-]+\.json")
REPORT_GENERATED = ("by export from the campaign's current evidence; saved reports in reports/ are not included, "
                    "because a saved report can be out of date or edited")


def sharing_copy(executable, entry, directory, trial, scratch):
    """Make the sharing copy of one capture now, from the verified original, with the kit's typed formatter.

    Returns (bytes or None, description). A sharing copy saved earlier is never trusted."""
    if not can_format(entry):
        return None, ("omitted: the original capture is not shared, and this kit's analyzer has no "
                      "format-capture capability to make a typed copy")
    original = directory / trial["capture_path"]
    if not original.is_file() or digest(original) != trial["capture_sha256"]:
        return None, "omitted: the imported capture is missing or changed after import, so no copy was made from it"
    output = scratch / f"{original.stem}.json"
    result = subprocess.run([str(executable), "format-capture", "--input", str(original), "--output", str(output)],
                            capture_output=True, text=True, timeout=600)
    if result.returncode or not output.is_file():
        return None, (f"omitted: the analyzer could not make a typed copy at export (format-capture exit "
                      f"{result.returncode}); the original capture is not shared")
    return output.read_bytes(), ("typed re-encoding of the production capture snapshot, made at export by the kit's "
                                 "analyzer (format-capture) from the imported capture after checking its SHA-256; the "
                                 "imported envelope and fields the production type does not define are not included")


def export(args):
    """Write a results ZIP of one campaign: an explicit allowlist of kit-written records and analyzer
    outputs. Imported capture files are never shared as imported; fixtures and binaries never leave."""
    directory = Path(args.campaign).resolve()
    output = Path(args.output).resolve()
    if output.exists():
        raise KitError(f"refusing to overwrite {output}")
    if not (directory / "campaign.json").is_file():
        raise KitError("not a campaign directory")
    campaign = json.loads((directory / "campaign.json").read_text())
    pacing = campaign["kind"] == "pacing"
    allowed = PACING_EXPORT if pacing else PYROWAVE_EXPORT
    recorded = campaign.get("local_paths", {})
    replacements = [(path, label) for path, label in ((str(directory), "<CAMPAIGN>"), (recorded.get("campaign"), "<CAMPAIGN>"),
                                                      (str(KIT), "<KIT>"), (recorded.get("kit"), "<KIT>"),
                                                      (str(Path.home()), "<HOME>")) if path]
    replacements.sort(key=lambda pair: -len(pair[0]))  # longest first, so a nested path is never half-replaced
    try:
        replacements.append((os.getlogin(), "<USER>"))
    except OSError:
        pass
    # Any absolute path left under these roots is unexpected and stops the export.
    leftover = re.compile(r"(/Users/|/home/|/private/|/var/|/tmp/|/Volumes/)")
    files, problems, unexpected, captures, saved_reports = [], [], [], [], []

    def sanitized(relative, data):
        try:
            text = data.decode()
        except UnicodeDecodeError:
            problems.append(relative + " (binary)")
            return None
        for old, new in replacements:
            text = text.replace(old, new)
        if leftover.search(text):
            problems.append(relative)
        return text.encode()

    for path in sorted(p for p in directory.rglob("*") if p.is_file()):
        relative = str(path.relative_to(directory))
        if pacing and (PACING_ORIGINAL.fullmatch(relative) or LOCAL_SHARING_COPY.fullmatch(relative)):
            continue  # imported originals and saved sharing copies stay local; sharing copies are made below
        if SAVED_REPORT.fullmatch(relative):
            saved_reports.append({"path": relative, "sha256": digest(path)})
            continue
        if not (COMMON_EXPORT.fullmatch(relative) or allowed.fullmatch(relative)):
            unexpected.append(relative)
            continue
        content = sanitized(relative, path.read_bytes())
        if content is not None:
            files.append((relative, content, digest(path)))
    if unexpected:
        hint = (" (an interrupted import left the .partial file; start a new campaign and keep this one as evidence)"
                if any(name.endswith(".partial") for name in unexpected) else "")
        raise KitError("export stopped: files the kit did not write are in the campaign: " + ", ".join(unexpected) + hint)
    if pacing:
        executable, entry = analyzer()
        with tempfile.TemporaryDirectory() as scratch:
            for trial in trials(directory):
                stem = Path(trial["capture_path"]).stem
                local = directory / "captures-shared" / f"{stem}.json"
                data, description = sharing_copy(executable, entry, directory, trial, Path(scratch))
                name = f"captures-shared/{stem}.json"
                content = sanitized(name, data) if data is not None else None
                if content is not None:
                    files.append((name, content, None))
                captures.append({"trial": stem, "original_path": trial["capture_path"],
                                 "original_sha256": trial["capture_sha256"],
                                 "shared_path": name if content is not None else None,
                                 "shared_sha256": hashlib.sha256(content).hexdigest() if content is not None else None,
                                 "shared": description,
                                 "local_copy_sha256": digest(local) if local.is_file() else None,
                                 "local_copy_matches_export": (local.is_file() and content is not None
                                                               and local.read_bytes() == content)})
    body = build_report(directory, campaign)
    body["generated"] = REPORT_GENERATED
    for name, data in (("REPORT.json", json.dumps(body, indent=2, sort_keys=True) + "\n"), ("REPORT.md", markdown(body))):
        content = sanitized(name, data.encode())
        if content is not None:
            files.append((name, content, None))
    kit_json = (KIT / "kit.json").read_text()
    for old, new in replacements:
        kit_json = kit_json.replace(old, new)
    if leftover.search(kit_json):
        problems.append("kit.json")
    if problems:
        raise KitError("export stopped: unsanitized local paths remain in " + ", ".join(problems))
    manifest = {"export_format": 2, "created_utc": now(),
                "scope": ("an allowlist of kit-written records, analyzer outputs and validated declared labels; local paths "
                          "in them are replaced by <CAMPAIGN>/<KIT>/<HOME>/<USER>. Imported capture files are never "
                          "included as imported (see captures). No fixtures or binaries. This is not a general privacy "
                          "certification."),
                "integrity_scope": INVENTORY_SCOPE,
                "files": [{"path": name, "original_sha256": original, "exported_sha256": hashlib.sha256(content).hexdigest()}
                          for name, content, original in files],
                "file_hash_meaning": ("original_sha256 is the campaign file's local bytes; exported_sha256 is the bytes in "
                                      "this ZIP after path replacement; null original_sha256 marks content made at export "
                                      "(REPORT.json, REPORT.md and sharing copies)"),
                "report": "REPORT.json and REPORT.md, generated " + REPORT_GENERATED,
                "local_reports_not_exported": saved_reports}
    if pacing:
        manifest["captures"] = captures
        manifest["captures_hash_meaning"] = (
            "original_sha256: the imported capture as recorded at import (kept locally, never exported); "
            "shared_sha256: the sharing copy in this ZIP, made at export; local_copy_sha256: the sharing copy saved by "
            "analyze in captures-shared/, which is never exported")
    manifest["integrity_problems"] = body["integrity_problems"]
    if manifest["integrity_problems"]:
        print("swiftlight-kit: warning: this campaign's evidence does not reconcile; the export records why:\n  "
              + "\n  ".join(manifest["integrity_problems"]), file=sys.stderr)
    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, "x", zipfile.ZIP_DEFLATED) as archive:
        stamp = (2020, 1, 1, 0, 0, 0)
        def add(name, content):
            info = zipfile.ZipInfo(f"campaign/{name}", stamp)
            info.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(info, content)
        for name, content, _ in files:
            add(name, content)
        add("kit.json", kit_json.encode())
        add("EXPORT-MANIFEST.json", (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode())
    print(output)


def main(argv=None):
    parser = argparse.ArgumentParser(prog="swiftlight-kit", description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("verify", help="check every kit file against SHA256SUMS")
    commands.add_parser("info", help="print the kit manifest summary")
    commands.add_parser("environment", help="print the private-safe machine/display/power observation")

    pyrowave = commands.add_parser("pyrowave", help="offscreen PyroWave decode measurements").add_subparsers(dest="action", required=True)
    for name in ("run", "compare"):
        sub = pyrowave.add_parser(name)
        sub.add_argument("--campaign", required=True, help="new directory for this campaign (must not exist)")
        sub.add_argument("--fixture", required=True, help="fixture name from 'info'")
        if name == "run":
            sub.add_argument("--variant", required=True)
        else:
            sub.add_argument("--baseline", required=True)
            sub.add_argument("--candidate", required=True)
        sub.add_argument("--repetitions", type=int, default=3 if name == "run" else 1,
                         help="runs (run) or A-B-B-A cycles (compare)")
        sub.add_argument("--profile")
        sub.add_argument("--fps", type=float)
        sub.add_argument("--frames", type=int)
        sub.add_argument("--warmup", type=int)
        sub.add_argument("--depth", type=int, choices=[8, 10])
        sub.add_argument("--cadence", choices=["paced", "saturated"], default="paced")
        sub.add_argument("--conditions", help="JSON file of declared conditions")

    pacing = commands.add_parser("pacing", help="import and analyze real app pacing captures").add_subparsers(dest="action", required=True)
    sub = pacing.add_parser("import")
    sub.add_argument("--campaign", required=True)
    sub.add_argument("--capture", required=True)
    sub.add_argument("--mode", required=True, choices=["immediate", "displayLink", "experimentalSourcePaced"],
                     help="the capture's recorded pacing mode (On decoded frame = immediate, Display paced = displayLink)")
    sub.add_argument("--repetition", type=int, required=True)
    sub.add_argument("--display-case", required=True,
                     choices=["externalAdaptiveSyncMac", "macBookProMotion", "iPadPro", "iPhoneProMotion", "unclassified"])
    sub.add_argument("--machine-token", required=True)
    sub.add_argument("--display-token", required=True)
    sub.add_argument("--app-executable-sha256", default="unavailable")
    sub.add_argument("--app-source-sha256", default="unavailable")
    sub.add_argument("--conditions")
    sub = pacing.add_parser("analyze")
    sub.add_argument("--campaign", required=True)
    sub = pacing.add_parser("compare")
    sub.add_argument("--campaign", required=True)
    sub.add_argument("--attest-matched-conditions", action="store_true",
                     help="you verified host/scene/network/power were matched across all trials")

    sub = commands.add_parser("report", help="summarize a campaign (descriptive)")
    sub.add_argument("--campaign", required=True)
    sub = commands.add_parser("export", help="write a private-safe results ZIP")
    sub.add_argument("--campaign", required=True)
    sub.add_argument("--output", required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "verify":
            result = verify_kit()
            kit = load_kit()
            print(f"kit OK: {result['files']} files verified; lane {kit['lane']}; SHA256SUMS {result['sha256sums_sha256']}")
        elif args.command == "info":
            kit = load_kit()
            print(json.dumps({key: kit.get(key) for key in ("label", "lane", "created_utc", "prerequisites", "variants", "fixtures", "pacing_analyzer")},
                             indent=2, sort_keys=True))
        elif args.command == "environment":
            print(json.dumps(environment(), indent=2, sort_keys=True))
        elif args.command == "pyrowave":
            (pyrowave_run if args.action == "run" else pyrowave_compare)(args)
        elif args.command == "pacing":
            {"import": pacing_import, "analyze": pacing_analyze, "compare": pacing_compare}[args.action](args)
        elif args.command == "report":
            report(args)
        elif args.command == "export":
            export(args)
        return 0
    except (KitError, ValueError, OSError, KeyError) as error:
        print(f"swiftlight-kit: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
