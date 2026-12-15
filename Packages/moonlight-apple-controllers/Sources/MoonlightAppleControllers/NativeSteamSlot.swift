import MoonlightControllerCore

/// One native Steam Controller's slot in a session: it stays attached through input pauses
/// (focus loss) and is released only when the link or the session ends. The client's
/// presentation decides which buttons, touch layout and facilities reach the host.
///
/// The slot keeps what the host should hold now (`latest`, `latestContacts`, a stopped gyro)
/// apart from what the sink accepted (`previous`, `contacts`, `gyroMoving`). Any difference is
/// owed: it is offered again by the next report or by the manager's retry, so a rejected
/// release does not depend on the controller changing again (the sources deduplicate
/// unchanged reports).
@MainActor final class NativeSteamSlot {
    let index: UInt8
    let device: ControllerDevice
    let presentation: ControllerPresentation
    /// The client's handle for this attachment; set when the arrival is accepted.
    var attachment: ControllerAttachment?
    private var admission: ControllerInputState.Admission
    /// The last state the sink accepted.
    private var previous: ControllerInputState?
    /// The state the host should hold now; nil until the first admitted report.
    private var latest: ControllerInputState?
    /// Contacts the sink accepted, per pad.
    private var contacts = [SteamControllerReport.Contact?](repeating: nil, count: 2)
    /// Contacts the host should hold now, per pad.
    private var latestContacts = [SteamControllerReport.Contact?](repeating: nil, count: 2)
    private var heldTouches: [Bool]
    private var battery: SteamControllerBattery?
    private var attributes: SteamControllerAttributes?
    private var announced = false
    /// The host's truth: the last gyro sample it accepted was moving.
    private var gyroMoving = false
    /// An ordinary gyro zero the sink did not accept while the host moves. The source records
    /// the zero it published, so an unchanged zero would not come again (R1 parity).
    private var gyroZeroRejected = false
    /// Advanced by pause and resume (admission changes). A client call that returns after one
    /// of them stops the operation that made it: the newer state wins. A rate change is not an
    /// admission change and stops nothing.
    private var phase: UInt64 = 0
    /// Sensors the host stopped (rate 0). Samples the source queued before it saw the stop arrive
    /// here later; they are dropped so they cannot follow the terminal zero (R1 F1).
    private var stoppedSensors: Set<MotionSensor> = []
    /// Input paused (focus loss): the slot stays attached; reports only update `latest`.
    private(set) var paused = false
    /// After a resume (or a slot made from a stale report), no report is gameplay input until
    /// the source's baseline says which controls are held now. A gameplay change never
    /// becomes the baseline.
    private(set) var awaitingBaseline = false

    static func device(_ link: NativeSteamControllerLink?, offersMotion: Bool = true) -> ControllerDevice {
        let transport = link?.transport ?? .usb
        var features: ControllerDevice.Features = [.analogTriggers, .rumble, .touchpads, .steamHaptics, .steamAttributes]
        if offersMotion { features.insert(.motion) }
        if link?.reportsBattery ?? true { features.insert(.battery) }
        if transport == .bluetooth { features.insert(.steamSettings) }
        return ControllerDevice(route: .nativeSteam(transport), kind: .steamController, features: features,
                                buttons: ControllerButtons(rawValue: SteamControllerReport.supportedButtons))
    }

    init(index: UInt8, device: ControllerDevice, presentation: ControllerPresentation, initial: SteamControllerReport) {
        self.index = index
        self.device = device
        self.presentation = presentation
        admission = .init(held: initial.state)
        heldTouches = [initial.leftPad != nil, initial.rightPad != nil]
    }

    private var presentsMotion: Bool { presentation.motion && device.features.contains(.motion) }
    private var presentsBattery: Bool { presentation.battery && device.features.contains(.battery) }
    private var presentsAttributes: Bool { presentation.steamAttributes && device.features.contains(.steamAttributes) }
    private var presentsTouch: Bool { presentation.touch != .none && device.features.contains(.touchpads) }

    /// Stops forwarding input while the host keeps this controller attached: held controls,
    /// pad contacts and a moving gyro are neutralized. Returns the neutral state's delivery;
    /// whatever the sink did not accept stays owed.
    func pause(_ sink: any ControllerSink, mask: UInt16) -> ControllerDelivery {
        guard !paused else { return .accepted }
        paused = true
        phase &+= 1
        return neutralize(sink, mask: mask)
    }

