#if os(iOS)
import CoreBluetooth
import Foundation
import SwiftlightCore

/// The page's view of the direct Bluetooth link. Updated on the main actor.
@MainActor final class SteamControllerBluetoothModel: ObservableObject {
    static let shared = SteamControllerBluetoothModel()
    @Published fileprivate(set) var display: SteamControllerBluetoothDisplay
    /// Opaque choices for S3, in discovery order. Never shown: rows are numbered.
    @Published fileprivate(set) var candidates: [UUID] = []

    private init() {
        display = SteamControllerBluetoothFlow(authorization: SteamControllerBluetooth.currentAuthorization,
                                               remembered: nil, userDisconnected: SteamControllerBluetooth.storedUserDisconnected).display
    }

    func connect() { SteamControllerBluetooth.shared.handle(.connectTapped) }
    func cancel() { SteamControllerBluetooth.shared.handle(.cancelTapped) }
    func disconnect() { SteamControllerBluetooth.shared.handle(.disconnectTapped) }
    func choose(_ id: UUID) { SteamControllerBluetooth.shared.handle(.chose(id)) }
    /// Foreground: reconnect a remembered controller quietly when Bluetooth is already allowed.
    /// Background (not transient inactivity such as the pairing alert) releases every attempt.
    func sceneActive(_ active: Bool) { SteamControllerBluetooth.shared.handle(active ? .becameActive : .enteredBackground) }
}

/// The iPhone/iPad direct link to a 2026 Steam Controller over Valve's custom GATT service,
/// following SDL's iOS backend (libsdl-org/SDL 9a8de4ad52eb405b8a42fb15ed78b64d435c37e0,
/// src/hidapi/ios/hid.m). The connection flow is `SteamControllerBluetoothFlow`; the per-capture
/// protocol is `SteamControllerBLELink`. Everything here runs on one serial queue, which is also
/// the CoreBluetooth delegate queue. Identifiers, serials and report bytes are never logged.
final class SteamControllerBluetooth: NSObject, @unchecked Sendable {
    static let shared = SteamControllerBluetooth()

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

    private static let rememberedKey = "mobile.steamControllerLink"
    private static let userDisconnectedKey = "mobile.steamControllerUserDisconnected"
    static var currentAuthorization: SteamControllerBluetoothFlow.Authorization {
        switch CBManager.authorization { // A class read; it never prompts (design Q1).
        case .allowedAlways: .allowed
        case .denied: .denied
        case .restricted: .restricted
        default: .notDetermined
        }
    }
    static var storedUserDisconnected: Bool { UserDefaults.standard.bool(forKey: userDisconnectedKey) }

    private let queue = DispatchQueue(label: "net.edrisil.swiftlight.steam-controller-ble")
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
    private var sink: (token: UUID, publish: @Sendable (NativeSteamControllerEvent) -> Void)?
    private var link: SteamControllerBLELink?
    private var nextConnectionID: UInt64 = 1
    private var linkRetryAfter: TimeInterval = 0
    private var motionRates: [MotionSensor: UInt16] = [:]
    private var tickTimer: DispatchSourceTimer?

    private override init() {
        let remembered = UserDefaults.standard.string(forKey: Self.rememberedKey).flatMap(UUID.init(uuidString:))
        flow = SteamControllerBluetoothFlow(authorization: Self.currentAuthorization, remembered: remembered,
                                            userDisconnected: Self.storedUserDisconnected)
        super.init()
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func handle(_ event: SteamControllerBluetoothFlow.Event) {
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
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let model = SteamControllerBluetoothModel.shared
                if model.display != display { model.display = display }
                if model.candidates != candidates { model.candidates = candidates }
            }
        }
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
            UserDefaults.standard.set(id.uuidString, forKey: Self.rememberedKey)
        case .setUserDisconnected(let value):
            UserDefaults.standard.set(value, forKey: Self.userDisconnectedKey)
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

