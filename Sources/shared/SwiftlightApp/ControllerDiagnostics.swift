import Foundation
import OSLog
import SwiftlightCore
import MoonlightControllerCore
import MoonlightAppleControllers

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
/// - an aggregate per slot of touch contact events sent: how many began, moved and ended, and
///   how many the stream accepted, blocked, did not support or failed, on the same schedule.
/// - one per change of a DualSense's HID link: bound (with transport), unmatched (with the
///   number of candidate interfaces), or an open or write failure's IOReturn.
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
    struct TouchCounts: Equatable {
        var began = 0, moved = 0, ended = 0, accepted = 0, blocked = 0, unsupported = 0, failed = 0
    }
    private var touches: [UInt8: TouchCounts] = [:]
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
        clickHeld[slot] = nil; transitions[slot] = nil; touches[slot] = nil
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

    /// Counts one contact event offered to the stream; no position, finger or time is kept.
    func touch(slot: UInt8, phase: ControllerTouch.Phase, result: ControllerDelivery) {
        guard enabled else { return }
        var counts = touches[slot] ?? TouchCounts()
        switch phase {
        case .began: counts.began += 1
        case .moved: counts.moved += 1
        case .ended: counts.ended += 1
        }
        switch result {
        case .accepted: counts.accepted += 1
        case .blocked: counts.blocked += 1
        case .unsupported: counts.unsupported += 1
        case .failed: counts.failed += 1
        }
        touches[slot] = counts
        changed.insert(slot)
        guard !flushScheduled else { return }
        flushScheduled = true
        schedule(interval) { [weak self] in self?.flush() }
    }

    func dualSenseNative(slot: UInt8, _ status: DualSenseNativeStatus) {
        guard enabled else { return }
        let text = switch status {
        case .bound(let transport): "bound \(transport == .bluetooth ? "bluetooth" : "usb")"
        case .unmatched(let candidates): "unmatched (\(candidates) candidate interfaces); gamecontroller route"
        case .openFailed(let code): "open failed IOReturn 0x\(String(UInt32(bitPattern: code), radix: 16)); gamecontroller route"
        case .outputFailed(let code): "trigger write failed IOReturn 0x\(String(UInt32(bitPattern: code), radix: 16)); later triggers use gamecontroller"
        case .removed: "interface removed"
        }
        line("controller slot \(slot): dualsense-hid \(text)")
    }

    /// Emits the changed slots' cumulative counts.
    func flush() {
        flushScheduled = false
        for slot in changed.sorted() { summarize(slot) }
        changed = []
    }

    private func summarize(_ slot: UInt8) {
        if let t = touches[slot] {
            line("controller slot \(slot): touch events began \(t.began) moved \(t.moved) ended \(t.ended)"
                 + " accepted \(t.accepted) blocked \(t.blocked) unsupported \(t.unsupported) failed \(t.failed) (cumulative)")
        }
        guard let c = transitions[slot] else { return }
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
