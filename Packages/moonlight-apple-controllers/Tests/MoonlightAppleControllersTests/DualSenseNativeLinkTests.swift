import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// A DualSense with its own HID link beside the GameController view, through the real manager
/// and public session. The link is a recording fake injected through the manager's seam: no
/// test here opens, reads or writes a device, and nothing shows what a physical controller does.
@Suite(.serialized) @MainActor struct DualSenseNativeLinkTests {
    typealias Program = DualSenseHID.TriggerProgram
    static let click = Program(mode: 0x02, parameters: [0x50, 0xA0, 0, 0, 0, 0, 0, 0, 0, 0])!
    static let stiff = Program(mode: 0x01, parameters: [0x00, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0])!
    static let buzz = Program(mode: 0x26, parameters: [0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0x00, 0x00, 0x28, 0x00])!
    static let touchpadClick: UInt32 = 0x100000

    @MainActor final class Harness {
        let manager: ControllerManager
        let sink = RecordingSink()
        let lab: OutputRecorder
        var events: [ControllerManager.Event] = []
        var linkRequests = 0
        init(_ connected: @escaping @MainActor () -> [GCController], links: [GCController: FakeDualSenseLink],
             triggered: [GCController], unmatched: Int? = nil) {
            lab = OutputRecorder(lit: [], triggered: triggered)
            manager = ControllerManager(controllerProvider: connected, neutralizationRetryDelays: [5])
            manager.triggerOutputs = { [lab] in lab.triggers(for: $0) }
            manager.dualSenseLinks = { [unowned self] controller, _ in
                linkRequests += 1
                if let link = links.first(where: { $0.key === controller })?.value { return .linked(link) }
                if let unmatched, controller.extendedGamepad is GCDualSenseGamepad { return .unmatched(candidates: unmatched) }
                return .notApplicable
            }
            manager.onEvent = { [unowned self] in events.append($0) }
        }
        var nativeStatuses: [DualSenseNativeStatus] {
            events.compactMap { if case .dualSenseNative(_, let status) = $0 { status } else { nil } }
        }
    }

    private func press(_ view: DualSenseView, _ value: Float) {
        let pad = view.pad, callback = pad.valueChangedHandler
        pad.valueChangedHandler = nil; pad.touchpadButton.setValue(value); pad.valueChangedHandler = callback
        callback?(pad, pad.touchpadButton)
    }

    private func began(_ finger: UInt32, _ x: Float, _ y: Float) -> ControllerTouch {
        ControllerTouch(phase: .began, surface: 0, finger: finger, x: x, y: y, pressure: 1)
    }
    private func moved(_ finger: UInt32, _ x: Float, _ y: Float) -> ControllerTouch {
        ControllerTouch(phase: .moved, surface: 0, finger: finger, x: x, y: y, pressure: 1)
    }
    private func ended(_ finger: UInt32) -> ControllerTouch {
        ControllerTouch(phase: .ended, surface: 0, finger: finger, x: 0, y: 0, pressure: 0)
    }

    // MARK: Arrival

