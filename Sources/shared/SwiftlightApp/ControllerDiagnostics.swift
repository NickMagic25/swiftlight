import Foundation
import OSLog
import SwiftlightCore
import MoonlightControllerCore

/// Opt-in trace of what each controller looks like to the host, for physical controller
/// validation. Launch with `SWIFTLIGHT_CONTROLLER_DIAGNOSTICS=1`.
///
/// It logs two kinds of line, both bounded:
/// - one per arrival offered to the host: slot, route category, family and GameStream type,
///   capability bits, whether the touchpad click is among the announced buttons, and the
///   delivery result. These are device facts, not input.
/// - an aggregate per slot of touchpad-click transitions sent in states: how many were offered
///   and how many the stream accepted, blocked, did not support or failed. Counts are
///   cumulative for the slot's controller and emitted at most once per `interval` while they
///   change, so no line corresponds to one press.
///
/// Following the diagnostics rules in AGENTS.md, it records no input events (no press or
/// release, direction or per-input time), raw reports, positions, other buttons, device, host
/// or app identity. Disabled instances do no work. Main actor: called from the stream's
/// controller sink.
@MainActor final class ControllerDiagnostics {
    static let environmentKey = "SWIFTLIGHT_CONTROLLER_DIAGNOSTICS"
    static let shared = ControllerDiagnostics(
        enabled: ProcessInfo.processInfo.environment[environmentKey] == "1",
        emit: { line in
            Logger(subsystem: "net.edrisil.swiftlight", category: "ControllerDiagnostics").notice("\(line, privacy: .public)")
        })

    struct Transitions: Equatable {
        var offered = 0, accepted = 0, blocked = 0, unsupported = 0, failed = 0
    }

    let enabled: Bool
    private let interval: TimeInterval
    private let maxLines: Int
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let emit: (String) -> Void
    private var lines = 0
    /// Whether the touchpad click is held in the slot's last accepted state.
    private var clickHeld: [UInt8: Bool] = [:]
    private var transitions: [UInt8: Transitions] = [:]
    private var changed: Set<UInt8> = []
    private var flushScheduled = false

    init(enabled: Bool, interval: TimeInterval = 10, maxLines: Int = 200,
         schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
         },
         emit: @escaping (String) -> Void) {
        self.enabled = enabled; self.interval = interval; self.maxLines = maxLines
        self.schedule = schedule; self.emit = emit
    }

    func arrival(slot: UInt8, device: ControllerDevice, family: ControllerFamily, buttons: UInt32,
                 capabilities: UInt16, result: ControllerDelivery) {
        guard enabled else { return }
        // The slot's previous controller ends here: its pending summary goes first.
        if changed.remove(slot) != nil { summarize(slot) }
        clickHeld[slot] = nil; transitions[slot] = nil
        let touchClick = buttons & ControllerButtons.touchpad.rawValue != 0
        line("controller slot \(slot): arrival route \(Self.route(device.route)) family \(family) type \(family.rawValue)"
             + " capabilities 0x\(String(capabilities, radix: 16)) touchpad-click \(touchClick ? "announced" : "absent")"
             + " delivery \(Self.result(result))")
    }

    func state(slot: UInt8, buttons: UInt32, result: ControllerDelivery) {
        guard enabled else { return }
        let held = buttons & ControllerButtons.touchpad.rawValue != 0
        guard held != (clickHeld[slot] ?? false) else { return }
        var counts = transitions[slot] ?? Transitions()
        counts.offered += 1
        switch result {
        case .accepted: counts.accepted += 1; clickHeld[slot] = held
        // A state the host did not take is offered again, and counted again.
        case .blocked: counts.blocked += 1
        case .unsupported: counts.unsupported += 1
        case .failed: counts.failed += 1
        }
        transitions[slot] = counts
        changed.insert(slot)
        guard !flushScheduled else { return }
        flushScheduled = true
        schedule(interval) { [weak self] in self?.flush() }
    }

    /// Emits the changed slots' cumulative counts.
    func flush() {
        flushScheduled = false
        for slot in changed.sorted() { summarize(slot) }
        changed = []
    }

    private func summarize(_ slot: UInt8) {
        let c = transitions[slot] ?? Transitions()
        line("controller slot \(slot): touchpad-click transitions offered \(c.offered) accepted \(c.accepted)"
             + " blocked \(c.blocked) unsupported \(c.unsupported) failed \(c.failed) (cumulative)")
    }

    private func line(_ text: String) {
        guard lines < maxLines else { return }
        lines += 1
        emit(lines == maxLines ? text + "; controller diagnostics line limit reached; relaunch to trace again" : text)
    }

    static func route(_ route: ControllerDevice.Route) -> String {
        switch route {
        case .gameController: return "gamecontroller"
        case .nativeSteam(let transport): return "native-steam-\(transport)"
        }
    }

    static func result(_ result: ControllerDelivery) -> String {
        switch result {
        case .accepted: return "accepted"
        case .blocked: return "blocked"
        case .unsupported: return "unsupported"
        case .failed: return "failed"
        }
    }
}
