import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Lifecycle, provenance and ownership boundaries of a DualSense's native link, through the real
/// manager and public session with injected links. No test opens, reads or writes a device.
@Suite(.serialized) @MainActor struct DualSenseNativeRepairTests {
    typealias Program = DualSenseHID.TriggerProgram
    static let click = Program(mode: 0x02, parameters: [0x50, 0xA0, 0, 0, 0, 0, 0, 0, 0, 0])!

    private func began(_ finger: UInt32, _ x: Float, _ y: Float) -> ControllerTouch {
        ControllerTouch(phase: .began, surface: 0, finger: finger, x: x, y: y, pressure: 1)
    }
    private func moved(_ finger: UInt32, _ x: Float, _ y: Float) -> ControllerTouch {
        ControllerTouch(phase: .moved, surface: 0, finger: finger, x: x, y: y, pressure: 1)
    }
    private func ended(_ finger: UInt32) -> ControllerTouch {
        ControllerTouch(phase: .ended, surface: 0, finger: finger, x: 0, y: 0, pressure: 0)
    }
    private func drainMain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func manager(_ view: GCController, _ link: any DualSenseNativeLink,
                         lab: OutputRecorder? = nil) -> ControllerManager {
        let manager = ControllerManager(controllerProvider: { [view] }, neutralizationRetryDelays: [60])
        manager.lightOutputs = { _ in nil }
        manager.triggerOutputs = { lab?.triggers(for: $0) }
        manager.dualSenseLinks = { controller, _ in controller === view ? .linked(link) : .notApplicable }
        return manager
    }

    // MARK: Touch baseline and provenance

    /// Nothing says what is down when the link opens: its first report is the baseline.
    @Test func theFirstReportIsTheBaselineAndAHeldFingerWaitsForItsLift() {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink(), sink = RecordingSink()
        let session = manager(view, link).begin(sink: sink)
        link.touch([0: .init(x: 0, y: 0)])
        link.touch([0: .init(x: 1, y: 0)])
        link.touch([:])
        #expect(sink.touches.isEmpty, "held at the baseline, moved, lifted: never begun")
        link.touch([0: .init(x: 1, y: 1)])
        #expect(sink.touches.map(\.touch) == [began(0, 1, 1)])
        session.end()
    }

    /// Publication numbers as the real link assigns them: a delivery published before the
    /// pause cannot begin after the resume, and a fresh touch after the resume is not swallowed
    /// (the link publishes only changes, so no neutral report follows the resume).
    @Test func aNumberedLinksPrePauseDeliveryIsRetiredButAFreshTouchAfterResumeBegins() async {
        let view = DualSenseView(touchSurfaces: false), link = NumberedDualSenseLink(), sink = RecordingSink()
        let session = manager(view, link).begin(sink: sink)
        link.publish([:]); link.flush()
        link.publish([0: .init(x: 0.5, y: 0.5)])
        session.pause(); session.resume()
        link.flush()
        #expect(sink.touches.isEmpty, "published before the pause: part of the resumed baseline, held")
        link.publish([:]); link.flush()
        link.publish([0: .init(x: 0.25, y: 0.25)]); link.flush()
        #expect(sink.touches.map(\.touch) == [began(0, 0.25, 0.25)])
        session.end()
    }

    @Test func aGesturePublishedDuringThePauseIsRetiredAndTheNextTouchBegins() {
        let view = DualSenseView(touchSurfaces: false), link = NumberedDualSenseLink(), sink = RecordingSink()
        let session = manager(view, link).begin(sink: sink)
        link.publish([:]); link.flush()
        session.pause()
        link.publish([0: .init(x: 0.5, y: 0.5)])
        link.publish([:])
        session.resume()
        link.flush()
        #expect(sink.touches.isEmpty)
        link.publish([1: .init(x: 0.75, y: 0.5)]); link.flush()
        #expect(sink.touches.map(\.touch) == [began(1, 0.75, 0.5)], "the resumed baseline was known to be neutral")
        session.end()
    }

    /// The arrival call is client code: a finger that lands while it runs is down when the
    /// arrival is accepted, so it is held, not begun, when its delivery arrives afterwards.
    @Test func aFingerPublishedWhileTheArrivalRunsIsHeldAtAcceptance() {
        let view = DualSenseView(touchSurfaces: false), link = NumberedDualSenseLink(), sink = RecordingSink()
        link.publish([:])
        sink.onArrival = { link.publish([0: .init(x: 0.5, y: 0.5)]) }
        let session = manager(view, link).begin(sink: sink)
        #expect(sink.arrivals.count == 1)
        link.flush()
        #expect(sink.touches.isEmpty, "down at acceptance: held")
        link.publish([:]); link.publish([1: .init(x: 0.25, y: 0.75)]); link.flush()
        #expect(sink.touches.map(\.touch) == [began(1, 0.25, 0.75)])
        session.end()
    }

