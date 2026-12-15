#if os(iOS)
import CoreBluetooth
import Foundation
import MoonlightControllerCore

/// What a client persists for the direct Bluetooth link: the remembered controller and whether
/// the user disconnected it. The client chooses the storage; values are local, never diagnostics.
public protocol SteamControllerBluetoothStore: Sendable {
    func loadRemembered() -> UUID?
    func saveRemembered(_ id: UUID)
    func loadUserDisconnected() -> Bool
    func saveUserDisconnected(_ value: Bool)
}

/// The iPhone/iPad direct link to a 2026 Steam Controller over Valve's custom GATT service,
/// following SDL's iOS backend (libsdl-org/SDL 9a8de4ad52eb405b8a42fb15ed78b64d435c37e0,
/// src/hidapi/ios/hid.m). The connection flow is `SteamControllerBluetoothFlow`; the per-capture
/// protocol is `SteamControllerBLELink`. Everything here runs on one serial queue, which is also
/// the CoreBluetooth delegate queue. Identifiers, serials and report bytes are never logged.
///
/// Creating one does nothing: the CoreBluetooth manager (and its permission prompt) is created
/// only by an explicit connect, a foreground reconnect or a stream start, as the flow decides.
/// The client owns one instance for the app's lifetime and presents `onChange`'s status.
public final class SteamControllerBluetoothCentral: NSObject, @unchecked Sendable {
    public typealias Change = @Sendable (SteamControllerBluetoothDisplay, [UUID]) -> Void

    static var service: CBUUID { CBUUID(string: "100F6C32-1735-4313-B402-38567131E5F3") }
    static var deviceInformation: CBUUID { CBUUID(string: "180A") }
    /// Valve maps each report id to characteristic 100F6C(id + 0x35)-1735-4313-B402-38567131E5F3.
    static func characteristic(reportID: UInt8) -> CBUUID {
        CBUUID(string: String(format: "100F6C%02X-1735-4313-B402-38567131E5F3", Int(reportID) + 0x35))
    }
    static func reportID(_ uuid: CBUUID) -> UInt8? {
        let text = uuid.uuidString.uppercased()
        guard text.hasPrefix("100F6C"), text.hasSuffix("-1735-4313-B402-38567131E5F3"),
              let value = UInt8(text.dropFirst(6).prefix(2), radix: 16), value > 0x35 else { return nil }
        return value - 0x35
    }
    static var featureCharacteristic: CBUUID { CBUUID(string: "100F6C34-1735-4313-B402-38567131E5F3") }
    private static let tickInterval: TimeInterval = 0.04
    private static let retireRetry: TimeInterval = 1

    /// The current authorization, from a class read that never prompts.
    public static var currentAuthorization: SteamControllerBluetoothFlow.Authorization {
        switch CBManager.authorization { // A class read; it never prompts (design Q1).
        case .allowedAlways: .allowed
        case .denied: .denied
        case .restricted: .restricted
        default: .notDetermined
        }
    }

    private let store: any SteamControllerBluetoothStore
    private let onChange: Change
    private let queue = DispatchQueue(label: "moonlight-apple-controllers.steam-controller-ble")
    private var central: CBCentralManager?
    private var flow: SteamControllerBluetoothFlow
    private var known: [UUID: CBPeripheral] = [:]
    private var timers: [String: DispatchWorkItem] = [:]
    private var port: Port?
    private var ready = false
    /// Which callbacks belong to the current attempt (cancellation is asynchronous).
    private var ownership = SteamControllerBluetoothOwnership()
    /// A disconnect waiting for the controller's stop and settings restoration to be written.
    private var drains = SteamControllerRestoreDrains()
    /// The port each drain is restoring, to match its write completions.
    private var drainPorts: [UUID: Port] = [:]

