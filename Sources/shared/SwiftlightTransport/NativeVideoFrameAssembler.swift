import Foundation
import CStreamBridge

/// Copies a borrowed common-c fragment chain directly into its final Swift owner.
/// The chain and every source pointer are used only during synchronous assembly.
enum NativeVideoFrameAssembler {
    static let maxFrameBytes = 32 * 1024 * 1024
    static let maxFragments = 65_536

    struct Assembly: Sendable {
        let bytes: Data
        let fragments: [PyrowaveFragment]
    }

    static func assemble(length: Int, head: UnsafeRawPointer?, isPyrowave: Bool) -> Assembly? {
        assemble(length: length, head: head, isPyrowave: isPyrowave) {
            sf_video_fragment_view($0, isPyrowave)
        }
    }

    /// The injected reader exercises malformed chains without exposing common-c
    /// internals. It must return views valid until this synchronous call returns.
    static func assemble(length: Int, head: UnsafeRawPointer?, isPyrowave: Bool,
                         readFragment: (UnsafeRawPointer) -> SFVideoFragmentView) -> Assembly? {
        guard length > 0, length <= maxFrameBytes, head != nil else { return nil }

        let storage = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 1)
        var ownsStorage = true
        defer { if ownsStorage { storage.deallocate() } }

        var next = head
        var copied = 0
        var count = 0
        var fragments: [PyrowaveFragment] = []
        while let entry = next {
            // Positive lengths and both bounds reject cycles without an unbounded
            // visited-node set. Never read another node once the declared AU is full.
            guard count < maxFragments, copied < length else { return nil }
            let fragment = readFragment(entry)
            let fragmentLength = Int(fragment.length)
            guard let source = fragment.bytes, fragmentLength > 0,
                  fragmentLength <= length - copied,
                  let kind = PyrowaveFragment.Kind(rawValue: fragment.kind),
                  isPyrowave || kind != .recordStart else { return nil }

            let destination = storage.advanced(by: copied)
            if kind == .lost {
                destination.initializeMemory(as: UInt8.self, repeating: 0, count: fragmentLength)
            } else {
                destination.copyMemory(from: source, byteCount: fragmentLength)
            }
            if isPyrowave {
                fragments.append(PyrowaveFragment(offset: UInt32(copied), length: UInt32(fragmentLength), kind: kind))
            }
            copied += fragmentLength
            count += 1
            next = fragment.next
        }
        guard copied == length else { return nil }

        // The custom deallocator owns the allocation independently of the borrowed
        // chain. No source pointer or C frame handle leaves this function.
        let bytes = Data(bytesNoCopy: storage, count: length, deallocator: .custom { pointer, _ in
            pointer.deallocate()
        })
        ownsStorage = false
        return Assembly(bytes: bytes, fragments: fragments)
    }
}
