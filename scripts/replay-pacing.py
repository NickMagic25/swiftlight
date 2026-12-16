#!/usr/bin/env python3
"""Compile and run the production pure pacing core without app/native/GPU work."""
from pathlib import Path
import hashlib
import json
import subprocess
import sys


def main():
    root = Path(__file__).resolve().parents[1]
    build = root / '.build' / 'pacing-replay'
    cache = root / '.build' / 'ModuleCache'
    build.mkdir(parents=True, exist_ok=True)
    cache.mkdir(parents=True, exist_ok=True)
    sources = [
        root / 'Sources/shared/SwiftlightCore/StreamPacingCapture.swift',
        root / 'Sources/shared/SwiftlightCore/StreamPacingEvaluation.swift',
        root / 'Sources/shared/SwiftlightCore/ExperimentalPacingPolicy.swift',
        root / 'Tests/PacingReplay/main.swift',
    ]
    binary = build / 'pacing-replay'
    flags = ['-swift-version', '6', '-parse-as-library', '-O', '-module-cache-path', str(cache)]
    subprocess.run(['swiftc', *flags, *map(str, sources), '-o', str(binary)], cwd=root, check=True)
    identity = {
        'scope': 'pure production core; no app/native decoder/GPU/host/display',
        'sources': {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sources},
        'binary_sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
        'flags': ['-swift-version', '6', '-parse-as-library', '-O'],
    }
    (build / 'identity.json').write_text(json.dumps(identity, indent=2) + '\n')
    return subprocess.run([str(binary), *sys.argv[1:]], cwd=root).returncode


if __name__ == '__main__':
    raise SystemExit(main())