    /// The framework's DualSense lists no touch surface with contact state; its own interface
    /// supplies one, so the host is told about the touchpad.
    @Test func aLinkedDualSenseArrivesWithItsTouchSurface() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        let arrival = try #require(h.sink.arrivals.first)
        #expect(arrival.device.route == .gameController, "one controller, one slot, one route")
        #expect(arrival.device.features.isSuperset(of: [.touchSurface, .adaptiveTriggers]))
        #expect(arrival.presentation.touch == .separatePads)
        #expect(arrival.device.buttons.rawValue & Self.touchpadClick == Self.touchpadClick)
        #expect(h.nativeStatuses == [.bound(.bluetooth)])
        #expect(h.sink.arrivals.count == 1)
        session.end()
    }

    @Test func anUnmatchedDualSenseStaysOnGameControllerAndSaysSo() throws {
        let view = DualSenseView(touchSurfaces: false)
        let h = Harness({ [view] }, links: [:], triggered: [view], unmatched: 2)
        let session = h.manager.begin(sink: h.sink)
        #expect(!(try #require(h.sink.arrivals.first)).device.features.contains(.touchSurface))
        #expect(h.nativeStatuses == [.unmatched(candidates: 2)])
        session.end()
    }

    // MARK: Touch

    @Test func contactsFromTheInterfaceBeginMoveAndEnd() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [])
        let session = h.manager.begin(sink: h.sink)
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([0: .init(x: 0.25, y: 0.5)])
        link.touch([0: .init(x: 0.25, y: 0.5), 1: .init(x: 1, y: 0)])
        link.touch([0: .init(x: 0.5, y: 0.5), 1: .init(x: 1, y: 0)])
        link.touch([1: .init(x: 1, y: 0)])
        link.touch([:])
        #expect(h.sink.touches.map(\.touch) == [began(0, 0.25, 0.5), began(1, 1, 0), moved(0, 0.5, 0.5), ended(0), ended(1)])
        #expect(h.sink.touches.allSatisfy { $0.slot == 0 })
        session.end()
    }

    /// The click is the GameController button; contacts are the interface's. Neither stands in
    /// for the other.
    @Test func theClickAndTheContactsTravelSeparately() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [])
        let session = h.manager.begin(sink: h.sink)
        press(view, 1)
        #expect(h.sink.frames.last?.state.buttons.rawValue == Self.touchpadClick)
        #expect(h.sink.touches.isEmpty, "a click is not a contact")
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([0: .init(x: 0.5, y: 0.5)])
        press(view, 0)
        #expect(h.sink.frames.last?.state.buttons.rawValue == 0)
        #expect(h.sink.touches.map(\.touch) == [began(0, 0.5, 0.5)], "a contact is not a click")
        session.end()
    }

    @Test func pauseEndsContactsAndResumeFiltersFingersStillDown() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [])
        let session = h.manager.begin(sink: h.sink)
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([0: .init(x: 0.5, y: 0.5)])
        session.pause()
        #expect(h.sink.touches.last?.touch == ended(0))
        let count = h.sink.touches.count
        link.touch([0: .init(x: 0.6, y: 0.5), 1: .init(x: 0.1, y: 0.1)])
        #expect(h.sink.touches.count == count, "nothing while paused")
        session.resume()
        link.touch([0: .init(x: 0.7, y: 0.5), 1: .init(x: 0.2, y: 0.1)])
        #expect(h.sink.touches.count == count, "fingers down across the pause stay filtered")
        link.touch([:])
        link.touch([0: .init(x: 0.3, y: 0.3)])
        #expect(h.sink.touches.suffix(1).map(\.touch) == [began(0, 0.3, 0.3)])
        session.end()
        #expect(h.sink.touches.last?.touch == ended(0), "the final releases end it")
    }

    @Test func aRefusedContactEndStaysOwed() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [])
        let session = h.manager.begin(sink: h.sink)
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([0: .init(x: 0.5, y: 0.5)])
        h.sink.touchResult = .blocked
        link.touch([:])
        #expect(h.manager.touchOwed == [0])
        h.sink.touchResult = .accepted
        h.manager.retryNeutralization()
        #expect(h.manager.touchOwed.isEmpty)
        #expect(h.sink.touches.map(\.touch.phase) == [.began, .ended])
        session.end()
    }

    @Test func anInterfaceThatGoesAwayEndsItsContactsAndIsClosed() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([1: .init(x: 0.5, y: 0.5)])
        link.remove()
        #expect(h.sink.touches.last?.touch == ended(1))
        #expect(h.nativeStatuses.last == .removed)
        #expect(link.log == ["close"])
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.stiff, right: nil)) == .accepted(.gameController),
                "the GameController route keeps the controller")
        session.end()
    }

    // MARK: Triggers

    /// The tester's blocks reach the controller byte for byte, Click included, and GameController
    /// never sets the triggers of a linked controller.
    @Test func hostBlocksAreWrittenExactlyThroughTheLink() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: Self.click)) == .accepted(.nativeDualSense))
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: nil, right: Self.buzz)) == .accepted(.nativeDualSense))
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: .off, right: nil)) == .accepted(.nativeDualSense))
        #expect(link.writes == [.init(left: Self.click, right: Self.click), .init(left: nil, right: Self.buzz),
                                .init(left: .off, right: nil)])
        #expect(h.lab.triggerLog.isEmpty)
        session.end()
    }

    @Test func pauseTurnsOffOnlyWhatTheLinkEngagedAndOffStillApplies() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        _ = session.feedback(slot: 0, .dualSenseTriggers(left: Self.stiff, right: nil))
        session.pause()
        #expect(link.writes.last == .init(left: .off, right: .off), "resistance does not outlast focus")
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil)) == .paused)
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: .off, right: nil)) == .accepted(.nativeDualSense))
        #expect(link.writes.count == 3)
        session.resume()
        _ = session.feedback(slot: 0, .dualSenseTriggers(left: nil, right: Self.buzz))
        session.end()
        #expect(Array(link.log.suffix(2)) == ["write 05 05", "close"], "off before the interface closes")
        #expect(h.lab.triggerLog.isEmpty, "GameController's triggers were never touched")
    }

    @Test func anIdleLinkIsClosedWithoutAWrite() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        session.pause(); session.resume()
        session.end()
        #expect(link.log == ["close"], "nothing engaged, nothing to stop")
    }

    @Test func aDepartingControllersTriggersAreTurnedOffBeforeItsLinkCloses() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let connected = Box<[GCController]>([view])
        let h = Harness({ connected.value }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        let attachment = try #require(session.attachment(slot: 0))
        _ = session.feedback(to: attachment, .dualSenseTriggers(left: nil, right: Self.click))
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([0: .init(x: 0.5, y: 0.5)])
        connected.value = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
        #expect(link.log == ["write - 02", "write 05 05", "close"])
        #expect(h.sink.touches.last?.touch == ended(0))
        #expect(session.feedback(to: attachment, .dualSenseTriggers(left: Self.click, right: nil)) == .detached)
        session.end()
        #expect(link.log.count == 3, "closed once")
    }

    /// A refused write is visible, and later effects take the GameController route, decoded
    /// there: Stiff as full feedback, and Click (no evidenced equivalent) as off.
    @Test func aFailedWriteIsReportedAndLaterEffectsUseGameController() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [view] }, links: [view: link], triggered: [view])
        let session = h.manager.begin(sink: h.sink)
        _ = session.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil))
        link.onOutputFailure?(Int32(bitPattern: 0xE000_02C0))
        #expect(h.nativeStatuses.last == .outputFailed(code: Int32(bitPattern: 0xE000_02C0)))
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.stiff, right: Self.click)) == .accepted(.gameController))
        let full = AdaptiveTriggerEffect.feedback(strengths: [Float](repeating: 1, count: 10))
        #expect(h.lab.triggerLog == ["0 left \(full)", "0 right off"])
        #expect(link.writes.count == 1)
        session.end()
    }

    /// Without a link every block is decoded for GameController as before: Stiff and Buzz play,
    /// and Click turns that trigger off rather than leaving an older effect.
    @Test func withoutALinkBlocksAreDecodedForGameController() throws {
        let view = DualSenseView(touchSurfaces: false)
        let h = Harness({ [view] }, links: [:], triggered: [view], unmatched: 0)
        let session = h.manager.begin(sink: h.sink)
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.stiff, right: Self.buzz)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil)) == .accepted(.gameController))
        let full = AdaptiveTriggerEffect.feedback(strengths: [Float](repeating: 1, count: 10))
        let buzz = AdaptiveTriggerEffect.vibration(amplitudes: [Float](repeating: 1, count: 10), frequency: Float(40) / 255)
        #expect(h.lab.triggerLog == ["0 left \(full)", "0 right \(buzz)", "0 left off"])
        session.end()
    }

    // MARK: Sessions and other controllers

    @Test func anEndedSessionsLinkIsClosedAndTheNextSessionLinksAgain() throws {
        let view = DualSenseView(touchSurfaces: false), first = FakeDualSenseLink(), second = FakeDualSenseLink()
        let links = Box<[GCController: FakeDualSenseLink]>([view: first])
        let lab = OutputRecorder(lit: [], triggered: [])
        let manager = ControllerManager(controllerProvider: { [view] }, neutralizationRetryDelays: [5])
        manager.triggerOutputs = { lab.triggers(for: $0) }
        manager.dualSenseLinks = { controller, _ in links.value[controller].map { .linked($0) } ?? .notApplicable }
        let sink = RecordingSink()
        let session = manager.begin(sink: sink)
        session.end()
        #expect(first.log == ["close"])
        links.value = [view: second]
        let next = manager.begin(sink: RecordingSink())
        first.touch([0: .init(x: 0.5, y: 0.5)])
        #expect(sink.touches.isEmpty, "a closed link delivers nothing")
        _ = next.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil))
        #expect(second.writes == [.init(left: Self.click, right: nil)])
        #expect(first.writes.isEmpty)
        next.end()
    }

    @Test func anXboxControllerBesideItIsUntouched() throws {
        let xbox = XboxView(share: false), dualSense = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let h = Harness({ [xbox, dualSense] }, links: [dualSense: link], triggered: [dualSense])
        let session = h.manager.begin(sink: h.sink)
        let slot = try #require(h.sink.arrivals.first { $0.device.kind == .dualSense }).slot
        let xboxArrival = try #require(h.sink.arrivals.first { $0.device.kind == .xbox })
        #expect(!xboxArrival.device.features.contains(.touchSurface))
        #expect(session.feedback(slot: Int(xboxArrival.slot), .dualSenseTriggers(left: Self.click, right: nil)) == .unsupported)
        link.touch([:]) // The interface's first report: no finger is down.
        link.touch([0: .init(x: 0.5, y: 0.5)])
        #expect(h.sink.touches.map(\.slot) == [slot])
        #expect(link.writes.isEmpty)
        #expect(h.nativeStatuses == [.bound(.bluetooth)])
        session.end()
    }
}

