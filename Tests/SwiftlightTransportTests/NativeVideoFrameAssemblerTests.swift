import XCTest
import CStreamBridge
@testable import SwiftlightTransport

final class NativeVideoFrameAssemblerTests: XCTestCase {
    func testAssemblyOwnsEveryByteAfterBorrowedChainIsReleased() throws {
        let result: NativeVideoFrameAssembler.Assembly
        let first = [UInt8](repeating: 0xA5, count: 2048)
        let second = [UInt8](repeating: 0x5A, count: 4096)
        do {
            let chain = FragmentChain([
                Fragment(bytes: first), Fragment(bytes: second), Fragment(bytes: [6])
            ])
            result = try XCTUnwrap(assemble(chain, length: first.count + second.count + 1))
            chain.overwritePayloads(with: 99)
        }
        XCTAssertEqual(result.bytes, Data(first + second + [6]))
        XCTAssertTrue(result.fragments.isEmpty)
    }

    func testPyrowaveLossZerosAndEveryBoundaryArePreserved() throws {
        let chain = FragmentChain([
            Fragment(bytes: [1, 2], kind: UInt32(SF_VIDEO_FRAGMENT_RECORD_START)),
            Fragment(bytes: [99, 99, 99], kind: UInt32(SF_VIDEO_FRAGMENT_LOST)),
            Fragment(bytes: [3, 4])
        ])
        let result = try XCTUnwrap(assemble(chain, length: 7, isPyrowave: true))
        XCTAssertEqual(result.bytes, Data([1, 2, 0, 0, 0, 3, 4]))
        XCTAssertEqual(result.fragments, [
            PyrowaveFragment(offset: 0, length: 2, kind: .recordStart),
            PyrowaveFragment(offset: 2, length: 3, kind: .lost),
            PyrowaveFragment(offset: 5, length: 2, kind: .data)
        ])
    }

    func testStandardCodecRetainsBaselineLossZeroingWithoutSidebands() throws {
        let chain = FragmentChain([
            Fragment(bytes: [99, 99], kind: UInt32(SF_VIDEO_FRAGMENT_LOST)), Fragment(bytes: [7])
        ])
        let result = try XCTUnwrap(assemble(chain, length: 3))
        XCTAssertEqual(result.bytes, Data([0, 0, 7]))
        XCTAssertTrue(result.fragments.isEmpty)
    }

    func testInvalidFrameLengthsAreRejectedBeforeReadingFragments() {
        let chain = FragmentChain([Fragment(bytes: [1])])
        for length in [Int.min, -1, 0, NativeVideoFrameAssembler.maxFrameBytes + 1, Int.max] {
            var reads = 0
            let result = NativeVideoFrameAssembler.assemble(length: length, head: chain.head, isPyrowave: false) {
                reads += 1
                return chain.read($0)
            }
            XCTAssertNil(result, "length \(length)")
            XCTAssertEqual(reads, 0)
        }
    }

    func testNullHeadAndNullPayloadAreRejectedIncludingLoss() {
        XCTAssertNil(NativeVideoFrameAssembler.assemble(length: 1, head: nil, isPyrowave: false))
        for kind in [UInt32(SF_VIDEO_FRAGMENT_DATA), UInt32(SF_VIDEO_FRAGMENT_LOST)] {
            let chain = FragmentChain([Fragment(bytes: nil, length: 1, kind: kind)])
            XCTAssertNil(assemble(chain, length: 1, isPyrowave: true))
        }
    }

    func testNonpositiveAndOversizedFragmentLengthsAreRejected() {
        for length: Int32 in [Int32.min, -1, 0, 2, Int32.max] {
            let chain = FragmentChain([Fragment(bytes: [1], length: length)])
            XCTAssertNil(assemble(chain, length: 1), "fragment length \(length)")
        }
    }

    func testTruncatedAndExcessChainsAreRejected() {
        let short = FragmentChain([Fragment(bytes: [1])])
        XCTAssertNil(assemble(short, length: 2))

        let extra = FragmentChain([Fragment(bytes: [1]), Fragment(bytes: [2])])
        var reads = 0
        XCTAssertNil(NativeVideoFrameAssembler.assemble(length: 1, head: extra.head, isPyrowave: false) {
            reads += 1
            return extra.read($0)
        })
        XCTAssertEqual(reads, 1, "Never read beyond the declared access unit")

        let overflowing = FragmentChain([Fragment(bytes: [1, 2]), Fragment(bytes: [3, 4])])
        XCTAssertNil(assemble(overflowing, length: 3))
    }

    func testCyclesAreRejectedWithBoundedTraversal() {
        let chain = FragmentChain([Fragment(bytes: [1]), Fragment(bytes: [2])])
        chain.link(1, to: 0)
        var reads = 0
        XCTAssertNil(NativeVideoFrameAssembler.assemble(length: 10, head: chain.head, isPyrowave: true) {
            reads += 1
            return chain.read($0)
        })
        XCTAssertEqual(reads, 10)
    }

