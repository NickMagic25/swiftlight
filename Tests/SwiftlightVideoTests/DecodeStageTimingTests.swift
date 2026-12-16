import XCTest
import MoonlightAppleDecoder
@testable import SwiftlightVideo

final class DecodeStageTimingTests: XCTestCase {
    private func traces() -> (CompletionTiming, DecodeTrace) {
        let trace = CompletionTiming(admissionNanoseconds: 10_000_000, preparationStartNanoseconds: 10_000_000,
            preparationEndNanoseconds: 11_000_000, callbackNanoseconds: 20_000_000)
        let backend = DecodeTrace(backendStartNanoseconds: 12_000_000, backendSubmitNanoseconds: 13_000_000,
            backendReturnNanoseconds: 14_000_000, gpuCommitNanoseconds: 15_000_000,
            gpuStartNanoseconds: 16_000_000, gpuEndNanoseconds: 18_000_000, gpuClockUncertaintyNanoseconds: 25)
        return (trace, backend)
    }

    func testSameFrameDecodeStagesReconcileAndReachBothRendererPopulations() throws {
        let (trace, backend) = traces()
        let stages = try XCTUnwrap(DecodeStageTiming(timing: trace, trace: backend, internalSamples: 1, showExisting: false))
        let decodePath = [stages.admissionToPreparationStartMilliseconds, stages.preparationMilliseconds,
            stages.preparationEndToBackendStartMilliseconds, stages.backendPreparationMilliseconds,
            stages.backendCallMilliseconds, stages.backendReturnToGPUCommitMilliseconds,
            stages.gpuCommitToStartMilliseconds, stages.gpuExecutionMilliseconds, stages.gpuEndToCallbackMilliseconds]
        XCTAssertEqual(decodePath.compactMap { $0 }.count, 9)
        XCTAssertEqual(decodePath.compactMap { $0 }.reduce(0, +), 10)
        XCTAssertEqual(stages.admissionToCallbackMilliseconds, 10)
        XCTAssertEqual(stages.backendReturnToCallbackMilliseconds, 6)
        let frame = FramePresentationMetadata(frameID: 31, generation: 9, callbackNanoseconds: 20_000_000,
            firstPacketNanoseconds: 5_000_000, scheduledArrivalNanoseconds: 8_000_000,
            admissionNanoseconds: 10_000_000, decodeStages: stages)
        let calibration = PresentationClockCalibration(sampledAtDecoderNanoseconds: 20_000_000,
            coreAnimationSeconds: 100, uncertaintyNanoseconds: 50)
        var submission = FrameRenderSubmissionMetadata(surface: nil, renderStartSeconds: 100.001, commitSeconds: 100.002)
        submission.gpuStartSeconds = 100.003; submission.gpuEndSeconds = 100.004
        submission.completedCallbackSeconds = 100.005
        let gpu = GPUFrameTiming(frame, submission: submission, succeeded: true, calibration: calibration)
        var window = PresentationTimingWindow()
        window.record(frame, presented: 100.006, calibration: calibration, submission: submission)
        let presented = try XCTUnwrap(window.samples.first)
        for value in [gpu.decodeGPUEndToRenderStartMilliseconds, presented.decodeGPUEndToRenderStartMilliseconds] {
            XCTAssertEqual(try XCTUnwrap(value), 3, accuracy: 0.000001)
        }
        XCTAssertEqual(gpu.decodeGPUToRenderCalibrationUncertaintyNanoseconds, 75)
        XCTAssertEqual(presented.decodeGPUToRenderCalibrationUncertaintyNanoseconds, 75)
        XCTAssertEqual(gpu.decodeStages?.gpuClockUncertaintyNanoseconds, 25)
        XCTAssertEqual(presented.decodeStages?.preparationMilliseconds, 1)
        XCTAssertEqual(gpu.firstPacketToArrivalMilliseconds, 3)
        XCTAssertEqual(gpu.arrivalToAdmissionMilliseconds, 2)
        let beforeRender = 3.0 + 2.0 + decodePath.compactMap { $0 }.reduce(0, +)
        let rendered = [presented.decodeCallbackToRenderStartMilliseconds, presented.renderCPUToCommitMilliseconds,
            presented.commitToGPUStartMilliseconds, presented.gpuExecutionMilliseconds, presented.gpuEndToPresentationMilliseconds]
        XCTAssertEqual(beforeRender + rendered.compactMap { $0 }.reduce(0, +),
            try XCTUnwrap(presented.firstPacketToPresentationMilliseconds), accuracy: 0.000001)
        XCTAssertNil(presented.admissionToVTSubmitMilliseconds)
        XCTAssertNil(presented.vtSubmitToDecodeCallbackMilliseconds)
        let uncalibrated = GPUFrameTiming(frame, submission: submission, succeeded: true, calibration: nil)
        XCTAssertNil(uncalibrated.decodeGPUEndToRenderStartMilliseconds)
        XCTAssertNil(uncalibrated.decodeGPUToRenderCalibrationUncertaintyNanoseconds)
        XCTAssertEqual(uncalibrated.decodeStages?.gpuExecutionMilliseconds, 2)
    }

