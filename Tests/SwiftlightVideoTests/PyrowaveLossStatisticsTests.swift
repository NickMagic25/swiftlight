import XCTest
import CoreVideo
import MoonlightAppleVideo
import CPyrowaveBridge
import CNativeVideoABI
@testable import SwiftlightVideo

final class PyrowaveLossStatisticsTests: XCTestCase {
    func testRejectedReasonsPreserveAdmissionRecoveryAndInlineCompletionAccounting() throws {
        var statistics = DecoderStatistics()
        XCTAssertNil(statistics.pyrowaveLoss)
        for result in [SP_NOT_READY, SP_CRITICAL_LOSS, SP_MALFORMED] {
            XCTAssertEqual(statistics.recordPyrowaveSubmission(result), .rejected(MAV_MALFORMED_INPUT.rawValue))
            XCTAssertEqual(statistics.accepted, 0)
            XCTAssertEqual(statistics.completed, 0)
            XCTAssertEqual(statistics.outstandingHighWater, 0)
        }
        XCTAssertEqual(statistics.recordPyrowaveSubmission(SP_INVALID), .rejected(MAV_INVALID_ARGUMENT.rawValue))
        XCTAssertEqual(statistics.recordPyrowaveSubmission(SP_WOULD_BLOCK), .wouldBlock)
        var loss = try XCTUnwrap(statistics.pyrowaveLoss)
        XCTAssertEqual([loss.readinessRejected, loss.criticalRejected, loss.malformedRejected, loss.invalidRejected], [1,1,1,1])
        XCTAssertEqual(loss.partialOutputs, 0)
        XCTAssertEqual(statistics.rejected, 4)
        XCTAssertEqual(statistics.wouldBlock, 1)
        // A real callback may run inline before submit returns. This is the same
        // post-return accounting function production uses, with no inferred terminal.
        statistics.completed = 1
        XCTAssertEqual(statistics.recordPyrowaveSubmission(SP_OK), .accepted)
        XCTAssertEqual(statistics.accepted, statistics.completed)
        XCTAssertEqual(statistics.outstandingHighWater, 0)
        loss = try XCTUnwrap(statistics.pyrowaveLoss)
        XCTAssertEqual(loss.readinessRejected, 1)
    }

    func testPartialClassificationUsesLostSidebandNotTransportTiming() {
        let timing = TransportFrameTiming(lastRequiredPacketNanoseconds: 0, fecReadyNanoseconds: 0,
            queueOfferNanoseconds: 0, handoffNanoseconds: 0, payloadBytes: 0, partialFrame: true)
        let intact = CompressedFrame(bytes: Data([0]), id: 1, transportTiming: timing)
        XCTAssertEqual(SubmissionMetadata(intact, pyrowave: true).pyrowavePartial, false)
        var lost = intact
        lost.transportTiming = nil
        lost.pyrowaveFragments = [.init(offset: 0, size: 8, kind: 1)]
        XCTAssertEqual(SubmissionMetadata(lost, pyrowave: true).pyrowavePartial, true)
        XCTAssertNil(SubmissionMetadata(lost).pyrowavePartial)
        lost.pyrowaveFragments = [.init(offset: 0, size: 0, kind: 1)]
        XCTAssertEqual(SubmissionMetadata(lost, pyrowave: true).pyrowavePartial, false)
        // These are metadata predicates only. Native prepare validates/rejects
        // the table before an output can use the classification.
    }