    @Test func aTypedWeaponOfStrengthZeroTurnsTheNativeTriggerOff() {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager(view, link, lab: lab).begin(sink: RecordingSink())
        let zero = AdaptiveTriggerEffect.weapon(start: 3.0 / 9, end: 6.0 / 9, strength: 0)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: zero)) == .accepted(.nativeDualSense))
        #expect(link.writes == [.init(left: nil, right: .off)])
        #expect(lab.triggerLog.isEmpty)
        session.end()
        #expect(link.log == ["write - 05", "close"], "off engaged nothing, so nothing more is written")
    }

    @Test func publicationsAreNumberedInOrderOnlyWhenTheContactsChange() {
        let publisher = DualSenseTouchPublisher()
        let absent = DualSenseHID.TouchRecord(present: false, trackingID: 0, x: 0, y: 0)
        #expect(publisher.snapshot() == .init(publication: 0, contacts: nil))
        #expect(publisher.publish([absent, absent]).map(\.publication) == [1])
        #expect(publisher.publish([absent, absent]).isEmpty, "unchanged")
        let first = DualSenseHID.TouchRecord(present: true, trackingID: 4, x: 0, y: 0)
        let replacement = DualSenseHID.TouchRecord(present: true, trackingID: 5, x: 1919, y: 1079)
        _ = publisher.publish([first, absent])
        let replaced = publisher.publish([replacement, absent])
        #expect(replaced.map(\.publication) == [3, 4])
        #expect(replaced.map(\.contacts) == [[:], [0: .init(x: 1, y: 1)]])
        #expect(publisher.snapshot() == .init(publication: 4, contacts: [0: .init(x: 1, y: 1)]))
    }

    // MARK: Touch identity across a refused end

    @Test func aReplacedFingersRefusedEndIsDeliveredBeforeTheNewContactBegins() {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink(), sink = RecordingSink()
        let manager = manager(view, link)
        let session = manager.begin(sink: sink)
        link.touch([:])
        link.touch([0: .init(x: 0, y: 0)])
        sink.touchResult = .blocked
        link.touch([:]); link.touch([0: .init(x: 1, y: 1)])
        sink.touchResult = .accepted
        manager.retryNeutralization()
        #expect(sink.touches.map(\.touch) == [began(0, 0, 0), ended(0), began(0, 1, 1)])
        #expect(manager.touchOwed.isEmpty)
        session.end()
    }

    /// The same boundary when the new finger lands where the old one was: the host holds the
    /// same position, but not the same contact.
    @Test func aReplacementAtTheSamePositionStillEndsTheOldContact() {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink(), sink = RecordingSink()
        let manager = manager(view, link)
        let session = manager.begin(sink: sink)
        link.touch([:])
        link.touch([0: .init(x: 0.5, y: 0.5)])
        sink.touchResult = .blocked
        link.touch([:]); link.touch([0: .init(x: 0.5, y: 0.5)])
        #expect(manager.touchOwed == [0])
        sink.touchResult = .accepted
        manager.retryNeutralization()
        #expect(sink.touches.map(\.touch) == [began(0, 0.5, 0.5), ended(0), began(0, 0.5, 0.5)])
        session.end()
    }

    // MARK: Removal and close ownership

    @Test func aRemovalWhoseContactEndReplacesTheSessionLeavesTheReplacementsLink() throws {
        let view = DualSenseView(touchSurfaces: false), old = FakeDualSenseLink(), new = FakeDualSenseLink()
        var current = old
        let manager = ControllerManager(controllerProvider: { [view] }, neutralizationRetryDelays: [60])
        let lab = OutputRecorder(lit: [], triggered: [view])
        manager.triggerOutputs = { lab.triggers(for: $0) }
        manager.dualSenseLinks = { _, _ in .linked(current) }
        let oldSink = RecordingSink(), newSink = RecordingSink()
        let first = manager.begin(sink: oldSink)
        old.touch([:]); old.touch([0: .init(x: 0.5, y: 0.5)])
        var next: ControllerSession?
        oldSink.onTouch = { touch in
            guard touch.phase == .ended, next == nil else { return }
            current = new
            next = manager.begin(sink: newSink)
        }
        old.remove()
        let replacement = try #require(next)
        #expect(old.log == ["close"])
        #expect(new.log.isEmpty, "the old removal cannot close the new session's link")
        #expect(replacement.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil)) == .accepted(.nativeDualSense))
        #expect(lab.triggerLog.isEmpty)
        new.touch([:]); new.touch([1: .init(x: 0.75, y: 0.5)])
        #expect(newSink.touches.map(\.touch) == [began(1, 0.75, 0.5)])
        #expect(first.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil)) == .ended)
        replacement.end()
    }

    @Test func aLinkClosedByItsRemovalOrDepartureIsPartOfTheEndingSessionsCleanup() async {
        for departure in [false, true] {
            let view = DualSenseView(touchSurfaces: false), link = DeferredCloseLink()
            let connected = Box<[GCController]>([view])
            let manager = ControllerManager(controllerProvider: { connected.value }, neutralizationRetryDelays: [60])
            manager.dualSenseLinks = { _, _ in .linked(link) }
            let session = manager.begin(sink: RecordingSink())
            if departure {
                connected.value = []
                NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: view)
            } else {
                link.onRemoved?()
            }
            #expect(link.closeCalls == 1)
            session.end()
            #expect(!session.isQuiescent, departure ? "departure" : "removal")
            link.finishClose()
            await drainMain()
            #expect(session.isQuiescent, departure ? "departure" : "removal")
        }
    }

    // MARK: One trigger owner for both feedback APIs

    @Test func typedEffectsOnALinkedSlotGoToTheLinkAsFactoryBlocks() throws {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager(view, link, lab: lab).begin(sink: RecordingSink())
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: Self.click, right: nil)) == .accepted(.nativeDualSense))
        let full = AdaptiveTriggerEffect.feedback(strengths: [Float](repeating: 1, count: 10))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: full, right: nil)) == .accepted(.nativeDualSense))
        let block = try #require(Program(full))
        #expect(link.writes.last == .init(left: block, right: nil), "only the side given; the other stays")
        #expect(lab.triggerLog.isEmpty, "never a second writer")
        let unheld = AdaptiveTriggerEffect.weapon(start: 0.05, end: 0.5, strength: 1)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: unheld)) == .unsupported)
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: .feedback(strengths: [2]), right: nil)) == .invalid)
        #expect(link.writes.count == 2, "a refused or invalid effect writes nothing")
        session.end()
        #expect(link.log.suffix(2) == ["write 05 05", "close"], "what the link engaged is turned off")
    }

    @Test func afterARefusedWriteBothAPIsUseGameController() {
        let view = DualSenseView(touchSurfaces: false), link = FakeDualSenseLink()
        let lab = OutputRecorder(lit: [], triggered: [view])
        let session = manager(view, link, lab: lab).begin(sink: RecordingSink())
        link.onOutputFailure?(-1)
        let full = AdaptiveTriggerEffect.feedback(strengths: [Float](repeating: 1, count: 10))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: full, right: nil)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .dualSenseTriggers(left: nil, right: Self.click)) == .accepted(.gameController))
        #expect(link.writes.isEmpty)
        session.end()
    }
}

