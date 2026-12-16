#if canImport(GameController)
import Foundation
import GameController
import CoreHaptics
import MoonlightControllerCore

/// Owns this process's controller routes: GameController views and, during a session, one native
/// Steam Controller source. One explicitly owned instance coordinates on the main actor; each
/// native source keeps its own serial queue.
///
/// Creating a manager does nothing else: controllers are observed once local input or a session
/// begins, and a native source (and any permission it needs) starts only when the session's
/// transport is ready.
///
/// Outside a session, or while it is paused, sampled input goes to the local input handler (for
/// example, menu navigation). A session has exclusive priority while it admits input.
@MainActor public final class ControllerManager {
    /// Input delivered outside an admitting session.
    public enum LocalInput: Sendable, Equatable {
        /// The controller at this slot was registered (or local admission was reset); these
        /// controls are held now.
        case attached(ControllerInputState)
        case changed(ControllerInputState)
        /// The controller left this slot.
        case removed
    }

    /// Lifecycle facts for the client's own presentation and diagnostics. Never input values.
    public enum Event: Sendable, Equatable {
        /// The sink accepted this controller's arrival at `slot`.
        case attached(slot: UInt8, ControllerDevice, ControllerAttachment)
        /// The attachment left `slot`; the slot may be reused by another attachment.
        case removed(slot: UInt8, ControllerAttachment)
        case nativeAccessDenied(inputMonitoringGranted: Bool)
        case nativeAccessRestored
        /// CoreHaptics refused `route` for the controller at `slot`, with this error code. The
        /// next route is tried on a fresh engine.
        case hapticsFailed(slot: UInt8, route: HapticRoute, code: Int)
        /// Effects for the controller at `slot` now play through `route`. Reported only when it
        /// changes.
        case hapticsRoute(slot: UInt8, HapticRoute)
        /// The DualSense at `slot` was or was not tied to its own HID interface, or that link
        /// failed or went away. Reported once per controller per session, and on each change.
        case dualSenseNative(slot: UInt8, DualSenseNativeStatus)
    }

    public typealias NativeSourceFactory = @MainActor (@escaping @Sendable (NativeSteamControllerEvent) -> Void)
        -> (any NativeSteamControllerSource)?
    public typealias PresentationPolicy = @MainActor (ControllerDevice) -> ControllerPresentation

    private let controllerProvider: @MainActor () -> [GCController]
    private let retryDelays: [Double]
    /// Lifecycle facts. Called on the main actor, after the manager's own state is updated.
    public var onEvent: (@MainActor (Event) -> Void)?

    // Routes shared by local input and a session.
    private var controllers: [Int: GCController] = [:]
    private var observers: [NSObjectProtocol] = []
    private var handlerQueues: [Int: DispatchQueue] = [:]
    private var gesturePreferences: [ObjectIdentifier: (GCControllerElement, GCControllerElement.SystemGestureState)] = [:]
    /// Advanced whenever callbacks are reinstalled; a callback from an older generation is dropped.
    public private(set) var generation: UInt64 = 0
    private var localHandler: (@MainActor (Int, LocalInput) -> Void)?
    private var localSeeded: Set<Int> = []