    func testMailboxConsumesEachContextAndRetainsSameFramePartialResources() throws {
        let mailbox = CompletionMailbox()
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        let resources = DecodeResourceUsage(compressedCopyBytesUpperBound: 304, compressedCopyCountUpperBound: 2)
        var backend = sva_decode_trace()
        backend.struct_size = UInt32(MemoryLayout<sva_decode_trace>.size); backend.version = UInt32(SVA_TRACE_VERSION)
        backend.valid = UInt32(SVA_BACKEND_START | SVA_BACKEND_SUBMIT | SVA_BACKEND_RETURN | SVA_GPU_COMMIT)
        backend.backend_start_ns = 12; backend.backend_submit_ns = 13; backend.backend_return_ns = 14; backend.gpu_commit_ns = 15
        func terminal(id: UInt64, generation: UInt64, status: mav_completion_status, suppressed: Bool = false) {
            var metadata: SubmissionMetadata? = SubmissionMetadata(CompressedFrame(bytes: Data([0]), id: id,
                pyrowaveFragments: [.init(offset: 0, size: 8, kind: 1)]), pyrowave: true)
            weak var weakMetadata = metadata
            var value = mav_completion()
            value.struct_size = UInt32(MemoryLayout<mav_completion>.size); value.version = UInt32(MAV_ABI_VERSION)
            value.frame_id = id; value.generation = generation; value.status = status; value.result = MAV_OK
            value.width = 16; value.height = 16; value.bit_depth = 8; value.internal_samples = 1
            if status == MAV_COMPLETION_OUTPUT { value.pixel_buffer = Unmanaged.passUnretained(pixel) }
            value.trace.valid = UInt32(MAV_TRACE_PREPARATION | MAV_TRACE_CALLBACK)
            value.trace.admission_ns = 10; value.trace.preparation_start_ns = 10; value.trace.preparation_end_ns = 11; value.trace.callback_ns = 20
            value.caller_context = Unmanaged.passRetained(metadata!).toOpaque(); metadata = nil
            mailbox.suppressOutput = suppressed
            mailbox.complete(value, backendTrace: backend,
                decodeResources: status == MAV_COMPLETION_OUTPUT ? resources : nil)
            XCTAssertNil(weakMetadata, "terminal consumes exactly the retain transferred with its context")
        }
        _ = mailbox.statistics.recordPyrowaveSubmission(SP_OK)
        terminal(id: 7, generation: 1, status: MAV_COMPLETION_OUTPUT)
        let frame = try XCTUnwrap(mailbox.latest)
        XCTAssertEqual(frame.id, 7); XCTAssertEqual(frame.generation, 1)
        XCTAssertEqual(frame.pyrowavePartial, true)
        XCTAssertEqual(frame.decodeResources, resources)
        XCTAssertEqual(frame.decodeStages?.decodeResources, resources)
        XCTAssertEqual(mailbox.statistics.pyrowaveLoss?.partialOutputs, 1)
        mailbox.latest = nil
        _ = mailbox.statistics.recordPyrowaveSubmission(SP_OK)
        terminal(id: 8, generation: 1, status: MAV_COMPLETION_CANCELLED, suppressed: true)
        XCTAssertNil(mailbox.latest)
        XCTAssertEqual(mailbox.statistics.pyrowaveLoss?.partialOutputs, 1)
        XCTAssertEqual(mailbox.statistics.cancelled, 1)
        _ = mailbox.statistics.recordPyrowaveSubmission(SP_OK)
        terminal(id: 9, generation: 2, status: MAV_COMPLETION_OUTPUT, suppressed: true)
        XCTAssertNil(mailbox.latest, "suppressed output cannot revive a reset/closed mailbox")
        XCTAssertEqual(mailbox.statistics.pyrowaveLoss?.partialOutputs, 2, "native output count is cumulative, not shown-output count")
        XCTAssertEqual(mailbox.statistics.staleOutput, 1)
        XCTAssertEqual(mailbox.statistics.accepted, mailbox.statistics.completed)
        XCTAssertEqual(mailbox.statistics.terminalIDs, [7,8,9])
        XCTAssertEqual(frame.decodeResources, resources, "retained immutable frame survives later terminals")
    }