    private func schedule(_ key: String, after seconds: TimeInterval, _ body: @escaping @Sendable (SteamControllerBluetooth) -> Void) {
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
            self.endLink(restore: true)
            self.sink = (token, publish)
            self.motionRates = [:]
            self.apply(.streamStarting)
        }
    }

    fileprivate func detach(token: UUID) {
        queue.async {
            guard self.sink?.token == token else { return }
            self.endLink(restore: true)
            self.sink = nil
            self.motionRates = [:]
        }
    }

    fileprivate func withLink(id: UInt64, _ body: @escaping @Sendable (SteamControllerBLELink, TimeInterval) -> SteamControllerBLELink.Status?) {
        queue.async {
            guard let link = self.link, link.connectionID == id else { return }
            if let status = body(link, Self.now()) { self.settle(status) }
        }
    }

    fileprivate func resumeInput(epoch: UInt64) {
        queue.async { self.link?.resumeInput(epoch: epoch) }
    }

    fileprivate func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {
        queue.async {
            self.motionRates[sensor] = hz
            if let link = self.link, link.connectionID == id { link.setMotionRate(sensor, hz: hz) }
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
        sink?.publish(.removed(link.connectionID))
    }

    private func linkForInput() -> SteamControllerBLELink? {
        if let link { return link }
        // Only the flow's accepted, ready controller becomes a native route.
        guard let sink, let port, case .ready(let owner, _) = flow.phase, owner == port.peripheral.identifier,
              Self.now() >= linkRetryAfter else { return nil }
        let id = nextConnectionID; nextConnectionID &+= 1
        let link = SteamControllerBLELink(connectionID: id, gatt: port, reportsBattery: port.battery != nil,
                                          now: Self.now(), publish: sink.publish)
        for (sensor, hz) in motionRates { link.setMotionRate(sensor, hz: hz) }
        self.link = link
        port.owner = id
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

extension SteamControllerBluetooth: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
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
        }
        apply(.managerState(power, Self.currentAuthorization))
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard name?.hasPrefix("Steam") == true else { return }
        known[peripheral.identifier] = peripheral
        apply(.discovered(peripheral.identifier))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard ownership.didConnect(peripheral.identifier, owner: flow.peripheral) else {
            central.cancelPeripheralConnection(peripheral); return
        }
        peripheral.delegate = self
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        // A cancelled attempt's completion is not this attempt's failure.
        if ownership.ended(peripheral.identifier) { apply(.connectFailed(peripheral.identifier)) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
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

extension SteamControllerBluetooth: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard admits(peripheral) else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            // Not a controller this route supports; end the attempt (S8).
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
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

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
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

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let drained = drainPorts[peripheral.identifier], drained.peripheral === peripheral {
            // A write of the drained port completed (or failed); disconnect once all are done.
            execute(drains.writeCompleted(peripheral.identifier, owner: flow.peripheral))
            return
        }
        guard admits(peripheral), let port, port.peripheral === peripheral else { return }
        let success = error == nil
        if characteristic === port.feature {
            let owner = port.featureWrites.isEmpty ? nil : port.featureWrites.removeFirst()
            guard let link, owner == link.connectionID else { return }
            settle(link.featureWritten(success: success, now: Self.now()))
        } else if let id = port.outputs.first(where: { $0.value === characteristic })?.key {
            let owner = port.outputWrites[id]?.isEmpty == false ? port.outputWrites[id]!.removeFirst() : nil
            guard let link, owner == link.connectionID else { return }
            settle(link.outputWritten(success: success, now: Self.now()))
        }
    }
}

/// One stream capture's view of the shared Bluetooth link (`ControllerHub`'s native source).
private final class SteamControllerBluetoothCapture: NativeSteamControllerSource, @unchecked Sendable {
    private let token = UUID()
    private let publish: @Sendable (NativeSteamControllerEvent) -> Void
    init(publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) { self.publish = publish }
    func start() { SteamControllerBluetooth.shared.attach(token: token, publish: publish) }
    func stop() { SteamControllerBluetooth.shared.detach(token: token) }
    func rumble(id: UInt64, low: UInt16, high: UInt16) {
        SteamControllerBluetooth.shared.withLink(id: id) { $0.rumble(low: low, high: high, now: $1) }
    }
    func haptic(id: UInt64, report: [UInt8]) {
        SteamControllerBluetooth.shared.withLink(id: id) { $0.haptic(report, now: $1) }
    }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) {
        SteamControllerBluetooth.shared.withLink(id: id) { $0.hostSettings(command: command, triples: triples, now: $1) }
    }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) {
        SteamControllerBluetooth.shared.setMotionRate(id: id, sensor: sensor, hz: hz)
    }
    func resumeInput(epoch: UInt64) { SteamControllerBluetooth.shared.resumeInput(epoch: epoch) }
}

extension SteamControllerBluetooth {
    static func makeSource(publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void) -> any NativeSteamControllerSource {
        SteamControllerBluetoothCapture(publish: publish)
    }
}
#endif
