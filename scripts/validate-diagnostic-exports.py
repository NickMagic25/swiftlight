#!/usr/bin/env python3
"""No-app regression for production diagnostic mapping, encoding and finalization.

The generated Swift program executes exact source bodies. Framework owners and
the disk writer are fake; Codable video declarations come from production source.
This is not a decoder, socket, UIKit/AppKit, GPU or filesystem-capture runtime test.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--output", type=Path, help="fresh directory for source, commands and logs")
    args = parser.parse_args()
    root = args.root.resolve()
    if args.output:
        out = args.output.resolve()
        out.mkdir(parents=True, exist_ok=False)
    else:
        parent = root / ".build/artifacts"
        parent.mkdir(parents=True, exist_ok=True)
        out = Path(tempfile.mkdtemp(prefix="diagnostic-exports-", dir=parent))
    blocks: list[dict[str, object]] = []

    def extract(path: str, marker: str, *, debug: bool = False, before: str | None = None) -> str:
        text = (root / path).read_text()
        if text.count(marker) != 1:
            raise RuntimeError(f"expected one source seam {path}: {marker!r}; update harness explicitly")
        start = text.index(marker)
        brace = text.index("{", start)
        depth = 0
        # These selected declarations have balanced braces in comments/strings.
        # Compilation and the semantic assertions fail loudly on unsupported drift.
        for end in range(brace, len(text)):
            depth += (text[end] == "{") - (text[end] == "}")
            if depth == 0:
                raw = text[start:end + 1]
                break
        else:
            raise RuntimeError(f"unclosed source seam {path}: {marker!r}")
        selected = raw
        selection = "exact body"
        if debug:
            if raw.count("#if DEBUG") != 1 or raw.count("#endif") != 1 or "#else" in raw:
                raise RuntimeError(f"unsupported DEBUG seam drift: {marker}")
            selected = re.sub(r"^\s*#(?:if DEBUG|endif)\s*\n", "", raw, flags=re.M)
            selection = "exact DEBUG branch; conditional wrapper removed"
        if before:
            if raw.count(before) != 1:
                raise RuntimeError(f"expected Codable declaration boundary {marker}: {before}")
            selected = raw[:raw.index(before)] + "\n}"
            selection = "exact Codable declarations; native initializer/mutators excluded"
        blocks.append({"source": path, "marker": marker, "selection": selection,
                       "raw_sha256": digest(raw), "compiled_sha256": digest(selected)})
        return selected

    transport = "Sources/shared/SwiftlightTransport/StreamTransport.swift"
    desktop = "Sources/desktop/Diagnostics.swift"
    mobile = "Sources/mobile/MobileStreamDiagnostics.swift"
    decoder = "Sources/shared/SwiftlightVideo/VideoDecoder.swift"
    renderer = "Sources/shared/SwiftlightVideo/MetalVideoRenderer.swift"
    types = "\n\n".join(extract(transport, marker) for marker in [
        "public struct TransportDiagnostics:", "public struct VideoReceiveBuffer:",
        "public struct TimingSummary:", "public struct VideoTransportStatistics:"])
    video = "\n\n".join([
        extract(decoder, "public struct TimingSummary:"),
        extract(decoder, "public struct PyrowaveLossStatistics:"),
        extract("Sources/shared/SwiftlightVideo/DecodeResourceUsage.swift", "public struct DecodeResourceUsage:"),
        extract(decoder, "public struct DecodeStageTiming:", before="    init?("),
        extract("Sources/shared/SwiftlightVideo/TransportStageTiming.swift", "public struct TransportStageTiming:", before="    init("),
        extract(decoder, "public struct DecoderStatistics:", before="    mutating func recordPyrowaveDecodeTime("),
        extract(renderer, "public struct FramePresentationTiming:"),
        extract(renderer, "public struct GPUFrameTiming:", before="    init("),
        extract(renderer, "public struct RenderStatistics:"),
    ])
    # The namespace preserves SwiftlightVideo.TimingSummary versus Transport's
    # equally named type without importing either native implementation module.
    video = "enum SwiftlightVideo {\n" + video + "\n}\n" + "\n".join(
        f"typealias {name} = SwiftlightVideo.{name}" for name in [
            "DecoderStatistics", "RenderStatistics", "GPUFrameTiming",
            "FramePresentationTiming", "DecodeResourceUsage", "PyrowaveLossStatistics"])
    replacements = {
        "__TRANSPORT_TYPES__": types,
        "__VIDEO_TYPES__": video,
        "__MAPPING__": extract(transport, "public var diagnostics: TransportDiagnostics?"),
        "__DESKTOP_TYPE__": extract(desktop, "private struct LiveDiagnostics:"),
        "__DESKTOP_DATA__": extract(desktop, "private func diagnosticsData()"),
        "__DESKTOP_FINISH__": extract(desktop, "func finishStreamDiagnostics()"),
        "__MOBILE_TYPE__": extract(mobile, "private struct MobileLatencySnapshot:"),
        "__MOBILE_METADATA__": extract(mobile, "private struct MobileLatencyCaptureMetadata:"),
        "__MOBILE_CAPTURE__": extract(mobile, "private func capture(pipeline:"),
        "__MOBILE_SUMMARIZE__": extract(mobile, "private static func summarize("),
        "__MOBILE_FINISH__": extract(mobile, "func finish(pipeline:", debug=True),
        "__MOBILE_WAIT__": extract(mobile, "func waitForWrites()", debug=True),
        "__MOBILE_OBSERVE__": extract(mobile, "private func observePresentationState("),
        "__MOBILE_STATE__": extract(mobile, "private struct PresentationState:"),
    }
    template = root / "Tests/DiagnosticExports/diagnostic-export-harness.swift.in"
    source = template.read_text()
    for marker, value in replacements.items():
        if source.count(marker) != 1:
            raise RuntimeError(f"expected one harness token: {marker}")
        source = source.replace(marker, value)
    if re.search(r"__[A-Z_]+__", source):
        raise RuntimeError("unexpanded harness token")
    (out / "probe.swift").write_text(source)
    header = root / "Sources/shared/CStreamBridge/include/StreamBridge.h"
    (out / "module.modulemap").write_text(f'module CStreamBridge {{ header "{header}" export * }}\n')
    (out / "probe.c").write_text("""#include "StreamBridge.h"
