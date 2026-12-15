import Foundation
import OSLog

/// Opt-in rumble trace for physical controller validation. Launch with
/// `SWIFTLIGHT_RUMBLE_DIAGNOSTICS=1` to log, at most once per interval, one summary per
/// active player slot: host callbacks (start versus stop), the selected route, the HID
/// queue hop and HID output write results. It records only slot numbers, counts, peak
/// magnitudes, route categories and IOReturn codes; never device, host or app identity,
/// raw reports or input events. Nothing is exported. Disabled instances do no work.
///
/// Synchronization: `lock` guards all mutable state. Callers may be the main actor or the
/// Steam HID queue. Emission runs on `queue`, outside the lock.
final class RumbleDiagnostics: @unchecked Sendable {
    enum Route: Sendable {
        /// Routed to the native Steam HID link for this connection.
        case steamHID(connection: UInt64)
        /// Routed to GameController haptics.
        case gameController
        /// No active stream input route; the callback was ignored.
        case noStream
        /// Stream active, but this slot has neither a Steam HID link nor GameController haptics.
        case noOutput
    }

    struct SlotCounts: Equatable, Sendable {
        var starts = 0, stops = 0, peakLow: UInt16 = 0, peakHigh: UInt16 = 0
        var steamHID = 0, gameController = 0, noStream = 0, noOutput = 0
        var delivered = 0, dropped = 0
        var nonzeroWrites = 0, nonzeroFailures = 0, stopWrites = 0, stopFailures = 0
        var lastFailure: Int32?
    }

    static let environmentKey = "SWIFTLIGHT_RUMBLE_DIAGNOSTICS"
    static let shared = RumbleDiagnostics(
        enabled: ProcessInfo.processInfo.environment[environmentKey] == "1",
        emit: { line in
            Logger(subsystem: "net.edrisil.swiftlight", category: "RumbleDiagnostics").notice("\(line, privacy: .public)")
        })

    /// Slots 0–3 are host player indices; anything else shares the final bucket.
    static let otherSlot = 4
    let enabled: Bool
    private let interval: DispatchTimeInterval
    private let maxSummaries: Int
    private let emit: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "net.edrisil.swiftlight.rumble-diagnostics")
    private let lock = NSLock()
    private var window = [SlotCounts](repeating: .init(), count: otherSlot + 1)
    // Connection IDs are local per-process counters, never logged.
    private var slotForConnection: [UInt64: Int] = [:]
    private var flushScheduled = false
    private var summaries = 0

    init(enabled: Bool, interval: DispatchTimeInterval = .seconds(1), maxSummaries: Int = 600,
         emit: @escaping @Sendable (String) -> Void) {
        self.enabled = enabled
        self.interval = interval
        self.maxSummaries = maxSummaries
        self.emit = emit
    }

    static func slot(_ index: Int) -> Int { (0..<otherSlot).contains(index) ? index : otherSlot }

    /// A host rumble callback reached the controller hub, and the route it took.
    func received(index: Int, low: UInt16, high: UInt16, route: Route) {
        guard enabled else { return }
        let slot = Self.slot(index)
        update { window in
            var counts = window[slot]
            if low != 0 || high != 0 {
                counts.starts += 1
                counts.peakLow = max(counts.peakLow, low); counts.peakHigh = max(counts.peakHigh, high)
            } else { counts.stops += 1 }
            switch route {
            case .steamHID(let connection):
                counts.steamHID += 1
                // Bounded by the hub's four player slots; a stale entry is replaced on reconnect.
                slotForConnection = slotForConnection.filter { $0.value != slot }
                slotForConnection[connection] = slot
            case .gameController: counts.gameController += 1
            case .noStream: counts.noStream += 1
            case .noOutput: counts.noOutput += 1
            }
            window[slot] = counts
        }
    }

    /// The HID queue ran a routed request: `delivered` is false when its link was gone.
    func hidDelivery(connection: UInt64, delivered: Bool) {
        guard enabled else { return }
        update { window in
            let slot = slotForConnection[connection] ?? Self.otherSlot
            if delivered { window[slot].delivered += 1 } else { window[slot].dropped += 1 }
        }
    }

    /// One 0x80 output report write, including motor refreshes. Counted only; never logged per write.
    func hidWrite(connection: UInt64, nonzero: Bool, status: Int32) {
        guard enabled else { return }
        update { window in
            let slot = slotForConnection[connection] ?? Self.otherSlot
            if nonzero { window[slot].nonzeroWrites += 1 } else { window[slot].stopWrites += 1 }
            if status != 0 {
                if nonzero { window[slot].nonzeroFailures += 1 } else { window[slot].stopFailures += 1 }
                window[slot].lastFailure = status
            }
        }
    }

    /// A GameController haptics route outcome reported by the controller package: a refused
    /// route with its CoreHaptics error code, or the route effects now play through. These are
    /// bounded per controller attachment, so each is logged as it happens.
    func haptics(slot: UInt8, route: Int, failureCode: Int?) {
        guard enabled else { return }
        emit(failureCode.map { "slot \(slot) GameController haptics route \(route) failed: CoreHaptics code \($0)" }
             ?? "slot \(slot) GameController haptics now play through route \(route)")
    }

    private func update(_ change: (inout [SlotCounts]) -> Void) {
        lock.lock()
        change(&window)
        let schedule = !flushScheduled && summaries < maxSummaries
        if schedule { flushScheduled = true }
        lock.unlock()
        if schedule { queue.asyncAfter(deadline: .now() + interval) { [self] in flush() } }
    }

    /// Emits and clears the current window. Runs automatically one interval after activity.
    func flush() {
        lock.lock()
        flushScheduled = false
        let counts = window
        window = [SlotCounts](repeating: .init(), count: Self.otherSlot + 1)
        var lines: [String] = []
        for (slot, value) in counts.enumerated() where value != SlotCounts() && summaries < maxSummaries {
            summaries += 1
            lines.append(Self.describe(slot: slot, value))
            if summaries == maxSummaries {
                lines.append("rumble diagnostics: summary limit \(maxSummaries) reached; relaunch to trace again")
            }
        }
        lock.unlock()
        lines.forEach(emit)
    }

    static func describe(slot: Int, _ c: SlotCounts) -> String {
        func percent(_ value: UInt16) -> Int { Int((Double(value) * 100 / Double(UInt16.max)).rounded()) }
        let name = slot == otherSlot ? "other" : String(slot)
        var line = "rumble slot \(name): callbacks start \(c.starts) stop \(c.stops)"
        line += " peak low \(percent(c.peakLow))% high \(percent(c.peakHigh))%"
        line += "; route steam-hid \(c.steamHID) gc-haptics \(c.gameController)"
        line += " no-stream \(c.noStream) no-output \(c.noOutput)"
        line += "; hid delivered \(c.delivered) dropped \(c.dropped)"
        line += "; writes nonzero \(c.nonzeroWrites) failed \(c.nonzeroFailures)"
        line += ", stop \(c.stopWrites) failed \(c.stopFailures)"
        if let failure = c.lastFailure { line += String(format: ", last IOReturn 0x%08x", UInt32(bitPattern: failure)) }
        return line
    }
}