    // One stream capture at a time.
    private var capture = SteamControllerCaptureOwnership()
    /// Each capture's links until it stops, the stops waiting for those links' writes, and
    /// the completions waiting on them.
    private var stops = SteamControllerCaptureStops()
    private var stopCompletions: [UUID: [@Sendable () -> Void]] = [:]
    /// Captures that have stopped: an attach submitted earlier never revives one.
    private var stoppedCaptures: Set<UUID> = []
    private var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    private var link: SteamControllerBLELink?
    private var nextConnectionID: UInt64 = 1
    private var linkRetryAfter: TimeInterval = 0
    private var tickTimer: DispatchSourceTimer?

    public init(store: any SteamControllerBluetoothStore, onChange: @escaping Change) {
        self.store = store
        self.onChange = onChange
        flow = SteamControllerBluetoothFlow(authorization: Self.currentAuthorization, remembered: store.loadRemembered(),
                                            userDisconnected: store.loadUserDisconnected())
        super.init()
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// A user, scene or stream event for the connection flow.
    public func handle(_ event: SteamControllerBluetoothFlow.Event) {
        queue.async {
            switch event {
            case .connectTapped, .becameActive, .streamStarting:
                // Access can change in Settings while the app runs; no manager callback reports it
                // when no manager exists yet. A class read never prompts.
                self.apply(.authorization(Self.currentAuthorization))
            default: break
            }
            self.apply(event)
        }
    }

    private func apply(_ event: SteamControllerBluetoothFlow.Event) {
        dispatchPrecondition(condition: .onQueue(queue))
        let commands = flow.handle(event)
        for command in commands { run(command) }
        let display = flow.display
        let candidates: [UUID] = if case .choosing(let ids) = flow.phase { ids } else { [] }
        onChange(display, candidates)
    }

    private func run(_ command: SteamControllerBluetoothFlow.Command) {
        switch command {
        case .createManager:
            guard central == nil else { return }
            // No system power alert: the page shows its own Bluetooth Off state.
            central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        case .retrieve(let quiet):
            guard let central else { return }
            var found = central.retrieveConnectedPeripherals(withServices: [Self.deviceInformation]).filter(Self.isSteam)
            if quiet, let remembered = flow.remembered, !found.contains(where: { $0.identifier == remembered }),
               let peripheral = central.retrievePeripherals(withIdentifiers: [remembered]).first {
                found.append(peripheral)
            }
            for peripheral in found { known[peripheral.identifier] = peripheral }
            apply(.retrieved(found.map(\.identifier)))
        case .scan:
            central?.scanForPeripherals(withServices: nil, options: nil)
            schedule("scan", after: SteamControllerBluetoothFlow.scanSeconds) { $0.central?.stopScan(); $0.apply(.scanEnded) }
        case .stopScan:
            central?.stopScan()
            cancelTimer("scan"); cancelTimer("choice")
        case .scheduleChoice:
            schedule("choice", after: SteamControllerBluetoothFlow.choiceSeconds) { $0.apply(.choiceDue) }
        case .connect(let id):
            guard central != nil else { return }
            // Retrying a controller still being restored: the connect waits for the drain's end.
            execute(drains.connect(id))
        case .cancelConnection(let id):
            cancelTimer("pairing"); cancelTimer("reconnect")
            ownership.cancel(id)
            var pendingWrites: Int?
            if let current = port, current.peripheral.identifier == id {
                // Stop effects and restore the controller's own settings before disconnecting:
                // cancellation does not wait for queued writes. Bounded by a deadline.
                endLink(restore: true)
                port = nil; ready = false
                pendingWrites = current.pendingWrites
                if current.pendingWrites > 0 { drainPorts[id] = current }
            }
            execute(drains.cancel(id, pendingWrites: pendingWrites, now: Self.now()))
        case .schedulePairingTimeout(let id):
            schedule("pairing", after: SteamControllerBluetoothFlow.pairingSeconds) { $0.apply(.pairingTimeout(id)) }
        case .scheduleReconnectWindow(let id):
            schedule("reconnect", after: SteamControllerBluetoothFlow.reconnectSeconds) { $0.apply(.reconnectWindowEnded(id)) }
        case .remember(let id):
            store.saveRemembered(id)
        case .setUserDisconnected(let value):
            store.saveUserDisconnected(value)
        }
    }

    /// Carries out the drain dispatcher's decisions.
    private func execute(_ actions: [SteamControllerRestoreDrains.Action]) {
        for action in actions {
            switch action {
            case .disconnect(let id):
                let peripheral = drainPorts.removeValue(forKey: id)?.peripheral ?? known[id]
                if let peripheral { central?.cancelPeripheralConnection(peripheral) }
            case .connect(let id):
                guard let central else { return }
                if known[id] == nil { known[id] = central.retrievePeripherals(withIdentifiers: [id]).first }
                guard let peripheral = known[id] else { apply(.connectFailed(id)); return }
                central.connect(peripheral, options: nil)
            case .scheduleDeadline(let id):
                schedule("drain-\(id.uuidString)", after: SteamControllerRestoreDrain.seconds) {
                    $0.execute($0.drains.deadline(id, owner: $0.flow.peripheral))
                }
            case .cancelDeadline(let id):
                cancelTimer("drain-\(id.uuidString)")
            }
        }
    }

    private static func isSteam(_ peripheral: CBPeripheral) -> Bool { peripheral.name?.hasPrefix("Steam") == true }

    private func schedule(_ key: String, after seconds: TimeInterval, _ body: @escaping @Sendable (SteamControllerBluetoothCentral) -> Void) {
        cancelTimer(key)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.timers[key] = nil
            body(self)
        }
        timers[key] = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func cancelTimer(_ key: String) { timers.removeValue(forKey: key)?.cancel() }

    // MARK: Capture

    fileprivate func attach(token: UUID, publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) {
        queue.async {
            guard !self.stoppedCaptures.contains(token) else { return }
            // The previous capture's link is restored here; that capture's stop still waits
            // for those writes, because the link stays recorded as its own.
            self.endLink(restore: true)
            self.capture.attach(token)
            self.publish = publish
            self.apply(.streamStarting)
        }
    }

    /// Ends this capture: no event reaches it afterwards, and if it still has the current
    /// link, that link restores the controller (every haptic engine stopped, lizard mode back
    /// on). `completion` runs on the queue once every write of every link this capture started
    /// (its configuration and restoration among them, on the live or a draining port, even for
    /// a link retired earlier) has completed or failed, at `SteamControllerRestoreDrain.seconds`,
    /// or when that connection is gone, whichever is first. The controller stays connected for
    /// the next stream. A second stop of the same capture joins the first.
    fileprivate func detach(token: UUID, completion: @escaping @Sendable () -> Void) {
        queue.async {
            self.stopCompletions[token, default: []].append(completion)
            // A stop still waiting is joined; a later one finds nothing left and completes.
            guard !self.stops.stopping(token) else { return }
            self.stoppedCaptures.insert(token)
            if self.capture.owns(token) {
                self.endLink(restore: true)
                _ = self.capture.detach(token)
                self.publish = nil
            }
            let ports = [self.port].compactMap { $0 } + Array(self.drainPorts.values)
            self.executeStops(self.stops.stop(token) { connection in
                ports.reduce(0) { $0 + $1.pendingWrites(owner: connection) }
            })
        }
    }

    /// Carries out the capture stops' decisions.
    private func executeStops(_ actions: [SteamControllerCaptureStops.Action]) {
        for action in actions {
            switch action {
            case .complete(let token):
                for completion in stopCompletions.removeValue(forKey: token) ?? [] { completion() }
            case .scheduleDeadline(let token):
                schedule("stop-\(token.uuidString)", after: SteamControllerRestoreDrain.seconds) {
                    $0.executeStops($0.stops.deadline(token))
                }
            case .cancelDeadline(let token):
                cancelTimer("stop-\(token.uuidString)")
            }
        }
    }

    /// Runs `body` only for this capture's current link with `id`.
    fileprivate func withLink(token: UUID, id: UInt64,
                              _ body: @escaping @Sendable (SteamControllerBLELink, TimeInterval) -> SteamControllerBLELink.Status?) {
        queue.async {
            guard self.capture.admits(token, id: id, link: self.link?.connectionID), let link = self.link else { return }
            if let status = body(link, Self.now()) { self.settle(status) }
        }
    }

    fileprivate func resumeInput(token: UUID, epoch: UInt64) {
        queue.async {
            guard self.capture.owns(token) else { return }
            self.link?.resumeInput(epoch: epoch)
        }
    }

    /// A rate for this capture's current link. It is remembered for a link the same capture
    /// starts later (a reconnect), never for another capture's.
    fileprivate func setMotionRate(token: UUID, id: UInt64, sensor: MotionSensor, hz: UInt16) {
        queue.async {
            guard self.capture.setMotionRate(token, id: id, link: self.link?.connectionID, sensor: sensor, hz: hz),
                  let link = self.link else { return }
            link.setMotionRate(sensor, hz: hz)
        }
    }

    private func settle(_ status: SteamControllerBLELink.Status) {
        switch status {
        case .active: return
        case .retire:
            apply(.outputRetired)
            linkRetryAfter = Self.now() + Self.retireRetry
            endLink(restore: false)
        case .stale:
            endLink(restore: false)
        }
    }

    /// Ends the current capture link; the next input notification starts a new one.
    private func endLink(restore: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        tickTimer?.cancel(); tickTimer = nil
        guard let link else { return }
        if restore { link.restore() }
        self.link = nil
        port?.owner = nil
        publish?(.removed(link.connectionID))
    }

    private func linkForInput() -> SteamControllerBLELink? {
        if let link { return link }
        // Only the flow's accepted, ready controller becomes a native route.
        guard let publish, let port, case .ready(let owner, _) = flow.phase, owner == port.peripheral.identifier,
              Self.now() >= linkRetryAfter else { return nil }
        let id = nextConnectionID; nextConnectionID &+= 1
        let link = SteamControllerBLELink(connectionID: id, gatt: port, reportsBattery: port.battery != nil,
                                          now: Self.now()) { publish(NativeSteamControllerEvent($0)) }
        for (sensor, hz) in capture.motionRates { link.setMotionRate(sensor, hz: hz) }
        self.link = link
        port.owner = id
        if let token = capture.token { stops.linkStarted(id, capture: token, peripheral: port.peripheral.identifier) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval)
        timer.setEventHandler { [weak self] in
            guard let self, let link = self.link else { return }
            self.settle(link.tick(now: Self.now()))
        }
        timer.resume()
        tickTimer = timer
        return link
    }

    /// The connected peripheral's characteristics. Completions for writes and reads arrive in
    /// request order per characteristic, so each queue entry names the link that issued it;
    /// completions for an ended link (such as its restore writes) are dropped.
    fileprivate final class Port: SteamControllerGATT {
        let peripheral: CBPeripheral
        let input: CBCharacteristic
        let inputReportID: UInt8
        let feature: CBCharacteristic
        let outputs: [UInt8: CBCharacteristic]
        let battery: CBCharacteristic?
        var owner: UInt64?
        var featureWrites: [UInt64?] = []
        var featureReads: [UInt64?] = []
        var outputWrites: [UInt8: [UInt64?]] = [:]
        var pendingWrites: Int { featureWrites.count + outputWrites.values.reduce(0) { $0 + $1.count } }
        func pendingWrites(owner: UInt64) -> Int {
            featureWrites.filter { $0 == owner }.count + outputWrites.values.reduce(0) { $0 + $1.filter { $0 == owner }.count }
        }
        /// Takes the oldest outstanding write on `characteristic` and returns the link that
        /// issued it (completions arrive in request order per characteristic).
        func completeWrite(_ characteristic: CBCharacteristic) -> UInt64? {
            if characteristic === feature { return featureWrites.isEmpty ? nil : featureWrites.removeFirst() }
            guard let id = outputs.first(where: { $0.value === characteristic })?.key,
                  outputWrites[id]?.isEmpty == false else { return nil }
            return outputWrites[id]!.removeFirst()
        }

        init(peripheral: CBPeripheral, input: CBCharacteristic, inputReportID: UInt8, feature: CBCharacteristic,
             outputs: [UInt8: CBCharacteristic], battery: CBCharacteristic?) {
            self.peripheral = peripheral; self.input = input; self.inputReportID = inputReportID
            self.feature = feature; self.outputs = outputs; self.battery = battery
        }
        func writeFeature(_ bytes: [UInt8]) {
            featureWrites.append(owner)
            peripheral.writeValue(Data(bytes), for: feature, type: .withResponse)
        }
        func readFeature() {
            featureReads.append(owner)
            peripheral.readValue(for: feature)
        }
        func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool {
            guard let characteristic = outputs[reportID] else { return false }
            outputWrites[reportID, default: []].append(owner)
            peripheral.writeValue(Data(bytes), for: characteristic, type: .withResponse)
            return true
        }
    }
}

extension SteamControllerBluetoothCentral: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let power: SteamControllerBluetoothFlow.Power = switch central.state {
        case .poweredOn: .on
        case .poweredOff: .off
        case .unsupported: .unsupported
        default: .unknown
        }
        if power != .on {
            // Every connection is gone (CoreBluetooth drops them on reset/off).
            cancelTimer("scan"); cancelTimer("choice"); cancelTimer("pairing"); cancelTimer("reconnect")
            endLink(restore: false); port = nil; ready = false
            execute(drains.reset()); drainPorts = [:]; ownership = SteamControllerBluetoothOwnership()
            executeStops(stops.allConnectionsEnded())
        }
        apply(.managerState(power, Self.currentAuthorization))
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard name?.hasPrefix("Steam") == true else { return }
        known[peripheral.identifier] = peripheral
        apply(.discovered(peripheral.identifier))
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard ownership.didConnect(peripheral.identifier, owner: flow.peripheral) else {
            central.cancelPeripheralConnection(peripheral); return
        }
        peripheral.delegate = self
        peripheral.discoverServices([Self.service])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        // A cancelled attempt's completion is not this attempt's failure.
        if ownership.ended(peripheral.identifier) { apply(.connectFailed(peripheral.identifier)) }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // No outstanding write of this peripheral's connection can complete any more; stops
        // waiting on another peripheral keep waiting.
        executeStops(stops.connectionEnded(peripheral: peripheral.identifier))
        if port?.peripheral.identifier == peripheral.identifier {
            endLink(restore: false); port = nil; ready = false
        }
        execute(drains.disconnected(peripheral.identifier)); drainPorts[peripheral.identifier] = nil
        if ownership.ended(peripheral.identifier) { apply(.disconnected(peripheral.identifier)) }
    }

    /// GATT progress belongs to the current, accepted connection of the flow's peripheral only.
    fileprivate func admits(_ peripheral: CBPeripheral) -> Bool {
        ownership.admits(peripheral.identifier, owner: flow.peripheral)
    }
}