    /// Forwards input again. Controls and contacts held across the pause must be released
    /// before they count, so nothing jumps into the game.
    func resume() {
        guard paused else { return }
        paused = false
        phase &+= 1
        awaitingBaseline = true
    }

    /// The slot was made from a report published before the current admission epoch.
    func requireBaseline() { awaitingBaseline = true }

    /// The source's current report for the resume being admitted: what it holds stays filtered
    /// until released. Nothing is sent. Returns false if no baseline was pending.
    @discardableResult func baseline(_ report: SteamControllerReport) -> Bool {
        guard !paused, awaitingBaseline else { return false }
        awaitingBaseline = false
        admission = .init(held: report.state)
        heldTouches = [report.leftPad != nil, report.rightPad != nil]
        return true
    }

    /// Offers the arrival, then replays the metadata this link already read. Returns the
    /// arrival's delivery.
    func announce(_ sink: any ControllerSink, mask: UInt16) -> ControllerDelivery {
        let delivery = sink.arrival(slot: index, slots: mask, device: device, presentation: presentation)
        guard delivery.isAccepted else { return delivery }
        announced = true
        // Arrival precedes metadata on the same reliable channel.
        if let attributes { sendAttributes(attributes, sink) }
        if let battery { sendBattery(battery, sink) }
        return delivery
    }

    func attributes(_ value: SteamControllerAttributes, sink: any ControllerSink) {
        attributes = value
        if announced { sendAttributes(value, sink) }
    }
    private func sendAttributes(_ value: SteamControllerAttributes, _ sink: any ControllerSink) {
        if presentsAttributes { _ = sink.steamAttributes(slot: index, value) }
    }

    func battery(_ value: SteamControllerBattery, sink: any ControllerSink) {
        battery = value
        if announced { sendBattery(value, sink) }
    }
    private func sendBattery(_ value: SteamControllerBattery, _ sink: any ControllerSink) {
        if presentsBattery { _ = sink.battery(slot: index, state: value.state, percent: value.percent) }
    }

    /// What the host accepted is recorded first. A sensor stopped from inside a call skips
    /// the rest of its samples; a pause or resume drops the rest of the batch. A moving gyro
    /// the host took after either is owed its zero (`owesGyroZero`), which the manager offers
    /// once the call has returned.
    func motion(_ samples: [MotionSample], sink: any ControllerSink) {
        guard announced, !paused, presentsMotion else { return }
        let start = phase
        for sample in samples where !stoppedSensors.contains(sample.sensor) {
            let accepted = sink.motion(slot: index, sample).isAccepted
            if sample.sensor == .gyroscope {
                if accepted { gyroMoving = sample != .zero(.gyroscope); gyroZeroRejected = false }
                else if sample == .zero(.gyroscope), gyroMoving { gyroZeroRejected = true }
            }
            guard phase == start else { return }
        }
    }

    /// One gameplay report. The report's state and contacts are recorded before any client
    /// call, so nothing a call does (a rate request, say) can lose the physical truth: what the
    /// sink did not take stays owed. A pause or resume from inside a call drops the rest of the
    /// report's offers (a pause already neutralized it).
    func update(_ report: SteamControllerReport, sink: any ControllerSink, mask: UInt16) {
        guard !paused, !awaitingBaseline else { return }
        let start = phase
        latest = admission.admit(report.state)
        if presentsTouch { latestContacts = [admitted(report.leftPad, pad: 0), admitted(report.rightPad, pad: 1)] }
        // A rejected terminal zero is retried with the next report rather than forgotten.
        if owesGyroZero { stopGyro(sink) }
        guard phase == start else { return }
        offerState(sink, mask: mask)
        guard phase == start else { return }
        offerTouches(sink)
    }

    /// A contact held since attach or resume is filtered until it lifts.
    private func admitted(_ contact: SteamControllerReport.Contact?, pad: Int) -> SteamControllerReport.Contact? {
        if heldTouches[pad] { heldTouches[pad] = contact != nil; return nil }
        return contact
    }

    /// Offers `latest` if the sink has not accepted it (or always, with `force`). Returns the
    /// delivery, or nil if nothing was offered.
    @discardableResult func offerState(_ sink: any ControllerSink, mask: UInt16, force: Bool = false) -> ControllerDelivery? {
        guard let latest, force || previous != latest else { return nil }
        let delivery = sink.state(slot: index, slots: mask, latest.keeping(presentation.buttons))
        if delivery.isAccepted { previous = latest }
        return delivery
    }