    // The current session.
    private var session: ControllerSession?
    private var sink: SessionSink?
    private var presentation: PresentationPolicy = { .complete($0) }
    private var nativeSourceFactory: NativeSourceFactory = { _ in nil }
    /// Input admission is paused (focus loss); every controller stays attached to the session.
    public private(set) var paused = false
    /// Input admission epoch, advanced at every pause and resume. Native events carry the epoch
    /// current when the source published them; gameplay input and motion from another epoch
    /// are dropped, so nothing captured before a pause (or during it) reaches the game after a
    /// resume. Lifecycle and metadata events are not epoch-bound.
    private let inputEpoch = InputEpoch()
    private var captureID = UUID()
    private var reader: (any NativeSteamControllerSource)?
    private var claimingSteam = false
    /// The current session's native source has not started yet, or has started and may still
    /// claim a Steam Controller. Until it does, reports that it cannot (access denied, or no
    /// source), or `nativeClaimWindow` passes after it starts, a Steam Controller's GameController view keeps its slot for
    /// local input but is not announced: the host would otherwise create a virtual controller
    /// from the view (without the native route's Steam capabilities) and replace it moments
    /// later, and software on the host that enumerated the first one may keep it.
    private var awaitingNativeClaim = false
    private let nativeClaimWindow: TimeInterval
    /// Steam Controller views that connected while the native source was running, each held for
    /// `nativeClaimWindow` from its connection for the same reason.
    private var steamViewsAwaitingClaim: Set<ObjectIdentifier> = []
    private func heldForNativeClaim(_ index: Int) -> Bool {
        guard let controller = controllers[index], GameControllerDevices.isSteamController(controller) else { return false }
        return awaitingNativeClaim || steamViewsAwaitingClaim.contains(ObjectIdentifier(controller))
    }
    private func holdForNativeClaim(_ controller: GCController) {
        let view = ObjectIdentifier(controller), id = captureID
        steamViewsAwaitingClaim.insert(view)
        DispatchQueue.main.asyncAfter(deadline: .now() + nativeClaimWindow) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.captureID == id, self.steamViewsAwaitingClaim.remove(view) != nil,
                      self.session != nil else { return }
                self.operation { self.refresh(resetAdmission: false) }
            }
        }
    }
    /// The current session's native slots: its client's ledger is their only owner.
    private var steamSlots: [UInt64: NativeSteamSlot] { sink?.ledger.native ?? [:] }
    // Per-connection facts that can arrive before the slot is claimed.
    private var steamLinks: [UInt64: NativeSteamControllerLink] = [:]
    private var steamMetadata = NativeArrivalMetadata()
    /// Native links whose arrival the sink did not take, with their last report, for the retry.
    private var nativeArrivalOwed: [UInt64: SteamControllerReport] = [:]
    /// Native links whose arrival the sink called unsupported; not offered again while connected.
    private var nativeArrivalRefused: Set<UInt64> = []
    /// GameController slots whose arrival the current client accepted (from its ledger). Only
    /// these are in a mask or receive events.
    private var announced: Set<Int> { sink.map { Set($0.ledger.generic.keys) } ?? [] }
    /// GameController slots whose arrival the sink did not take (retried) or refused (not retried).
    private var arrivalOwed: Set<Int> = []
    private var arrivalRefused: Set<Int> = []
    private func genericAttachment(_ index: Int) -> ControllerAttachment? { sink?.ledger.generic[index]?.attachment }
    /// GameController slots whose last gyro sample the current host accepted was moving: it
    /// integrates that rate until it accepts a zero. Read from the client's ledger, its only
    /// record. Internal for tests.
    var hostGyroMoving: Set<Int> { sink.map { Set($0.ledger.generic.filter(\.value.gyroMoving).keys) } ?? [] }
    private func hostMoving(_ index: Int) -> Bool { sink?.ledger.generic[index]?.gyroMoving == true }
    /// Each GameController slot's device and presentation. Internal for tests.
    var genericDevices: [Int: (ControllerDevice, ControllerPresentation)] = [:]
    /// The latest admitted state of each GameController slot: what the host should hold.
    private var lastAdmitted: [Int: ControllerInputState] = [:]
    // Generic GameController sensors: host-requested rates, delivered gyro, sensors we activated.
    var motionGates: [Int: MotionRateGate] = [:]
    /// Sensors this manager turned on, by the exact instance.
    private var activatedMotion = ManualSensorOwnership<GCMotion>()
    private var lastBattery: [Int: SteamControllerBattery] = [:]
    private var batteryTask: Task<Void, Never>?
    /// Haptic engines and running effects, by slot and actuator locality.
    private var engines: [Int: [GCHapticsLocality: any HapticOutput]] = [:]
    private var players: [Int: [GCHapticsLocality: any HapticEffect]] = [:]
    /// What each controller's haptics taught this manager, by that exact controller: the route
    /// each actuator last played on (where its next request starts), the route most recently
    /// learned on any of them (only a starting hint for an actuator not yet known: it is not
    /// evidence about another actuator's routes), and the actuators that refused every route
    /// (asked nothing more). Kept across sessions while the controller stays connected, never
    /// inherited by another controller in its slot. The controller is held, so its identity
    /// cannot be reused while its knowledge is kept.
    private var hapticKnowledge: [ObjectIdentifier: HapticKnowledge] = [:]
    private struct HapticKnowledge {
        let controller: GCController
        var route: HapticRoute?
        var working: [GCHapticsLocality: HapticRoute] = [:]
        var exhausted: Set<GCHapticsLocality> = []
    }
    /// Each GameController slot's admitted touch contacts and the filter for contacts held at
    /// admission. What the host holds is in the client's ledger.
    private var latestTouch: [Int: TouchContacts] = [:]
    private var touchAdmission: [Int: TouchSurface.Admission] = [:]
    /// GameController slots whose host-held contacts differ from what it should hold after a
    /// refused touch event. Internal for tests.
    var touchOwed: Set<Int> = []
    /// Fingers whose contact ended while the host still holds it (its end was refused or not yet
    /// offered). The host is given that end before the same finger number begins or moves again,
    /// so a later contact is never drawn as a continuation of the ended one.
    private var touchEndOwed: [Int: Set<UInt32>] = [:]
    /// Lights this route colored, with each controller's own color to give back.
    private var lightRestore: [Int: (output: any LightOutput, rgb: [Float])] = [:]
    /// Slots whose adaptive triggers this route set to an effect other than off.
    private var triggersEngaged: Set<Int> = []
    /// A controller's light and adaptive triggers; replaced only by tests.
    var lightOutputs: @MainActor (GCController) -> (any LightOutput)? = { $0.light }
    var triggerOutputs: @MainActor (GCController) -> (left: any AdaptiveTriggerOutput, right: any AdaptiveTriggerOutput)? = {
        guard let pad = $0.extendedGamepad as? GCDualSenseGamepad else { return nil }
        return (pad.leftTrigger, pad.rightTrigger)
    }
    /// What became of tying a GameController DualSense to its own HID interface.
    enum DualSenseLinking {
        case linked(any DualSenseNativeLink)
        case unmatched(candidates: Int)
        case openFailed(code: Int32)
        /// Not a DualSense, or no native interface on this platform.
        case notApplicable
    }
    /// Ties a session's DualSense view to its own HID interface. Off unless the client opts in
    /// (`platformDualSenseHID`), so a manager built with injected views never reaches a real
    /// device; replaced only by tests.
    var dualSenseLinks: @MainActor (_ controller: GCController, _ connected: [GCController]) -> DualSenseLinking = { _, _ in .notApplicable }

    /// The platform's DualSense HID links: macOS opens the interface without seizing it; other
    /// platforms have none, and the GameController route serves the controller.
    static func platformDualSenseLinks(_ controller: GCController, _ connected: [GCController]) -> DualSenseLinking {
#if os(macOS)
        guard MacDualSenseHID.isDualSense(controller) else { return .notApplicable }
        switch MacDualSenseHID.link(for: controller, connected: connected) {
        case .linked(let link): return .linked(link)
        case .unmatched(let candidates): return .unmatched(candidates: candidates)
        case .openFailed(let code): return .openFailed(code: code)
        }
#else
        return .notApplicable
#endif
    }
    /// A GameController slot's DualSense HID link for the current session, with the view it
    /// belongs to, its latest contacts and its own trigger ownership.
    private struct DualSenseBinding {
        let link: any DualSenseNativeLink
        let controller: GCController
        /// The link's contacts as of this binding's latest epoch (its start, or the latest
        /// admission reset); nil until an authoritative report says, which is then the baseline:
        /// contacts it shows are held, not fresh.
        var contacts: TouchContacts?
        /// Deliveries the link numbered at or below this were published before the epoch began;
        /// their effect is already in `contacts`, so they are not delivered again.
        var publishedBefore: UInt64 = 0
        /// Set by a refused write: later trigger effects use the GameController route.
        var outputFailed = false
        /// This route wrote an effect other than off through the link.
        var triggersEngaged = false
    }
    private var dualSense: [Int: DualSenseBinding] = [:]
    /// Views whose link was attempted in this session, so each is tried (and reported) once.
    private var dualSenseTried: Set<ObjectIdentifier> = []
    /// Makes one actuator's engine; replaced only by tests.
    var hapticOutputs: @MainActor (GCDeviceHaptics, GCHapticsLocality) -> (any HapticOutput)? = {
        $0.createEngine(withLocality: $1)
    }
    private var streamAdmission: [Int: ControllerInputState.Admission] = [:]

    /// Gyro zeros a generic controller owes because the sink did not accept them; owned
    /// independently of the host's requested rates and the motion dedup caches. Whether the
    /// host integrates a moving rate is its client's ledger fact (`hostGyroMoving`).
    var genericZeroOwed: Set<Int> = []
    /// Advanced by every admission change: pause, resume, and every refresh of the routes
    /// (begin, end, hotplug). An operation whose client call returns after one of them offers
    /// nothing more from before it; what it already learned is recorded first.
    private var phase: UInt64 = 0
    /// Arrivals being offered right now, by controller (GameController) or connection (native),
    /// and the native slots they hold. A nested refresh or retry neither offers them again nor
    /// gives their slot away, so one accepted arrival commits exactly one attachment.
    private var arrivalsInFlight: Set<ObjectIdentifier> = []
    private var nativeArrivalsInFlight: Set<UInt64> = []
    private var reservedSlots: Set<Int> = []

    // Non-reentrant delivery. Client code (the sink, `onEvent`, the local handler and the
    // source factory) is never called while another client call is running. Whatever the
    // client does from inside a call (pause, resume, end, begin, a rate request, a retry, a
    // hotplug) changes admission and ownership at once; the deliveries it needs wait until the
    // outermost operation has recorded its own result, and are then offered from current state.
    private var operationDepth = 0
    private var calloutDepth = 0
    /// A nested change happened or a delivery waited: settle once the operation unwinds.
    fileprivate var flushPending = false
    private var obligationsNoted = false
    /// Ended sessions' final releases, each for its own client, in order.
    private var pendingTerminal: [() -> Void] = []
    /// Departed controllers whose first delivery is still to come, in order: the local handler's
    /// removal, then (for the client that held it) the departure its ledger owns.
    private var pendingDepartures: [Departure] = []
    private struct Departure {
        let index: Int
        let seeded: Bool
        let host: HostDeparture?
        weak var owner: SessionSink?
    }
    /// Manager-local work (local seeding, local removals) continues on a later main-actor turn.
    private var localContinuation = false
    /// How many synchronous passes settle what nested changes left, before the bounded retry
    /// takes over. A client that re-enters from every call cannot spin the main actor.
    private static let settlePasses = 4
    /// Slots whose current state the sink did not accept: a GameController slot's latest state
    /// (neutral while paused), or the removal of a slot that left. Any later accepted state
    /// for the slot settles it. A native slot also owes its own pending delivery.
    var stateOwed: Set<Int> = []
    /// The client's own release was not accepted (while paused).
    private var releaseOwed = false
    private var retryTask: Task<Void, Never>?
    private var retryRun: UInt64 = 0

    /// - Parameters:
    ///   - controllerProvider: the GameController views to consider (tests inject their own).
    ///   - neutralizationRetryDelays: the bounded retry of owed delivery; after the last attempt
    ///     the sink hears `inputCleanupFailed` once if something is still owed.
    ///   - platformDualSenseHID: during a session, hold a DualSense's own HID interface beside
    ///     its GameController view, for exact trigger effects and touch contacts (macOS; ignored
    ///     elsewhere). Only for a client whose views are the system's own controllers.
    public init(controllerProvider: @escaping @MainActor () -> [GCController] = { GCController.controllers() },
                neutralizationRetryDelays: [Double] = [0.05, 0.1, 0.2, 0.4, 0.8, 1, 1, 1, 1, 1],
                nativeClaimWindow: TimeInterval = 2,
                platformDualSenseHID: Bool = false) {
        self.controllerProvider = controllerProvider
        self.retryDelays = neutralizationRetryDelays
        self.nativeClaimWindow = nativeClaimWindow
        if platformDualSenseHID { dualSenseLinks = Self.platformDualSenseLinks }
    }

    // MARK: Operations and client calls

    /// Runs one manager operation. Called from inside a client call, it is nested: its state
    /// changes apply now and its deliveries wait. The outermost operation settles them after it
    /// has recorded everything it learned, so cleanup always follows the result it supersedes.
    private func operation<T>(marksNested: Bool = true, _ body: () -> T) -> T {
        if calloutDepth > 0, marksNested { flushPending = true }
        operationDepth += 1
        let result = body()
        operationDepth -= 1
        if operationDepth == 0 { settle() }
        return result
    }

    /// One call into client code. The sink's own calls go through `SessionSink`.
    private func callout<T>(_ body: () -> T) -> T {
        calloutDepth += 1
        defer { calloutDepth -= 1 }
        return body()
    }

    /// Whether a sink delivery must wait: a client call is running.
    fileprivate func deferringDelivery() -> Bool {
        guard calloutDepth > 0 else { return false }
        flushPending = true
        return true
    }

    fileprivate func clientCall<T>(_ body: () -> T) -> T { callout(body) }

    private func emit(_ event: Event) {
        guard let onEvent else { return }
        callout { onEvent(event) }
    }

    /// After the outermost operation: ended sessions' final releases (each for its own
    /// client, built from its ledger now), then departures, local seeding and everything owed,
    /// offered from current state. Bounded: whatever the host is still owed after a few passes
    /// goes to the timed retry, and unfinished local work to a later main-actor turn. A
    /// delivery that only waited is not a rejection and starts no retry by itself.
    private func settle() {
        operationDepth += 1
        var passes = 0, settled = false
        while true {
            if !pendingTerminal.isEmpty {
                pendingTerminal.removeFirst()()
                continue
            }
            guard flushPending, passes < Self.settlePasses else { break }
            flushPending = false
            passes += 1
            settled = true
            if localHandler != nil { seedLocalInput() }
            offerOwed()
        }
        flushPending = false
        operationDepth -= 1
        if localWorkPending { continueLocalWork() }
        if admissionCanResume { continueAdmission() }
        if settled || obligationsNoted {
            obligationsNoted = false
            startRetryIfOwed()
        }
    }

    /// Work the settling passes left that no retry owns: a departure still to be delivered
    /// (its local removal, or its first delivery), or a handler registered from its own
    /// callbacks still to be seeded.
    private var localWorkPending: Bool {
        !pendingDepartures.isEmpty
            || localHandler != nil && controllers.contains { !localSeeded.contains($0.key) && $0.value.extendedGamepad != nil }
    }

    /// One coalesced continuation for local work, on a later main-actor turn: it finishes for
    /// the handler registered then (a superseded or cleared handler is never called), bounded
    /// per turn like any settle, and independent of the host's retry and its failure budget.
    private func continueLocalWork() {
        guard !localContinuation else { return }
        localContinuation = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.localContinuation = false
            self.operation(marksNested: false) {
                self.deliverDepartures()
                if self.localHandler != nil { self.seedLocalInput() }
            }
        }
    }

    /// A connected controller the last refresh had no free slot for, and the slots in use when
    /// it was turned away. Only settling contact debt frees a slot without a controller event
    /// (which refreshes by itself), so admission resumes once the slots in use have changed.
    private var admissionWaiting: UInt16?
    private var admissionContinuation = false

    private var admissionCanResume: Bool {
        guard let waiting = admissionWaiting, !observers.isEmpty else { return false }
        let used = occupiedMask
        return used != waiting && used & 0xF != 0xF
    }

    /// One coalesced continuation on a later main-actor turn: the refresh a connect
    /// notification runs, so it reads the provider again (a controller that left is not
    /// admitted) and admits through the current session's ordinary arrival path.
    private func continueAdmission() {
        guard !admissionContinuation else { return }
        admissionContinuation = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.admissionContinuation = false
            guard self.admissionCanResume else { return }
            self.operation { self.refresh(resetAdmission: false) }
        }
    }

    // MARK: Local input

    /// Sets (or clears, with nil) the handler for input outside an admitting session. `reset`
    /// re-announces every controller as `.attached` with what it holds now.
    public func setLocalInputHandler(_ handler: (@MainActor (Int, LocalInput) -> Void)?, reset: Bool = false) {
        operation { setLocalHandler(handler, reset: reset) }
    }

    private func setLocalHandler(_ handler: (@MainActor (Int, LocalInput) -> Void)?, reset: Bool) {
        localHandler = handler
        if handler == nil {
            localSeeded = []
            if session == nil { deactivate() }
            return
        }
        observeControllers()
        if session == nil { refresh(resetAdmission: reset) } else { seedLocalInput() }
    }

    /// During a session (refreshes happen only at its lifecycle changes), a newly set handler
    /// learns what each registered controller holds now.
    private func seedLocalInput() {
        guard !deferringDelivery() else { return }
        let callbackGeneration = generation
        for (index, controller) in controllers.sorted(by: { $0.key < $1.key }) where !localSeeded.contains(index) {
            guard let localHandler, generation == callbackGeneration, let pad = controller.extendedGamepad else { continue }
            localSeeded.insert(index)
            callout { localHandler(index, .attached(ExtendedGamepadInput.state(pad))) }
        }
    }

    /// Whether sampled input currently goes to the local handler.
    public var deliversLocalInput: Bool { localHandler != nil && (session == nil || paused) }

    // MARK: Session

    /// Begins a session for `sink`, ending any current one first. Native input starts at
    /// `ControllerSession.transportReady()`.
    public func begin(sink: any ControllerSink, presentation: @escaping PresentationPolicy = { .complete($0) },
                      nativeSource: @escaping NativeSourceFactory = { _ in nil }) -> ControllerSession {
        operation { beginSession(sink: sink, presentation: presentation, nativeSource: nativeSource) }
    }

    private func beginSession(sink: any ControllerSink, presentation: @escaping PresentationPolicy,
                              nativeSource: @escaping NativeSourceFactory) -> ControllerSession {
        // The previous session's controllers keep their routes (and slots) for the next one. A
        // callback during its final releases may itself begin a session; that one ends too.
        while let previous = session { end(previous, keepRoutes: true) }
        paused = false
        retireCallbacks()
        let session = ControllerSession(manager: self)
        self.session = session
        self.sink = SessionSink(sink, manager: self)
        self.presentation = presentation
        self.nativeSourceFactory = nativeSource
        resetSessionState()
        stopHaptics()
        observeControllers()
        // Native input starts at `transportReady()`; until its source has had the chance to
        // claim a Steam Controller, that controller's GameController view is not announced.
        awaitingNativeClaim = true
        refresh(resetAdmission: true)
        return session
    }

    func isCurrent(_ session: ControllerSession) -> Bool { self.session === session }

    func transportReady(_ session: ControllerSession) {
        operation { startNativeSource(session) }
    }

    private func startNativeSource(_ session: ControllerSession) {
        guard isCurrent(session), !session.requestedNativeSource else { return }
        session.requestedNativeSource = true
        // A window can acquire its input route before its transport finishes connecting.
        if controllers.keys.contains(where: { !announced.contains($0) }) {
            refresh(resetAdmission: false)
            guard isCurrent(session) else { return }
        }
        let id = captureID
        let epoch = inputEpoch
        let factory = nativeSourceFactory
        // The session owns whatever source the factory returns from before it runs: if the
        // factory ends the session, the session is not quiescent until that source has stopped.
        session.beginCleanup()
        let reader = callout {
            factory { [weak self] event in
                let published = epoch.value
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.captureID == id else { return }
                    self.operation { self.handleSteam(event, epoch: published) }
                }
            }
        }
        // The factory is client code: a session it ended never starts the source, but stops it
        // and waits for its completion like any source it owned.
        guard let reader else {
            session.cleanupFinished()
            if isCurrent(session) { endNativeClaimWindow() }
            return
        }
        guard isCurrent(session), captureID == id else {
            reader.stop { [weak session] in DispatchQueue.main.async { session?.cleanupFinished() } }
            return
        }
        self.reader = reader
        awaitingNativeClaim = true
        DispatchQueue.main.asyncAfter(deadline: .now() + nativeClaimWindow) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.captureID == id, self.awaitingNativeClaim else { return }
                self.operation { self.endNativeClaimWindow() }
            }
        }
        reader.start()
    }

    /// Announces the Steam Controller views the native source did not claim.
    private func endNativeClaimWindow() {
        guard awaitingNativeClaim || !steamViewsAwaitingClaim.isEmpty else { return }
        awaitingNativeClaim = false; steamViewsAwaitingClaim = []
        if session != nil { refresh(resetAdmission: false) }
    }

    /// Focus loss or an in-app input pause. The session keeps every controller attached with its
    /// slot, identity, presentation and host motion requests; only input admission stops. Held
    /// controls, touches and gyro are neutralized, and callbacks queued before the pause retire.
    func pause(_ session: ControllerSession) {
        operation { pauseInput(session) }
    }

    private func pauseInput(_ session: ControllerSession) {
        guard isCurrent(session), !paused, let sink else { return }
        paused = true
        inputEpoch.advance()
        phase &+= 1
        let pausing = phase
        // Each call below is client code: it may end or replace this session, or resume it.
        // Whatever it did is newer than this pause, so the pause stops there.
        func current() -> Bool { isCurrent(session) && phase == pausing }
        stopHaptics()
        let slots = steamSlots.sorted { $0.value.index < $1.value.index }
        for (id, _) in slots {
            reader?.rumble(id: id, low: 0, high: 0)
            for stop in SteamHapticReport.stopAll { reader?.haptic(id: id, report: stop) }
        }
        for (_, slot) in slots {
            _ = slot.pause(sink, mask: activeMask)
            guard current() else { noteObligations(); return }
        }
        for index in announced.sorted() where controllers[index] != nil {
            stopGenericGyro(index: index)
            guard current() else { noteObligations(); return }
            offerTouch(index: index)
            guard current() else { noteObligations(); return }
            offerState(index: index)
            guard current() else { noteObligations(); return }
        }
        releaseOwed = !sink.releaseHeldInput().isAccepted
        guard current() else { noteObligations(); return }
        // Reinstalls callbacks for the paused route (local input only) and gives gestures back.
        refresh(resetAdmission: false)
        noteObligations()
    }

    func resume(_ session: ControllerSession) {
        operation { resumeInput(session) }
    }

    private func resumeInput(_ session: ControllerSession) {
        guard isCurrent(session), paused else { return }
        paused = false
        releaseOwed = false
        // The bounded retry restarts for whatever is still owed when input flows again.
        retryTask?.cancel(); retryTask = nil
        inputEpoch.advance()
        phase &+= 1
        for slot in steamSlots.values { slot.resume() }
        // The source publishes each link's current report for this exact epoch, even if
        // unchanged, so the first new press after resume is not taken as held. It also forgets
        // its motion samples: the next one is sent even if unchanged, at the host's rates.
        reader?.resumeInput(epoch: inputEpoch.value)
        refresh(resetAdmission: true)
    }

    /// Ends the session. It is retired before any client code runs, so a sink callback that
    /// calls `end()` again does nothing and nothing the client does from a callback reaches this
    /// session. The native source is told to stop, every controller's final release is offered
    /// once to the client's sink (after the client call that ended it, if any, has returned and
    /// recorded its result in the client's ledger), and the session is quiescent once both the
    /// source's own completion and those final releases are done. Debt still owed ends with the session: the client releases its
    /// transport.
    func end(_ session: ControllerSession, keepRoutes: Bool = false) {
        operation { endSession(session, keepRoutes: keepRoutes) }
    }

    private func endSession(_ session: ControllerSession, keepRoutes: Bool) {
        guard isCurrent(session), let owner = sink else { return }
        self.session = nil
        session.detach()
        sink = nil
        // Admission closes now. The ledger stays with its owner: a client call still running
        // records what it learned there, and the final releases read it when they run.
        owner.retire()
        paused = false
        retryTask?.cancel(); retryTask = nil
        retireCallbacks()
        captureID = UUID()
        awaitingNativeClaim = false; steamViewsAwaitingClaim = []
        let source = reader
        reader = nil
        steamLinks = [:]; steamMetadata = NativeArrivalMetadata()
        resetSessionState()
        stopHaptics()
        restoreLights()
        for index in dualSense.keys.sorted() { unbindDualSense(index, cleanup: session) }
        dualSenseTried = []
        presentation = { .complete($0) }
        nativeSourceFactory = { _ in nil }
        // Quiescence also waits for the final releases; a source's own completion was counted
        // when the session took it. Restoration starts now; its callbacks are retired by capture.
        session.beginCleanup()
        source?.stop { [weak session] in DispatchQueue.main.async { session?.cleanupFinished() } }
        session.markEnded()
        let release: () -> Void = { [weak self] in
            if let self { self.finalReleases(owner) } else { owner.ledger.clear() }
            session.cleanupFinished()
        }
        // From inside a client call they wait until that call has returned and been recorded.
        if calloutDepth > 0 { pendingTerminal.append(release); flushPending = true } else { release() }
        // A callback above may have begun another session, which owns the routes now.
        guard self.session == nil, !keepRoutes else { return }
        if localHandler != nil { refresh(resetAdmission: true) } else { deactivate() }
    }

    /// An ended session's final releases, for its own client only, from what its ledger holds
    /// now (after every call that was running when it ended has recorded its result): the
    /// departures it still owes, each with its published `.removed`, then every native and
    /// GameController slot the client holds, each with the smaller mask. The ledger is then
    /// emptied, so its slots and client are released.
    private func finalReleases(_ owner: SessionSink) {
        let ledger = owner.ledger, client = owner.client
        var mask = ledger.mask
        callout {
            for leaving in ledger.departures {
                let bit = UInt16(1) << leaving.index
                if let slot = leaving.slot {
                    if leaving.removalOpen, mask & bit == 0 { slot.release(client, mask: mask) }
                } else {
                    if leaving.zero { _ = client.motion(slot: UInt8(leaving.index), .zero(.gyroscope)) }
                    for touch in TouchSurface.transitions(from: leaving.touchEnds, to: [:]) {
                        _ = client.touch(slot: UInt8(leaving.index), touch)
                    }
                    if leaving.removalOpen, mask & bit == 0 { _ = client.state(slot: UInt8(leaving.index), slots: mask, .neutral) }
                }
                if let attachment = leaving.attachment { emit(.removed(slot: UInt8(leaving.index), attachment)) }
            }
            for slot in ledger.native.values.sorted(by: { $0.index < $1.index }) {
                mask &= ~(1 << slot.index)
                slot.release(client, mask: mask)
            }
            for (index, exposure) in ledger.generic.sorted(by: { $0.key < $1.key }) {
                if exposure.gyroMoving { _ = client.motion(slot: UInt8(index), .zero(.gyroscope)) }
                for touch in TouchSurface.transitions(from: exposure.touches, to: [:]) { _ = client.touch(slot: UInt8(index), touch) }
                mask &= ~(1 << index)
                _ = client.state(slot: UInt8(index), slots: mask, .neutral)
            }
        }
        ledger.clear()
    }

    // MARK: Owed delivery

    var owesNeutralization: Bool {
        !stateOwed.isEmpty || !genericZeroOwed.isEmpty || !touchOwed.isEmpty || (paused && releaseOwed)
            || steamSlots.values.contains { $0.owesDelivery }
            || sink?.ledger.departures.contains { !$0.touchEnds.isEmpty } == true
    }

    /// Owed delivery plus arrivals the sink did not take and departures not yet delivered;
    /// the retry runs while any remain.
    private var retryPending: Bool {
        owesNeutralization || !arrivalOwed.isEmpty || !nativeArrivalOwed.isEmpty
            || pendingDepartures.contains { $0.host != nil && $0.owner != nil && $0.owner === sink }
    }

    /// Offers everything owed again without waiting for input, a resume or the end of the
    /// session. Returns true while delivery is still owed. From inside a client call it offers
    /// nothing itself: what is owed follows once that call has returned. Internal for tests.
    @discardableResult func retryNeutralization() -> Bool {
        operation {
            if calloutDepth == 0 { offerOwed() }
            return owesNeutralization
        }
    }

    /// Departures first, then everything owed, from current state.
    private func offerOwed() {
        deliverDepartures()
        guard let sink, retryPending else { return }
        let start = phase
        // Each call below is client code: stop if it ended, replaced, paused, resumed or
        // refreshed the session; the newer operation owns what remains.
        func current() -> Bool { self.sink === sink && phase == start }
        offerDepartedTouchEnds(sink)
        guard current() else { return }
        for index in stateOwed.sorted() {
            if let slot = steamSlots.values.first(where: { Int($0.index) == index }) {
                // Any accepted state for the slot settles its older removal.
                let earlier = sink.ledger.openRemovals(at: index)
                if slot.offerState(sink, mask: activeMask, force: true)?.isAccepted == true {
                    sink.ledger.settle(earlier)
                    if current() { stateOwed.remove(index) }
                }
            } else {
                offerState(index: index)
            }
            guard current() else { return }
        }
        for slot in steamSlots.values.sorted(by: { $0.index < $1.index }) where slot.owesDelivery {
            slot.retry(sink, mask: activeMask)
            guard current() else { return }
        }
        for index in genericZeroOwed.sorted() {
            stopGenericGyro(index: index)
            guard current() else { return }
        }
        for index in touchOwed.sorted() {
            offerTouch(index: index)
            guard current() else { return }
        }
        if paused, releaseOwed {
            releaseOwed = !sink.releaseHeldInput().isAccepted
            guard current() else { return }
        }
        for index in arrivalOwed.sorted() where controllers[index] != nil && !heldForNativeClaim(index) {
            announceGeneric(index)
            guard current() else { return }
        }
        for (id, report) in nativeArrivalOwed.sorted(by: { $0.key < $1.key }) where steamLinks[id] != nil {
            // A stored report has no current provenance: the slot waits for the current baseline.
            attachSteam(id, report, sink: sink, published: nil)
            guard current() else { return }
        }
    }

    /// Starts the bounded retry when something is owed and none is running. A running retry
    /// keeps its bound, so a stalled sink fails within it even while new rejections arrive.
    /// Inside an operation this waits until it has settled, so a delivery that only waited
    /// never starts the retry (or spends its budget) by itself.
    private func noteObligations() {
        if operationDepth > 0 { obligationsNoted = true; return }
        startRetryIfOwed()
    }

    private func startRetryIfOwed() {
        guard session != nil, retryTask == nil, retryPending else { return }
        scheduleRetry()
    }

    /// Bounded retry (about 6.5 s by default). If delivery is still owed after the last attempt,
    /// the host may keep a held control or integrate the last angular rate, so the sink hears
    /// `inputCleanupFailed` once per session. Resume, end and a new session retire it.
    private func scheduleRetry() {
        retryTask?.cancel()
        guard let session else { return }
        retryRun &+= 1
        let run = retryRun
        let delays = retryDelays
        retryTask = Task { @MainActor [weak self, weak session] in
            for delay in delays {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                guard let session, self.isCurrent(session) else { self.retryFinished(run); return }
                self.retryNeutralization()
                guard self.retryPending else { self.retryFinished(run); return }
            }
            guard !Task.isCancelled, let self else { return }
            self.retryFinished(run)
            guard let session, self.isCurrent(session), self.owesNeutralization,
                  let sink = self.sink, !session.reportedCleanupFailure else { return }
            session.reportedCleanupFailure = true
            self.operation { sink.inputCleanupFailed() }
        }
    }

    /// A finished retry clears itself, so the next obligation starts a new one.
    private func retryFinished(_ run: UInt64) {
        if retryRun == run { retryTask = nil }
    }

    /// What the host should hold for a GameController slot now: its latest admitted state
    /// while input flows, neutral while paused or once its controller left.
    private func desiredState(_ index: Int) -> ControllerInputState {
        guard !paused, controllers[index] != nil, announced.contains(index), let latest = lastAdmitted[index] else { return .neutral }
        return latest.keeping(genericDevices[index]?.1.buttons ?? ControllerButtons(rawValue: .max))
    }

    /// Offers a GameController slot's current state (a removal, with a mask that leaves it
    /// out, once its controller left). The slot is settled only if the sink accepted it and it
    /// is still what the host should hold when the call returns: a pause from inside the call
    /// (whenever the consumer took the outer state) leaves the newer neutral owed. An accepted
    /// state also settles, in the client's ledger, the removals it owed at that slot before
    /// the call, even if the call ended the session.
    private func offerState(index: Int) {
        guard let sink else { return }
        let state = desiredState(index)
        let earlier = sink.ledger.openRemovals(at: index)
        let accepted = sink.state(slot: UInt8(index), slots: activeMask, state).isAccepted
        if accepted { sink.ledger.settle(earlier) }
        guard self.sink === sink else { return }
        if accepted, desiredState(index) == state { stateOwed.remove(index) } else { stateOwed.insert(index) }
    }

    // MARK: GameController routes

    private func observeControllers() {
        guard observers.isEmpty else { return }
        for name in [NSNotification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.operation { self?.refresh(resetAdmission: false) } }
            })
        }
    }

    /// The slots the host knows: accepted GameController arrivals and native slots.
    private var activeMask: UInt16 {
        var mask = announced.reduce(UInt16(0)) { $0 | (UInt16(1) << $1) }
        for slot in steamSlots.values { mask |= UInt16(1) << slot.index }
        return mask
    }

    /// Slots in use, announced or not, including a native arrival still being offered, and
    /// slots whose departed contacts still owe the current client their ends: the wire names a
    /// contact by slot and finger only, so a later attachment there could be ended by them.
    private var occupiedMask: UInt16 {
        var mask = controllers.keys.reduce(UInt16(0)) { $0 | (UInt16(1) << $1) }
        for slot in steamSlots.values { mask |= UInt16(1) << slot.index }
        for index in reservedSlots { mask |= UInt16(1) << index }
        for leaving in sink?.ledger.departures ?? [] where !leaving.touchEnds.isEmpty {
            mask |= UInt16(1) << leaving.index
        }
        return mask
    }

    private func refresh(resetAdmission: Bool) {
        let previous = controllers
        retireCallbacks()
        // Any client call below that ends, replaces or refreshes the session advances the
        // generation; this refresh then stops and installs nothing more.
        let callbackGeneration = generation
        // Unsupported profiles do not occupy a slot. Preserve surviving slots when another
        // controller is connected or unplugged.
        let connected = controllerProvider()
        let streaming = session != nil && !paused
        let excluded = GameControllerDevices.nativelyOwned(connected, previous: previous,
                                                           nativeLinks: steamSlots.count + (claimingSteam ? 1 : 0))
        let available = connected.filter { controller in
            controller.extendedGamepad != nil && !excluded.contains { $0 === controller }
        }
        controllers = previous.filter { _, controller in available.contains { $0 === controller } }
        // Knowledge of a controller that is no longer connected (it may have left while no
        // session or menu was observing) goes with it.
        hapticKnowledge = hapticKnowledge.filter { _, known in connected.contains { $0 === known.controller } }
        if resetAdmission { streamAdmission = [:]; touchAdmission = [:]; localSeeded = [] }
        // Controllers leaving a slot (disconnect, replacement or native takeover). Their state
        // goes first, so every removal below carries the final mask; each removal is owed
        // until the sink accepts it.
        for (index, controller) in previous.sorted(by: { $0.key < $1.key }) where controllers[index] !== controller {
            // The client's exposure becomes a departure its ledger owns until delivered.
            var host: HostDeparture?
            if let sink, let exposure = sink.ledger.generic.removeValue(forKey: index) {
                stateOwed.insert(index)
                host = sink.ledger.depart(index: index, attachment: exposure.attachment,
                                          zero: genericZeroOwed.contains(index) || exposure.gyroMoving,
                                          exposure: exposure.attachment)
                host?.touchEnds = exposure.touches
            }
            arrivalOwed.remove(index); arrivalRefused.remove(index); lastAdmitted[index] = nil
            // Restore exactly the sensors this route turned on for the controller leaving this
            // slot, before the slot is reused. The host drops its motion with the smaller mask.
            activatedMotion.removeOwner(index: index)?.sensorsActive = false
            motionGates[index] = nil; lastBattery[index] = nil; genericZeroOwed.remove(index); genericDevices[index] = nil
            controller.playerIndex = .indexUnset
            streamAdmission[index] = nil
            for player in (players.removeValue(forKey: index) ?? [:]).values { player.stop() }
            for engine in (engines.removeValue(forKey: index) ?? [:]).values { engine.stop() }
            hapticKnowledge[ObjectIdentifier(controller)] = nil
            latestTouch[index] = nil; touchAdmission[index] = nil; touchOwed.remove(index); touchEndOwed[index] = nil
            releaseTriggers(index, controller); restoreLight(index)
            unbindDualSense(index, cleanup: session); dualSenseTried.remove(ObjectIdentifier(controller))
            pendingDepartures.append(Departure(index: index, seeded: localSeeded.remove(index) != nil, host: host, owner: sink))
        }
        admissionWaiting = nil
        for controller in available where !controllers.values.contains(where: { $0 === controller }) {
            guard let index = (0..<4).first(where: { occupiedMask & (1 << $0) == 0 }) else {
                admissionWaiting = occupiedMask
                break
            }
            controllers[index] = controller
            if session != nil, reader != nil, !awaitingNativeClaim, GameControllerDevices.isSteamController(controller) {
                holdForNativeClaim(controller)
            }
        }
        // Removals are lifecycle facts, already taken out of the session's state above: each
        // published attachment gets its `.removed` exactly once, even if a callback pauses,
        // resumes or refreshes. From inside a client call they wait for it to return.
        deliverDepartures()
        // A callback above that refreshed the routes installed the newer callbacks.
        guard generation == callbackGeneration else { noteObligations(); return }
        if streaming {
            // GameController owns the system Home gesture even when raw HID supplies the Steam
            // controller's state. Its physical profile may have no extended pad.
            for controller in connected where GameControllerDevices.isSteamController(controller)
                || controllers.values.contains(where: { $0 === controller }) {
                if let home = controller.physicalInputProfile.buttons[GCInputButtonHome] { claimSystemGesture(home) }
            }
        }
        for (index, controller) in controllers.sorted(by: { $0.key < $1.key }) {
            guard let pad = controller.extendedGamepad else { continue }
            if session != nil {
                bindDualSense(index, controller, connected: connected, generation: callbackGeneration)
                guard generation == callbackGeneration else { return }
            }
            controller.playerIndex = GCControllerPlayerIndex(rawValue: index) ?? .indexUnset
            handlerQueues[index] = controller.handlerQueue
            controller.handlerQueue = .main
            if streaming {
                // Request direct events only for mapped controls. The OS still arbitrates Home's
                // overlay gesture; iOS 26 can deliver a double press to the app. Forward its
                // delivered edges without another timer and restore the preference later.
                for element in ExtendedGamepadInput.gameplayElements(pad) { claimSystemGesture(element) }
            }
            let current = ExtendedGamepadInput.state(pad)
            let contacts = touchContacts(index, pad)
            if streamAdmission[index] == nil { streamAdmission[index] = .init(held: current) }
            if touchAdmission[index] == nil {
                // A new admission is a new epoch for the native contacts too.
                let contacts = startNativeTouchEpoch(index) ?? contacts
                touchAdmission[index] = .init(held: contacts)
            }
            pad.valueChangedHandler = { [weak self] pad, _ in
                // handlerQueue is explicitly main. Never retain a sink in this callback: a
                // retired callback cannot target a new session.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.receive(ExtendedGamepadInput.state(pad), touch: self.touchContacts(index, pad),
                                 index: index, generation: callbackGeneration)
                }
            }
            if let motion = GameControllerDevices.reportedMotion(controller) {
                motion.valueChangedHandler = { [weak self] motion in
                    MainActor.assumeIsolated { self?.receiveMotion(motion, index: index, generation: callbackGeneration) }
                }
            }
            if let localHandler, !localSeeded.contains(index), !deferringDelivery() {
                localSeeded.insert(index)
                callout { localHandler(index, .attached(current)) }
                guard generation == callbackGeneration else { return }
            }
            if streaming, var admission = streamAdmission[index] {
                lastAdmitted[index] = admission.admit(current)
                streamAdmission[index] = admission
            }
            if streaming, var admission = touchAdmission[index] {
                latestTouch[index] = admission.admit(touchContacts(index, pad))
                touchAdmission[index] = admission
            }
            if session != nil, !announced.contains(index), !arrivalRefused.contains(index), !heldForNativeClaim(index) {
                announceGeneric(index)
                guard generation == callbackGeneration else { return }
            } else if streaming, announced.contains(index), let latest = lastAdmitted[index] {
                send(latest, index: index)
                guard generation == callbackGeneration else { return }
            }
        }
        scheduleBatteryPolling()
        noteObligations()
    }

    /// Delivers departed attachments in order, each exactly once: the local handler's removal,
    /// then (for the session it left) a gyro zero, its removal state and `.removed`. Nothing is
    /// delivered from inside a client call; the settle that follows it does this. Whatever an
    /// ended or replaced session's client was not given here stays in its ledger and follows
    /// in that client's final releases.
    private func deliverDepartures() {
        guard !pendingDepartures.isEmpty, !deferringDelivery() else { return }
        while !pendingDepartures.isEmpty {
            let leaving = pendingDepartures.removeFirst()
            if leaving.seeded, let localHandler { callout { localHandler(leaving.index, .removed) } }
            guard let host = leaving.host, let owner = leaving.owner, owner === sink else { continue }
            // A removal is a lifecycle event: the host hears the smaller mask even while paused,
            // and even when no other controller remains to send another state.
            if host.zero {
                host.zero = false
                _ = owner.motion(slot: UInt8(leaving.index), .zero(.gyroscope))
            }
            // Each contact the client holds is owed its end until the client accepts it: an
            // accepted removal state does not say the host let go of independent contacts.
            offerTouchEnds(host, to: owner)
            if host.removalOpen, sink === owner { stateOwed.insert(leaving.index); offerState(index: leaving.index) }
            if let attachment = host.attachment, sink === owner {
                host.attachment = nil
                emit(.removed(slot: UInt8(leaving.index), attachment))
            }
            owner.ledger.prune()
        }
    }

    /// Offers a GameController slot's arrival. Only an accepted arrival attaches it: then its
    /// current state follows. A blocked or failed arrival is retried within the bounded retry;
    /// an unsupported one is not offered again while the controller stays.
    private func announceGeneric(_ index: Int) {
        guard let sink, let controller = controllers[index], let pad = controller.extendedGamepad,
              !announced.contains(index), !arrivalsInFlight.contains(ObjectIdentifier(controller)) else { return }
        let device = genericDevices[index]?.0 ?? describe(controller, pad, index: index)
        let shown = genericDevices[index]?.1 ?? presentation(device)
        genericDevices[index] = (device, shown)
        // In flight by controller: a replacement that takes this slot meanwhile is its own arrival.
        arrivalsInFlight.insert(ObjectIdentifier(controller))
        let delivery = sink.arrival(slot: UInt8(index), slots: activeMask | (1 << index), device: device, presentation: shown)
        arrivalsInFlight.remove(ObjectIdentifier(controller))
        // The arrival is lifecycle: it commits across an input pause or resume from the
        // callback, but not into an ended session or for a controller that left meanwhile.
        guard self.sink === sink, controllers[index] === controller, !announced.contains(index) else {
            // The client took an arrival that cannot attach: its ledger owes that slot's
            // removal, offered now or in its final releases once its session ended.
            if delivery.isAccepted, sink.ledger.generic[index] == nil {
                sink.ledger.depart(index: index, attachment: nil, zero: false)
                if self.sink === sink {
                    stateOwed.insert(index)
                    offerState(index: index)
                    noteObligations()
                }
            }
            return
        }
        switch delivery {
        case .accepted:
            arrivalOwed.remove(index)
            let attachment = ControllerAttachment()
            sink.ledger.generic[index] = .init(attachment: attachment)
            // What is held when the host learns of the controller stays filtered until released,
            // as for a native slot: a control pressed while the arrival waited does not jump in.
            if session != nil, streamAdmission[index] != nil {
                let held = ExtendedGamepadInput.state(pad)
                var admission = ControllerInputState.Admission(held: held)
                lastAdmitted[index] = admission.admit(held)
                streamAdmission[index] = admission
                // The arrival call is client code: the link may have published meanwhile.
                // Its current snapshot is the baseline, and earlier deliveries still queued
                // are part of it.
                let contacts = startNativeTouchEpoch(index) ?? touchContacts(index, pad)
                var touches = TouchSurface.Admission(held: contacts)
                latestTouch[index] = touches.admit(contacts)
                touchAdmission[index] = touches
            }
            emit(.attached(slot: UInt8(index), device, attachment))
            guard self.sink === sink, announced.contains(index) else { return }
            sendBattery(index: index, force: true)
            guard self.sink === sink else { return }
            if !paused, let latest = lastAdmitted[index] { send(latest, index: index) }
        case .unsupported:
            arrivalOwed.remove(index)
            arrivalRefused.insert(index)
        case .blocked, .failed:
            arrivalOwed.insert(index)
        }
    }

    private func receiveMotion(_ motion: GCMotion, index: Int, generation callbackGeneration: UInt64) {
        guard callbackGeneration == generation else { return }
        deliverGenericMotion([
            GameControllerSensors.accelerometer(x: motion.acceleration.x, y: motion.acceleration.y, z: motion.acceleration.z),
            GameControllerSensors.gyroscope(x: motion.rotationRate.x, y: motion.rotationRate.y, z: motion.rotationRate.z)],
            index: index, nowMs: UInt64(ProcessInfo.processInfo.systemUptime * 1000))
    }

    /// One GameController motion callback's samples, after the generation check. Internal for
    /// tests (a GCMotion cannot be constructed there).
    ///
    /// What the host accepted is recorded first: a moving gyro sample means the host integrates
    /// that rate (`hostGyroMoving`) until it accepts a zero. A sample the sink did not accept is
    /// forgotten by the gate (dedup only), so the next one is offered even if unchanged; that
    /// never erases what the host holds. A rejected gyro zero is owed while the host moves.
    ///
    /// The gate is used in place, so a rate the callback requested is never overwritten. An
    /// accepted moving gyro settles an older owed zero only while the gyro is still admitted
    /// when the call returns; after a pause or gyro stop from inside the call, the zero is owed
    /// and follows once this operation has settled. A pause, resume or refresh from inside the
    /// call also drops the rest of the batch.
    func deliverGenericMotion(_ samples: [MotionSample], index: Int, nowMs: UInt64) {
        operation { offerGenericMotion(samples, index: index, nowMs: nowMs) }
    }

    private func offerGenericMotion(_ samples: [MotionSample], index: Int, nowMs: UInt64) {
        guard !paused, let sink, let attachment = genericAttachment(index),
              let (device, shown) = genericDevices[index], shown.motion, device.features.contains(.motion),
              motionGates[index] != nil else { return }
        let start = phase
        for sample in samples where motionGates[index]?.admit(sample, nowMs: nowMs) == true {
            let accepted = sink.motion(slot: UInt8(index), sample).isAccepted
            // What the host took is its client's fact first, wherever the call moved admission:
            // a session ended from inside the call zeroes it in its final releases.
            if accepted, sample.sensor == .gyroscope { sink.ledger.gyro(index, attachment, moving: sample != .zero(.gyroscope)) }
            // A sample for an attachment that left (or an ended session) is not this slot's.
            guard self.sink === sink, genericAttachment(index) == attachment else { return }
            if !accepted { motionGates[index]?.forget(sample.sensor) }
            if sample.sensor == .gyroscope {
                if accepted, sample == .zero(.gyroscope) {
                    genericZeroOwed.remove(index)
                } else if accepted {
                    // Sustained current motion supersedes an older zero; a newer pause or stop does not.
                    if !paused, motionGates[index]?.isActive(.gyroscope) == true { genericZeroOwed.remove(index) }
                    else { genericZeroOwed.insert(index) }
                } else if sample == .zero(.gyroscope), hostMoving(index) {
                    genericZeroOwed.insert(index)
                }
            }
            guard phase == start else { break }
        }
        noteObligations()
    }

    /// An accepted gyro sample gives the host a current rate, so an owed zero is settled; an
    /// accelerometer sample, accepted or not, never settles it.
    static func settlesGyroDebt(_ sample: MotionSample, accepted: Bool) -> Bool {
        accepted && sample.sensor == .gyroscope
    }

    /// The rate is applied before any client call, so a newer request from inside the zero's
    /// call is the one that stays.
    private func genericMotionRate(_ session: ControllerSession, index: Int, sensor: MotionSensor,
                                   rateHz: UInt16) -> ControllerFeedbackResult {
        guard announced.contains(index), let controller = controllers[index],
              let motion = GameControllerDevices.reportedMotion(controller) else { return .unsupported }
        var gate = motionGates[index] ?? MotionRateGate()
        gate.setRate(sensor, hz: rateHz)
        motionGates[index] = gate
        if motion.sensorsRequireManualActivation {
            if gate.isAnyActive, !motion.sensorsActive { motion.sensorsActive = true; activatedMotion.activated(motion, index: index) }
            if !gate.isAnyActive, activatedMotion.release(motion, index: index) { motion.sensorsActive = false }
        }
        if sensor == .gyroscope, rateHz == 0 {
            stopGenericGyro(index: index)
            guard isCurrent(session), controllers[index] === controller else { return .ended }
        }
        noteObligations()
        return .accepted(.gameController)
    }

    /// A host integrating angular rate must not keep the last nonzero sample.
    private func stopGenericGyro(index: Int) {
        guard let sink, let attachment = genericAttachment(index), genericZeroOwed.contains(index) || hostMoving(index) else { return }
        // A rejected zero stays owed in `genericZeroOwed`, whatever later rate changes do to the gate.
        let accepted = sink.motion(slot: UInt8(index), .zero(.gyroscope)).isAccepted
        if accepted { sink.ledger.gyro(index, attachment, moving: false) }
        guard self.sink === sink, genericAttachment(index) == attachment else { return }
        if accepted {
            genericZeroOwed.remove(index)
            motionGates[index]?.resetSamples()
        } else {
            genericZeroOwed.insert(index)
        }
    }

    private func sendBattery(index: Int, force: Bool) {
        guard let sink, announced.contains(index), genericDevices[index]?.1.battery != false,
              let battery = controllers[index]?.battery else { return }
        let value = GameControllerSensors.battery(level: battery.batteryLevel, stateRawValue: battery.batteryState.rawValue)
        guard force || lastBattery[index] != value else { return }
        let accepted = sink.battery(slot: UInt8(index), state: value.state, percent: value.percent).isAccepted
        if accepted, self.sink === sink, announced.contains(index) { lastBattery[index] = value }
    }

    /// GCDeviceBattery has no change callback; poll at a low rate during a session.
    private func scheduleBatteryPolling() {
        guard session != nil, controllers.values.contains(where: { $0.battery != nil }) else {
            batteryTask?.cancel(); batteryTask = nil; return
        }
        guard batteryTask == nil else { return }
        batteryTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, let sink = self.sink else { return }
                self.operation {
                    for index in self.controllers.keys.sorted() where self.sink === sink { self.sendBattery(index: index, force: false) }
                }
            }
        }
    }

    private func receive(_ input: ControllerInputState, touch contacts: TouchContacts, index: Int,
                         generation callbackGeneration: UInt64) {
        operation {
            guard callbackGeneration == generation, controllers[index] != nil else { return }
            if session != nil, !paused, var admission = streamAdmission[index] {
                let accepted = admission.admit(input); streamAdmission[index] = admission
                if var touches = touchAdmission[index] {
                    latestTouch[index] = touches.admit(contacts); touchAdmission[index] = touches
                }
                let start = phase
                send(accepted, index: index)
                if phase == start, announced.contains(index), touchOwed.contains(index) || latestTouch[index] != hostTouches(index) {
                    offerTouch(index: index)
                }
                noteObligations()
            } else if session == nil || paused, let localHandler, localSeeded.contains(index) {
                callout { localHandler(index, .changed(input)) }
            }
        }
    }

    // MARK: DualSense HID link

    /// A slot's contacts as its route knows them: from the DualSense's own interface while it
    /// is linked, otherwise from the GameController view.
    private func touchContacts(_ index: Int, _ pad: GCExtendedGamepad) -> TouchContacts {
        if let binding = dualSense[index], binding.link.readsTouch { return binding.contacts ?? [:] }
        return ExtendedGamepadInput.touchContacts(pad)
    }

    /// Ties a session's DualSense view to its own HID interface, once per view per session, and
    /// reports the outcome. An existing link only gets this generation's callbacks.
    private func bindDualSense(_ index: Int, _ controller: GCController, connected: [GCController], generation callbackGeneration: UInt64) {
        if let binding = dualSense[index], binding.controller === controller {
            installDualSenseCallbacks(index, binding.link, generation: callbackGeneration)
            return
        }
        guard dualSenseTried.insert(ObjectIdentifier(controller)).inserted else { return }
        let status: DualSenseNativeStatus
        switch dualSenseLinks(controller, connected) {
        case .notApplicable: return
        case .unmatched(let candidates): status = .unmatched(candidates: candidates)
        case .openFailed(let code): status = .openFailed(code: code)
        case .linked(let link):
            dualSense[index] = DualSenseBinding(link: link, controller: controller)
            installDualSenseCallbacks(index, link, generation: callbackGeneration)
            status = .bound(link.transport)
        }
        emit(.dualSenseNative(slot: UInt8(index), status))
    }

    private func installDualSenseCallbacks(_ index: Int, _ link: any DualSenseNativeLink, generation callbackGeneration: UInt64) {
        link.onTouch = { [weak self, weak link] contacts in
            guard let self, let link else { return }
            self.receiveNativeTouch(contacts, index: index, link: link, generation: callbackGeneration)
        }
        link.onOutputFailure = { [weak self, weak link] code in
            guard let self, let link else { return }
            self.operation {
                guard self.dualSense[index]?.link === link else { return }
                self.dualSense[index]?.outputFailed = true
                self.emit(.dualSenseNative(slot: UInt8(index), .outputFailed(code: code)))
            }
        }
        link.onRemoved = { [weak self, weak link] in
            guard let self, let link else { return }
            self.operation {
                guard self.dualSense[index]?.link === link else { return }
                // Retired before any client code runs: nothing a callback below does (ending,
                // replacing or rebinding the session) can be undone by this removal, and the
                // close stays this session's cleanup. The device is gone, so nothing is written.
                self.dualSense[index]?.triggersEngaged = false
                self.unbindDualSense(index, cleanup: self.session)
                let start = self.generation
                self.emit(.dualSenseNative(slot: UInt8(index), .removed))
                // Its contacts end; the GameController route keeps the controller.
                guard self.generation == start else { return }
                self.admitTouch([:], index: index)
            }
        }
    }

    /// Contacts from a linked DualSense. They are always recorded as the link's current truth,
    /// so a later admission filters fingers already down; they reach the host only while input
    /// flows, through the same admission and ledger as any contact.
    private func receiveNativeTouch(_ contacts: TouchContacts, index: Int, link: any DualSenseNativeLink,
                                    generation callbackGeneration: UInt64) {
        operation {
            guard var binding = dualSense[index], binding.link === link else { return }
            // Published before this epoch began: already part of its baseline.
            if let publication = link.deliveringPublication, publication <= binding.publishedBefore { return }
            let baseline = binding.contacts == nil
            binding.contacts = contacts
            dualSense[index] = binding
            guard callbackGeneration == generation, session != nil, !paused, controllers[index] != nil,
                  touchAdmission[index] != nil else { return }
            // The epoch's first authoritative report: fingers it shows were already down.
            if baseline { touchAdmission[index] = .init(held: contacts) }
            admitTouch(contacts, index: index)
        }
    }

    /// Admits a slot's contacts and offers the host what changed, while input flows.
    private func admitTouch(_ contacts: TouchContacts, index: Int) {
        guard session != nil, !paused, controllers[index] != nil, var touches = touchAdmission[index] else { return }
        latestTouch[index] = touches.admit(contacts); touchAdmission[index] = touches
        if announced.contains(index), touchOwed.contains(index) || latestTouch[index] != hostTouches(index) {
            offerTouch(index: index)
        }
        noteObligations()
    }

    /// Begins a new epoch for a slot's native contacts, when its admission starts again: what
    /// the link published before now is its baseline, and its deliveries still queued are not
    /// delivered again. A link that cannot number its contacts leaves the baseline unknown, so
    /// its next delivery is the baseline. Nil without a touch-reading link.
    private func startNativeTouchEpoch(_ index: Int) -> TouchContacts? {
        guard var binding = dualSense[index], binding.link.readsTouch else { return nil }
        if let snapshot = binding.link.touchSnapshot() {
            binding.publishedBefore = snapshot.publication
            binding.contacts = snapshot.contacts
        } else {
            binding.contacts = nil
        }
        dualSense[index] = binding
        return binding.contacts ?? [:]
    }

    /// Closes a slot's link after any trigger release it owes. The session it served (if any)
    /// counts the close as cleanup, wherever the link leaves from, so it is quiescent only once
    /// the link can call nothing more.
    private func unbindDualSense(_ index: Int, cleanup session: ControllerSession?) {
        guard let binding = dualSense.removeValue(forKey: index) else { return }
        if binding.triggersEngaged { binding.link.writeTriggers(left: .off, right: .off) }
        session?.beginCleanup()
        binding.link.close { [weak session] in DispatchQueue.main.async { session?.cleanupFinished() } }
    }

    /// Offers a departed attachment's contact ends to its own client, in finger order; each
    /// accepted end is settled, a refused one stays owed. Stops if a call changes the session.
    /// The slot stays out of use while ends are owed there; if a later attachment of this
    /// client holds it anyway (it attached from inside the call that left these ends owed),
    /// they wait, because they would end that attachment's contacts.
    private func offerTouchEnds(_ leaving: HostDeparture, to owner: SessionSink) {
        for touch in TouchSurface.transitions(from: leaving.touchEnds, to: [:]) {
            guard sink === owner, owner.ledger.mask & (UInt16(1) << leaving.index) == 0 else { return }
            if owner.touch(slot: UInt8(leaving.index), touch).isAccepted { leaving.touchEnds[touch.finger] = nil }
        }
    }

    /// Offers the current client every contact end it is still owed for departed attachments.
    /// A later attachment in the same slot, or another client, is never offered them.
    private func offerDepartedTouchEnds(_ owner: SessionSink) {
        for leaving in owner.ledger.departures where !leaving.touchEnds.isEmpty {
            offerTouchEnds(leaving, to: owner)
            guard sink === owner else { return }
        }
        owner.ledger.prune()
    }

    /// What a GameController slot's host holds: the contacts its client accepted.
    private func hostTouches(_ index: Int) -> TouchContacts { sink?.ledger.generic[index]?.touches ?? [:] }

    /// The contacts the host should hold for a slot: its admitted contacts while input flows
    /// and touch is presented, none while paused or once its controller left.
    private func desiredTouch(_ index: Int) -> TouchContacts {
        guard !paused, controllers[index] != nil, announced.contains(index),
              genericDevices[index]?.1.touch != ControllerPresentation.Touch.none else { return [:] }
        return latestTouch[index] ?? [:]
    }

    /// Offers the events that take the host's contacts for a slot to what it should hold. Each
    /// accepted event is recorded for that exact attachment, wherever the ledger then holds it;
    /// anything refused, or changed by a call, stays owed.
    ///
    /// A finger the host holds that should not be held has ended: its end is owed before that
    /// finger number begins or moves again, even if a later contact took the number meanwhile.
    private func offerTouch(index: Int) {
        guard let sink, let attachment = genericAttachment(index) else {
            touchOwed.remove(index); touchEndOwed[index] = nil; return
        }
        let start = phase
        func owedEnds() -> Set<UInt32> {
            let host = hostTouches(index), desired = desiredTouch(index)
            var owed = (touchEndOwed[index] ?? []).filter { host[$0] != nil }
            owed.formUnion(host.keys.filter { desired[$0] == nil })
            return owed
        }
        // The owed ends first; once the host has let go of them, what should be held.
        offering: for _ in 0..<2 {
            let owed = owedEnds()
            touchEndOwed[index] = owed.isEmpty ? nil : owed
            let target = desiredTouch(index).filter { !owed.contains($0.key) }
            let events = TouchSurface.transitions(from: hostTouches(index), to: target)
            if events.isEmpty, owed.isEmpty { break }
            for touch in events {
                let accepted = sink.touch(slot: UInt8(index), touch).isAccepted
                if accepted {
                    sink.ledger.touch(index, attachment, finger: touch.finger,
                                      touch.phase == .ended ? nil : TouchContact(x: touch.x, y: touch.y))
                }
                guard self.sink === sink, genericAttachment(index) == attachment, phase == start, accepted else { break offering }
            }
            if owed.isEmpty { break }
        }
        guard self.sink === sink, genericAttachment(index) == attachment else { return }
        let owed = owedEnds()
        touchEndOwed[index] = owed.isEmpty ? nil : owed
        if hostTouches(index) == desiredTouch(index), owed.isEmpty { touchOwed.remove(index) } else { touchOwed.insert(index) }
    }

    /// The device as this route describes it, with the light and adaptive triggers it can drive.
    private func describe(_ controller: GCController, _ pad: GCExtendedGamepad, index: Int) -> ControllerDevice {
        var device = GameControllerDevices.device(controller, pad)
        // A DualSense's own interface supplies the contacts its GameController view cannot.
        if let binding = dualSense[index], binding.controller === controller, binding.link.readsTouch {
            device.features.insert(.touchSurface)
        }
        if lightOutputs(controller) != nil { device.features.insert(.light) } else { device.features.remove(.light) }
        if triggerOutputs(controller) != nil { device.features.insert(.adaptiveTriggers) } else { device.features.remove(.adaptiveTriggers) }
        return device
    }

    /// Records the slot's latest admitted state and offers it once its arrival was accepted.
    /// A state the sink does not accept stays owed.
    private func send(_ input: ControllerInputState, index: Int) {
        lastAdmitted[index] = input
        guard sink != nil, !paused, announced.contains(index) else { return }
        offerState(index: index)
    }

    // MARK: Native Steam Controller

    /// One native event, with the admission epoch its source published it in. That epoch is
    /// the report's provenance for the whole operation: a client call that pauses or resumes
    /// the session (a takeover's GameController removal, an arrival) never makes an earlier
    /// report current.
    private func handleSteam(_ event: NativeSteamControllerEvent, epoch: UInt64? = nil) {
        guard let sink else { return }
        let published = epoch ?? inputEpoch.value
        let current = published == inputEpoch.value
        switch event {
        case .accessDenied(let granted):
            emit(.nativeAccessDenied(inputMonitoringGranted: granted))
            // The native route cannot claim anything: the GameController views play now.
            if self.sink === sink { endNativeClaimWindow() }
        case .accessRestored:
            emit(.nativeAccessRestored)
        case .connected(let id, let link):
            steamLinks[id] = link
        case .attributes(let id, let value):
            if let slot = steamSlots[id] { slot.attributes(value, sink: sink) } else { steamMetadata.attributes[id] = value }
        case .battery(let id, let value):
            if let slot = steamSlots[id] { slot.battery(value, sink: sink) } else { steamMetadata.batteries[id] = value }
        case .motion(let id, let samples):
            guard current else { return }
            steamSlots[id]?.motion(samples, sink: sink)
            guard self.sink === sink else { return }
            noteObligations()
        case .baseline(let id, let report, let requested):
            // Only the baseline this admission asked for, for a link that is still connected.
            guard requested == inputEpoch.value, !paused, steamLinks[id] != nil else { return }
            if let slot = steamSlots[id] { slot.baseline(report) }
            else { attachSteam(id, report, sink: sink, published: requested) }
        case .input(let id, let report):
            if steamSlots[id] == nil {
                // A link attaches only between its `.connected` and `.removed`.
                guard steamLinks[id] != nil else { return }
                attachSteam(id, report, sink: sink, published: published)
            } else if current {
                // Reports published before the latest pause or resume are not gameplay input.
                guard let slot = steamSlots[id] else { return }
                let earlier = sink.ledger.openRemovals(at: Int(slot.index))
                slot.update(report, sink: sink, mask: activeMask)
                // Any accepted state for the slot settles its older removal.
                if slot.holdsAcceptedState { sink.ledger.settle(earlier) }
                guard self.sink === sink else { return }
                if steamSlots[id] === slot, slot.holdsAcceptedState { stateOwed.remove(Int(slot.index)) }
                noteObligations()
            }
        case .removed(let id):
            steamLinks[id] = nil; steamMetadata.remove(id)
            nativeArrivalOwed[id] = nil; nativeArrivalRefused.remove(id)
            // The slot leaves admission now; its release and `.removed` are its client's
            // departure until delivered, here or in that client's final releases.
            guard let slot = sink.ledger.native.removeValue(forKey: id) else { return }
            let leaving = sink.ledger.depart(index: Int(slot.index), attachment: slot.attachment, zero: false, slot: slot)
            if slot.release(sink, mask: activeMask).isAccepted { leaving.removalOpen = false }
            else if self.sink === sink { stateOwed.insert(Int(slot.index)) }
            guard self.sink === sink else { return }
            if let attachment = leaving.attachment {
                leaving.attachment = nil
                emit(.removed(slot: slot.index, attachment))
            }
            sink.ledger.prune()
            guard self.sink === sink else { return }
            refresh(resetAdmission: false)
        }
    }

    /// Attaches a native controller from its first report. A report published in an earlier
    /// admission epoch (or a stored one, with no provenance) still attaches it (presence is
    /// lifecycle), but none of its controls count: the slot waits for the current baseline.
    /// Only an accepted arrival attaches it; a blocked or failed one is retried with the next
    /// report and within the bounded retry.
    ///
    /// The slot is reserved while its arrival is offered, so no other arrival takes it. The
    /// report counts only if the epoch it was published in is still current when the arrival
    /// commits, whatever the takeover refresh or the arrival's own call did before that. An
    /// accepted arrival that cannot commit is owed its removal by the client's ledger.
    private func attachSteam(_ id: UInt64, _ report: SteamControllerReport, sink: SessionSink, published: UInt64?) {
        guard !nativeArrivalRefused.contains(id), steamSlots[id] == nil, !nativeArrivalsInFlight.contains(id) else { return }
        let publishedCurrent = published == inputEpoch.value
        // Release any GameController view of the same Valve device before claiming its slot.
        if controllers.values.contains(where: { GameControllerDevices.isSteamController($0) }) {
            claimingSteam = true
            refresh(resetAdmission: false)
            claimingSteam = false
            guard self.sink === sink, steamSlots[id] == nil, steamLinks[id] != nil else { return }
        }
        guard let index = (0..<4).first(where: { occupiedMask & (1 << $0) == 0 }) else { return }
        let device = NativeSteamSlot.device(steamLinks[id])
        let slot = NativeSteamSlot(index: UInt8(index), device: device, presentation: presentation(device), initial: report)
        steamMetadata.prime(slot, id: id, sink: sink)
        nativeArrivalsInFlight.insert(id)
        reservedSlots.insert(index)
        let delivery = slot.announce(sink, mask: activeMask | (1 << index))
        nativeArrivalsInFlight.remove(id)
        reservedSlots.remove(index)
        guard self.sink === sink, steamSlots[id] == nil, steamLinks[id] != nil, occupiedMask & (1 << index) == 0 else {
            // The client took an arrival that cannot commit: its ledger owes that slot's
            // removal, offered now or in its final releases once its session ended.
            if delivery.isAccepted, sink.ledger.native.values.allSatisfy({ Int($0.index) != index }),
               sink.ledger.generic[index] == nil {
                sink.ledger.depart(index: index, attachment: nil, zero: false)
                if self.sink === sink { stateOwed.insert(index); noteObligations() }
            }
            return
        }
        switch delivery {
        case .accepted: break
        case .unsupported:
            nativeArrivalOwed[id] = nil
            nativeArrivalRefused.insert(id)
            return
        case .blocked, .failed:
            nativeArrivalOwed[id] = report
            noteObligations()
            return
        }
        nativeArrivalOwed[id] = nil
        steamMetadata.remove(id)
        let attachment = ControllerAttachment()
        slot.attachment = attachment
        sink.ledger.native[id] = slot
        // The report counts only if the epoch it was published in is still current at commit.
        let stillCurrent = published == inputEpoch.value
        if paused {
            // Attached during a pause: it waits, like the others, for input to resume.
            _ = slot.pause(sink, mask: activeMask)
            guard self.sink === sink, steamSlots[id] === slot else { return }
        } else if !stillCurrent {
            slot.requireBaseline()
            // A resume since the report was published already asked for this epoch's baseline.
            if !publishedCurrent { reader?.resumeInput(epoch: inputEpoch.value) }
        }
        emit(.attached(slot: UInt8(index), device, attachment))
        guard self.sink === sink, steamSlots[id] === slot else { return }
        if stillCurrent, !paused {
            let earlier = sink.ledger.openRemovals(at: index)
            slot.update(report, sink: sink, mask: activeMask)
            if slot.holdsAcceptedState { sink.ledger.settle(earlier) }
            guard self.sink === sink else { return }
            if steamSlots[id] === slot, slot.holdsAcceptedState { stateOwed.remove(index) }
        }
        noteObligations()
    }

    // MARK: Feedback

    /// The attachment at `slot`, if a controller is attached there.
    func attachment(_ session: ControllerSession, slot index: Int) -> ControllerAttachment? {
        guard isCurrent(session) else { return nil }
        if let slot = steamSlots.values.first(where: { Int($0.index) == index }) { return slot.attachment }
        return genericAttachment(index)
    }

    func feedback(_ session: ControllerSession, to attachment: ControllerAttachment,
                  _ command: ControllerFeedback) -> ControllerFeedbackResult {
        guard isCurrent(session) else { return .ended }
        if let slot = steamSlots.values.first(where: { $0.attachment == attachment }) {
            return feedback(session, slot: Int(slot.index), command)
        }
        guard let index = sink?.ledger.generic.first(where: { $0.value.attachment == attachment })?.key else { return .detached }
        return feedback(session, slot: index, command)
    }

    /// Validates a request for the slot's route and hands it to that route. Acceptance is local
    /// admission, not proof that the controller performed it.
    func feedback(_ session: ControllerSession, slot index: Int, _ command: ControllerFeedback) -> ControllerFeedbackResult {
        operation(marksNested: false) { routeFeedback(session, slot: index, command) }
    }

    private func routeFeedback(_ session: ControllerSession, slot index: Int, _ command: ControllerFeedback) -> ControllerFeedbackResult {
        guard isCurrent(session), let sink else { return .ended }
        let native = steamSlots.first(where: { Int($0.value.index) == index })
        switch command {
        case .motionRate(let sensor, let hz):
            // A rate request from inside a client call settles what it leaves owed afterwards.
            if calloutDepth > 0 { flushPending = true }
            if let (id, slot) = native {
                // The slot and the source take the request first, then the zero is offered: a
                // newer request from inside that call is the last one both of them hear.
                slot.setMotionRate(sensor, hz: hz)
                reader?.setMotionRate(id: id, sensor: sensor, hz: hz)
                if sensor == .gyroscope, hz == 0 { slot.stopGyro(sink) }
                guard isCurrent(session), steamSlots[id] === slot else { return .ended }
                noteObligations()
                return .accepted(.nativeSteam(connection: id))
            }
            return genericMotionRate(session, index: index, sensor: sensor, rateHz: hz)
        case .steamHaptic(let report):
            guard let (id, slot) = native, slot.device.features.contains(.steamHaptics) else { return .unsupported }
            guard SteamHapticReport.isValid(report) else { return .invalid }
            // A stop still applies while paused; new effects wait for resume.
            if paused, SteamHapticReport.stopKey(report) == nil { return .paused }
            reader?.haptic(id: id, report: report)
            return .accepted(.nativeSteam(connection: id))
        case .steamSettings(let command, let triples):
            // The settings relay exists on Bluetooth LE links only.
            guard let (id, slot) = native, slot.device.features.contains(.steamSettings) else { return .unsupported }
            guard SteamControllerSettings.hostWrite(command: command, triples: triples, motion: true) != nil else { return .invalid }
            reader?.hostSettings(id: id, command: command, triples: triples)
            return .accepted(.nativeSteam(connection: id))
        case .rumble(let low, let high):
            // No new feedback while input is paused; effects already stopped at pause.
            if paused, low != 0 || high != 0 { return .paused }
            if let (id, _) = native {
                reader?.rumble(id: id, low: low, high: high)
                return .accepted(.nativeSteam(connection: id))
            }
            guard announced.contains(index), let haptics = controllers[index]?.haptics else { return .unsupported }
            play(Self.rumbleActuators(haptics.supportedLocalities, low: low, high: high), on: haptics, index: index)
            return .accepted(.gameController)
        case .triggerRumble(let left, let right):
            if paused, left != 0 || right != 0 { return .paused }
            guard native == nil, announced.contains(index), let haptics = controllers[index]?.haptics,
                  let plan = Self.triggerActuators(haptics.supportedLocalities, left: left, right: right) else { return .unsupported }
            play(plan, on: haptics, index: index)
            return .accepted(.gameController)
        case .light(let red, let green, let blue):
            guard native == nil, announced.contains(index), let controller = controllers[index],
                  let light = lightOutputs(controller) else { return .unsupported }
            if lightRestore[index] == nil { lightRestore[index] = (light, light.rgb) }
            light.rgb = [Float(red) / 255, Float(green) / 255, Float(blue) / 255]
            return .accepted(.gameController)
        case .dualSenseTriggers(let left, let right):
            guard native == nil, announced.contains(index), let controller = controllers[index] else { return .unsupported }
            if let binding = dualSense[index], binding.controller === controller, !binding.outputFailed {
                let engages = [left, right].contains { $0.map { !$0.isOff } ?? false }
                if paused, engages { return .paused }
                // Recorded before the write: cleanup that runs meanwhile turns both off.
                if engages { dualSense[index]?.triggersEngaged = true }
                binding.link.writeTriggers(left: left, right: right)
                return .accepted(.nativeDualSense)
            }
            func effect(_ program: DualSenseHID.TriggerProgram?) -> AdaptiveTriggerEffect? {
                program.map {
                    if case .effect(let effect) = AdaptiveTriggerEffect.dualSense(type: $0.mode, payload: $0.parameters) { return effect }
                    return .off
                }
            }
            return routeFeedback(session, slot: index, .adaptiveTriggers(left: effect(left), right: effect(right)))
        case .adaptiveTriggers(let left, let right):
            guard native == nil, announced.contains(index), let controller = controllers[index] else { return .unsupported }
            // While the controller's own interface accepts writes it owns these triggers: the
            // same effects go there as the controller's factory blocks, never also through
            // GameController. One the block cannot hold is refused, not approximated.
            if let binding = dualSense[index], binding.controller === controller, !binding.outputFailed {
                guard [left, right].allSatisfy({ $0?.isValid ?? true }) else { return .invalid }
                let programs = (left.map(DualSenseHID.TriggerProgram.init), right.map(DualSenseHID.TriggerProgram.init))
                if case .some(nil) = programs.0 { return .unsupported }
                if case .some(nil) = programs.1 { return .unsupported }
                return routeFeedback(session, slot: index, .dualSenseTriggers(left: programs.0 ?? nil, right: programs.1 ?? nil))
            }
            guard let triggers = triggerOutputs(controller) else { return .unsupported }
            guard [left, right].allSatisfy({ $0?.isValid ?? true }) else { return .invalid }
            let engages = [left, right].contains(where: { $0 != nil && $0 != .off })
            if paused, engages { return .paused }
            // Recorded before either setter: cleanup that runs meanwhile turns both off.
            if engages { triggersEngaged.insert(index) }
            let owner = feedbackOwner(index)
            if let left { triggers.left.apply(left) }
            // An output that paused, ended or replaced the session has had its cleanup; the
            // other side is not set afterwards.
            if let right, let owner, owns(owner, index) { triggers.right.apply(right) }
            return .accepted(.gameController)
        }
    }

    /// One actuator's part of a host effect: a continuous pattern at `intensity` (0 stops it).
    struct Actuation: Equatable {
        var locality: GCHapticsLocality
        var intensity: Float
        var sharpness: Float
    }

    /// Where a host's two-motor rumble plays. A controller with separate handle actuators gets
    /// the low-frequency motor on the left handle and the high-frequency motor on the right
    /// (GameController's own woofer/tweeter guidance), each at its own level. Otherwise the
    /// guaranteed default actuator plays the stronger motor, as before.
    static func rumbleActuators(_ localities: Set<GCHapticsLocality>, low: UInt16, high: UInt16) -> [Actuation] {
        let low = Float(low) / Float(UInt16.max), high = Float(high) / Float(UInt16.max)
        guard localities.isSuperset(of: [.leftHandle, .rightHandle]) else {
            return [Actuation(locality: .default, intensity: max(low, high), sharpness: high)]
        }
        return [Actuation(locality: .leftHandle, intensity: low, sharpness: 0),
                Actuation(locality: .rightHandle, intensity: high, sharpness: 1)]
    }

    /// Where a host's trigger rumble plays: only on a controller reporting both trigger
    /// actuators; nil otherwise.
    static func triggerActuators(_ localities: Set<GCHapticsLocality>, left: UInt16, right: UInt16) -> [Actuation]? {
        guard localities.isSuperset(of: [.leftTrigger, .rightTrigger]) else { return nil }
        return [Actuation(locality: .leftTrigger, intensity: Float(left) / Float(UInt16.max), sharpness: 1),
                Actuation(locality: .rightTrigger, intensity: Float(right) / Float(UInt16.max), sharpness: 1)]
    }

    /// Who a feedback operation acts for: the session's client, the phase it began in and the
    /// exact controller. Client code (event handlers) and injected outputs run inside the
    /// operation and may pause, resume, end or replace the session or change the controller;
    /// cleanup then runs at once, so the operation starts and caches nothing more.
    private struct FeedbackOwner {
        let sink: SessionSink
        let phase: UInt64
        let controller: GCController
    }

    private func feedbackOwner(_ index: Int) -> FeedbackOwner? {
        guard let sink, let controller = controllers[index] else { return nil }
        return FeedbackOwner(sink: sink, phase: phase, controller: controller)
    }

    private func owns(_ owner: FeedbackOwner, _ index: Int) -> Bool {
        sink === owner.sink && phase == owner.phase && controllers[index] === owner.controller
    }

    /// Replaces each named actuator's running effect; an actuator at zero is only stopped.
    private func play(_ actuations: [Actuation], on haptics: GCDeviceHaptics, index: Int) {
        guard let owner = feedbackOwner(index) else { return }
        let id = ObjectIdentifier(owner.controller)
        // Once retired, the operation stops nothing more: cleanup stopped its effects, and
        // whatever now plays at this slot belongs to a later request.
        for actuation in actuations {
            guard owns(owner, index) else { return }
            players[index]?.removeValue(forKey: actuation.locality)?.stop()
            guard actuation.intensity > 0,
                  hapticKnowledge[id]?.exhausted.contains(actuation.locality) != true else { continue }
            actuate(actuation, on: haptics, index: index, owner: owner)
        }
    }

    /// Starts one effect: on the actuator's known route, else from the controller's hint, then
    /// each route not yet tried for it in this request. A refused route can leave its engine
    /// unable to start again, so the next route gets a fresh engine; a cached engine that no
    /// longer starts is replaced once on the same route. At most one engine per route is made
    /// for one request. Every step after client code or an injected output first checks the
    /// operation's owner, and a retired operation changes only what is still its own.
    private func actuate(_ actuation: Actuation, on haptics: GCDeviceHaptics, index: Int, owner: FeedbackOwner) {
        let slot = UInt8(index), id = ObjectIdentifier(owner.controller), locality = actuation.locality
        var route = hapticKnowledge[id]?.working[locality] ?? hapticKnowledge[id]?.route ?? .patternPlayer
        var tried: Set<HapticRoute> = []
        var replacedStale = false
        while owns(owner, index) {
            let cached = engines[index]?[locality]
            guard let engine = cached ?? hapticOutputs(haptics, locality) else { return }
            // A new engine joins the cache only for its owner.
            guard owns(owner, index) else { if cached == nil { engine.stop() }; return }
            engines[index, default: [:]][locality] = engine
            do {
                try engine.start()
            } catch {
                discard(engine, index, locality, owner)
                guard owns(owner, index) else { return }
                if cached != nil, !replacedStale { replacedStale = true; continue }
                guard advance(&route, tried: &tried, failing: error, slot: slot, controller: owner.controller, locality: locality) else { return }
                continue
            }
            // Cleanup during the start already stopped the cached engine.
            guard owns(owner, index) else { return }
            do {
                let effect = try engine.play(route, intensity: actuation.intensity, sharpness: actuation.sharpness)
                // Cleanup during the play ran before this effect was recorded: stop it here.
                guard owns(owner, index) else { effect.stop(); return }
                players[index, default: [:]][locality] = effect
                var knowledge = hapticKnowledge[id] ?? HapticKnowledge(controller: owner.controller)
                // A route newly learned for this actuator becomes the controller's hint, which is
                // reported when it changes.
                guard knowledge.working[locality] != route else { return }
                knowledge.working[locality] = route
                let changed = knowledge.route != route
                knowledge.route = route
                hapticKnowledge[id] = knowledge
                if changed { emit(.hapticsRoute(slot: slot, route)) }
                return
            } catch {
                discard(engine, index, locality, owner)
                guard owns(owner, index) else { return }
                guard advance(&route, tried: &tried, failing: error, slot: slot, controller: owner.controller, locality: locality) else { return }
            }
        }
    }

    /// Reports a refused route and moves to the first route not yet tried for that actuator in
    /// this request; false once every route has failed for it, and it is then asked nothing more
    /// while its controller stays. Other actuators keep their own engines and routes.
    private func advance(_ route: inout HapticRoute, tried: inout Set<HapticRoute>, failing error: any Error,
                         slot: UInt8, controller: GCController, locality: GCHapticsLocality) -> Bool {
        tried.insert(route)
        let id = ObjectIdentifier(controller)
        guard let next = HapticRoute.allCases.first(where: { !tried.contains($0) }) else {
            hapticKnowledge[id, default: HapticKnowledge(controller: controller)].exhausted.insert(locality)
            emit(.hapticsFailed(slot: slot, route: route, code: (error as NSError).code))
            return false
        }
        emit(.hapticsFailed(slot: slot, route: route, code: (error as NSError).code))
        route = next
        return true
    }

    /// Stops an engine that failed this operation. While the operation owns the slot the engine
    /// is the cached one and leaves the cache; once retired, an engine still cached belongs to a
    /// later request (it may have played on it) and stays, and a newer cached engine is never
    /// touched.
    private func discard(_ engine: any HapticOutput, _ index: Int, _ locality: GCHapticsLocality, _ owner: FeedbackOwner) {
        if let cached = engines[index]?[locality], cached === engine {
            guard owns(owner, index) else { return }
            engines[index]?[locality] = nil
        }
        engine.stop()
    }

    // MARK: Teardown

    private func claimSystemGesture(_ element: GCControllerElement) {
        let id = ObjectIdentifier(element)
        guard gesturePreferences[id] == nil else { return }
        gesturePreferences[id] = (element, element.preferredSystemGestureState)
        element.preferredSystemGestureState = .disabled
    }

    private func retireCallbacks() {
        generation &+= 1
        phase &+= 1
        batteryTask?.cancel(); batteryTask = nil
        for (index, controller) in controllers {
            controller.extendedGamepad?.valueChangedHandler = nil
            controller.motion?.valueChangedHandler = nil
            if let queue = handlerQueues[index] { controller.handlerQueue = queue }
        }
        handlerQueues = [:]
        for (element, preference) in gesturePreferences.values { element.preferredSystemGestureState = preference }
        gesturePreferences.removeAll()
    }

    private func deactivate() {
        retireCallbacks()
        // Feedback is released while the controllers are still known.
        stopHaptics()
        restoreLights()
        for index in dualSense.keys.sorted() { unbindDualSense(index, cleanup: nil) }
        for controller in controllers.values { controller.playerIndex = .indexUnset }
        controllers = [:]; streamAdmission = [:]; touchAdmission = [:]; localSeeded = []
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers = []
    }

    /// Per-session admission, sensor, battery and debt state. What the client holds stays in
    /// its ledger for its final releases (which zero any moving gyro it accepted); sensors
    /// this route activated are turned back off.
    private func resetSessionState() {
        // The previous session's obligations end with it; they never fail a later one.
        retryTask?.cancel(); retryTask = nil
        genericZeroOwed = []; stateOwed = []; touchOwed = []; touchEndOwed = [:]; releaseOwed = false
        latestTouch = [:]; touchAdmission = [:]
        arrivalsInFlight = []; nativeArrivalsInFlight = []
        arrivalOwed = []; arrivalRefused = []
        genericDevices = [:]; lastAdmitted = [:]
        nativeArrivalOwed = [:]; nativeArrivalRefused = []
        for motion in activatedMotion.releaseAll() { motion.sensorsActive = false }
        motionGates = [:]; lastBattery = [:]
        batteryTask?.cancel(); batteryTask = nil
    }

    private func stopHaptics() {
        for player in players.values.flatMap(\.values) { player.stop() }; players = [:]
        for engine in engines.values.flatMap(\.values) { engine.stop() }; engines = [:]
        let engaged = triggersEngaged.union(dualSense.filter(\.value.triggersEngaged).keys)
        for index in engaged.sorted() { releaseTriggers(index, controllers[index]) }
    }

    /// Turns a slot's adaptive triggers off if this route engaged them.
    private func releaseTriggers(_ index: Int, _ controller: GCController?) {
        if let binding = dualSense[index], binding.triggersEngaged {
            dualSense[index]?.triggersEngaged = false
            binding.link.writeTriggers(left: .off, right: .off)
        }
        guard triggersEngaged.remove(index) != nil, let controller, let triggers = triggerOutputs(controller) else { return }
        triggers.left.apply(.off); triggers.right.apply(.off)
    }

    /// Gives a slot's light its own color back, if this route colored it.
    private func restoreLight(_ index: Int) {
        guard let (light, rgb) = lightRestore.removeValue(forKey: index) else { return }
        light.rgb = rgb
    }

    private func restoreLights() {
        for index in lightRestore.keys.sorted() { restoreLight(index) }
    }
}