extension SteamControllerBluetoothCentral: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard admits(peripheral) else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            // Not a controller this route supports; end the attempt (S8).
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard admits(peripheral), service.uuid == Self.service, let characteristics = service.characteristics else { return }
        var outputs: [UInt8: CBCharacteristic] = [:]
        var inputs: [UInt8: CBCharacteristic] = [:]
        var feature: CBCharacteristic?
        var battery: CBCharacteristic?
        for characteristic in characteristics {
            if characteristic.uuid == Self.featureCharacteristic { feature = characteristic; continue }
            guard let id = Self.reportID(characteristic.uuid) else { continue }
            switch id {
            case 0x45, 0x47: inputs[id] = characteristic
            case SteamControllerBattery.reportID where characteristic.properties.contains(.notify): battery = characteristic
            case 0x80...: outputs[id] = characteristic
            default: break
            }
        }
        // The 2026 controller's state report (SDL accepts either id; 0x45 is the documented MTU layout).
        let reportID: UInt8 = inputs[0x45] != nil ? 0x45 : 0x47
        guard let feature, let input = inputs[reportID] else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        port = Port(peripheral: peripheral, input: input, inputReportID: reportID, feature: feature,
                    outputs: outputs, battery: battery)
        peripheral.setNotifyValue(true, for: input)
        if let battery { peripheral.setNotifyValue(true, for: battery) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard admits(peripheral), let port, port.peripheral === peripheral else { return }
        if characteristic === port.feature {
            let owner = port.featureReads.isEmpty ? nil : port.featureReads.removeFirst()
            guard let link, owner == link.connectionID else { return }
            settle(link.featureRead(error == nil ? characteristic.value.map(Array.init) : nil, now: Self.now()))
            return
        }
        guard error == nil, let value = characteristic.value else { return }
        let reportID: UInt8
        if characteristic === port.input { reportID = port.inputReportID }
        else if characteristic === port.battery { reportID = SteamControllerBattery.reportID }
        else { return }
        if reportID == port.inputReportID, !ready {
            // The first input notification is the only signal that pairing was accepted (SDL hid.m).
            ready = true
            cancelTimer("pairing"); cancelTimer("reconnect")
            apply(.firstInput(peripheral.identifier))
        }
        linkForInput()?.notified(reportID: reportID, payload: Array(value), now: Self.now())
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let drained = drainPorts[peripheral.identifier], drained.peripheral === peripheral {
            // A write of the drained port completed (or failed); disconnect once all are done.
            executeStops(stops.writeCompleted(owner: drained.completeWrite(characteristic)))
            execute(drains.writeCompleted(peripheral.identifier, owner: flow.peripheral))
            return
        }
        guard let port, port.peripheral === peripheral else { return }
        let success = error == nil
        let feature = characteristic === port.feature
        // Every completion on this port is recorded, so a stopped capture's restoration
        // completes here whatever link is current now and whatever the flow admits.
        let owner = port.completeWrite(characteristic)
        executeStops(stops.writeCompleted(owner: owner))
        guard admits(peripheral), let link, let owner, owner == link.connectionID else { return }
        settle(feature ? link.featureWritten(success: success, now: Self.now())
                       : link.outputWritten(success: success, now: Self.now()))
    }
}