/// A link that numbers its publications as the real one does, holding each delivery until
/// `flush` as the real link's main-queue hop does. Its snapshot is the latest publication.
@MainActor final class NumberedDualSenseLink: DualSenseNativeLink {
    let readsTouch = true
    let transport: DualSenseHID.Transport = .usb
    var onTouch: (@MainActor (TouchContacts) -> Void)?
    var onOutputFailure: (@MainActor (Int32) -> Void)?
    var onRemoved: (@MainActor () -> Void)?
    private(set) var deliveringPublication: UInt64?
    private var latest = DualSenseTouchSnapshot(publication: 0, contacts: nil)
    private var queued: [(UInt64, TouchContacts)] = []
    private var closed = false

    func publish(_ contacts: TouchContacts) {
        latest = .init(publication: latest.publication + 1, contacts: contacts)
        queued.append((latest.publication, contacts))
    }
    func flush() {
        let pending = queued; queued = []
        for (publication, contacts) in pending where !closed {
            deliveringPublication = publication
            onTouch?(contacts)
            deliveringPublication = nil
        }
    }
    func touchSnapshot() -> DualSenseTouchSnapshot? { latest }
    func writeTriggers(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?) {}
    func close(completion: @escaping @Sendable () -> Void) {
        closed = true
        onTouch = nil; onOutputFailure = nil; onRemoved = nil
        completion()
    }
}

/// A link whose close completes only when the test says so.
@MainActor final class DeferredCloseLink: DualSenseNativeLink {
    let readsTouch = true
    let transport: DualSenseHID.Transport = .bluetooth
    var onTouch: (@MainActor (TouchContacts) -> Void)?
    var onOutputFailure: (@MainActor (Int32) -> Void)?
    var onRemoved: (@MainActor () -> Void)?
    private(set) var closeCalls = 0
    private var completions: [@Sendable () -> Void] = []

    func writeTriggers(left: DualSenseHID.TriggerProgram?, right: DualSenseHID.TriggerProgram?) {}
    func close(completion: @escaping @Sendable () -> Void) {
        closeCalls += 1
        onTouch = nil; onOutputFailure = nil; onRemoved = nil
        completions.append(completion)
    }
    func finishClose() {
        let pending = completions; completions = []
        for completion in pending { completion() }
    }
}