/// One consumer session on a `ControllerManager`. An active session keeps its manager alive,
/// so dropping the manager never abandons a running capture: `end()` (or a replacing `begin`)
/// is what stops it, and a client must call one of them. A handle whose session has ended or
/// been replaced does nothing.
@MainActor public final class ControllerSession {
    /// Strong while active; cleared when the session ends or is replaced.
    private var manager: ControllerManager?
    fileprivate var reportedCleanupFailure = false
    fileprivate var requestedNativeSource = false
    private var quiescent = false
    /// Cleanup this session owns and has not finished: a source from the moment its factory
    /// is called until its stop completes, and the final releases once it ends. Counts only
    /// accumulate and complete; quiescence is published once, after the end, when none remain.
    private var cleanupRemaining = 0
    private var ended = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    fileprivate init(manager: ControllerManager) { self.manager = manager }

    /// Whether this is the manager's current session.
    public var isActive: Bool { manager != nil }
    /// True once the session has ended, its final releases were offered and every native source
    /// it took (including one its factory returned after ending it) has finished its cleanup.
    public var isQuiescent: Bool { quiescent }

    /// The client's transport can carry controller events: start the native source.
    public func transportReady() { manager?.transportReady(self) }
    /// Whether delivery the sink did not accept is still owed: a state (a held control or its
    /// release, a removal), a touch, a gyro zero, or the client's own release while paused.
    /// Read from inside a sink call, it also counts delivery that waits for that call to return.
    public var owesNeutralization: Bool {
        guard let manager, manager.isCurrent(self) else { return false }
        return manager.owesNeutralization
    }
    /// Offers owed delivery again now (for example, when the client's queue has room); the
    /// bounded retry also does this on its own. Returns true while something is still owed.
    /// From inside a sink call it offers nothing itself: the sink is never called again while
    /// one of its calls is running, so what is owed follows once that call has returned.
    @discardableResult public func retryOwedNeutralization() -> Bool {
        guard let manager, manager.isCurrent(self) else { return false }
        return manager.retryNeutralization()
    }
    /// Pauses input admission now. Called from inside a sink call, admission closes at once and
    /// the neutralization is offered once that call has returned.
    public func pause() { manager?.pause(self) }
    public func resume() { manager?.resume(self) }
    /// The attachment now at `slot`, if any. A client that works asynchronously keeps this and
    /// addresses feedback with it, so a later occupant of the slot never receives that work.
    public func attachment(slot: Int) -> ControllerAttachment? { manager?.attachment(self, slot: slot) }
    /// Routes host feedback to the controller at `slot` (the host's own addressing).
    @discardableResult public func feedback(slot: Int, _ command: ControllerFeedback) -> ControllerFeedbackResult {
        manager?.feedback(self, slot: slot, command) ?? .ended
    }
    /// Routes feedback to one attachment; `.detached` once it has left, even if its slot is reused.
    @discardableResult public func feedback(to attachment: ControllerAttachment, _ command: ControllerFeedback) -> ControllerFeedbackResult {
        manager?.feedback(self, to: attachment, command) ?? .ended
    }
    /// Ends the session now: admission closes, the native source begins its bounded cleanup,
    /// and each controller's final release is offered once, covering everything the client
    /// holds (including what it accepted in the call that ended the session). Debt still owed ends with the
    /// session; the client then releases its own transport. Safe to call again, or from any
    /// sink callback: the session is retired before client code runs, and from inside a call
    /// the final releases are offered once that call has returned.
    public func end() { manager?.end(self) }

