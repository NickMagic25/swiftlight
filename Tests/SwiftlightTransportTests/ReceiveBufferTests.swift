import XCTest
import CStreamBridge
@testable import SwiftlightTransport

final class ReceiveBufferTests: XCTestCase {
    func testUnavailableValuesProduceNoReport() {
        XCTAssertNil(VideoReceiveBuffer(requestedBytes: 0, grantedBytes: 1))
        XCTAssertNil(VideoReceiveBuffer(requestedBytes: 1, grantedBytes: 0))
        XCTAssertNil(VideoReceiveBuffer(requestedBytes: -1, grantedBytes: 4))
    }

    func testReducedGrantAndHeadroomAtDocumentedPyroWaveBudgets() throws {
        // PyroWave request: 8192 × (1392 + 16) bytes. On a Mac with the default
        // kern.ipc.maxsockbuf of 8 MiB, getsockopt reports an 8,388,608-byte grant.
        let requested = 8192 * (1392 + 16)
        let reduced = try XCTUnwrap(VideoReceiveBuffer(requestedBytes: requested, grantedBytes: 8_388_608))
        XCTAssertTrue(reduced.isReduced)
        XCTAssertFalse(try XCTUnwrap(VideoReceiveBuffer(requestedBytes: requested, grantedBytes: requested)).isReduced)

        // Nominal payload-equivalent arithmetic only: 8.39 MB divided by 1,500 Mbps is about 45 ms.
        XCTAssertEqual(try XCTUnwrap(reduced.milliseconds(atBitrateKbps: 1_500_000)), 44.74, accuracy: 0.01)
        XCTAssertFalse(reduced.holdsFewerFrames(bitrateKbps: 1_500_000, framesPerSecond: 165))
        // The previous 2048-packet request (2,883,584 bytes) is nominally about 15 ms at that rate,
        // and under two average frame payloads at a manual 10 Gbps / 60 FPS budget.
        let previous = try XCTUnwrap(VideoReceiveBuffer(requestedBytes: 2_883_584, grantedBytes: 2_883_584))
        XCTAssertEqual(try XCTUnwrap(previous.milliseconds(atBitrateKbps: 1_500_000)), 15.38, accuracy: 0.01)
        XCTAssertTrue(previous.holdsFewerFrames(bitrateKbps: 10_000_000, framesPerSecond: 60))
        XCTAssertFalse(previous.holdsFewerFrames(bitrateKbps: 0, framesPerSecond: 60))
        XCTAssertNil(previous.milliseconds(atBitrateKbps: 0))
    }

    func testDiagnosticsLayoutCarriesReceiveBufferFields() {
        var native = SFTransportDiagnostics()
        native.receive_buffer_requested_bytes = 11_534_336
        native.receive_buffer_granted_bytes = 8_388_608
        let value = VideoReceiveBuffer(requestedBytes: Int(native.receive_buffer_requested_bytes),
                                       grantedBytes: Int(native.receive_buffer_granted_bytes))
        XCTAssertEqual(value?.requestedBytes, 11_534_336)
        XCTAssertEqual(value?.grantedBytes, 8_388_608)
    }
}