    func testOptionalFieldsPreserveOlderStatisticsExports() throws {
        var decoder = DecoderStatistics()
        _ = decoder.recordPyrowaveSubmission(SP_NOT_READY)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoder)) as? [String: Any])
        object.removeValue(forKey: "pyrowaveLoss")
        let old = try JSONDecoder().decode(DecoderStatistics.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.pyrowaveLoss)
        XCTAssertEqual(old.rejected, 1)
        let renderer = RenderStatistics()
        let rendered = try JSONDecoder().decode(RenderStatistics.self, from: JSONEncoder().encode(renderer))
        XCTAssertNil(rendered.pyrowavePartialPresentations)
    }

    func testResourceMetadataRequiresApplicableNativeBackendTrace() throws {
        let resources = DecodeResourceUsage(compressedCopyBytesUpperBound: 0, compressedCopyCountUpperBound: 0)
        var trace = mav_trace()
        trace.valid = UInt32(MAV_TRACE_PREPARATION | MAV_TRACE_CALLBACK)
        trace.admission_ns = 10; trace.preparation_start_ns = 10; trace.preparation_end_ns = 11; trace.callback_ns = 20
        var backend = sva_decode_trace()
        backend.struct_size = UInt32(MemoryLayout<sva_decode_trace>.size); backend.version = UInt32(SVA_TRACE_VERSION)
        backend.valid = UInt32(SVA_BACKEND_START); backend.backend_start_ns = 12
        let actual = try XCTUnwrap(DecodeStageTiming(trace: trace, backend: backend, internalSamples: 1,
            showExisting: false, decodeResources: resources))
        XCTAssertEqual(actual.decodeResources, resources, "reported zero differs from an unavailable resource value")
        XCTAssertNil(DecodeStageTiming(trace: trace, backend: nil, internalSamples: 1,
            showExisting: false, decodeResources: resources)?.decodeResources)
        XCTAssertNil(DecodeStageTiming(trace: trace, backend: backend, internalSamples: 2,
            showExisting: false, decodeResources: resources)?.decodeResources)
        XCTAssertNil(DecodeStageTiming(trace: trace, backend: backend, internalSamples: 1,
            showExisting: true, decodeResources: resources)?.decodeResources)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(actual)) as? [String:Any])
        object.removeValue(forKey: "decodeResources")
        XCTAssertNil(try JSONDecoder().decode(DecodeStageTiming.self,
            from: JSONSerialization.data(withJSONObject: object)).decodeResources)
    }
}

final class PyrowavePresentationStatisticsTests: XCTestCase {
    private let resources = DecodeResourceUsage(compressedCopyBytesUpperBound: 304, compressedCopyCountUpperBound: 2)
    private func metadata(partial: Bool? = true, generation: UInt64 = 7) -> FramePresentationMetadata {
        FramePresentationMetadata(frameID: 42, generation: generation, callbackNanoseconds: 100,
            firstPacketNanoseconds: 0, pyrowavePartial: partial, decodeResources: resources)
    }
    private func submission() -> FrameRenderSubmissionMetadata {
        FrameRenderSubmissionMetadata(surface: nil, renderStartSeconds: 1, commitSeconds: 1.1)
    }

