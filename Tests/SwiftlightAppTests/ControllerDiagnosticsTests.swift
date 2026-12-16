import Foundation
import Testing
@testable import SwiftlightApp
import SwiftlightCore
import MoonlightControllerCore
import MoonlightAppleControllers

/// The opt-in controller trace for the MR22 DualSense touchpad-click retest: what the host was
/// told the controller is, and aggregate counts of the click transitions the stream carried.
/// It never records an individual input event.
@MainActor struct ControllerDiagnosticsTests {
    private let dualSense = ControllerDevice(route: .gameController, kind: .dualSense, features: [.analogTriggers, .rumble],
                                             buttons: [.a, .b, .touchpad])

    /// Runs scheduled summaries only when the test says so.
    final class ManualClock {
        var pending: [@MainActor () -> Void] = []
        var delays: [TimeInterval] = []
        func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) { delays.append(delay); pending.append(work) }
        @MainActor func fire() { let work = pending; pending = []; work.forEach { $0() } }
    }

    private func make(maxLines: Int = 200, clock: ManualClock, lines: @escaping (String) -> Void) -> ControllerDiagnostics {
        ControllerDiagnostics(enabled: true, maxLines: maxLines, schedule: clock.schedule, emit: lines)
    }

    @Test func disabledDiagnosticsEmitAndScheduleNothing() {
        var lines: [String] = []
        let clock = ManualClock()
        let diagnostics = ControllerDiagnostics(enabled: false, schedule: clock.schedule, emit: { lines.append($0) })
        diagnostics.arrival(slot: 0, device: dualSense, family: .playStation, buttons: 0x100000, capabilities: 0x03, result: .accepted)
        diagnostics.state(slot: 0, buttons: 0x100000, result: .accepted)
        #expect(lines.isEmpty && clock.pending.isEmpty)
    }

    @Test func anArrivalSaysWhatTheHostWasToldAndNothingElse() {
        var lines: [String] = []
        let diagnostics = make(clock: ManualClock()) { lines.append($0) }
        diagnostics.arrival(slot: 1, device: dualSense, family: .playStation, buttons: 0x100000 | 0x1000,
                            capabilities: 0x03, result: .accepted)
        diagnostics.arrival(slot: 2, device: ControllerDevice(route: .nativeSteam(.puck), kind: .steamController, features: [],
                                                             buttons: []),
                            family: .steam, buttons: 0x1000, capabilities: 0x7fff, result: .blocked)
        #expect(lines == [
            "controller slot 1: arrival route gamecontroller family playStation type 2 capabilities 0x3 touchpad-click announced delivery accepted",
            "controller slot 2: arrival route native-steam-puck family steam type 4 capabilities 0x7fff touchpad-click absent delivery blocked",
        ])
    }

    /// The three-click retest: six transitions, all accepted, reported as one cumulative count
    /// after the interval. Nothing is emitted per press, and the count has no direction.
    @Test func threeClicksAreOneAggregateLineNotSixEvents() {
        var lines: [String] = []
        let clock = ManualClock()
        let diagnostics = make(clock: clock) { lines.append($0) }
        for _ in 0..<3 {
            diagnostics.state(slot: 0, buttons: 0x100000 | 0x1000, result: .accepted)
            diagnostics.state(slot: 0, buttons: 0x1000, result: .accepted)
            diagnostics.state(slot: 0, buttons: 0, result: .accepted) // other buttons are not transitions
        }
        #expect(lines.isEmpty, "no line per input")
        #expect(clock.pending.count == 1 && clock.delays == [10], "one bounded low-rate summary")
        clock.fire()
        #expect(lines == ["controller slot 0: touchpad-click transitions offered 6 accepted 6 blocked 0 unsupported 0 failed 0 (cumulative)"])
        #expect(!lines.joined().contains("down") && !lines.joined().contains(" up "))
    }

    /// Negative delivery is counted: a blocked transition is offered again and counted again,
    /// and transitions the stream refused show which way delivery failed.
    @Test func undeliveredTransitionsAreCountedByResult() {
        var lines: [String] = []
        let clock = ManualClock()
        let diagnostics = make(clock: clock) { lines.append($0) }
        diagnostics.state(slot: 0, buttons: 0x100000, result: .blocked)
        diagnostics.state(slot: 0, buttons: 0x100000, result: .accepted)
        diagnostics.state(slot: 0, buttons: 0, result: .failed)
        diagnostics.state(slot: 0, buttons: 0, result: .unsupported)
        diagnostics.state(slot: 1, buttons: 0x100000, result: .accepted)
        clock.fire()
        #expect(lines == [
            "controller slot 0: touchpad-click transitions offered 4 accepted 1 blocked 1 unsupported 1 failed 1 (cumulative)",
            "controller slot 1: touchpad-click transitions offered 1 accepted 1 blocked 0 unsupported 0 failed 0 (cumulative)",
        ])
        // Counts stay cumulative across summaries; an unchanged slot is not repeated.
        diagnostics.state(slot: 1, buttons: 0, result: .accepted)
        clock.fire()
        #expect(lines.last == "controller slot 1: touchpad-click transitions offered 2 accepted 2 blocked 0 unsupported 0 failed 0 (cumulative)")
        #expect(lines.count == 3)
    }

    /// A new controller in the slot first closes its predecessor's pending count, then starts
    /// from zero.
    @Test func anArrivalClosesThePreviousControllersCounts() {
        var lines: [String] = []
        let clock = ManualClock()
        let diagnostics = make(clock: clock) { lines.append($0) }
        diagnostics.state(slot: 0, buttons: 0x100000, result: .accepted)
        diagnostics.arrival(slot: 0, device: dualSense, family: .playStation, buttons: 0x100000, capabilities: 0x0b, result: .accepted)
        diagnostics.state(slot: 0, buttons: 0x100000, result: .accepted)
        clock.fire()
        #expect(lines.count == 3)
        #expect(lines[0].hasSuffix("offered 1 accepted 1 blocked 0 unsupported 0 failed 0 (cumulative)"))
        #expect(lines[1].contains("arrival"))
        #expect(lines[2].hasSuffix("offered 1 accepted 1 blocked 0 unsupported 0 failed 0 (cumulative)"))
    }

    @Test func theTraceIsBounded() {
        var lines: [String] = []
        let clock = ManualClock()
        let diagnostics = make(maxLines: 2, clock: clock) { lines.append($0) }
        for slot: UInt8 in 0..<3 {
            diagnostics.state(slot: slot, buttons: 0x100000, result: .accepted)
        }
        clock.fire()
        #expect(lines.count == 2 && lines[1].hasSuffix("line limit reached; relaunch to trace again"))
    }
    /// Contact events are counted like click transitions: one cumulative line per interval with
    /// phases and results, never a position, finger or single event.
    @Test func touchEventsAreOneAggregateLine() {
        var lines: [String] = []
        let clock = ManualClock()
        let diagnostics = make(clock: clock) { lines.append($0) }
        diagnostics.touch(slot: 0, phase: .began, result: .accepted)
        diagnostics.touch(slot: 0, phase: .moved, result: .accepted)
        diagnostics.touch(slot: 0, phase: .moved, result: .unsupported)
        diagnostics.touch(slot: 0, phase: .ended, result: .blocked)
        #expect(lines.isEmpty, "no line per input")
        clock.fire()
        #expect(lines == ["controller slot 0: touch events began 1 moved 2 ended 1 accepted 2 blocked 1 unsupported 1 failed 0 (cumulative)"])
    }

    @Test func dualSenseLinkChangesAreLinesWithoutIdentity() {
        var lines: [String] = []
        let diagnostics = make(clock: ManualClock()) { lines.append($0) }
        diagnostics.dualSenseNative(slot: 0, .bound(.bluetooth))
        diagnostics.dualSenseNative(slot: 1, .unmatched(candidates: 2))
        diagnostics.dualSenseNative(slot: 0, .outputFailed(code: Int32(bitPattern: 0xE00002C0)))
        #expect(lines == [
            "controller slot 0: dualsense-hid bound bluetooth",
            "controller slot 1: dualsense-hid unmatched (2 candidate interfaces); gamecontroller route",
            "controller slot 0: dualsense-hid trigger write failed IOReturn 0xe00002c0; later triggers use gamecontroller",
        ])
    }
}
