import Foundation
import GameController
import Testing
import SwiftlightCore
import SwiftlightTransport
@testable import SwiftlightApp

/// The user-reported focus bug: losing focus must pause input, not detach the stream's
/// controller. Drives the real ControllerHub with a fake native Steam source and records every
/// host-facing controller event.
@Suite(.serialized) @MainActor struct ControllerFocusPauseTests {
    @Test func focusPauseKeepsTheNativeSteamControllerAttachedUntilTheStreamEnds() async throws {
        let host = HostRecorder()
        let source = FakeNativeSource()
        let hub = ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                                nativeSourceFactory: { _, publish in source.publish = publish; return source },
                                output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        #expect(source.starts == 1)

        // Native slot 0 arrives as a Steam controller, then held input, a pad touch and gyro.
        source.send(.connected(1, NativeSteamControllerLink(transport: .puck)))
        source.send(.input(1, try report()))
        source.send(.input(1, try report(pressed: true)))
        await drainMain()
        hub.motionState(index: 0, sensor: .gyroscope, rateHz: 250)
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 3, y: 0, z: 0)]))
        await drainMain()
        let arrival = try #require(host.arrivals.first)
        #expect(host.arrivals.count == 1 && arrival.index == 0 && arrival.type == ControllerFamily.steam.rawValue && arrival.mask == 1)
        #expect(host.frames.last?.buttons != 0, "held input reached the host")
        #expect(host.touches.last?.phase == 1)
        #expect(source.rates == [.init(sensor: .gyroscope, hz: 250)])

        for cycle in 0..<3 {
            let framesBefore = host.frames.count
            hub.pause()   // focus loss / capture release shortcut
            #expect(hub.paused)
            // Neutral state with the controller still present (bit 0), a touch-up and a gyro zero.
            let pauseFrames = host.frames.dropFirst(framesBefore)
            #expect(!pauseFrames.isEmpty && pauseFrames.allSatisfy { $0.mask == 1 && $0.buttons == 0 })
            if cycle == 0 {
                #expect(host.touches.last?.phase == 2)
                #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 0))
            }

            // Nothing new reaches the game while paused, including late queued events.
            let quiet = (host.frames.count, host.touches.count, host.motions.count)
            source.send(.input(1, try report(pressed: true)))
            source.send(.motion(1, [.init(sensor: .gyroscope, x: 5, y: 0, z: 0)]))
            await drainMain()
            #expect((host.frames.count, host.touches.count, host.motions.count) == quiet)
            // Host rate requests while paused still reach the controller.
            hub.motionState(index: 0, sensor: .accelerometer, rateHz: 100)

            hub.start(transport: transport)   // focus regained
            #expect(!hub.paused)
            // A control still held from before the pause does not jump into the game.
            source.send(.input(1, try report(pressed: true)))
            await drainMain()
            #expect(host.frames.last?.buttons ?? 0 == 0)
            source.send(.input(1, try report()))
            source.send(.input(1, try report(pressed: true)))
            source.send(.motion(1, [.init(sensor: .gyroscope, x: 6, y: 0, z: 0)]))
            await drainMain()
            #expect(host.frames.last?.buttons != 0, "a fresh press is forwarded after resume")
            #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 6))
        }
        #expect(host.arrivals.count == 1, "no second arrival: same slot, family and capabilities")
        #expect(source.starts == 1 && source.stops == 0, "the native source keeps running")
        #expect(!host.frames.contains { $0.mask == 0 }, "never detached while the stream lives")
        #expect(source.rates.filter { $0.sensor == .accelerometer }.count == 3)

        // Ending the stream detaches the controller once.
        hub.stop()
        #expect(source.stops == 1)
        #expect(host.frames.filter { $0.mask == 0 }.count == 1)
        hub.stop()
        #expect(host.frames.filter { $0.mask == 0 }.count == 1)
    }

    @Test func aControllerArrivingWhilePausedWaitsForResume() async throws {
        let host = HostRecorder()
        let source = FakeNativeSource()
        let hub = ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                                nativeSourceFactory: { _, publish in source.publish = publish; return source },
                                output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        hub.pause()
        source.send(.connected(1, NativeSteamControllerLink(transport: .usb)))
        source.send(.input(1, try report(pressed: true)))
        await drainMain()
        #expect(host.arrivals.count == 1, "attached to the stream")
        #expect(host.frames.allSatisfy { $0.buttons == 0 }, "but no input while paused")
        hub.start(transport: transport)
        source.send(.input(1, try report(pressed: true)))
        await drainMain()
        #expect(host.frames.last?.buttons ?? 0 == 0, "held through the pause")
        hub.stop()
    }

    // QA RQ3 / R2 F2: reports queued before the pause and during it, with resume before the main
    // queue drains, never reach the game; lifecycle and metadata still do.
    @Test func nativeEventsQueuedAcrossPauseAndResumeAreNotGameplayInput() async throws {
        let host = HostRecorder()
        let source = FakeNativeSource()
        let hub = ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                                nativeSourceFactory: { _, publish in source.publish = publish; return source },
                                output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        source.send(.connected(1, NativeSteamControllerLink(transport: .puck)))
        source.send(.input(1, try report()))
        await drainMain()
        hub.motionState(index: 0, sensor: .gyroscope, rateHz: 250)
        let framesBefore = host.frames.count, motionsBefore = host.motions.count

        source.send(.input(1, try report(pressed: true)))                        // queued before the pause
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 3, y: 0, z: 0)]))
        hub.pause()
        source.send(.input(1, try report(pressed: true)))                        // queued during the pause
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 4, y: 0, z: 0)]))
        source.send(.battery(1, .init(state: .discharging, percent: 70)))      // metadata
        let resumes = source.resumes.count
        hub.start(transport: transport)                                           // resume before draining
        #expect(source.resumes.count == resumes + 1, "source baseline and motion refresh requested at resume")
        await drainMain()
        #expect(host.frames.dropFirst(framesBefore).allSatisfy { $0.buttons == 0 }, "no stale press")
        #expect(host.touches.allSatisfy { $0.phase != 1 } || host.touches.last?.phase == 2)
        #expect(host.motions.dropFirst(motionsBefore).allSatisfy { $0.x == 0 }, "no stale gyro")
        #expect(host.batteries == 1, "metadata is not epoch-bound")

        // The first fresh report decides what is held: a button still down stays filtered.
        source.send(.input(1, try report(pressed: true)))
        await drainMain()
        #expect(host.frames.last?.buttons ?? 0 == 0)
        source.send(.input(1, try report()))
        source.send(.input(1, try report(pressed: true)))
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 5, y: 0, z: 0)]))
        await drainMain()
        #expect(host.frames.last?.buttons != 0)
        #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 5))
        hub.stop()
    }

    // QA RQ5: a rejected pause zero is retried while still paused, with no input, resume or
    // teardown; the attachment stays and no gameplay input is sent.
    @Test func rejectedPauseZeroIsRetriedWhilePaused() async throws {
        let host = HostRecorder()
        let source = FakeNativeSource()
        let hub = ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                                nativeSourceFactory: { _, publish in source.publish = publish; return source },
                                output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        source.send(.connected(1, NativeSteamControllerLink(transport: .puck)))
        source.send(.input(1, try report()))
        await drainMain()
        hub.motionState(index: 0, sensor: .gyroscope, rateHz: 250)
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 3, y: 0, z: 0)]))
        await drainMain()
        host.rejectMotion = true
        hub.pause()
        #expect(host.motions.last?.x == 3, "the pause zero was rejected")
        #expect(hub.retryPausedNeutralization(), "still owed while the queue rejects")
        host.rejectMotion = false                       // the input queue recovers
        #expect(!hub.retryPausedNeutralization())
        #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 0))
        #expect(!hub.retryPausedNeutralization(), "nothing more owed: one zero")
        #expect(host.motions.filter { $0.x == 0 }.count == 1)
        #expect(hub.paused && host.arrivals.count == 1 && !host.frames.contains { $0.mask == 0 })

        // The automatic retry runs without any call from the test.
        source.send(.input(1, try report()))
        hub.start(transport: transport)
        source.send(.motion(1, [.init(sensor: .gyroscope, x: 6, y: 0, z: 0)]))
        await drainMain()
        host.rejectMotion = true
        hub.pause()
        host.rejectMotion = false
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 0))
        hub.stop()
        #expect(!hub.retryPausedNeutralization(), "retired at the end of the stream")
    }

    // QA Q4 / lead decision: a pause zero still owed after the whole retry budget ends the stream
    // exactly once; recovery, resume, stop and a replacement stream never fail.
    @Test func exhaustedPauseNeutralizationFailsTheStreamOnce() async throws {
        final class Bridge { var owes = false; var releases = 0 }
        func make(_ host: HostRecorder, _ source: FakeNativeSource, _ bridge: Bridge) -> ControllerHub {
            ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                          nativeSourceFactory: { _, publish in source.publish = publish; return source },
                          output: { _ in host }, inputAvailable: { _ in true },
                          releaseInputs: { _ in bridge.releases += 1; return !bridge.owes },
                          pausedRetryDelays: [0.01, 0.01, 0.01])
        }
        func moving(_ hub: ControllerHub, _ source: FakeNativeSource) async throws {
            source.send(.connected(1, NativeSteamControllerLink(transport: .puck)))
            source.send(.input(1, try report()))
            await drainMain()
            hub.motionState(index: 0, sensor: .gyroscope, rateHz: 250)
            source.send(.motion(1, [.init(sensor: .gyroscope, x: 3, y: 0, z: 0)]))
            await drainMain()
        }
        // Swift-side zero rejected for the whole budget: one failure, attachment kept until then.
        do {
            let host = HostRecorder(), source = FakeNativeSource(), bridge = Bridge()
            let hub = make(host, source, bridge)
            let transport = try makeTransport()
            var failures = 0
            hub.onInputCleanupFailure(of: transport) { failures += 1 }
            hub.start(transport: transport)
            try await moving(hub, source)
            host.rejectMotion = true
            hub.pause()
            try await Task.sleep(for: .milliseconds(200))
            #expect(failures == 1, "exactly one terminal failure")
            #expect(hub.paused && host.arrivals.count == 1 && !host.frames.contains { $0.mask == 0 }, "no silent detach")
            try await Task.sleep(for: .milliseconds(100))
            #expect(failures == 1)
            hub.stop()
        }
        // Bridge-side debt alone exhausts the same way; recovery within the budget does not fail.
        do {
            let host = HostRecorder(), source = FakeNativeSource(), bridge = Bridge()
            let hub = make(host, source, bridge)
            let transport = try makeTransport()
            var failures = 0
            hub.onInputCleanupFailure(of: transport) { failures += 1 }
            hub.start(transport: transport)
            try await moving(hub, source)
            bridge.owes = true
            hub.pause()
            try await Task.sleep(for: .milliseconds(200))
            #expect(failures == 1 && bridge.releases >= 4, "bridge debt retried, then failed once")
            hub.start(transport: transport)
            bridge.owes = true
            hub.pause()
            bridge.owes = false                          // the queue recovers while paused
            try await Task.sleep(for: .milliseconds(200))
            #expect(failures == 1, "recovered: no second failure")
            hub.stop()
        }
        // Stale retirement: resume, stop, and a replacement stream's retries never fail the old one.
        do {
            let host = HostRecorder(), source = FakeNativeSource(), bridge = Bridge()
            let hub = make(host, source, bridge)
            let first = try makeTransport(), second = try makeTransport()
            var failures = [0, 0]
            hub.onInputCleanupFailure(of: first) { failures[0] += 1 }
            hub.start(transport: first)
            try await moving(hub, source)
            host.rejectMotion = true
            hub.pause(); hub.start(transport: first)     // resumed before exhaustion
            hub.pause(); hub.stop()                      // stopped before exhaustion
            hub.onInputCleanupFailure(of: second) { failures[1] += 1 }
            hub.start(transport: second)
            host.rejectMotion = false
            hub.pause()
            try await Task.sleep(for: .milliseconds(200))
            #expect(failures == [0, 0])
            hub.stop()
        }
    }

    /// A generic GameController hub with a requested gyro rate at slot 0, driven through the
    /// hub's real generic delivery and pause paths.
    private func genericHub(_ host: HostRecorder, _ controller: GCController) -> ControllerHub {
        ControllerHub(controllerProvider: { [controller] }, controllerSender: { _, _, _, _ in },
                      nativeSourceFactory: { _, _ in nil }, output: { _ in host }, inputAvailable: { _ in true },
                      releaseInputs: { _ in true }, pausedRetryDelays: [0.01, 0.01, 0.01])
    }
    private func gyroRate(_ hub: ControllerHub) {
        var gate = MotionRateGate(); gate.setRate(.gyroscope, hz: 1000)
        hub.motionGates[0] = gate
    }
    private func gyro(_ x: Float) -> MotionSample { .init(sensor: .gyroscope, x: x, y: 0, z: 0) }

    // R2 N1: an accepted ordinary gyro zero settles owed generic debt (no failure at the next
    // pause); a rejected zero or an accelerometer zero does not; same-stream pause debt stays.
    @Test func anAcceptedOrdinaryGyroZeroSettlesGenericDebt() async throws {
        let controller = GCController.withExtendedGamepad()
        let host = HostRecorder(), hub = genericHub(host, controller)
        let transport = try makeTransport()
        var failures = 0
        hub.onInputCleanupFailure(of: transport) { failures += 1 }
        hub.start(transport: transport); gyroRate(hub)
        hub.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 3))
        host.rejectMotion = true
        hub.pause()
        #expect(hub.genericZeroOwed == [0], "pause zero rejected: owed")
        hub.start(transport: transport)                  // resume before the budget runs out
        #expect(hub.genericZeroOwed == [0], "debt kept through resume")
        hub.deliverGenericMotion([gyro(0)], index: 0, nowMs: 20)
        #expect(hub.genericZeroOwed == [0], "a rejected ordinary zero does not settle it")
        host.rejectMotion = false
        hub.deliverGenericMotion([gyro(1)], index: 0, nowMs: 25)
        #expect(hub.genericZeroOwed == [0], "an accepted moving sample does not settle it")
        hub.deliverGenericMotion([.init(sensor: .accelerometer, x: 0, y: 0, z: 0)], index: 0, nowMs: 30)
        #expect(hub.genericZeroOwed == [0], "an accelerometer zero does not settle it")
        hub.deliverGenericMotion([gyro(0)], index: 0, nowMs: 40)
        #expect(host.motions.last == .init(index: 0, sensor: .gyroscope, x: 0))
        #expect(hub.genericZeroOwed.isEmpty, "the accepted ordinary zero settles it")
        host.rejectMotion = true                         // admission blocked again
        hub.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(failures == 0, "no failure for debt that no longer exists")
        hub.stop()
    }

    // QA Q4 residual: A's generic debt (its pause zero and its takeover zero both rejected) is
    // retired when B takes over directly with the same physical controller; B rejects motion
    // admission and is never failed for A's debt.
    @Test func previousStreamsGenericDebtNeverFailsAReplacement() async throws {
        let controller = GCController.withExtendedGamepad()
        let host = HostRecorder(), hub = genericHub(host, controller)
        let a = try makeTransport(), b = try makeTransport()
        var failures = [0, 0]
        hub.onInputCleanupFailure(of: a) { failures[0] += 1 }
        hub.start(transport: a); gyroRate(hub)
        hub.deliverGenericMotion([gyro(3)], index: 0, nowMs: 10)
        host.rejectMotion = true
        hub.pause()
        #expect(hub.genericZeroOwed == [0])
        hub.onInputCleanupFailure(of: b) { failures[1] += 1 }
        hub.start(transport: b)                          // direct takeover; A's zero rejected again
        #expect(host.arrivals.count == 2 && host.arrivals.last?.index == 0, "same controller, same slot on B")
        #expect(hub.genericZeroOwed.isEmpty, "A's debt retired with A")
        hub.pause()
        try await Task.sleep(for: .milliseconds(200))
        #expect(failures == [0, 0])
        hub.stop()
    }

    // R2 N2: registering a failure handler never keeps a transport alive, even if the hub never
    // started with it (startup failed before attachment).
    @Test func cleanupFailureRegistrationDoesNotRetainTheTransport() throws {
        let hub = ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                                nativeSourceFactory: { _, _ in nil }, inputAvailable: { _ in true })
        weak var released: StreamTransport?
        do {
            let transport = try makeTransport()
            released = transport
            hub.onInputCleanupFailure(of: transport) {}
            hub.stop()                                   // returns early: never started
        }
        #expect(released == nil)
    }

    // R2 F3 / R1 N1: a GameController removed during a pause is reported with the smaller mask.
    @Test func gameControllerRemovedWhilePausedIsReported() throws {
        let controller = GCController.withExtendedGamepad()
        var connected = [controller]
        let host = HostRecorder()
        var sent: [HostRecorder.Frame] = []
        let hub = ControllerHub(controllerProvider: { connected }, controllerSender: { _, index, mask, input in
            sent.append(.init(index: index, mask: mask, buttons: input.buttons.rawValue))
        }, nativeSourceFactory: { _, _ in nil }, output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        hub.pause()
        connected = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: controller)
        #expect(sent.last == .init(index: 0, mask: 0, buttons: 0), "the host hears the removal while paused")
        hub.start(transport: transport)
        hub.stop()
    }

    @Test func focusPauseKeepsAGameControllerAttachedWithNeutralStateAndHeldAdmission() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let host = HostRecorder()
        var sent: [HostRecorder.Frame] = []
        let hub = ControllerHub(controllerProvider: { [controller] }, controllerSender: { _, index, mask, input in
            sent.append(.init(index: index, mask: mask, buttons: input.buttons.rawValue))
        }, nativeSourceFactory: { _, _ in nil }, output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        #expect(host.arrivals.count == 1)
        press(pad.buttonA, 1, pad)
        #expect(sent.last?.buttons == ControllerButtons.a.rawValue)

        hub.pause()
        #expect(sent.last == .init(index: 0, mask: 1, buttons: 0), "neutral, still attached")
        let count = sent.count
        press(pad.buttonB, 1, pad)
        #expect(sent.count == count, "no gameplay input while paused")

        hub.start(transport: transport)
        #expect(host.arrivals.count == 1, "no second arrival")
        press(pad.buttonB, 1, pad)
        #expect(sent.last?.buttons == 0, "A and B were held through the pause")
        press(pad.buttonA, 0, pad)
        press(pad.buttonA, 1, pad)
        #expect(sent.last?.buttons == ControllerButtons.a.rawValue)
        #expect(!sent.contains { $0.mask == 0 })
        hub.stop()
    }

    private func press(_ button: GCControllerButtonInput, _ value: Float, _ pad: GCExtendedGamepad) {
        let callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; button.setValue(value); pad.valueChangedHandler = callback
        callback?(pad, button)
    }

    // MARK: Helpers

    private func drainMain() async {
        // Native events hop to the main queue; this runs after every one already enqueued.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func report(pressed: Bool = false) throws -> SteamControllerReport {
        var bytes = [UInt8](repeating: 0, count: 46)
        bytes[0] = 0x45
        if pressed {
            bytes[2] = 1          // a face button
            bytes[5] = 0x02       // left pad touch
            bytes[19] = 0x40
        }
        return try #require(bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
    }

    private func makeTransport() throws -> StreamTransport {
        let configuration = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        return try StreamTransport(configuration: configuration,
            callbacks: .init(setup: { _ in true }, video: { _ in true }, event: { _ in }))
    }
}