    func testBothCallbackOrdersCountOnlyResolvedSuccessfulPartialPresentations() throws {
        for presentedFirst in [false,true] {
            var joiner = PresentationTimingJoiner()
            XCTAssertNil(joiner.pyrowavePartialPresentations)
            let id = joiner.begin(metadata(), submission: submission())
            XCTAssertEqual(joiner.pyrowavePartialPresentations, 0)
            let resolved: PresentationTimingJoiner.Resolved?
            if presentedFirst {
                XCTAssertNil(joiner.presented(id, at: 1.3, callbackSeconds: 1.4, calibration: nil))
                XCTAssertEqual(joiner.pyrowavePartialPresentations, 0)
                resolved = joiner.completed(id, gpuStart: 1.1, gpuEnd: 1.2, at: 1.5)
            } else {
                XCTAssertNil(joiner.completed(id, gpuStart: 1.1, gpuEnd: 1.2, at: 1.5))
                XCTAssertEqual(joiner.pyrowavePartialPresentations, 0)
                resolved = joiner.presented(id, at: 1.3, callbackSeconds: 1.4, calibration: nil)
            }
            let result = try XCTUnwrap(resolved)
            XCTAssertEqual(joiner.pyrowavePartialPresentations, 1)
            XCTAssertNil(joiner.presented(id, at: 1.3, callbackSeconds: 1.4, calibration: nil))
            XCTAssertNil(joiner.completed(id, gpuStart: 1.1, gpuEnd: 1.2, at: 1.5))
            XCTAssertEqual(joiner.pyrowavePartialPresentations, 1)
            var window = PresentationTimingWindow()
            window.record(result.frame, presented: result.presented, calibration: result.calibration, submission: result.submission)
            let sample = try XCTUnwrap(window.samples.first)
            XCTAssertEqual(sample.frameID, 42); XCTAssertEqual(sample.generation, 7)
            XCTAssertEqual(sample.pyrowavePartial, true); XCTAssertEqual(sample.decodeResources, resources)
            XCTAssertEqual(GPUFrameTiming(result.frame, submission: result.submission, succeeded: true, calibration: nil).decodeResources, resources)
            // A redraw is another presentation event, while the distinct-frame
            // timing window continues to deduplicate the same frame identity.
            let redraw = joiner.begin(metadata(), submission: submission())
            _ = joiner.completed(redraw, gpuStart: 1.1, gpuEnd: 1.2, at: 1.5)
            _ = joiner.presented(redraw, at: 1.6, callbackSeconds: 1.7, calibration: nil)
            XCTAssertEqual(joiner.pyrowavePartialPresentations, 2)
        }
    }

    func testOffscreenZeroFailedFullAndEvictedCallbacksNeverCountAsShownPartial() {
        var offscreen = PresentationTimingJoiner()
        let offscreenID = offscreen.reserveSubmissionID()
        XCTAssertNil(offscreen.completed(offscreenID, gpuStart: 1, gpuEnd: 2, at: 3))
        XCTAssertNil(offscreen.pyrowavePartialPresentations)
        var joiner = PresentationTimingJoiner()
        for presented in [0.0,-1.0,Double.nan,Double.infinity] {
            let id = joiner.begin(metadata(), submission: submission())
            _ = joiner.completed(id, gpuStart: 1.1, gpuEnd: 1.2, at: 1.3)
            XCTAssertNil(joiner.presented(id, at: presented, callbackSeconds: 1.4, calibration: nil))
        }
        let failed = joiner.begin(metadata(), submission: submission())
        _ = joiner.presented(failed, at: 1.4, callbackSeconds: 1.5, calibration: nil)
        _ = joiner.completed(failed, gpuStart: 1.1, gpuEnd: 1.2, at: 1.3, succeeded: false)
        for partial in [false,nil] as [Bool?] {
            let id = joiner.begin(metadata(partial: partial), submission: submission())
            _ = joiner.completed(id, gpuStart: 1.1, gpuEnd: 1.2, at: 1.3)
            _ = joiner.presented(id, at: 1.4, callbackSeconds: 1.5, calibration: nil)
        }
        XCTAssertEqual(joiner.pyrowavePartialPresentations, 0)
        let evicted = joiner.begin(metadata(generation: 1), submission: submission())
        var latest = evicted
        for generation in UInt64(2)...1025 { latest = joiner.begin(metadata(generation: generation), submission: submission()) }
        XCTAssertEqual(joiner.count, 1024)
        XCTAssertNil(joiner.completed(evicted, gpuStart: 1, gpuEnd: 2, at: 3))
        XCTAssertNil(joiner.presented(evicted, at: 4, callbackSeconds: 5, calibration: nil))
        XCTAssertEqual(joiner.pyrowavePartialPresentations, 0)
        _ = joiner.completed(latest, gpuStart: 1, gpuEnd: 2, at: 3)
        let current = joiner.presented(latest, at: 4, callbackSeconds: 5, calibration: nil)
        XCTAssertEqual(current?.frame.generation, 1025)
        XCTAssertEqual(joiner.pyrowavePartialPresentations, 1)
    }
}