    /// Offers each pad's current contact where the host holds another (an end after a
    /// rejected end, or the current position after a rejected move).
    func offerTouches(_ sink: any ControllerSink) {
        let start = phase
        for pad in contacts.indices where contacts[pad] != latestContacts[pad] {
            touch(latestContacts[pad], pad: pad, sink: sink)
            guard phase == start else { return }
        }
    }

    private func touch(_ contact: SteamControllerReport.Contact?, pad: Int, sink: any ControllerSink) {
        guard contact != contacts[pad] else { return }
        let phase: ControllerTouch.Phase = contact == nil ? .ended : (contacts[pad] == nil ? .began : .moved)
        let x = contact?.x ?? 0
        let combined = presentation.touch == .combinedSurface
        let event = ControllerTouch(phase: phase, surface: combined ? 0 : UInt8(pad), finger: combined ? UInt32(pad) : 0,
                                    x: combined ? (Float(pad) + x) / 2 : x, y: contact?.y ?? 0, pressure: contact?.pressure ?? 0)
        if sink.touch(slot: index, event).isAccepted { contacts[pad] = contact }
    }

    /// The host's rate request, recorded before the source hears it and before any zero is
    /// offered (a host integrating angular rate must not keep the last nonzero sample).
    func setMotionRate(_ sensor: MotionSensor, hz: UInt16) {
        if hz == 0 { stoppedSensors.insert(sensor) } else { stoppedSensors.remove(sensor) }
    }

    /// The request applied to the slot alone: recorded, then a stopped gyro's zero offered.
    func motionRate(_ sensor: MotionSensor, hz: UInt16, sink: any ControllerSink) {
        setMotionRate(sensor, hz: hz)
        if sensor == .gyroscope, hz == 0 { stopGyro(sink) }
    }

    /// A gyro zero is owed: the host holds a nonzero rate while the gyro is stopped or paused,
    /// or after the sink refused the controller's own zero.
    var owesGyroZero: Bool { gyroMoving && (paused || stoppedSensors.contains(.gyroscope) || gyroZeroRejected) }
    /// A contact the host holds differs from the pad's current one.
    var owesTouch: Bool { contacts != latestContacts }
    /// Anything the host should have but the sink has not accepted.
    var owesDelivery: Bool { (latest != nil && previous != latest) || owesTouch || owesGyroZero }
    /// The sink accepted the state the host should hold now.
    var holdsAcceptedState: Bool { latest != nil && previous == latest }

    /// Offers everything owed again: the gyro zero, pad contacts and the current state.
    func retry(_ sink: any ControllerSink, mask: UInt16) {
        let start = phase
        if owesGyroZero { stopGyro(sink) }
        guard phase == start else { return }
        offerTouches(sink)
        guard phase == start else { return }
        offerState(sink, mask: mask)
    }

    func stopGyro(_ sink: any ControllerSink) {
        if gyroMoving, sink.motion(slot: index, .zero(.gyroscope)).isAccepted { gyroMoving = false; gyroZeroRejected = false }
    }

    /// Zeroes the gyro, ends contacts and sends a neutral state with `mask` (the removal of
    /// this slot when the mask leaves it out). Returns the neutral state's delivery.
    @discardableResult func release(_ sink: any ControllerSink, mask: UInt16) -> ControllerDelivery {
        stopGyro(sink)
        return neutralize(sink, mask: mask)
    }

    private func neutralize(_ sink: any ControllerSink, mask: UInt16) -> ControllerDelivery {
        if owesGyroZero { stopGyro(sink) }
        latest = .neutral
        latestContacts = [nil, nil]
        offerTouches(sink)
        return offerState(sink, mask: mask, force: true) ?? .accepted
    }
}

/// Attributes and battery that arrive before a native link's slot is announced. They are read
/// once per connection, so a failed arrival keeps them for the next attempt (R1 F3).
@MainActor struct NativeArrivalMetadata {
    var attributes: [UInt64: SteamControllerAttributes] = [:]
    var batteries: [UInt64: SteamControllerBattery] = [:]

    /// Gives the slot this link's pending metadata; the slot replays it after an accepted
    /// arrival. Nothing is consumed: `remove` once the arrival is accepted.
    func prime(_ slot: NativeSteamSlot, id: UInt64, sink: any ControllerSink) {
        if let value = attributes[id] { slot.attributes(value, sink: sink) }
        if let value = batteries[id] { slot.battery(value, sink: sink) }
    }

    mutating func remove(_ id: UInt64) { attributes[id] = nil; batteries[id] = nil }
}