private final class FakeNativeSource: NativeSteamControllerSource, @unchecked Sendable {
    struct Rate: Equatable { var sensor: MotionSensor; var hz: UInt16 }
    var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    var starts = 0, stops = 0
    var rates: [Rate] = []
    /// The last report per link, as a real source caches it.
    var cached: [UInt64: SteamControllerReport] = [:]
    func send(_ event: NativeSteamControllerEvent) {
        if case .input(let id, let report) = event { cached[id] = report }
        publish?(event)
    }
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func rumble(id: UInt64, low: UInt16, high: UInt16) {}
    func haptic(id: UInt64, report: [UInt8]) {}
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {}
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) { rates.append(.init(sensor: sensor, hz: hz)) }
    var resumes: [UInt64] = []
    func resumeInput(epoch: UInt64) {
        resumes.append(epoch)
        for (id, report) in cached.sorted(by: { $0.key < $1.key }) { publish?(.baseline(id, report, epoch: epoch)) }
    }
}

private final class HostRecorder: SteamControllerOutput {
    struct Arrival: Equatable { var index: UInt8, mask: UInt16, type: UInt8, capabilities: UInt16 }
    struct Frame: Equatable { var index: UInt8, mask: UInt16, buttons: UInt32 }
    struct Touch: Equatable { var index, phase, pad: UInt8 }
    struct Motion: Equatable { var index: UInt8, sensor: MotionSensor, x: Float }
    var arrivals: [Arrival] = [], frames: [Frame] = [], touches: [Touch] = [], motions: [Motion] = []
    var sticks: [Int16] = []
    var batteries = 0
    var rejectMotion = false
    func controllerArrival(index: UInt8, activeMask: UInt16, type: UInt8, buttons: UInt32, capabilities: UInt16) -> Bool {
        arrivals.append(.init(index: index, mask: activeMask, type: type, capabilities: capabilities)); return true
    }
    func controller(index: UInt8, activeMask: UInt16, buttons: UInt32, leftTrigger: UInt8, rightTrigger: UInt8,
                    leftX: Int16, leftY: Int16, rightX: Int16, rightY: Int16) {
        frames.append(.init(index: index, mask: activeMask, buttons: buttons)); sticks.append(leftX)
    }
    func controllerTouch(index: UInt8, phase: UInt8, pad: UInt8, finger: UInt32, x: Float, y: Float, pressure: Float) -> Bool {
        touches.append(.init(index: index, phase: phase, pad: pad)); return true
    }
    func controllerMotion(index: UInt8, sensor: MotionSensor, x: Float, y: Float, z: Float) -> Bool {
        guard !rejectMotion else { return false }
        motions.append(.init(index: index, sensor: sensor, x: x)); return true
    }
    func controllerBattery(index: UInt8, state: ControllerBatteryState, percent: UInt8?) -> Bool { batteries += 1; return true }
    func steamControllerAttributes(index: UInt8, _ attributes: SteamControllerAttributes) -> Bool { true }
}