    /// The manager ended or replaced this session.
    fileprivate func detach() { manager = nil }

    /// Returns when the session is quiescent: ended, its final releases offered, and its native
    /// source has restored its controllers and delivered its last callback. If the waiting task is cancelled, this
    /// returns at once; the cleanup itself continues. It never ends the session itself.
    public func waitUntilQuiescent() async {
        if quiescent { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if quiescent || Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume() }
        }
    }

    fileprivate func beginCleanup() { cleanupRemaining += 1 }

    fileprivate func cleanupFinished() {
        cleanupRemaining -= 1
        quiesceIfDone()
    }

    /// The session ended: quiescent once the cleanup it owns has finished.
    fileprivate func markEnded() {
        ended = true
        quiesceIfDone()
    }

    private func quiesceIfDone() {
        guard ended, cleanupRemaining <= 0, !quiescent else { return }
        quiescent = true
        let pending = waiters
        waiters = [:]
        for continuation in pending.values { continuation.resume() }
    }
}

/// One session's owner: it forwards the session's events to the client's sink, one call at a
/// time, and keeps that client's ledger. While any client call is running, a delivery waits
/// (it reads as not accepted and the manager owes it) and is offered once the outermost
/// operation has recorded its result. Once its session ends or is replaced it is retired: it
/// forwards nothing (returning `.failed`), while its ledger stays with it until its final
/// releases have been offered.
@MainActor private final class SessionSink: ControllerSink {
    let client: any ControllerSink
    /// What this client may hold, written from its own delivery results only.
    let ledger = HostLedger()
    private weak var manager: ControllerManager?
    private var retired = false
    init(_ client: any ControllerSink, manager: ControllerManager) { self.client = client; self.manager = manager }