#include <string.h>
static SFTransportDiagnostics value;
static int available;
void probe_set(int ok, int requested, int granted) {
    memset(&value, 0, sizeof(value)); available = ok;
    value.receive_buffer_requested_bytes = requested;
    value.receive_buffer_granted_bytes = granted;
    value.video.acquired_bytes = 703;
    strcpy(value.local_address, "FORBIDDEN_LOCAL_ADDRESS");
    strcpy(value.interface_name, "synthetic-interface");
}
bool sf_stream_diagnostics(SFStream *stream, SFTransportDiagnostics *diagnostics) {
    (void)stream; if (!available) return false; *diagnostics = value; return true;
}
""")
    manifest = {
        "scope": "exact production capture/getter/encoder/finalizer bodies; DEBUG-selected mobile only; "
                 "desktop compiled without DEBUG (no temporary capture writes); production Codable "
                 "declarations with native constructors/mutators excluded; fake C endpoint, clock, "
                 "app/pipeline/Core values and gated in-memory writer; no app/socket/device/GPU",
        "template_sha256": digest(template.read_text()), "probe_sha256": digest(source),
        "blocks": blocks,
    }
    (out / "extractions.json").write_text(json.dumps(manifest, indent=2) + "\n")
    commands = [
        ["clang", "-c", str(out / "probe.c"), "-I", str(header.parent), "-o", str(out / "probe.o")],
        ["swiftc", "-swift-version", "6", "-parse-as-library", "-I", str(out),
         "-module-cache-path", str(out / "ModuleCache"), str(out / "probe.swift"),
         str(out / "probe.o"), "-o", str(out / "probe")],
        [str(out / "probe")],
    ]
    results = []
    print(f"Diagnostic export artifacts: {out}", flush=True)
    for index, command in enumerate(commands):
        timeout = 120 if index < 2 else 30
        try:
            result = subprocess.run(command, cwd=root, text=True, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, timeout=timeout)
            output, status = result.stdout, result.returncode
        except subprocess.TimeoutExpired as error:
            captured = error.stdout or b""
            output = captured.decode(errors="replace") if isinstance(captured, bytes) else captured
            output += f"\nFAILED: command exceeded {timeout}s deadline\n"
            status = 124
        (out / f"{index + 1}.log").write_text(output)
        results.append({"argv": command, "exit": status, "timeout_seconds": timeout})
        (out / "commands.json").write_text(json.dumps(results, indent=2) + "\n")
        print(output, end="", flush=True)
        if status:
            return status
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError) as error:
        print(f"FAILED diagnostic export harness: {error}", file=sys.stderr)
        sys.exit(1)