    func testMissingValidityFlagsDoNotExposePopulatedTimestampBytes() {
        // Absent validity flags arrive from the decoder package as nil fields.
        let trace = CompletionTiming(admissionNanoseconds: 10_000_000)
        let backend = DecodeTrace()
        XCTAssertNil(DecodeStageTiming(timing: trace, trace: backend, internalSamples: 1, showExisting: false))
    }

    func testInvertedOutOfBoundsAndUncertainStagesRemainUnavailable() throws {
        var (trace, backend) = traces()
        trace.preparationEndNanoseconds = trace.preparationStartNanoseconds! - 1
        backend.backendReturnNanoseconds = backend.backendSubmitNanoseconds! - 1
        backend.gpuStartNanoseconds = backend.gpuEndNanoseconds! + 1
        var stages = try XCTUnwrap(DecodeStageTiming(timing: trace, trace: backend, internalSamples: 1, showExisting: false))
        XCTAssertNil(stages.preparationMilliseconds)
        XCTAssertNil(stages.backendCallMilliseconds)
        XCTAssertNil(stages.gpuExecutionMilliseconds)
        XCTAssertNil(stages.gpuClockUncertaintyNanoseconds)
        (trace, backend) = traces(); backend.gpuClockUncertaintyNanoseconds = 1_000_001
        stages = try XCTUnwrap(DecodeStageTiming(timing: trace, trace: backend, internalSamples: 1, showExisting: false))
        XCTAssertNil(stages.gpuStartNanoseconds)
        XCTAssertNil(stages.gpuEndToCallbackMilliseconds)
        (trace, backend) = traces(); backend.backendStartNanoseconds = trace.admissionNanoseconds - 1
        backend.backendReturnNanoseconds = trace.callbackNanoseconds! + 1
        backend.gpuStartNanoseconds = backend.gpuCommitNanoseconds! - 1
        stages = try XCTUnwrap(DecodeStageTiming(timing: trace, trace: backend, internalSamples: 1, showExisting: false))
        XCTAssertNil(stages.backendStartNanoseconds)
        XCTAssertNil(stages.backendReturnNanoseconds)
        XCTAssertNil(stages.gpuExecutionMilliseconds)
    }

    func testAggregateAndShowExistingCompletionsPreserveOnlyPreparation() throws {
        let (trace, backend) = traces()
        for (count, existing) in [(2, false), (1, true)] {
            let stages = try XCTUnwrap(DecodeStageTiming(timing: trace, trace: backend, internalSamples: count, showExisting: existing))
            XCTAssertEqual(stages.preparationMilliseconds, 1)
            XCTAssertNil(stages.backendCallMilliseconds)
            XCTAssertNil(stages.gpuExecutionMilliseconds)
        }
    }

    /// Behaviour change pinned with the retirement of CNativeVideoABI: the decoder
    /// package reads the stage tail with mav_completion_get_decode_trace, so an absent
    /// or partial (shorter, wrong-version) ABI-2 tail arrives as `trace == nil`
    /// instead of an adapter-copied partial struct. Swiftlight keeps preparation
    /// stages from the completion prefix and reports no backend or GPU stages.
    func testPartialOrAbsentStageTailKeepsPreparationOnly() throws {
        let (trace, _) = traces()
        let stages = try XCTUnwrap(DecodeStageTiming(timing: trace, trace: nil, internalSamples: 1, showExisting: false))
        XCTAssertEqual(stages.preparationMilliseconds, 1)
        XCTAssertEqual(stages.admissionToCallbackMilliseconds, 10)
        XCTAssertNil(stages.backendStartNanoseconds)
        XCTAssertNil(stages.backendCallMilliseconds)
        XCTAssertNil(stages.gpuExecutionMilliseconds)
        // The mailbox carries the same nil tail through to the decoded frame.
        let mailbox = CompletionMailbox()
        let buffer = try XCTUnwrap(Self.pixelBuffer())
        mailbox.complete(TerminalRecord(frameID: 31, generation: 9, status: .output, result: 0, backendStatus: 0,
            frame: DecodedVideoFrame(pixelBuffer: buffer, width: 16, height: 16, bitDepth: 8, color: VideoColor()),
            width: 16, height: 16, bitDepth: 8, color: VideoColor(), hardwareAccelerated: true, internalSamples: 1,
            showExisting: false, timing: trace, trace: nil, metadata: nil, pyrowave: false))
        let frame = try XCTUnwrap(mailbox.latest)
        XCTAssertEqual(frame.decodeStages?.preparationMilliseconds, 1)
        XCTAssertNil(frame.decodeStages?.backendStartNanoseconds)
        XCTAssertTrue(frame.pixelBuffer === buffer)
        XCTAssertEqual(frame.contentRect, CGRect(x: 0, y: 0, width: 16, height: 16))
        XCTAssertEqual(mailbox.statistics.output, 1)
        XCTAssertEqual(mailbox.statistics.admissionToTerminalMilliseconds, [10])
    }

    private static func pixelBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return buffer
    }
}
