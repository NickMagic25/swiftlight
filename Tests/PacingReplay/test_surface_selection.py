#!/usr/bin/env python3
"""CPU-only regression: exact production acquisition methods plus the real reducer.

This does not import AppKit/UIKit/Metal, open a display, decode media, or exercise
OS drawable timing. Stub collaborators inject a replacement at nextDrawable. The
production methods and complete capture reducer are copied without logic edits.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def extract(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


HEADER = r'''
import Foundation
func CACurrentMediaTime() -> Double { 10.05 }
enum Injection: Error { case hdr }
final class DecodedFrame {
    let id: UInt64, generation: UInt64
    let pacingToken: PacingFrameToken?
    init(_ id: UInt64, generation: UInt64 = 7, token: PacingFrameToken?) {
        self.id = id; self.generation = generation; pacingToken = token
    }
}
struct PresentationSubmissionTiming {
    var selectedAtSeconds: Double?
    var drawableAcquisitionMilliseconds: Double?
}
final class Signal { var signals = 0; func signal() { signals += 1 } }
final class Drawable {}
final class Layer {
    var onAcquire: (() -> Void)?
    func nextDrawable() -> Drawable? { onAcquire?(); return Drawable() }
}
struct Options { var cacheEDRMetadata = true; var configureEDRBeforeAcquire = true }
final class Pipeline {
    var renderOptions = Options()
    var latest: DecodedFrame?
    let pacingRecorder: PacingCaptureRecorder?
    var failures = 0
    init(_ recorder: PacingCaptureRecorder?) { pacingRecorder = recorder }
    func takeLatestFrame() -> DecodedFrame? { defer { latest = nil }; return latest }
    func reportRendererFailure() { failures += 1 }
}
class Surface {
    let pipeline: Pipeline
    let metalLayer = Layer()
    let window: Bool? = true
    var lastFrame: DecodedFrame?
    var rendered: [UInt64] = []
    var changeHDRFor: UInt64?
    var throwHDRFor: UInt64?
    var hdrCalls: [UInt64] = []
    init(_ pipeline: Pipeline) { self.pipeline = pipeline }
    func complete(_ frame: DecodedFrame) {
        rendered.append(frame.id)
        guard let token = frame.pacingToken, let recorder = pipeline.pacingRecorder,
              let attempt = recorder.submitted(token, renderSubmissionID: UInt64(rendered.count + 10), drawableID: 1,
                  selectedLocalSeconds: 10.05, commitLocalSeconds: 10.06) else { return }
        recorder.gpuCompleted(attempt, at: 10.08, succeeded: true)
        recorder.presented(attempt, at: 100.1, localSeconds: 10.1,
            calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: 10.11)
    }
}
final class MacSurface: Surface {
    var frameSignal: Signal? = Signal()
    var needsRedraw = false
    func applyEDRMetadata(_ frame: DecodedFrame, force: Bool = false) -> Bool {
        hdrCalls.append(frame.id); return frame.id == changeHDRFor
    }
    func renderAvailableFrame(into drawable: Drawable, timing: PresentationSubmissionTiming, selectedFrame: DecodedFrame? = nil) {
        if let frame = selectedFrame ?? pipeline.takeLatestFrame() { lastFrame = frame; complete(frame) }
    }
    func run() { renderAvailableFrameInPool() }
__MAC__
}
final class MobileSurface: Surface {
    var stopped = false
    var signal: Signal? = Signal()
    var renderer: Bool? = true
    struct Bounds { let width = 100; let height = 100 }
    var bounds = Bounds()
    var redraw = false
    func updateDrawableGeometry() {}
    func applyHDRMetadata(_ frame: DecodedFrame) throws -> Bool {
        hdrCalls.append(frame.id)
        if frame.id == throwHDRFor { throw Injection.hdr }
        return frame.id == changeHDRFor
    }
    func render(into drawable: Drawable, timing: PresentationSubmissionTiming, selectedFrame: DecodedFrame? = nil) {
        if let frame = selectedFrame { complete(frame) }
    }
    func run() { renderImmediateFrame() }
__MOBILE__
}
func source(_ recorder: PacingCaptureRecorder?, id: UInt64, at seconds: Double,
            generation: UInt64 = 7, frameGeneration: UInt64? = nil, staleToken: Bool = false) -> DecodedFrame {
    guard let recorder else { return DecodedFrame(id, generation: generation, token: nil) }
    let token = recorder.observeSource(hostFrameID: id, rtpTimestamp: UInt32(id * 1500), at: seconds)!
    recorder.admitted(token, at: seconds + 0.001)
    recorder.decoded(token, generation: generation, at: seconds + 0.002)
    return DecodedFrame(id, generation: frameGeneration ?? generation,
        token: staleToken ? PacingFrameToken(index: token.index, epoch: token.epoch + 1) : token)
}
func runSurface(_ surface: Surface) {
    if let mac = surface as? MacSurface { mac.run() }
    if let mobile = surface as? MobileSurface { mobile.run() }
}
'''


CASES = r'''
var rows: [[String: Any]] = []
for platform in ["Mac", "mobile"] {
    var scenarios = ["replacement", "no-replacement", "same-token-identity", "pending-attempt", "prior-positive",
                     "wrong-generation", "stale-token", "new-generation-B", "new-epoch-same-host-generation",
                     "no-capture-default", "HDR-replacement"]
    scenarios += platform == "Mac" ? ["default-options"] : ["initial-HDR-throw", "replacement-HDR-throw"]
    for scenario in scenarios {
        let recorder: PacingCaptureRecorder? = scenario == "no-capture-default" ? nil : PacingCaptureRecorder(plan: .init(warmupSeconds: 0))
        let pipeline = Pipeline(recorder)
        let a = source(recorder, id: 1, at: 10, frameGeneration: scenario == "wrong-generation" ? 8 : nil,
                       staleToken: scenario == "stale-token")
        pipeline.latest = a
        let surface: Surface = platform == "Mac" ? MacSurface(pipeline) : MobileSurface(pipeline)
        var previousAttempt: PacingAttemptToken?
        if scenario == "pending-attempt" || scenario == "prior-positive" {
            previousAttempt = recorder!.submitted(a.pacingToken!, renderSubmissionID: 1, drawableID: 1,
                                                  selectedLocalSeconds: 10.003, commitLocalSeconds: 10.004)!
            // Actual redraws keep A in the surface after it left the decoder mailbox.
            pipeline.latest = nil; surface.lastFrame = a
            (surface as? MacSurface)?.needsRedraw = true
            (surface as? MobileSurface)?.redraw = true
            if scenario == "prior-positive" {
                recorder!.presented(previousAttempt!, at: 100.005, localSeconds: 10.005,
                                    calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: 10.006)
            }
        }
        if scenario == "default-options" {
            pipeline.renderOptions.cacheEDRMetadata = false
            pipeline.renderOptions.configureEDRBeforeAcquire = false
        }
        if scenario == "HDR-replacement" { surface.changeHDRFor = 2 }
        if scenario == "initial-HDR-throw" { surface.throwHDRFor = 1 }
        if scenario == "replacement-HDR-throw" { surface.throwHDRFor = 2 }
        let replaces = scenario != "no-replacement" && scenario != "default-options" && scenario != "initial-HDR-throw"
        if replaces {
            surface.metalLayer.onAcquire = {
                if scenario == "same-token-identity" {
                    pipeline.latest = DecodedFrame(a.id, generation: a.generation, token: a.pacingToken)
                } else {
                    if scenario == "new-epoch-same-host-generation" { recorder?.beginEpoch(at: 10.007) }
                    pipeline.latest = source(recorder, id: scenario == "new-epoch-same-host-generation" ? 1 : 2,
                                             at: 10.01, generation: scenario == "new-generation-B" ? 8 : 7)
                }
            }
        }
        runSurface(surface)
        var errors: [String] = []
        func require(_ condition: Bool, _ text: String) { if !condition { errors.append(text) } }
        if scenario == "HDR-replacement" {
            let intermediate = recorder!.capture(at: 10.12)
            require(surface.rendered.isEmpty, "metadata change must defer the new selection")
            require(intermediate.frames[0].terminal == .selectionReplaced, "A has known selection discard")
            require(intermediate.frames[1].terminal == nil, "retained B must remain unresolved")
            surface.changeHDRFor = nil; surface.metalLayer.onAcquire = nil
            runSurface(surface)
        }
        if let recorder, let previousAttempt, scenario == "pending-attempt" {
            require(recorder.capture(at: 10.12).frames[0].terminal == nil, "pending render attempt must not become a selection discard")
            recorder.gpuCompleted(previousAttempt, at: 10.13, succeeded: true)
            recorder.presented(previousAttempt, at: 100.14, localSeconds: 10.14,
                               calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: 10.15)
        }
        let snapshot = recorder?.capture(at: 12.2, finish: true)
        let expectedRendered: [UInt64]
        if scenario == "initial-HDR-throw" || scenario == "replacement-HDR-throw" { expectedRendered = [] }
        else if !replaces || scenario == "same-token-identity" || scenario == "new-epoch-same-host-generation" { expectedRendered = [1] }
        else { expectedRendered = [2] }
        require(surface.rendered == expectedRendered, "rendered identity changed: \(surface.rendered)")
        require(pipeline.failures == ((scenario == "initial-HDR-throw" || scenario == "replacement-HDR-throw") ? 1 : 0), "failure delivery count changed")
        if let snapshot {
            let expectedCount = replaces && scenario != "same-token-identity" ? 2 : 1
            require(snapshot.frames.count == expectedCount, "frame denominator changed")
            let first = snapshot.frames[0]
            let firstExpected: PacingTerminalOutcome
            if scenario == "wrong-generation" || scenario == "stale-token" { firstExpected = .censored }
            else if scenario == "initial-HDR-throw" { firstExpected = .renderFailure }
            else if !replaces || scenario == "same-token-identity" || scenario == "pending-attempt" || scenario == "prior-positive" { firstExpected = .presented }
            else { firstExpected = .selectionReplaced }
            require(first.terminal == firstExpected, "first terminal \(String(describing: first.terminal)) expected \(firstExpected)")
            if snapshot.frames.count == 2 {
                require(snapshot.frames[1].terminal == (scenario == "replacement-HDR-throw" ? .renderFailure : .presented), "B terminal changed")
            }
            require(snapshot.frames.allSatisfy { $0.repeatPresentations == 0 }, "duplicate presentation accounting")
            require(snapshot.frames.compactMap(\.terminal).count == expectedCount, "terminal conservation failed")
            require(first.generation == 7, "wrong frame generation bound")
        } else { require(pipeline.pacingRecorder == nil, "capture should remain unavailable") }
        let row: [String: Any] = ["platform": platform, "scenario": scenario, "passed": errors.isEmpty,
                                  "errors": errors, "rendered": surface.rendered, "hdrCalls": surface.hdrCalls,
                                  "terminals": snapshot?.frames.map { $0.terminal?.rawValue ?? "nil" } ?? [],
                                  "frameCount": snapshot?.frames.count ?? 0, "attemptCount": snapshot?.presentations.count ?? 0]
        rows.append(row)
    }
}
let object: [String: Any] = ["rows": rows, "passed": rows.allSatisfy { $0["passed"] as? Bool == true }]
print(String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
exit(object["passed"] as? Bool == true ? 0 : 1)
'''


RETAINED_CASES = r'''
var rows: [[String: Any]] = []
for platform in ["Mac", "mobile"] {
    for scenario in ["unattempted", "pending", "positive", "no-replacement", "censored", "repeated-nil",
                     "no-capture", "HDR-replacement", "same-identity", "stale-token", "wrong-generation",
                     "new-generation-B", "new-epoch-same-host"] {
        let recorder: PacingCaptureRecorder? = scenario == "no-capture" ? nil : PacingCaptureRecorder(plan: .init(warmupSeconds: 0))
        let pipeline = Pipeline(recorder)
        let a = source(recorder, id: 1, at: 10, frameGeneration: scenario == "wrong-generation" ? 8 : nil,
                       staleToken: scenario == "stale-token")
        pipeline.latest = a
        let surface: Surface = platform == "Mac" ? MacSurface(pipeline) : MobileSurface(pipeline)
        var priorAttempt: PacingAttemptToken?
        if scenario == "pending" || scenario == "positive" {
            priorAttempt = recorder!.submitted(a.pacingToken!, renderSubmissionID: 1, drawableID: 1,
                                               selectedLocalSeconds: 10.003, commitLocalSeconds: 10.004)!
            pipeline.latest = nil; surface.lastFrame = a
            (surface as? MacSurface)?.needsRedraw = true
            (surface as? MobileSurface)?.redraw = true
            if scenario == "positive" {
                recorder!.presented(priorAttempt!, at: 100.005, localSeconds: 10.005,
                                    calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: 10.006)
            }
        }
        var errors: [String] = []
        func require(_ condition: Bool, _ text: String) { if !condition { errors.append(text) } }
        surface.metalLayer.returnsNil = true
        runSurface(surface)
        require(surface.rendered.isEmpty && surface.lastFrame === a, "nil drawable must retain exact A without rendering")
        if let snapshot = recorder?.capture(at: 10.007) {
            require(snapshot.frames[0].terminal == (scenario == "positive" ? .presented : nil), "initial retention changed A")
            require(snapshot.presentations.count == (priorAttempt == nil ? 0 : 1), "nil acquisition invented an attempt")
        }
        let replacementTime = scenario == "censored" ? 12.11 : 10.01
        if scenario == "censored" { _ = recorder!.capture(at: 12.1); surface.callbackLocalTime = 12.21 }
        if scenario != "no-replacement" {
            if scenario == "same-identity" {
                pipeline.latest = DecodedFrame(a.id, generation: a.generation, token: a.pacingToken)
            } else {
                if scenario == "new-epoch-same-host" { recorder?.beginEpoch(at: 10.008) }
                pipeline.latest = source(recorder, id: scenario == "new-epoch-same-host" ? 1 : 2,
                                         at: replacementTime, generation: scenario == "new-generation-B" ? 8 : 7)
            }
        }
        if scenario == "repeated-nil" {
            runSurface(surface)
            if let snapshot = recorder?.capture(at: 10.017) {
                require(snapshot.frames[0].terminal == .selectionReplaced && snapshot.frames[1].terminal == nil,
                        "replacement before a second nil must classify A and retain B")
            }
            runSurface(surface) // Same retained B, no new input and another nil.
            pipeline.latest = source(recorder, id: 3, at: 10.02)
            runSurface(surface)
            require(surface.rendered.isEmpty, "repeated nil must not render")
        }
        if scenario == "HDR-replacement" { surface.changeHDRFor = 2 }
        surface.metalLayer.returnsNil = false
        runSurface(surface)
        if scenario == "HDR-replacement" {
            let snapshot = recorder!.capture(at: 10.12)
            require(surface.rendered.isEmpty && surface.lastFrame?.id == 2, "HDR change must retain B")
            require(snapshot.frames[0].terminal == .selectionReplaced && snapshot.frames[1].terminal == nil,
                    "HDR deferral must classify only displaced A")
            surface.changeHDRFor = nil
            runSurface(surface)
        }
        if scenario == "pending", let recorder, let priorAttempt {
            require(recorder.capture(at: 10.12).frames[0].terminal == nil, "retained replacement must preserve actual pending A attempt")
            recorder.gpuCompleted(priorAttempt, at: 10.13, succeeded: true)
            recorder.presented(priorAttempt, at: 100.14, localSeconds: 10.14,
                               calibrationUncertaintySeconds: 0.000001, callbackLocalSeconds: 10.15)
        }
        let snapshot = recorder?.capture(at: scenario == "censored" ? 14.3 : 12.2, finish: true)
        require(surface.rendered == [scenario == "no-replacement" || scenario == "same-identity" || scenario == "new-epoch-same-host" ? 1 : scenario == "repeated-nil" ? 3 : 2],
                "rendered identity changed")
        require(pipeline.failures == 0, "retention introduced a failure")
        if let snapshot {
            let expectedFrames = scenario == "no-replacement" || scenario == "same-identity" ? 1 : scenario == "repeated-nil" ? 3 : 2
            require(snapshot.frames.count == expectedFrames, "frame denominator changed")
            let expectedFirst: PacingTerminalOutcome
            if scenario == "censored" || scenario == "stale-token" || scenario == "wrong-generation" { expectedFirst = .censored }
            else if scenario == "pending" || scenario == "positive" || scenario == "no-replacement" || scenario == "same-identity" { expectedFirst = .presented }
            else { expectedFirst = .selectionReplaced }
            require(snapshot.frames[0].terminal == expectedFirst, "A has wrong final terminal")
            require(snapshot.frames.last!.terminal == .presented && snapshot.frames.last!.firstPositiveAttempt != nil, "current frame must have literal positive presentation")
            if scenario == "repeated-nil" { require(snapshot.frames[1].terminal == .selectionReplaced, "intermediate B discard missing") }
            require(snapshot.frames.compactMap(\.terminal).count == expectedFrames, "terminal conservation changed")
            require(snapshot.frames.allSatisfy { $0.repeatPresentations == 0 }, "retention invented repeated presentation")
        }
        rows.append(["platform": platform, "scenario": scenario, "passed": errors.isEmpty, "errors": errors,
                     "rendered": surface.rendered, "terminals": snapshot?.frames.map { $0.terminal?.rawValue ?? "nil" } ?? [],
                     "frameCount": snapshot?.frames.count ?? 0, "attemptCount": snapshot?.presentations.count ?? 0])
    }
}
let passed = rows.allSatisfy { $0["passed"] as? Bool == true }
print(String(decoding: try JSONSerialization.data(withJSONObject: ["rows": rows, "passed": passed], options: [.sortedKeys]), as: UTF8.self))
exit(passed ? 0 : 1)
'''


GENERIC_STUBS = r'''
enum ScaleMode { case fit, fill, integer }
enum ColorSpace { case linearSRGB }
struct Settings { let scaling = ScaleMode.fit }
struct HDRState { let outputColorSpace = ColorSpace.linearSRGB }
struct Texture { let pixelFormat = 1 }
protocol CAMetalDrawable { var texture: Texture { get } }
extension Drawable: CAMetalDrawable { var texture: Texture { Texture() } }
extension Layer { var pixelFormat: Int { 1 }; var drawableSize: Int { 1 } }
extension Bool { var isKeyWindow: Bool { self } }
struct AppStub: Sendable { let isActive = true }
let NSApp = AppStub()
final class DisplayLink { var isPaused = false }
struct RenderResult { let succeeded = true }
final class MockRenderer {
    var onRender: ((DecodedFrame) -> Void)?
    func render(_ frame: DecodedFrame, into drawable: any CAMetalDrawable, scaleMode: ScaleMode,
                outputColorSpace: ColorSpace, submissionTiming: PresentationSubmissionTiming,
                completion: (RenderResult) -> Void) throws -> Bool {
        onRender?(frame); completion(RenderResult()); return true
    }
}
extension Signal { func cancel() {} }
extension Pipeline {
    func recordFrame(_ frame: DecodedFrame, viewport: Int) {}
    func setFrameAvailableHandler(_ callback: (() -> Void)?) {}
}
'''


GENERIC_CASES = r'''
var rows: [[String: Any]] = []
for platform in ["Mac", "mobile"] {
    let recorder = PacingCaptureRecorder(plan: .init(warmupSeconds: 0))
    let pipeline = Pipeline(recorder)
    let a = source(recorder, id: 1, at: 10)
    pipeline.latest = a
    let surface: Surface = platform == "Mac" ? MacSurface(pipeline) : MobileSurface(pipeline)
    surface.mockRenderer.onRender = { [weak surface] frame in surface?.complete(frame) }
    (surface as? MobileSurface)?.renderer = surface.mockRenderer
    surface.changeHDRFor = 1
    func runGeneric() {
        (surface as? MacSurface)?.runGeneric()
        (surface as? MobileSurface)?.runGeneric()
    }
    runGeneric()
    var errors: [String] = []
    func require(_ condition: Bool, _ text: String) { if !condition { errors.append(text) } }
    let first = recorder.capture(at: 10.007)
    require(surface.lastFrame === a && surface.rendered.isEmpty, "generic HDR guard must retain unattempted A")
    require(first.frames[0].terminal == nil && first.presentations.isEmpty, "deferral invented terminal/attempt")
    pipeline.latest = source(recorder, id: 2, at: 10.01)
    surface.changeHDRFor = nil
    runGeneric()
    let result = recorder.capture(at: 12.2, finish: true)
    require(surface.rendered == [2], "generic renderer must render exact B")
    require(result.frames.map(\.terminal) == [.selectionReplaced, .presented], "generic retained replacement lost known cause")
    require(result.frames.count == 2 && result.presentations.count == 1, "generic denominator/attempt count changed")
    require(result.frames.allSatisfy { $0.repeatPresentations == 0 }, "generic replacement invented repeat")
    rows.append(["platform": platform, "scenario": "generic-HDR-deferred-A-then-B", "passed": errors.isEmpty,
                 "errors": errors, "rendered": surface.rendered,
                 "terminals": result.frames.map { $0.terminal?.rawValue ?? "nil" }])
}
let passed = rows.allSatisfy { $0["passed"] as? Bool == true }
print(String(decoding: try JSONSerialization.data(withJSONObject: ["rows": rows, "passed": passed], options: [.sortedKeys]), as: UTF8.self))
exit(passed ? 0 : 1)
'''


def extended_header():
    """Change scalar collaborators only; keep the imported original HEADER literal stable."""
    text = HEADER.replace("    func nextDrawable() -> Drawable? { onAcquire?(); return Drawable() }",
                          "    var returnsNil = false\n    func nextDrawable() -> Drawable? { onAcquire?(); return returnsNil ? nil : Drawable() }")
    text = text.replace("    var rendered: [UInt64] = []", "    var rendered: [UInt64] = []\n    var callbackLocalTime = 10.11")
    # Later censor-preservation cases use later monotonic stage values as well.
    text = text.replace("selectedLocalSeconds: 10.05, commitLocalSeconds: 10.06", "selectedLocalSeconds: callbackLocalTime - 0.06, commitLocalSeconds: callbackLocalTime - 0.05")
    text = text.replace("at: 10.08, succeeded: true", "at: callbackLocalTime - 0.03, succeeded: true")
    text = text.replace("at: 100.1, localSeconds: 10.1", "at: callbackLocalTime + 89.99, localSeconds: callbackLocalTime - 0.01")
    return text.replace("callbackLocalSeconds: 10.11", "callbackLocalSeconds: callbackLocalTime")


def generic_header(mac_generic, mobile_generic):
    text = extended_header()
    old = extract(text, "    func renderAvailableFrame(into drawable: Drawable,", "    func run() { renderAvailableFrameInPool() }")
    text = text.replace(old, mac_generic)
    old = extract(text, "    func render(into drawable: Drawable,", "    func run() { renderImmediateFrame() }")
    text = text.replace(old, mobile_generic)
    text = text.replace("    func run() { renderAvailableFrameInPool() }", "    var renderer: MockRenderer? { mockRenderer }\n    func runGeneric() { renderAvailableFrame(into: Drawable(), timing: .init()) }\n    func run() { renderAvailableFrameInPool() }")
    text = text.replace("    func run() { renderImmediateFrame() }", "    func runGeneric() { render(into: Drawable(), timing: .init()) }\n    func run() { renderImmediateFrame() }")
    text = text.replace("    var renderer: Bool? = true", "    var renderer: MockRenderer? = MockRenderer()")
    text = text.replace("class Surface {", "class Surface {\n    var mockRenderer = MockRenderer()\n    var initialCapturePending = false\n    var settings = Settings()\n    var hdrLayerState = HDRState()\n    var outputColorSpace = ColorSpace.linearSRGB\n    var onError: ((String) -> Void)?\n    var displayLink: DisplayLink?\n    func capture() {}")
    text = text.replace("struct PresentationSubmissionTiming {", "struct PresentationSubmissionTiming {\n    var displayCallbackSeconds: Double?\n    var targetDeadlineSeconds: Double?\n    var targetPresentationSeconds: Double?")
    return GENERIC_STUBS + text


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=ROOT)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    output = args.output or Path(tempfile.mkdtemp(prefix="pacing-surface-selection-"))
    if args.output:
        output.mkdir(parents=True, exist_ok=False)
    paths = ["Sources/shared/SwiftlightCore/StreamPacingCapture.swift", "Sources/desktop/MacStreamSurface.swift",
             "Sources/mobile/MobileStreamSurface.swift"]
    sources = {path: (args.source_root / path).read_bytes() for path in paths}
    hashes = {path: hashlib.sha256(data).hexdigest() for path, data in sources.items()}
    capture = output / "StreamPacingCapture.swift"
    capture.write_bytes(sources[paths[0]])
    mac = extract(sources[paths[1]].decode(), "    private func renderAvailableFrameInPool() {", "    private func renderAvailableFrame(into drawable:")
    mobile = extract(sources[paths[2]].decode(), "    private func renderImmediateFrame() {", "    private func render(into drawable:")
    (output / "Mac.method.swift").write_text(mac)
    (output / "Mobile.method.swift").write_text(mobile)
    mac_generic = extract(sources[paths[1]].decode(), "    private func renderAvailableFrame(into drawable:", "    @discardableResult private func applyEDRMetadata(")
    mobile_generic = extract(sources[paths[2]].decode(), "    private func render(into drawable:", "    @discardableResult private func applyHDRMetadata(")
    (output / "Mac.generic.swift").write_text(mac_generic)
    (output / "Mobile.generic.swift").write_text(mobile_generic)
    result = {"scope": __doc__, "sourceSHA256": hashes,
              "scriptSHA256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
              "methodSHA256": {"mac": hashlib.sha256(mac.encode()).hexdigest(), "mobile": hashlib.sha256(mobile.encode()).hexdigest()},
              "genericMethodSHA256": {"mac": hashlib.sha256(mac_generic.encode()).hexdigest(), "mobile": hashlib.sha256(mobile_generic.encode()).hexdigest()},
              "originalHeaderSHA256": hashlib.sha256(HEADER.encode()).hexdigest(),
              "original25CasesSHA256": hashlib.sha256(CASES.encode()).hexdigest(),
              "groups": [], "rows": [], "passed": True}
    groups = [("original25", HEADER, CASES), ("retained26", extended_header(), RETAINED_CASES),
              ("generic2", generic_header(mac_generic, mobile_generic), GENERIC_CASES)]
    for name, header, cases in groups:
        directory = output / name
        directory.mkdir()
        main_file = directory / "main.swift"
        main_file.write_text(header.replace("__MAC__", mac).replace("__MOBILE__", mobile) + cases)
        command = ["swiftc", "-swift-version", "6", "-module-cache-path", str(output / "ModuleCache"),
                   str(capture), str(main_file), "-o", str(directory / "surface-selection")]
        build = subprocess.run(command, capture_output=True, text=True, timeout=60)
        (directory / "compile.log").write_text(build.stdout + build.stderr)
        group = {"name": name, "compileCommand": command, "compileExit": build.returncode, "passed": False}
        if build.returncode == 0:
            run = subprocess.run([str(directory / "surface-selection")], capture_output=True, text=True, timeout=10)
            (directory / "run.log").write_text(run.stdout + run.stderr)
            group["runExit"] = run.returncode
            if run.returncode in (0, 1):
                group.update(json.loads(run.stdout))
                result["rows"].extend(dict(row, group=name) for row in group["rows"])
        else:
            print(build.stderr)
        result["groups"].append(group)
        result["passed"] = result["passed"] and group["passed"]
    result["sourceUnchanged"] = hashes == {path: hashlib.sha256((args.source_root / path).read_bytes()).hexdigest() for path in paths}
    (output / "results.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))
    return 0 if result.get("passed") and result["sourceUnchanged"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