    func retire() { retired = true }

    private func deliver(_ call: () -> ControllerDelivery) -> ControllerDelivery {
        guard !retired else { return .failed }
        guard let manager else { return call() }
        if manager.deferringDelivery() { return .blocked }
        return manager.clientCall(call)
    }

    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        deliver { client.arrival(slot: slot, slots: slots, device: device, presentation: presentation) }
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        deliver { client.state(slot: slot, slots: slots, state) }
    }
    func touch(slot: UInt8, _ touch: ControllerTouch) -> ControllerDelivery {
        deliver { client.touch(slot: slot, touch) }
    }
    func motion(slot: UInt8, _ sample: MotionSample) -> ControllerDelivery {
        deliver { client.motion(slot: slot, sample) }
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery {
        deliver { client.battery(slot: slot, state: state, percent: percent) }
    }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery {
        deliver { client.steamAttributes(slot: slot, attributes) }
    }
    func releaseHeldInput() -> ControllerDelivery {
        deliver { client.releaseHeldInput() }
    }
    func inputCleanupFailed() {
        guard !retired else { return }
        if let manager { manager.clientCall { client.inputCleanupFailed() } } else { client.inputCleanupFailed() }
    }
}

/// What one session's client may hold, beyond admission: every slot whose arrival it accepted
/// and has not been released (GameController exposures with their handle and moving gyro,
/// native slots, which keep their own accepted state and contacts), and every departure still
/// owed to it. It is the only record of those facts. Each result is written here by the
/// operation that offered it, whether or not its session is still current when the call
/// returns; the manager's admission reads the current client's ledger; and an ended session's
/// final releases are built from it when they run.
@MainActor final class HostLedger {
    struct Generic {
        let attachment: ControllerAttachment
        /// The last gyro sample the client accepted was moving: the host integrates that rate
        /// until it accepts a zero.
        var gyroMoving = false
        /// Touch contacts the client accepted and has not accepted the end of.
        var touches: TouchContacts = [:]
    }
    var generic: [Int: Generic] = [:]
    var native: [UInt64: NativeSteamSlot] = [:]
    /// In order; resolved ones are pruned.
    private(set) var departures: [HostDeparture] = []