/// One stream capture's view of the shared Bluetooth link: a session's native source. It is
/// one-shot, like the Mac reader: it starts at most once, and once stopped it never attaches
/// again, so a stale capture cannot take the link back.
private final class SteamControllerBluetoothCapture: NativeSteamControllerSource, @unchecked Sendable {
    private enum Phase { case idle, started, stopped }
    private let token = UUID()
    private let central: SteamControllerBluetoothCentral
    private let publish: @Sendable (NativeSteamControllerEvent) -> Void
    /// Guards `phase` and orders submissions: start and stop may come from any thread, and each
    /// submits to the central's serial queue while holding it, so an attach is never queued
    /// after its own stop. The central also refuses an attach for a stopped capture.
    private let lock = NSLock()
    private var phase = Phase.idle
    init(central: SteamControllerBluetoothCentral, publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) {
        self.central = central
        self.publish = publish
    }
    func start() {
        lock.withLock {
            guard phase == .idle else { return }
            phase = .started
            central.attach(token: token, publish: publish)
        }
    }
    func stop(completion: @escaping @Sendable () -> Void) {
        lock.withLock {
            phase = .stopped
            central.detach(token: token, completion: completion)
        }
    }
    func rumble(id: UInt64, low: UInt16, high: UInt16) {
        central.withLink(token: token, id: id) { $0.rumble(low: low, high: high, now: $1) }
    }
    func haptic(id: UInt64, report: [UInt8]) {
        central.withLink(token: token, id: id) { $0.haptic(report, now: $1) }
    }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {
        central.withLink(token: token, id: id) { $0.hostSettings(command: command, triples: triples, now: $1) }
    }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {
        central.setMotionRate(token: token, id: id, sensor: sensor, hz: hz)
    }
    func resumeInput(epoch: UInt64) { central.resumeInput(token: token, epoch: epoch) }
}

extension SteamControllerBluetoothCentral {
    /// A native source for one session: it owns the shared link only while it is the latest
    /// capture, and every command is checked against that ownership.
    public func makeSource(publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) -> any NativeSteamControllerSource {
        SteamControllerBluetoothCapture(central: self, publish: publish)
    }
}
#endif