// MARK: Resume baseline through real native sources (R2 C1, QA Q2/Q3)

/// A native source made of a real publication gate: the BLE link (both platforms) or the Mac
/// HID reader. The shim only stands in for the platform manager (start/stop) and keeps the
/// source's own serial queue.
private protocol BaselineDevice: AnyObject {
    var source: any NativeSteamControllerSource { get }
    func attach(_ publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void)
    /// One 0x45 control report (46 bytes with its ID), delivered on the source queue.
    func send(_ report: [UInt8])
    func flush()
}

private final class SourceShim: NativeSteamControllerSource, @unchecked Sendable {
    let resume: (UInt64) -> Void
    var resumes: [UInt64] = []
    init(resume: @escaping (UInt64) -> Void) { self.resume = resume }
    func start() {}
    func stop() {}
    func rumble(id: UInt64, low: UInt16, high: UInt16) {}
    func haptic(id: UInt64, report: [UInt8]) {}
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {}
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {}
    func resumeInput(epoch: UInt64) { resumes.append(epoch); resume(epoch) }
}

private final class NullGATT: SteamControllerGATT {
    func writeFeature(_ bytes: [UInt8]) {}
    func readFeature() {}
    func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool { true }
}

private final class BLEDevice: BaselineDevice, @unchecked Sendable {
    let queue = DispatchQueue(label: "test.ble-source")
    let gatt = NullGATT()
    var link: SteamControllerBLELink?
    var now: TimeInterval = 0
    lazy var shim = SourceShim { [unowned self] epoch in self.queue.async { self.link?.resumeInput(epoch: epoch) } }
    var source: any NativeSteamControllerSource { shim }
    func attach(_ publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) {
        queue.sync { link = SteamControllerBLELink(connectionID: 7, gatt: gatt, now: 0, publish: publish) }
    }
    func send(_ report: [UInt8]) {
        queue.async { [self] in now += 0.004; link?.notified(reportID: 0x45, payload: Array(report.dropFirst()), now: now) }
    }
    func flush() { queue.sync {} }
}