    /// The slots the client holds attached (not departures).
    var mask: UInt16 {
        var mask = generic.keys.reduce(UInt16(0)) { $0 | (UInt16(1) << $1) }
        for slot in native.values { mask |= UInt16(1) << slot.index }
        return mask
    }

    @discardableResult func depart(index: Int, attachment: ControllerAttachment?, zero: Bool,
                                   slot: NativeSteamSlot? = nil, exposure: ControllerAttachment? = nil) -> HostDeparture {
        let leaving = HostDeparture(index: index, attachment: attachment, zero: zero, slot: slot, exposure: exposure)
        departures.append(leaving)
        return leaving
    }

    /// A gyro sample the client accepted for this exact attachment, wherever the ledger now
    /// holds it: still exposed, or departed from inside the call that offered the sample. A
    /// departed attachment then owes its zero if the sample moved, and no longer owes one if it
    /// was the zero. A later attachment at the same slot is never touched.
    func gyro(_ index: Int, _ attachment: ControllerAttachment, moving: Bool) {
        if generic[index]?.attachment == attachment {
            generic[index]?.gyroMoving = moving
        } else if let leaving = departures.first(where: { $0.exposure == attachment }) {
            leaving.zero = moving
            prune()
        }
    }

    /// A touch event the client accepted for this exact attachment (nil for an ended contact),
    /// wherever the ledger now holds it: still exposed, or departed from inside the call that
    /// offered it, where a begun contact is then owed its end. A later attachment at the same
    /// slot is never touched.
    func touch(_ index: Int, _ attachment: ControllerAttachment, finger: UInt32, _ contact: TouchContact?) {
        if generic[index]?.attachment == attachment {
            generic[index]?.touches[finger] = contact
        } else if let leaving = departures.first(where: { $0.exposure == attachment }) {
            leaving.touchEnds[finger] = contact
            prune()
        }
    }

