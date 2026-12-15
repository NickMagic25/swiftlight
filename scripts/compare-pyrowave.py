#!/usr/bin/env python3
"""Replay frozen production probes in repeated A-B-B-A order; no compilation."""
import argparse
import json
from pathlib import Path

from pyrowave_benchmark import (add_workload_arguments, comparison_summary, digest,
                                run_probe, verify_build_manifest, verify_fixture, workload_options)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", "--wrapper", dest="baseline", type=Path, required=True)
    parser.add_argument("--candidate", "--direct", dest="candidate", type=Path, required=True)
    parser.add_argument("--fixture", type=Path, required=True)
    add_workload_arguments(parser)
    parser.add_argument("--repetitions", type=int, default=1, help="number of ABBA cycles (four runs each)")
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    try:
        profile = workload_options(args)
        fixture = verify_fixture(args.fixture, profile)
        if not 1 <= args.repetitions <= 20:
            raise ValueError("repetitions must be in 1...20")
        manifests = {}
        for label in ("baseline", "candidate"):
            executable = getattr(args, label).resolve()
            manifests[label] = verify_build_manifest(executable, json.loads(executable.with_suffix(".build.json").read_text()))
        # The same frozen harness is mandatory; differently instrumented tools
        # must not be presented as a production source performance comparison.
        if manifests["baseline"]["harness_sha256"] != manifests["candidate"]["harness_sha256"]:
            raise ValueError("comparison requires the same frozen harness source")
        # Manifests from before harness_flags existed were compiled without -O.
        if manifests["baseline"].get("harness_flags", []) != manifests["candidate"].get("harness_flags", []):
            raise ValueError("comparison requires the same harness optimization flags")
        if manifests["baseline"]["compiler_version"] != manifests["candidate"]["compiler_version"]:
            raise ValueError("comparison compiler versions differ")
        args.output_dir.mkdir(parents=True, exist_ok=True)
        runs = []
        for cycle in range(args.repetitions):
            for label in ("baseline", "candidate", "candidate", "baseline"):
                output = args.output_dir / f"{len(runs) + 1:02d}-{label}-{args.cadence}-{args.fps:g}.json"
                report = run_probe(getattr(args, label), args.fixture, output, args, profile, manifests[label])
                report["variant"] = label
                report["cycle"] = cycle + 1
                output.write_text(json.dumps(report, indent=2, sort_keys=True, allow_nan=False) + "\n")
                runs.append(report)
        summary = comparison_summary(runs)
        summary.update(order=[run["variant"] for run in runs], fixture=fixture,
                       run_reports=[{"variant": run["variant"], "cycle": run["cycle"],
                                     "executable_sha256": run["executable_sha256"], "analysis": run["analysis"],
                                     "decoder_statistics": run["decoder_statistics"], "frame_ownership": run["frame_ownership"]}
                                    for run in runs],
                       profile_id=args.profile, repetitions=args.repetitions,
                       build_manifests_sha256={label: digest(getattr(args, label).resolve().with_suffix(".build.json")) for label in manifests})
        path = args.output_dir / "comparison.json"
        path.write_text(json.dumps(summary, indent=2, sort_keys=True, allow_nan=False) + "\n")
        print(path)
        return 0
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