#if os(macOS)
import IOKit.hid
private final class MacDevice: BaselineDevice, @unchecked Sendable {
    var reader: MacSteamControllerReader?
    var now: TimeInterval = 0
    lazy var shim = SourceShim { [unowned self] epoch in self.reader?.resumeInput(epoch: epoch) }
    var source: any NativeSteamControllerSource { shim }
    func attach(_ publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) {
        let reader = MacSteamControllerReader(publish: publish)
        MacSteamControllerReader.queue.sync {
            reader.matched(.init(id: 1, product: 0x1304, reopen: { kIOReturnSuccess }, write: { _, _ in kIOReturnSuccess }),
                           status: kIOReturnSuccess, now: 0)
        }
        self.reader = reader
    }
    func send(_ report: [UInt8]) {
        MacSteamControllerReader.queue.async { [self] in
            now += 0.004
            report.withUnsafeBufferPointer { reader?.receive(id: 1, reportID: 0x45, bytes: $0, now: now) }
        }
    }
    func flush() { MacSteamControllerReader.queue.sync {} }
}
#endif

@Suite(.serialized) @MainActor struct ControllerResumeBaselineTests {
    private static var devices: [() -> any BaselineDevice] {
        #if os(macOS)
        [{ BLEDevice() }, { MacDevice() }]
        #else
        [{ BLEDevice() }]
        #endif
    }

