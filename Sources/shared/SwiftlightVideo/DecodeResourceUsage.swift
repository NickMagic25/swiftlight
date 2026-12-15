/// Resource accounting supplied by one native decode completion and carried with
/// that frame's identity. An absent value means the backend does not report it;
/// a reported zero remains distinct from an unavailable measurement.
///
/// The direct PyroWave backend accounts for compressed record concatenation and
/// upload, plus the exceptional alignment copy when needed. These are upper
/// bounds: the native decoder can discard duplicate records. They do not measure
/// memory bandwidth, resident allocation, decoded texture storage, socket memory,
/// or copies made elsewhere in the transport and rendering pipeline.
public struct DecodeResourceUsage: Codable, Sendable, Equatable {
    public let compressedCopyBytesUpperBound: UInt64
    public let compressedCopyCountUpperBound: UInt32

    public init(compressedCopyBytesUpperBound: UInt64, compressedCopyCountUpperBound: UInt32) {
        self.compressedCopyBytesUpperBound = compressedCopyBytesUpperBound
        self.compressedCopyCountUpperBound = compressedCopyCountUpperBound
    }
}
