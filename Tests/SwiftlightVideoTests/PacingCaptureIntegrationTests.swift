import XCTest
import Foundation
import SwiftlightCore
import Metal
@testable import SwiftlightVideo

final class PacingCaptureIntegrationTests: XCTestCase {
    func testActualOutputRetainsCaptureTokenAndRawZeroBeforeLegacyJoinDropsIt() throws {
        let capture = try hardwareCapture(explicitZero: true)
        let frame = try XCTUnwrap(capture.frames.first), attempt = try XCTUnwrap(capture.presentations.first)
        XCTAssertTrue(frame.admitted); XCTAssertTrue(frame.decoded)
        XCTAssertNotNil(frame.generation)
        XCTAssertEqual(frame.rtpTimestamp, 90_000)
        XCTAssertEqual(frame.terminal, .explicitZeroPresentation)
        XCTAssertEqual(frame.zeroPresentationReports, 1)
        XCTAssertTrue(attempt.explicitZero)
        XCTAssertNotNil(attempt.gpuCompleteLocalSeconds)
        XCTAssertNil(attempt.presentedSeconds)
        XCTAssertNil(frame.firstPositiveAttempt)
    }

    func testOffscreenGPUCompletionDoesNotInventAZeroOrPositivePresentation() throws {
        let capture = try hardwareCapture(explicitZero: false)
        let frame = try XCTUnwrap(capture.frames.first), attempt = try XCTUnwrap(capture.presentations.first)
        XCTAssertTrue(frame.decoded)
        XCTAssertNotNil(attempt.gpuCompleteLocalSeconds)
        XCTAssertNil(attempt.presentedSeconds)
        XCTAssertFalse(attempt.explicitZero)
        XCTAssertEqual(frame.zeroPresentationReports, 0)
        XCTAssertEqual(frame.terminal, .unknown)
    }

    private func hardwareCapture(explicitZero: Bool) throws -> PacingCaptureSnapshot {
        guard ProcessInfo.processInfo.environment["SWIFTLIGHT_RUN_HARDWARE_TESTS"] == "1" else {
            throw XCTSkip("Opt in to offscreen production decode/Metal correctness; no visible presentation")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = root.appendingPathComponent("fixtures/hevc-sdr8")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.appendingPathComponent("manifest.json"))) as? [String: Any])
        let unit = try XCTUnwrap((object["access_units"] as? [[String: Any]])?.first)
        let offset = try XCTUnwrap(unit["offset"] as? Int), length = try XCTUnwrap(unit["length"] as? Int)
        let bytes = try Data(contentsOf: fixture.appendingPathComponent("payload.bin"))
        let recorder = PacingCaptureRecorder(plan: .init(warmupSeconds: 0))
        let decoder = try VideoDecoder(codec: .hevc, pacingRecorder: recorder)
        defer { try? decoder.close() }
        // Shader compilation is setup, outside the two-second source join being tested.
        let renderer = try MetalVideoRenderer(pacingRecorder: recorder)
        let now = VideoDecoder.monotonicNanoseconds
        XCTAssertEqual(decoder.submit(.init(bytes: bytes.subdata(in: offset..<(offset + length)), id: 77,
            randomAccess: true, arrivalNanoseconds: now, firstPacketNanoseconds: now, rtpTimestamp: 90_000)), .accepted)
        try decoder.drain()
        let frame = try XCTUnwrap(decoder.takeLatestFrame())
        XCTAssertNotNil(frame.pacingToken)
        try decoder.close()
        // Retained output and its scalar token remain usable after decoder destruction.
        let target = try renderer.makeReadbackTarget(width: frame.width, height: frame.height)
        let drawable: (any MTLDrawable)? = explicitZero ? PacingZeroDrawable() : nil
        XCTAssertTrue(try renderer.encode(frame, target: target, drawable: drawable, present: nil, scaleMode: .fit, completion: nil))
        try renderer.waitUntilIdleForValidation()
        return recorder.capture(at: Double(VideoDecoder.monotonicNanoseconds) / 1_000_000_000, finish: true)
    }

    func testRejectedSourceUsesWorkerEpochWithoutInventingNativeGeneration() throws {
        let recorder = PacingCaptureRecorder(plan: .init(warmupSeconds: 0))
        let decoder = try VideoDecoder(codec: .hevc, pacingRecorder: recorder)
        defer { try? decoder.close() }
        let frame = CompressedFrame(bytes: Data(), id: 17, rtpTimestamp: 90_000)
        XCTAssertEqual(decoder.submit(frame), .rejected(2))
        XCTAssertEqual(decoder.submit(frame), .rejected(2))
        try decoder.reset()
        XCTAssertEqual(decoder.submit(frame), .rejected(2))
        let capture = recorder.capture(at: Double(VideoDecoder.monotonicNanoseconds) / 1_000_000_000)
        XCTAssertEqual(capture.frames.count, 2, "Retries deduplicate within an epoch; reset starts a distinct source identity")
        let first = try XCTUnwrap(capture.frames.first), last = try XCTUnwrap(capture.frames.last)
        XCTAssertNotEqual(first.sessionEpoch, last.sessionEpoch)
        for record in capture.frames {
            XCTAssertEqual(record.hostFrameID, 17)
            XCTAssertEqual(record.rtpTimestamp, 90_000)
            XCTAssertNil(record.generation, "A synchronous rejection has no native generation evidence")
            XCTAssertFalse(record.admitted)
            XCTAssertEqual(record.terminal, .decodeRejected)
        }
    }

    func testLocalClockConversionRetainsUnavailableAndUncertaintyBoundaries() throws {
        let calibration = PresentationClockCalibration(sampledAtDecoderNanoseconds: 2_000_000_000,
            coreAnimationSeconds: 100, uncertaintyNanoseconds: 1_000_000)
        XCTAssertEqual(try XCTUnwrap(calibration.localSeconds(forCoreAnimationSeconds: 100.25)), 2.25, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(calibration.localSeconds(forCoreAnimationSeconds: 99.75)), 1.75, accuracy: 0.000001)
        XCTAssertNil(calibration.localSeconds(forCoreAnimationSeconds: 0))
        XCTAssertNil(calibration.localSeconds(forCoreAnimationSeconds: .nan))
        XCTAssertNil(calibration.localSeconds(forCoreAnimationSeconds: 97))
        let uncertain = PresentationClockCalibration(sampledAtDecoderNanoseconds: 2_000_000_000,
            coreAnimationSeconds: 100, uncertaintyNanoseconds: 1_000_001)
        XCTAssertNil(uncertain.localSeconds(forCoreAnimationSeconds: 100.25))
    }
}

/// An explicit zero API callback during registration, not a real on-screen drawable.
private final class PacingZeroDrawable: NSObject, MTLDrawable, @unchecked Sendable {
    let presentedTime: CFTimeInterval = 0
    let drawableID = 17
    func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) { block(self) }
    func present() {}
    func present(at presentationTime: CFTimeInterval) {}
    func present(afterMinimumDuration duration: CFTimeInterval) {}
}