    private struct Rig {
        let hub: ControllerHub, host: HostRecorder, device: any BaselineDevice, transport: StreamTransport
        var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    }

    private func rig(_ make: () -> any BaselineDevice) throws -> Rig {
        let host = HostRecorder(), device = make()
        let box = PublishBox()
        let hub = ControllerHub(controllerProvider: { [] }, controllerSender: { _, _, _, _ in },
                                nativeSourceFactory: { _, publish in device.attach(publish); box.publish = publish; return device.source },
                                output: { _ in host }, inputAvailable: { _ in true })
        let transport = try makeTransport()
        hub.start(transport: transport)
        return Rig(hub: hub, host: host, device: device, transport: transport, publish: box.publish)
    }

    private func settle(_ device: any BaselineDevice) async {
        device.flush()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    // Controls: a face button, B, a left-pad contact and a deflected left stick.
    private static let a = 1, b = 2, pad = 4, stick = 8
    private func report(_ controls: Int = 0) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: 46)
        r[0] = 0x45
        if controls & Self.a != 0 { r[2] |= 0x01 }
        if controls & Self.b != 0 { r[2] |= 0x02 }
        if controls & Self.pad != 0 { r[5] |= 0x02; r[19] = 0x40 }
        if controls & Self.stick != 0 { r[11] = 0x40 }
        return r
    }
    /// The host button bits the face button maps to.
    private var aBits: UInt32 {
        report(Self.a).withUnsafeBufferPointer(SteamControllerReport.init(bytes:))!.state.buttons.rawValue
    }
    private func pressedFrames(_ host: HostRecorder, after count: Int) -> [HostRecorder.Frame] {
        host.frames.dropFirst(count).filter { $0.buttons != 0 }
    }

    // R2 C1 / QA Q2: neutral → pause/resume → the unchanged neutral is deduplicated by the source
    // → the first new press is delivered exactly once.
    @Test func firstNewPressAfterNeutralResumeIsDeliveredOnce() async throws {
        for make in Self.devices {
            let r = try rig(make)
            r.device.send(report()); await settle(r.device)
            #expect(r.host.arrivals.count == 1)
            r.hub.pause(); r.hub.start(transport: r.transport)
            await settle(r.device); await settle(r.device)
            r.device.send(report()); await settle(r.device)        // unchanged: not republished
            let before = r.host.frames.count
            r.device.send(report(Self.a)); await settle(r.device)
            #expect(pressedFrames(r.host, after: before).count == 1, "\(type(of: r.device)): first press delivered once")
            r.device.send(report()); await settle(r.device)
            #expect(r.host.frames.last?.buttons == 0)
            #expect(r.host.arrivals.count == 1, "same attachment")
            r.hub.stop()
        }
    }

    // A control held through the pause stays suppressed until released and pressed again; pads
    // and analog likewise, and fresh transitions afterwards are delivered.
    @Test func controlsHeldThroughThePauseWaitForRelease() async throws {
        for make in Self.devices {
            let r = try rig(make)
            r.device.send(report()); r.device.send(report(Self.a | Self.pad | Self.stick)); await settle(r.device)
            #expect(r.host.frames.last?.buttons != 0 && r.host.touches.last?.phase == 1)
            r.hub.pause(); r.hub.start(transport: r.transport)
            await settle(r.device); await settle(r.device)
            let frames = r.host.frames.count, touches = r.host.touches.count
            r.device.send(report(Self.a | Self.pad | Self.stick | Self.b)); await settle(r.device)
            #expect(r.host.frames.dropFirst(frames).allSatisfy { $0.buttons & aBits == 0 }, "held A filtered")
            #expect(r.host.frames.dropFirst(frames).contains { $0.buttons != 0 }, "fresh B delivered")
            #expect(r.host.sticks.dropFirst(frames).allSatisfy { $0 == 0 }, "held stick filtered")
            #expect(r.host.touches.count == touches, "held pad contact filtered")
            r.device.send(report()); await settle(r.device)
            let again = r.host.frames.count, touchesAgain = r.host.touches.count
            r.device.send(report(Self.a | Self.pad | Self.stick)); await settle(r.device)
            #expect(r.host.frames.dropFirst(again).contains { $0.buttons & aBits != 0 }, "re-pressed A delivered")
            #expect(r.host.sticks.dropFirst(again).contains { $0 != 0 }, "fresh stick delivered")
            #expect(r.host.touches.dropFirst(touchesAgain).first?.phase == 1, "fresh pad contact delivered")
            r.hub.stop()
        }
    }

    // A press and release queued before and during the pause cannot leak after a fast resume.
    @Test func inputQueuedAroundAFastResumeDoesNotLeak() async throws {
        for make in Self.devices {
            let r = try rig(make)
            r.device.send(report()); await settle(r.device)
            let before = r.host.frames.count
            r.device.send(report(Self.a))                       // queued before the pause
            r.hub.pause()
            r.device.send(report(Self.a | Self.b)); r.device.send(report())   // during the pause
            r.hub.start(transport: r.transport)                 // resume before anything drains
            await settle(r.device); await settle(r.device)
            #expect(pressedFrames(r.host, after: before).isEmpty, "\(type(of: r.device)): nothing leaked")
            r.device.send(report(Self.a)); await settle(r.device)
            #expect(pressedFrames(r.host, after: before).count == 1, "the next new press counts")
            r.hub.stop()
        }
    }

    // QA Q3: no slot existed at the pause. A stale neutral arriving after resume attaches the
    // controller (presence is lifecycle) but cannot admit controls held now.
    @Test func staleInitialReportCannotAdmitCurrentlyHeldControls() async throws {
        for make in Self.devices {
            let r = try rig(make)
            r.device.send(report()); r.device.flush()           // first report published, not yet on main
            r.hub.pause()
            r.device.send(report(Self.a | Self.pad | Self.stick)); r.device.flush()   // held during the pause
            r.hub.start(transport: r.transport)
            await settle(r.device); await settle(r.device); await settle(r.device)
            #expect(r.host.arrivals.count == 1, "\(type(of: r.device)): attached")
            #expect(r.host.frames.allSatisfy { $0.buttons == 0 } && r.host.sticks.allSatisfy { $0 == 0 }, "held controls not admitted")
            #expect(r.host.touches.allSatisfy { $0.phase != 1 })
            r.device.send(report(Self.a | Self.pad | Self.stick | Self.b)); await settle(r.device)
            #expect(r.host.frames.allSatisfy { $0.buttons & aBits == 0 } && r.host.sticks.allSatisfy { $0 == 0 })
            r.device.send(report()); r.device.send(report(Self.a)); await settle(r.device)
            #expect(r.host.frames.last.map { $0.buttons & aBits != 0 } == true, "released and pressed again")
            r.hub.stop()
        }
    }

    // A baseline from an earlier resume, delivered after a second pause/resume, cannot seed the
    // newer admission: only the exact requested epoch counts.
    @Test func olderBaselineCannotSeedANewerResume() async throws {
        let r = try rig { BLEDevice() }
        let device = r.device as! BLEDevice
        r.device.send(report()); await settle(r.device)
        r.hub.pause(); r.hub.start(transport: r.transport)      // resume 1: baseline (neutral) requested
        device.flush()                                          // published, still queued for main
        r.hub.pause()
        r.device.send(report(Self.a)); device.flush()           // A held during the second pause
        r.hub.start(transport: r.transport)                     // resume 2: baseline (A held)
        await settle(r.device); await settle(r.device)
        #expect(device.shim.resumes.count == 2 && device.shim.resumes[0] != device.shim.resumes[1])
        let before = r.host.frames.count
        r.device.send(report(Self.a | Self.b)); await settle(r.device)
        let pressed = pressedFrames(r.host, after: before)
        #expect(pressed.count == 1 && pressed[0].buttons & aBits == 0, "A stays held: the neutral baseline of resume 1 was not used")
        r.hub.stop()
    }

    // A baseline for a removed link, or delivered after the stream stopped, attaches nothing.
    @Test func lateBaselinesAfterRemovalReplacementOrStopAreIgnored() async throws {
        let r = try rig { BLEDevice() }
        let publish = try #require(r.publish)
        let neutral = try #require(report().withUnsafeBufferPointer(SteamControllerReport.init(bytes:)))
        r.device.send(report()); await settle(r.device)
        r.hub.pause()
        publish(.removed(7))                                    // removed while a baseline is pending
        r.hub.start(transport: r.transport)
        await settle(r.device); await settle(r.device)
        let device = r.device as! BLEDevice
        let epoch = try #require(device.shim.resumes.last)
        publish(.baseline(7, neutral, epoch: epoch))            // late baseline for the removed link
        await settle(r.device)
        #expect(r.host.arrivals.count == 1 && r.host.frames.last?.mask == 0, "not resurrected")
        // Replacement: a new connection id attaches normally.
        publish(.connected(8, NativeSteamControllerLink(transport: .bluetooth)))
        publish(.input(8, neutral))
        await settle(r.device)
        #expect(r.host.arrivals.count == 2)
        publish(.baseline(7, neutral, epoch: epoch)); await settle(r.device)
        #expect(r.host.arrivals.count == 2)
        // After stop and a new stream, the old capture's baseline is ignored.
        r.hub.stop()
        let next = try makeTransport()
        r.hub.start(transport: next)
        publish(.connected(9, NativeSteamControllerLink(transport: .bluetooth)))
        publish(.baseline(9, neutral, epoch: epoch)); await settle(r.device)
        #expect(r.host.arrivals.count == 2, "old capture retired")
        r.hub.stop()
    }

    private func makeTransport() throws -> StreamTransport {
        let configuration = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        return try StreamTransport(configuration: configuration,
            callbacks: .init(setup: { _ in true }, video: { _ in true }, event: { _ in }))
    }
}

private final class PublishBox: @unchecked Sendable {
    var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
}
