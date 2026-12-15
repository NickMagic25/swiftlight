import Foundation
import CoreVideo
import Metal
import Testing
import MAVFakeEngine
@testable import MoonlightAppleDecoder

/// Frame-contract rows 1-3. Default runs use CoreVideo only; the GPU-lease
/// variants create a Metal device and run only with SWIFTLIGHT_RUN_HARDWARE_TESTS=1.
extension DecoderFacadeTests {
/// Nested in the serialized fake-engine suite: the fake backend is process-global.
@Suite
struct VideoFrameContractTests {
    init() { mav_fake_reset_state() }

    private func decodedFrame() throws -> (VideoDecoder, DecodedVideoFrame) {
        let recorder = Recorder()
        let decoder = try makeDecoder(recorder)
        _ = try decoder.submit(AccessUnit(AV1.key(), frameID: 1))
        return (decoder, try #require(recorder.completions.first?.frame))
    }

    @Test("F1: each adapter exposes the same read-only metadata")
    func sameMetadata() throws {
        let (decoder, decoded) = try decodedFrame()
        defer { try? decoder.close() }
        let buffer = try #require(decoded.pixelBuffer)
        let app = DecodedVideoFrame(pixelBuffer: buffer, width: decoded.width, height: decoded.height,
                                    bitDepth: decoded.bitDepth, color: decoded.color)
        for frame in [decoded, app] as [any VideoFrame] {
            #expect(frame.width == 64 && frame.height == 64 && frame.bitDepth == 8)
            #expect(frame.color == decoded.color)
            #expect(frame.contentRect == CGRect(x: 0, y: 0, width: 64, height: 64))
            guard case .pixelBuffer(let storage) = frame.storage else { Issue.record("expected pixel buffer storage"); continue }
            #expect(storage === buffer)
        }
    }

    @Test("F2: the frame (and its owner) is held through a fake command completion")
    func heldThroughCompletion() throws {
        var pendingCompletions: [() -> Void] = []
        weak var weakFrame: DecodedVideoFrame?
        do {
            let (decoder, frame) = try decodedFrame()
            weakFrame = frame
            try decoder.close()
            // A renderer captures the frame in its command buffer's completed handler.
            pendingCompletions.append { withExtendedLifetime(frame) {} }
        }
        #expect(weakFrame != nil)
        pendingCompletions.removeAll()   // the "GPU" completed and released the handler
        #expect(weakFrame == nil)
    }

    @Test("F3: a lease outlives its decoder", .enabled(if: ProcessInfo.processInfo.environment["SWIFTLIGHT_RUN_HARDWARE_TESTS"] == "1"))
    func gpuLeaseOutlivesProducer() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 8, height: 8, mipmapped: false)
        let planes = (0..<3).compactMap { _ in device.makeTexture(descriptor: descriptor) }
        final class TestLease: GPUFrameLease, @unchecked Sendable {
            let planes: [any MTLTexture]; let device: any MTLDevice; let chroma = Chroma.yuv444
            init(_ planes: [any MTLTexture]) { self.planes = planes; device = planes[0].device }
        }
        let frame = DecodedVideoFrame(lease: TestLease(planes), width: 8, height: 8, bitDepth: 8, color: VideoColor())
        guard case .gpuPlanes(let lease) = frame.storage else { Issue.record("expected GPU storage"); return }
        #expect(lease.planes.count == 3 && lease.device.registryID == device.registryID && lease.chroma == .yuv444)
        #expect(frame.contentRect == CGRect(x: 0, y: 0, width: 8, height: 8))
    }

    @Test("F3: a pixel-buffer output outlives its decoder")
    func pixelOutputOutlivesProducer() throws {
        let (decoder, frame) = try decodedFrame()
        try decoder.close()
        #expect(mav_fake_engine_retained() == 0)
        #expect(CVPixelBufferGetWidth(try #require(frame.pixelBuffer)) == 64)
    }
}
}