    /// Removals still owed at `index`, captured before a state is offered there.
    func openRemovals(at index: Int) -> [HostDeparture] {
        departures.filter { $0.index == index && $0.removalOpen }
    }

    /// An accepted state at the slot settles the removals owed there before it was offered.
    func settle(_ removals: [HostDeparture]) {
        guard !removals.isEmpty else { return }
        for leaving in removals { leaving.removalOpen = false }
        prune()
    }

    func prune() { departures.removeAll { $0.isResolved } }

    func clear() { generic = [:]; native = [:]; departures = [] }
}

/// An attachment that left a slot (or an arrival the client took that could not attach),
/// while its client may still hold it: what it is still owed. Each part is delivered once,
/// except contact ends, which stay owed until the client accepts them.
@MainActor final class HostDeparture {
    let index: Int
    /// The published handle whose `.removed` is still to come.
    var attachment: ControllerAttachment?
    /// A GameController gyro zero still to offer.
    var zero: Bool
    /// GameController touch contacts the client holds, each owed its end.
    var touchEnds: TouchContacts = [:]
    /// A native slot releases itself (gyro zero, contacts, neutral state).
    let slot: NativeSteamSlot?
    /// The GameController attachment this departure took over from the client's exposure, kept
    /// after its `.removed` is delivered: a gyro result accepted for it still lands here.
    let exposure: ControllerAttachment?
    /// The client has not accepted the slot's removal (or any later state there).
    var removalOpen = true
    var isResolved: Bool { !removalOpen && attachment == nil && !zero && touchEnds.isEmpty }

    init(index: Int, attachment: ControllerAttachment?, zero: Bool, slot: NativeSteamSlot?,
         exposure: ControllerAttachment? = nil) {
        self.index = index; self.attachment = attachment; self.zero = zero; self.slot = slot
        self.exposure = exposure
    }
}

/// The admission epoch, readable from a native source's queue.
final class InputEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0
    var value: UInt64 { lock.withLock { current } }
    func advance() { lock.withLock { current &+= 1 } }
}
#endif