/// A value a test changes after a provider captured it.
@MainActor final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// A DualSense HID link that records what the manager asks of it. Closing it stops its
/// callbacks, as the real link does.
@MainActor final class FakeDualSenseLink: DualSenseNativeLink {
    struct Write: Equatable { var left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram? }
    var readsTouch = true
    let transport: DualSenseHID.Transport = .bluetooth
    var onTouch: (@MainActor (TouchContacts) -> Void)?
    var onOutputFailure: (@MainActor (Int32) -> Void)?
    var onRemoved: (@MainActor () -> Void)?
    var writes: [Write] = []
    var log: [String] = []
    private(set) var closed = false

    func writeTriggers(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?) {
        guard !closed else { log.append("write after close"); return }
        writes.append(Write(left: left, right: right))
        func mode(_ program: DualSenseHID.TriggerProgram?) -> String { program.map { String(format: "%02X", $0.mode) } ?? "-" }
        log.append("write \(mode(left)) \(mode(right))")
    }

    func close(completion: @escaping @Sendable () -> Void) {
        if !closed { log.append("close") }
        closed = true
        onTouch = nil; onOutputFailure = nil; onRemoved = nil
        completion()
    }

    func touch(_ contacts: TouchContacts) { onTouch?(contacts) }
    func remove() { onRemoved?() }
}

