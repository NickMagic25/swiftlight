import XCTest
import CStreamBridge
import SwiftlightCore
@testable import SwiftlightTransport

final class TransportBackendOwnershipTests: XCTestCase {
    private final class Probe {
        let backend: TransportBackend
        let accept: Bool
        var frames: [CompressedVideoFrame] = []
        init(backend: TransportBackend, accept: Bool = true) {
            self.backend = backend; self.accept = accept
        }
    }

    private func consume(_ scenario: UInt32, backend: TransportBackend, accept: Bool = true) -> (Int32, UInt32, Probe) {
        let probe = Probe(backend: backend, accept: accept)
        var completions: UInt32 = 0
        let result = sf_stream_validate_frame_callback(scenario, backend == .swiftNative, { context, raw in
            guard let context, let raw else { return -1 }
            let probe = Unmanaged<Probe>.fromOpaque(context).takeUnretainedValue()
            guard let frame = StreamTransport.acquireVideoFrame(raw.pointee, backend: probe.backend) else { return -1 }
            probe.frames.append(frame)
            return probe.accept ? 0 : -1
        }, Unmanaged.passUnretained(probe).toOpaque(), &completions)
        return (result, completions, probe)
    }

    func testBothBackendsAcquireOwnedBytesAndSameMetadataBeforeCompletion() throws {
        for backend in TransportBackend.allCases {
            let (result, completions, probe) = consume(0, backend: backend)
            XCTAssertEqual(result, 0); XCTAssertEqual(completions, 1)
            let frame = try XCTUnwrap(probe.frames.first)
            XCTAssertEqual(frame.data, Data("abcdef".utf8), "Source and C staging storage were overwritten after callback")
            XCTAssertEqual(frame.frameID, 42)
            XCTAssertEqual(frame.receiveTimeUs, 100); XCTAssertEqual(frame.enqueueTimeUs, 200)
            XCTAssertEqual(frame.presentationTimeUs, 300); XCTAssertEqual(frame.rtpTimestamp, 400)
            XCTAssertEqual(frame.enqueueUptimeNanoseconds - frame.receiveUptimeNanoseconds, 100_000)
            XCTAssertEqual(frame.fecReadyUptimeNanoseconds - frame.lastRequiredPacketUptimeNanoseconds, 25_000)
            XCTAssertEqual(frame.queueOfferUptimeNanoseconds - frame.enqueueUptimeNanoseconds, 25_000)
            XCTAssertGreaterThan(frame.handoffUptimeNanoseconds, 0)
            XCTAssertEqual(frame.hostProcessingLatencyMilliseconds, 12.3)
            XCTAssertEqual(frame.payloadBytes, 6); XCTAssertFalse(frame.transportPartial)
            XCTAssertTrue(frame.isIDR); XCTAssertTrue(frame.hdrActive)
            XCTAssertEqual(frame.hdrMetadata?.maxDisplayLuminance, 1000)
            XCTAssertEqual(frame.hdrMetadata?.maxContentLightLevel, 1200)
            XCTAssertTrue(frame.pyrowaveFragments.isEmpty); XCTAssertEqual(frame.pyrowaveCriticalPackets, 0)
        }
    }

    func testDecoderRejectionAndMalformedOrCancelledFramesCompleteExactlyOnce() {
        for backend in TransportBackend.allCases {
            let (rejected, completions, probe) = consume(1, backend: backend, accept: false)
            XCTAssertEqual(rejected, -1); XCTAssertEqual(completions, 1); XCTAssertEqual(probe.frames.count, 1)
            for scenario: UInt32 in 2...9 {
                let (result, completed, malformed) = consume(scenario, backend: backend)
                XCTAssertEqual(result, -1, "\(backend) scenario \(scenario)")
                XCTAssertEqual(completed, 1, "\(backend) scenario \(scenario)")
                XCTAssertTrue(malformed.frames.isEmpty, "\(backend) scenario \(scenario)")
            }
        }
    }

    func testBothBackendsRetainPyrowaveLossBoundariesCriticalPrefixAndPartialClocks() throws {
        for backend in TransportBackend.allCases {
            let (result, completions, probe) = consume(10, backend: backend)
            XCTAssertEqual(result, 0); XCTAssertEqual(completions, 1)
            let frame = try XCTUnwrap(probe.frames.first)
            XCTAssertEqual(frame.data, Data([97, 98, 99, 0, 0, 0]))
            XCTAssertEqual(frame.pyrowaveFragments, [
                PyrowaveFragment(offset: 0, length: 3, kind: .recordStart),
                PyrowaveFragment(offset: 3, length: 3, kind: .lost)
            ])
            XCTAssertEqual(frame.pyrowaveCriticalPackets, 1)
            XCTAssertTrue(frame.transportPartial); XCTAssertEqual(frame.lastRequiredPacketUptimeNanoseconds, 0)
            XCTAssertTrue(frame.hdrActive); XCTAssertEqual(frame.hdrMetadata?.maxDisplayLuminance, 1000)
            let (invalid, rejectedCompletions, rejected) = consume(11, backend: backend)
            XCTAssertEqual(invalid, -1); XCTAssertEqual(rejectedCompletions, 1)
            XCTAssertTrue(rejected.frames.isEmpty)
        }
    }

    func testBothBackendsCanBeConstructedAndRetainImmutableSelection() throws {
        for backend in TransportBackend.allCases {
            for format: UInt32 in [0x100, 0x1000, 0x80000] {
                let configuration = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
                    serverCodecSupport: 0xFFFFFFFF, width: 1920, height: 1080, fps: 120, bitrateKbps: 20_000,
                    supportedVideoFormats: format, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1,
                    backend: backend)
                let transport = try StreamTransport(configuration: configuration,
                    callbacks: TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in }))
                XCTAssertEqual(transport.backend, backend)
            }
        }
    }

    func testBackendMismatchRejectsWithoutFallback() {
        var contiguous = SFVideoFrame()
        let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        storage.initialize(to: 1)
        defer { storage.deallocate() }
        contiguous.bytes = UnsafePointer(storage); contiguous.length = 1
        XCTAssertNil(StreamTransport.acquireVideoFrame(contiguous, backend: .swiftNative))
        contiguous.fragment_head = UnsafeRawPointer(storage)
        XCTAssertNil(StreamTransport.acquireVideoFrame(contiguous, backend: .commonC))
    }
}
