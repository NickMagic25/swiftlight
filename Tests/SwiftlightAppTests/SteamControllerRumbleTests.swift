import Foundation
import Testing
@testable import SwiftlightApp

struct SteamControllerRumbleTests {
    @Test func writesBothMotorsRenewsTheHoldAndStopsOnTimeout() {
        let queue = DispatchQueue(label: "swiftlight.test.steam-rumble")
        queue.sync {
            var now = DispatchTime.now()
            var writes: [[UInt8]] = []
            let rumble = SteamControllerRumble(queue: queue, now: { now }) { writes.append($0); return true }
            let first: [UInt8] = [0x80, 0, 0, 0, 0x34, 0x12, 0, 0xcd, 0xab, 0]
            let second: [UInt8] = [0x80, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0]
            let stop: [UInt8] = [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0]

            rumble.set(low: 0x1234, high: 0xabcd)
            now = now + .milliseconds(40)
            rumble.refresh()
            #expect(writes == [first, first])

            now = now + .milliseconds(400)
            rumble.set(low: 0, high: 0xffff)
            now = now + .milliseconds(499)
            rumble.refresh()
            #expect(writes.suffix(2).elementsEqual([second, second]))
            now = now + .milliseconds(1)
            rumble.refresh()
            rumble.refresh()
            #expect(writes == [first, first, second, second, stop])
        }
    }

    @Test func stopAndCaptureTeardownRetireOnlyTheirOwnLink() {
        let queue = DispatchQueue(label: "swiftlight.test.steam-rumble")
        queue.sync {
            var firstWrites: [[UInt8]] = [], secondWrites: [[UInt8]] = []
            let first = SteamControllerRumble(queue: queue) { firstWrites.append($0); return true }
            let second = SteamControllerRumble(queue: queue) { secondWrites.append($0); return true }

            first.set(low: 10, high: 0)
            second.set(low: 0, high: 20)
            first.set(low: 0, high: 0)
            first.refresh()
            first.stop()
            #expect(firstWrites.count == 2 && firstWrites.last?.dropFirst().allSatisfy { $0 == 0 } == true)
            second.refresh()
            #expect(secondWrites.count == 2 && secondWrites.last?[7] == 20)
            second.stop()
            second.refresh()
            #expect(secondWrites.count == 3 && secondWrites.last?.dropFirst().allSatisfy { $0 == 0 } == true)
        }
    }
}