    func testUnknownKindsAndUnexpectedStandardRecordBoundariesAreRejected() {
        for kind in [UInt32(3), UInt32.max] {
            let chain = FragmentChain([Fragment(bytes: [1], kind: kind)])
            XCTAssertNil(assemble(chain, length: 1, isPyrowave: true))
        }
        let record = FragmentChain([Fragment(bytes: [1], kind: UInt32(SF_VIDEO_FRAGMENT_RECORD_START))])
        XCTAssertNil(assemble(record, length: 1))
    }

    func testExactFragmentLimitIsAcceptedAndAdditionalFragmentIsRejected() throws {
        let limit = NativeVideoFrameAssembler.maxFragments
        let addresses = UnsafeMutablePointer<UInt8>.allocate(capacity: limit + 1)
        let payload = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        payload.initialize(to: 7)
        defer { addresses.deallocate(); payload.deallocate() }
        let start = UnsafeRawPointer(addresses)

        for nodeCount in [limit, limit + 1] {
            var reads = 0
            let result = NativeVideoFrameAssembler.assemble(length: nodeCount, head: start, isPyrowave: false) { entry in
                reads += 1
                let index = start.distance(to: entry)
                return SFVideoFragmentView(bytes: UnsafePointer(payload), length: 1, kind: UInt32(SF_VIDEO_FRAGMENT_DATA),
                    next: index + 1 < nodeCount ? start.advanced(by: index + 1) : nil)
            }
            XCTAssertEqual(reads, limit)
            if nodeCount == limit {
                let bytes = try XCTUnwrap(result).bytes
                XCTAssertEqual(bytes.count, limit)
                XCTAssertTrue(bytes.allSatisfy { $0 == 7 })
            } else {
                XCTAssertNil(result)
            }
        }
    }

    func testExactMaximumFrameLengthIsAccepted() throws {
        let limit = NativeVideoFrameAssembler.maxFrameBytes
        let payload = UnsafeMutablePointer<UInt8>.allocate(capacity: limit)
        payload.initialize(repeating: 0xA5, count: limit)
        defer { payload.deallocate() }
        let result = try XCTUnwrap(NativeVideoFrameAssembler.assemble(length: limit,
            head: UnsafeRawPointer(payload), isPyrowave: false) { _ in
                SFVideoFragmentView(bytes: UnsafePointer(payload), length: Int32(limit),
                    kind: UInt32(SF_VIDEO_FRAGMENT_DATA), next: nil)
            })
        XCTAssertEqual(result.bytes.count, limit)
        XCTAssertEqual(result.bytes.first, 0xA5)
        XCTAssertEqual(result.bytes.last, 0xA5)
    }

    private func assemble(_ chain: FragmentChain, length: Int,
                          isPyrowave: Bool = false) -> NativeVideoFrameAssembler.Assembly? {
        NativeVideoFrameAssembler.assemble(length: length, head: chain.head,
            isPyrowave: isPyrowave, readFragment: chain.read)
    }
}

private struct Fragment {
    let bytes: [UInt8]?
    var length: Int32? = nil
    var kind = UInt32(SF_VIDEO_FRAGMENT_DATA)
}

/// Owns test-only views and payloads, independent of the common-c LENTRY layout.
private final class FragmentChain {
    private let nodes: UnsafeMutablePointer<SFVideoFragmentView>
    private let count: Int
    private var payloads: [(pointer: UnsafeMutablePointer<UInt8>, count: Int)] = []

    var head: UnsafeRawPointer? { count > 0 ? UnsafeRawPointer(nodes) : nil }

    init(_ fragments: [Fragment]) {
        count = fragments.count
        nodes = .allocate(capacity: max(1, count))
        nodes.initialize(repeating: SFVideoFragmentView(), count: count)
        for (index, fragment) in fragments.enumerated() {
            var bytes: UnsafePointer<UInt8>?
            if let source = fragment.bytes {
                let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, source.count))
                storage.initialize(from: source, count: source.count)
                payloads.append((storage, source.count))
                bytes = UnsafePointer(storage)
            }
            nodes[index] = SFVideoFragmentView(bytes: bytes, length: fragment.length ?? Int32(fragment.bytes?.count ?? 0),
                kind: fragment.kind, next: index + 1 < count ? UnsafeRawPointer(nodes.advanced(by: index + 1)) : nil)
        }
    }

    deinit {
        nodes.deinitialize(count: count)
        nodes.deallocate()
        for payload in payloads { payload.pointer.deallocate() }
    }

    func read(_ pointer: UnsafeRawPointer) -> SFVideoFragmentView {
        pointer.assumingMemoryBound(to: SFVideoFragmentView.self).pointee
    }

    func link(_ index: Int, to target: Int) {
        nodes[index].next = UnsafeRawPointer(nodes.advanced(by: target))
    }

    func overwritePayloads(with byte: UInt8) {
        for payload in payloads { payload.pointer.update(repeating: byte, count: payload.count) }
    }
}
