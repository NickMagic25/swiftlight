import CoreGraphics
import CoreVideo
import Metal
import MoonlightAppleVideo

/// Immutable, read-only decoded picture consumed by renderers. A conformer retains
/// its TRUE owner (CVPixelBuffer, `mav_gpu_frame` or another engine's lease) for its
/// whole lifetime. A renderer must keep the frame referenced until its GPU command
/// buffer completes (for example captured in `addCompletedHandler`). Planes and
/// buffers are never written. No application timing, statistics, mailbox or
/// ownership counters belong to this contract.
@available(macOS 14, iOS 17, tvOS 17, *)
public protocol VideoFrame: AnyObject, Sendable {
    var width: Int { get }
    var height: Int { get }
    var bitDepth: Int { get }
    var color: VideoColor { get }
    /// Visible source pixels (clean aperture), top-left origin.
    var contentRect: CGRect { get }
    var storage: VideoFrameStorage { get }
}

@available(macOS 14, iOS 17, tvOS 17, *)
public enum VideoFrameStorage: @unchecked Sendable {
    /// Retained by the frame. Never write or map planes for presentation.
    case pixelBuffer(CVPixelBuffer)
    case gpuPlanes(any GPUFrameLease)
}

@available(macOS 14, iOS 17, tvOS 17, *)
public enum Chroma: Sendable, Equatable {
    case yuv420, yuv444
    /// 1 (4:2:0) or 3 (4:4:4) as used by the C ABIs; nil for anything else.
    public init?(nativeFormat: UInt32) {
        switch nativeFormat { case 1: self = .yuv420; case 3: self = .yuv444; default: return nil }
    }
    public var nativeFormat: UInt32 { self == .yuv420 ? 1 : 3 }
}

/// Three immutable GPU planes retained independently of the producing decoder.
/// Decode and render must use the planes' own device: compare `registryID`.
@available(macOS 14, iOS 17, tvOS 17, *)
public protocol GPUFrameLease: AnyObject, Sendable {
    /// Exactly three planes, read-only use.
    var planes: [any MTLTexture] { get }
    var device: any MTLDevice { get }
    var chroma: Chroma { get }
}

/// Package adapter over the engine's retained `mav_gpu_frame`.
@available(macOS 14, iOS 17, tvOS 17, *)
final class MAVGPUFrameLease: GPUFrameLease, @unchecked Sendable {
    // Immutable after init; the C lease is retained for this object's lifetime.
    private let handle: mav_gpu_frame
    private let engine: NativeEngine
    let planes: [any MTLTexture]
    let device: any MTLDevice
    let chroma: Chroma
    init?(_ handle: mav_gpu_frame, engine: NativeEngine) {
        engine.gpuRetain(handle)
        var planes: [any MTLTexture] = []
        for index in 0..<3 {
            guard let pointer = engine.gpuPlane(handle, UInt32(index)),
                  let texture = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() as? any MTLTexture else {
                engine.gpuRelease(handle); return nil
            }
            planes.append(texture)
        }
        guard let chroma = Chroma(nativeFormat: engine.gpuChroma(handle)) else { engine.gpuRelease(handle); return nil }
        self.handle = handle; self.engine = engine; self.planes = planes; device = planes[0].device; self.chroma = chroma
    }
    deinit { engine.gpuRelease(handle) }
}

/// Decoder output from this package, or an application-constructed frame over its
/// own retained pixel buffer or lease. Immutable after construction.
@available(macOS 14, iOS 17, tvOS 17, *)
public final class DecodedVideoFrame: VideoFrame, @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let bitDepth: Int
    public let color: VideoColor
    public let storage: VideoFrameStorage
    public init(pixelBuffer: CVPixelBuffer, width: Int, height: Int, bitDepth: Int, color: VideoColor) {
        self.width = width; self.height = height; self.bitDepth = bitDepth; self.color = color
        storage = .pixelBuffer(pixelBuffer)
    }
    public init(lease: any GPUFrameLease, width: Int, height: Int, bitDepth: Int, color: VideoColor) {
        self.width = width; self.height = height; self.bitDepth = bitDepth; self.color = color
        storage = .gpuPlanes(lease)
    }
    public var contentRect: CGRect {
        guard case .pixelBuffer(let pixelBuffer) = storage else { return CGRect(x: 0, y: 0, width: width, height: height) }
        let raw = CVImageBufferGetCleanRect(pixelBuffer)
        let bufferWidth = CVPixelBufferGetWidth(pixelBuffer), bufferHeight = CVPixelBufferGetHeight(pixelBuffer)
        let physical = CGRect(x: 0, y: 0, width: bufferWidth, height: bufferHeight)
        let fallback = CGRect(x: 0, y: 0, width: min(width, bufferWidth), height: min(height, bufferHeight))
        let converted = CGRect(x: raw.minX, y: CGFloat(bufferHeight) - raw.maxY, width: raw.width, height: raw.height)
        // Clean aperture is in buffer coordinates. Clipping it to visible stream
        // dimensions would crop a padded buffer twice when its aperture is offset.
        let clipped = converted.intersection(physical)
        return clipped.isEmpty || clipped.isNull || clipped == physical ? fallback : clipped
    }
    public var pixelBuffer: CVPixelBuffer? {
        if case .pixelBuffer(let buffer) = storage { buffer } else { nil }
    }
    public var gpuLease: (any GPUFrameLease)? {
        if case .gpuPlanes(let lease) = storage { lease } else { nil }
    }
}
