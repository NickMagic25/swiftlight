import Foundation
import Testing
import MoonlightAppleControllers
import MoonlightControllerCore

// The Swift runner of the shared Swift/C parity corpus (Tests/ParityCorpus). It replays every
// scenario through the Swift API only (ControllerManager, a Swift source and sink, the Core flow,
// parsers and link) and compares its log with the scenario's golden, minus the `[c] ` lines that
// record C-facade-only behavior. Steps written `c: …` exist only in the C facade (handles,
// notifications, manager destroy, wrong-thread and reentrant calls) and are skipped here; every
// other step has a Swift form. A row whose golden has no engine line at all is reported as
// cancelled ("not applicable") with its `@swift-not-applicable` reason, never as an empty pass.
// The C runner (examples/CScenarioClient) checks the same goldens through the C facade.
// Scripted sources only: no device, HID, Bluetooth or permission prompt.

private let corpus = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("ParityCorpus")

private func scenarios() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: corpus.path)) ?? [])
        .filter { $0.hasSuffix(".scenario") }.sorted()
}
/// The golden's engine lines: everything but the `[c] ` lines only the C facade produces.
private func engineLines(_ name: String) -> [String] {
    let golden = (try? String(contentsOf: corpus.appendingPathComponent(name).deletingPathExtension().appendingPathExtension("golden"), encoding: .utf8)) ?? ""
    return golden.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("[c] ") }
}
/// Rows the Swift API replays and compares (they have engine lines).
private func swiftRows() -> [String] { scenarios().filter { !engineLines($0).isEmpty } }
/// Rows whose every expected line is C-facade-only; reported, not passed.
private func facadeOnlyRows() -> [String] { scenarios().filter { engineLines($0).isEmpty } }

@MainActor private final class Log {
    var lines: [String] = []
    func callAsFunction(_ line: String) { lines.append(line) }
}

private func deliveryName(_ d: ControllerDelivery) -> String {
    switch d { case .accepted: "accepted"; case .blocked: "blocked"; case .unsupported: "unsupported"; case .failed: "failed" }
}
private func delivery(_ s: String) -> ControllerDelivery {
    switch s { case "blocked": .blocked; case "unsupported": .unsupported; case "failed": .failed; default: .accepted }
}
private func kindIndex(_ k: ControllerDevice.Kind) -> Int {
    switch k { case .steamController: 0; case .xbox: 1; case .dualSense: 2; case .dualShock4: 3; case .nintendo: 4; case .other: 5 }
}
private func transportName(_ t: SteamControllerAttributes.Transport) -> String {
    switch t { case .usb: "usb"; case .bluetooth: "bluetooth"; case .puck: "puck" }
}
private func transport(_ s: String) -> SteamControllerAttributes.Transport {
    switch s { case "usb": .usb; case "bluetooth": .bluetooth; default: .puck }
}
private func reportBytes(_ button: String) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 46)
    b[0] = 0x45
    if button == "a" { b[2] = 1 } else if button == "ab" { b[2] = 3 }
    if button == "lpad" { b[5] = 0x02; b[19] = 0x40; b[21] = 0x20; b[23] = 0x40 } // left pad touched (bit 25)
    return b
}
private func f4(_ v: Float) -> String { String(format: "%.4f", Double(v)) }
private func presentBits(_ a: SteamControllerAttributes) -> Int {
    var present = 0
    if a.firmwareBuildTime != nil { present |= 1 << 0 }
    if a.bootloaderBuildTime != nil { present |= 1 << 1 }
    if a.boardRevision != nil { present |= 1 << 2 }
    if a.capabilities != nil { present |= 1 << 3 }
    if a.radioFirmwareBuildTime != nil { present |= 1 << 4 }
    if a.dongleFirmwareBuildTime != nil { present |= 1 << 5 }
    if a.buildID != nil { present |= 1 << 6 }
    if a.unitSerial != nil { present |= 1 << 7 }
    if a.boardSerial != nil { present |= 1 << 8 }
    return present
}
private func report(_ bytes: [UInt8]) -> SteamControllerReport? {
    bytes.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))
}
private func unhex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex, let j = s.index(i, offsetBy: 2, limitedBy: s.endIndex) {
        out.append(UInt8(s[i..<j], radix: 16) ?? 0); i = j
    }
    return out
}

@MainActor private final class ScriptedSink: ControllerSink {
    let label: String, log: Log
    var arrivals: [ControllerDelivery] = []
    var stateResult: ControllerDelivery = .accepted
    var endOnArrival = false, endOnState = false
    weak var session: ControllerSession?
    init(_ label: String, _ log: Log) { self.label = label; self.log = log }

    func arrival(slot: UInt8, slots: UInt16, device: ControllerDevice, presentation: ControllerPresentation) -> ControllerDelivery {
        if endOnArrival { endOnArrival = false; session?.end() }
        let r = arrivals.isEmpty ? .accepted : arrivals.removeFirst()
        let route = if case .nativeSteam(let t) = device.route { transportName(t) } else { "gc" }
        log("sink \(label) arrival slot=\(slot) slots=\(slots) route=\(route) kind=\(kindIndex(device.kind)) -> \(deliveryName(r))")
        return r
    }
    func state(slot: UInt8, slots: UInt16, _ state: ControllerInputState) -> ControllerDelivery {
        if endOnState { endOnState = false; session?.end() }
        log("sink \(label) state slot=\(slot) slots=\(slots) buttons=0x\(String(state.buttons.rawValue, radix: 16)) -> \(deliveryName(stateResult))")
        return stateResult
    }
    func touch(slot: UInt8, _ t: ControllerTouch) -> ControllerDelivery {
        log("sink \(label) touch slot=\(slot) phase=\(t.phase.rawValue) surface=\(t.surface) finger=\(t.finger) x=\(f4(t.x)) y=\(f4(t.y)) p=\(f4(t.pressure))")
        return .accepted
    }
    func motion(slot: UInt8, _ m: MotionSample) -> ControllerDelivery {
        log("sink \(label) motion slot=\(slot) sensor=\(m.sensor.rawValue) x=\(f4(m.x)) y=\(f4(m.y)) z=\(f4(m.z))"); return .accepted
    }
    func battery(slot: UInt8, state: ControllerBatteryState, percent: UInt8?) -> ControllerDelivery {
        log("sink \(label) battery slot=\(slot) state=\(state.rawValue) pct=\(percent ?? 0xFF)"); return .accepted
    }
    func steamAttributes(slot: UInt8, _ attributes: SteamControllerAttributes) -> ControllerDelivery {
        log("sink \(label) attributes slot=\(slot) transport=\(attributes.transport.rawValue) present=0x\(String(presentBits(attributes), radix: 16)) fw=\(attributes.firmwareBuildTime ?? 0) build=\(attributes.buildID ?? "")")
        return .accepted
    }
    func releaseHeldInput() -> ControllerDelivery { log("sink \(label) release-held -> accepted"); return .accepted }
    func inputCleanupFailed() { log("sink \(label) cleanup-failed") }
}

/// A scripted source with the C runner's behavior: cache the last report per connection, answer
/// resume with baselines, hold stop completions until the script completes them.
private final class ScriptedSource: NativeSteamControllerSource, @unchecked Sendable {
    let label: String
    let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var publish: (@Sendable (NativeSteamControllerEvent) -> Void)?
    private var cached: [UInt64: SteamControllerReport] = [:]
    private var completions: [@Sendable () -> Void] = []
    private(set) var stopRequested = false
    private var stopCompleted = false
    /// Complete the stop from inside `stop` itself (the C runner's `complete-in-stop`).
    var completeInStop = false

    init(_ label: String, publish: @escaping @Sendable (NativeSteamControllerEvent) -> Void, log: @escaping @Sendable (String) -> Void) {
        self.label = label; self.publish = publish; self.log = log
    }
    func send(_ event: NativeSteamControllerEvent) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .input(let id, let r): cached[id] = r
        case .removed(let id): cached[id] = nil
        default: break
        }
        publish?(event)
    }
    /// Completes a requested stop once; false if none was requested or it already completed.
    func completeStop() -> Bool {
        lock.lock()
        guard stopRequested, !stopCompleted else { lock.unlock(); return false }
        stopCompleted = true
        let pending = completions; completions = []
        lock.unlock()
        pending.forEach { $0() }
        return true
    }
    func start() { log("source \(label) start") }
    func stop(completion: @escaping @Sendable () -> Void) {
        lock.lock(); let first = !stopRequested; stopRequested = true; completions.append(completion); lock.unlock()
        if first { log("source \(label) stop") }
        if first, completeInStop { _ = completeStop() }
    }
    func rumble(id: UInt64, low: UInt16, high: UInt16) { log("source \(label) rumble conn=\(id) \(low) \(high)") }
    func haptic(id: UInt64, report: [UInt8]) { log("source \(label) haptic conn=\(id) n=\(report.count)") }
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8]) { log("source \(label) settings conn=\(id) cmd=\(command) n=\(triples.count)") }
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16) { log("source \(label) motion-rate conn=\(id) sensor=\(sensor.rawValue) hz=\(hz)") }
    func resumeInput(epoch: UInt64) {
        log("source \(label) resume epoch=\(epoch)")
        lock.lock(); let reports = cached.sorted { $0.key < $1.key }; let publish = publish; lock.unlock()
        for (id, r) in reports { publish?(.baseline(id, r, epoch: epoch)) }
    }
}

/// The scripted GATT of the Core link route.
@MainActor private final class ScriptedGATT: SteamControllerGATT {
    let log: Log
    /// Run once inside the next GATT callback (the Swift form of destroying an owner there:
    /// dropping the runner's reference).
    var inFrame: [() -> Void] = []
    init(_ log: Log) { self.log = log }
    private func hooks() { let h = inFrame; inFrame = []; h.forEach { $0() } }
    nonisolated func writeFeature(_ bytes: [UInt8]) {
        MainActor.assumeIsolated { log("gatt feature n=\(bytes.count) \(bytes.prefix(100).map { String(format: "%02x", $0) }.joined())"); hooks() }
    }
    nonisolated func readFeature() { MainActor.assumeIsolated { log("gatt read"); hooks() } }
    nonisolated func writeOutput(reportID: UInt8, _ bytes: [UInt8]) -> Bool {
        MainActor.assumeIsolated { log("gatt output id=0x\(String(format: "%02x", reportID)) n=\(bytes.count)"); hooks() }
        return (0x80...0x85).contains(reportID)
    }
}

/// Main-queue turns: the engine's native ingress and retries hop through the main queue.
@MainActor private func drain() async {
    for _ in 0..<40 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
    try? await Task.sleep(for: .milliseconds(10))
    for _ in 0..<40 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
}

@MainActor private final class SwiftRunner {
    let log = Log()
    var manager: ControllerManager?
    var sessions: [String: ControllerSession] = [:]
    var sinks: [String: ScriptedSink] = [:]
    var sources: [String: ScriptedSource] = [:]
    var completeInStop: Set<String> = []
    var attachments: [ControllerAttachment] = []
    var flow: SteamControllerBluetoothFlow?
    var gatt: ScriptedGATT?
    var link: SteamControllerBLELink?

    func attachmentLabel(_ a: ControllerAttachment) -> String {
        if let i = attachments.firstIndex(of: a) { return "A\(i + 1)" }
        attachments.append(a); return "A\(attachments.count)"
    }
    func sink(_ label: String) -> ScriptedSink {
        if let s = sinks[label] { return s }
        let s = ScriptedSink(label, log); sinks[label] = s; return s
    }

    func run(_ path: URL) async throws -> [String] {
        for raw in try String(contentsOf: path, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let c = t.first, !c.hasPrefix("@"), c != "c:" else { continue }
            try await step(c, t)
        }
        await drain()
        return log.lines
    }

    private func step(_ c: String, _ t: [String]) async throws {
        switch c {
        case "manager":
            let m = t.count > 1 && t[1] == "retry"
                ? ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: [0.01, 0.01, 0.01])
                // Scripted steps own every retry of a plain row. The default retry first fires
                // after 50 ms; a slow host can take that long between steps, which offers a
                // stored arrival before the scenario's next report (r02 on the tvOS 27.3
                // simulator). Its golden scripts no such retry, so here it never fires.
                : ControllerManager(controllerProvider: { [] }, neutralizationRetryDelays: [3600])
            m.onEvent = { [unowned self] event in
                switch event {
                case .attached(let slot, _, let a): log("event attached slot=\(slot) \(attachmentLabel(a))")
                case .removed(let slot, let a): log("event removed slot=\(slot) \(attachmentLabel(a))")
                case .nativeAccessDenied: log("event kind=3")
                case .nativeAccessRestored: log("event kind=4")
                case .hapticsFailed: log("event kind=5")
                case .hapticsRoute: log("event kind=6")
                // As in the C facade: a manager without the DualSense HID opt-in never emits it.
                case .dualSenseNative: break
                }
            }
            manager = m
        case "begin":
            let label = t[1], sink = sink(label), log = log
            let noSource = t.count > 2 && t[2] == "nosource"
            let factory: ControllerManager.NativeSourceFactory = { [unowned self] publish in
                log("factory \(label)")
                let source = ScriptedSource(label, publish: publish) { line in
                    // Source calls arrive on the main thread, as the engine makes them.
                    MainActor.assumeIsolated { log(line) }
                }
                source.completeInStop = completeInStop.contains(label)
                sources[label] = source
                return source
            }
            let none: ControllerManager.NativeSourceFactory = { @MainActor @Sendable _ in nil }
            let session = manager!.begin(sink: sink, presentation: { .complete($0) }, nativeSource: noSource ? none : factory)
            sink.session = session
            sessions[label] = session
        case "ready": sessions[t[1]]?.transportReady()
        case "pause": sessions[t[1]]?.pause()
        case "resume": sessions[t[1]]?.resume()
        case "end": sessions[t[1]]?.end()
        case "query":
            let s = sessions[t[1]]!
            log("query \(t[1]) active=\(s.isActive ? 1 : 0) quiescent=\(s.isQuiescent ? 1 : 0)")
        case "src":
            let label = t[1]
            switch t[2] {
            case "connected": sources[label]?.send(.connected(UInt64(t[3])!, NativeSteamControllerLink(transport: transport(t[4]), reportsBattery: true)))
            case "input": sources[label]?.send(.input(UInt64(t[3])!, report(reportBytes(t[4]))!))
            case "removed": sources[label]?.send(.removed(UInt64(t[3])!))
            case "battery":
                sources[label]?.send(.battery(UInt64(t[3])!, SteamControllerBattery(state: ControllerBatteryState(rawValue: UInt8(t[4])!)!, percent: UInt8(t[5])!)))
            case "motion":
                sources[label]?.send(.motion(UInt64(t[3])!, [MotionSample(sensor: .accelerometer, x: 1.5, y: -2.25, z: 9.75),
                                                             MotionSample(sensor: .gyroscope, x: 0.125, y: 0.25, z: -0.5)]))
            case "attributes":
                var a = SteamControllerAttributes(transport: .puck)
                a.firmwareBuildTime = 0x1234; a.buildID = "abc"
                sources[label]?.send(.attributes(UInt64(t[3])!, a))
            case "input-thread":
                let source = sources[label]!, event = NativeSteamControllerEvent.input(UInt64(t[3])!, report(reportBytes(t[4]))!)
                await onThread { source.send(event) }
            case "complete-in-stop": completeInStop.insert(label)
            case "stop-complete", "stop-complete-thread":
                guard let source = sources[label], source.stopRequested else { log("\(label) stop-complete: no stop pending"); return }
                let completed = t[2] == "stop-complete" ? source.completeStop() : await onThreadResult { source.completeStop() }
                if completed { log("\(label) stop completed") }
            default: Issue.record("unknown src step \(t[2])")
            }
        case "sink":
            let s = sink(t[1])
            switch t[2] {
            case "arrival": s.arrivals = t.dropFirst(3).map(delivery)
            case "state": s.stateResult = delivery(t[3])
            case "on-arrival": s.endOnArrival = true
            case "on-state": s.endOnState = true
            default: Issue.record("unknown sink step \(t[2])")
            }
        case "feedback": feedback(t)
        case "drain": await drain()
        case "wait":
            try await Task.sleep(for: .milliseconds(Int(t[1])!))
            await drain()
        case "flow": flowStep(t)
        case "report":
            var bytes = reportBytes(t[1])
            if t[1] == "short" { bytes = Array(bytes.prefix(10)) }
            guard let r = report(bytes) else { log("report \(t[1]) -> invalid"); return }
            let s = r.state
            log("report \(t[1]) buttons=0x\(String(s.buttons.rawValue, radix: 16)) lt=\(s.leftTrigger) rt=\(s.rightTrigger) lx=\(s.leftX) ly=\(s.leftY) rx=\(s.rightX) ry=\(s.rightY) pads=\(r.leftPad == nil ? 0 : 1)/\(r.rightPad == nil ? 0 : 1)")
        case "battery-report":
            var bytes = [UInt8](repeating: 0, count: 15)
            bytes[0] = 0x43; bytes[1] = UInt8(t[1])!; bytes[2] = UInt8(t[2])!
            guard let b = bytes.withUnsafeBufferPointer(SteamControllerBattery.init(bytes:)) else { log("battery-report -> invalid"); return }
            log("battery-report \(t[1]) \(t[2]) -> state=\(b.state.rawValue) pct=\(b.percent ?? 0xFF)")
        case "imu":
            // Same synthetic report as the C runner: accel words 1000,-2000,4000, gyro 100,-200,300.
            var bytes = [UInt8](repeating: 0, count: 54)
            bytes[0] = t[1] == "42" ? 0x42 : t[1] == "47" ? 0x47 : 0x45
            let count = t[1] == "short" ? 40 : bytes[0] == 0x42 ? 54 : 46
            for (i, w) in [Int16(1000), -2000, 4000, 100, -200, 300].enumerated() {
                let u = UInt16(bitPattern: w); bytes[34 + 2 * i] = UInt8(u & 0xFF); bytes[35 + 2 * i] = UInt8(u >> 8)
            }
            guard let s = Array(bytes.prefix(count)).withUnsafeBufferPointer(SteamControllerIMU.samples) else { log("imu \(t[1]) -> invalid"); return }
            let a = s.accelerometer, g = s.gyroscope
            log("imu \(t[1]) accel=\(a.sensor.rawValue):\(f4(a.x)),\(f4(a.y)),\(f4(a.z)) gyro=\(g.sensor.rawValue):\(f4(g.x)),\(f4(g.y)),\(f4(g.z))")
        case "haptic-size":
            if let size = SteamHapticReport.size(UInt8(t[1], radix: 16)!) { log("haptic-size \(t[1]) -> \(size)") } else { log("haptic-size \(t[1]) -> none") }
        case "haptic-valid":
            log("haptic-valid \(t[1]) -> \(SteamHapticReport.isValid(t[1] == "-" ? [] : unhex(t[1])) ? 1 : 0)")
        case "link": linkStep(t)
        default:
            Issue.record("step \(c) has no Swift form; write it as a c: step")
        }
    }

    private func feedback(_ t: [String]) {
        let label = t[1], session = sessions[label]!
        let kind = t[4], a = Array(t.dropFirst(5))
        let command: ControllerFeedback = switch kind {
        case "rumble": .rumble(low: UInt16(a[0])!, high: UInt16(a[1])!)
        case "settings": .steamSettings(command: UInt8(a[0])!, triples: [])
        case "haptic": .steamHaptic(unhex(a[0]))
        case "motion": .motionRate(MotionSensor(rawValue: UInt8(a[0])!)!, hz: UInt16(a[1])!)
        default: .light(red: UInt8(a[0])!, green: UInt8(a[1])!, blue: UInt8(a[2])!)
        }
        let result: ControllerFeedbackResult
        let target: String
        if t[2] == "slot" {
            result = session.feedback(slot: Int(t[3])!, command); target = "slot=\(t[3])"
        } else {
            let index = Int(t[3].dropFirst())! - 1
            result = session.feedback(to: attachments[index], command); target = "att=\(t[3])"
        }
        let text = switch result {
        case .accepted(.nativeSteam(let connection)): "accepted native \(connection)"
        case .accepted(.gameController): "accepted gc 0"
        // Unreachable without the DualSense HID opt-in; no corpus row produces it.
        case .accepted(.nativeDualSense): "accepted dualsense 0"
        case .paused: "paused"
        case .unsupported: "unsupported"
        case .invalid: "invalid"
        case .detached: "detached"
        case .ended: "ended"
        }
        log("feedback \(label) \(target) \(kind) -> \(text)")
    }

    // MARK: Core flow route

    private func uuid(_ label: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[15] = UInt8(label.dropFirst())!
        return bytes.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
    private func uuidLabel(_ id: UUID) -> String { "U\(id.uuid.15)" }
    private func authorization(_ s: String) -> SteamControllerBluetoothFlow.Authorization {
        switch s { case "allowed": .allowed; case "denied": .denied; case "restricted": .restricted; default: .notDetermined }
    }
    private func displayName(_ d: SteamControllerBluetoothDisplay) -> String {
        switch d {
        case .permissionNotAsked: "permissionNotAsked"
        case .notConnected: "notConnected"
        case .looking: "looking"
        case .choosing(let n): "choosing(\(n))"
        case .connecting: "connecting"
        case .connected(let stopped): "connected(stopped=\(stopped ? 1 : 0))"
        case .reconnecting: "reconnecting"
        case .notFound: "notFound"
        case .couldNotConnect: "couldNotConnect"
        case .disconnectedByUser: "disconnectedByUser"
        case .bluetoothOff: "bluetoothOff"
        case .denied: "denied"
        case .restricted: "restricted"
        case .unsupported: "unsupported"
        }
    }
    private func commandName(_ c: SteamControllerBluetoothFlow.Command) -> String {
        switch c {
        case .createManager: "createManager"
        case .retrieve(let quiet): "retrieve(\(quiet ? 1 : 0))"
        case .scan: "scan"
        case .stopScan: "stopScan"
        case .scheduleChoice: "scheduleChoice"
        case .connect(let id): "connect(\(uuidLabel(id)))"
        case .cancelConnection(let id): "cancelConnection(\(uuidLabel(id)))"
        case .schedulePairingTimeout(let id): "schedulePairingTimeout(\(uuidLabel(id)))"
        case .scheduleReconnectWindow(let id): "scheduleReconnectWindow(\(uuidLabel(id)))"
        case .remember(let id): "remember(\(uuidLabel(id)))"
        case .setUserDisconnected(let v): "setUserDisconnected(\(v ? 1 : 0))"
        }
    }
    private func flowStep(_ t: [String]) {
        // Destroying the owner is dropping the reference. (A too-small command buffer has no
        // Swift form, since `handle` returns an array: that step is `c:` only.)
        if t[1] == "destroy" { flow = nil; return }
        if t[1] == "new" {
            let f = SteamControllerBluetoothFlow(authorization: authorization(t[2]), remembered: nil, userDisconnected: false)
            flow = f
            log("flow new display=\(displayName(f.display))")
            return
        }
        let k = t[2]
        let event: SteamControllerBluetoothFlow.Event = switch k {
        case "connectTapped": .connectTapped
        case "cancelTapped": .cancelTapped
        case "disconnectTapped": .disconnectTapped
        case "chose": .chose(uuid(t[3]))
        case "managerState":
            .managerState(t[3] == "on" ? .on : t[3] == "off" ? .off : t[3] == "unsupported" ? .unsupported : .unknown, authorization(t[4]))
        case "retrieved": .retrieved(t.dropFirst(3).map(uuid))
        case "discovered": .discovered(uuid(t[3]))
        case "choiceDue": .choiceDue
        case "scanEnded": .scanEnded
        case "firstInput": .firstInput(uuid(t[3]))
        case "connectFailed": .connectFailed(uuid(t[3]))
        case "disconnected": .disconnected(uuid(t[3]))
        case "pairingTimeout": .pairingTimeout(uuid(t[3]))
        case "reconnectWindowEnded": .reconnectWindowEnded(uuid(t[3]))
        case "outputRetired": .outputRetired
        case "authorization": .authorization(authorization(t[3]))
        case "becameActive": .becameActive
        case "streamStarting": .streamStarting
        default: .enteredBackground
        }
        guard var current = flow else { Issue.record("flow step after release must be a c: step"); return }
        let commands = current.handle(event)
        flow = current
        log("flow ev \(k) -> [\(commands.map(commandName).joined(separator: " "))] display=\(displayName(current.display))")
    }

    // MARK: Core link route

    private func statusName(_ s: SteamControllerBLELink.Status) -> String {
        switch s { case .active: "active"; case .retire: "retire"; case .stale: "stale" }
    }
    private func linkStep(_ t: [String]) {
        let k = t[1]
        if k == "new" {
            let g = ScriptedGATT(log)
            gatt = g
            link = SteamControllerBLELink(connectionID: UInt64(t[2])!, gatt: g, offersMotion: true, reportsBattery: false, now: 0) { [log] event in
                MainActor.assumeIsolated {
                    switch event {
                    case .connected(let id, let transport, let battery):
                        log("link-event connected \(id) transport=\(transport.rawValue) battery=\(battery ? 1 : 0)")
                    case .input(let id, let r): log("link-event input \(id) buttons=0x\(String(r.state.buttons.rawValue, radix: 16))")
                    case .baseline(let id, _, let epoch): log("link-event baseline \(id) epoch=\(epoch)")
                    case .motion(let id, let samples):
                        for m in samples { log("link-event motion \(id) sensor=\(m.sensor.rawValue) x=\(f4(m.x)) y=\(f4(m.y)) z=\(f4(m.z))") }
                    case .battery(let id, let b): log("link-event battery \(id) state=\(b.state.rawValue) pct=\(b.percent ?? 0xFF)")
                    case .attributes(let id, let a):
                        let present = presentBits(a)
                        log("link-event attributes \(id) present=0x\(String(present, radix: 16)) fw=\(a.firmwareBuildTime ?? 0)")
                    }
                }
            }
            return
        }
        // Destroying the owner is dropping the reference (the C runner logs only `[c]` lines).
        if k == "destroy" { link = nil; gatt = nil; return }
        if k == "destroy-in-gatt" { gatt?.inFrame.append { [unowned self] in link = nil; gatt = nil }; return }
        if k == "flow-destroy-in-gatt" { gatt?.inFrame.append { [unowned self] in flow = nil }; return }
        guard let link else { Issue.record("link step after release must be a c: step"); return }
        let status: SteamControllerBLELink.Status
        switch k {
        case "motion": link.setMotionRate(MotionSensor(rawValue: UInt8(t[2])!)!, hz: UInt16(t[3])!); return
        case "resume": link.resumeInput(epoch: UInt64(t[2])!); return
        case "restore": log("link restore -> queued=\(link.restore())"); return
        case "haptic": status = link.haptic(unhex(t[2]), now: Double(t[3])!)
        case "settings": status = link.hostSettings(command: UInt8(t[2])!, triples: t[3] == "-" ? [] : unhex(t[3]), now: Double(t[4])!)
        case "output": status = link.outputWritten(success: t[2] != "0", now: Double(t[3])!)
        case "notify":
            link.notified(reportID: 0x45, payload: [UInt8](repeating: 0, count: 45), now: Double(t[2])!)
            return
        case "written": status = link.featureWritten(success: t[2] != "0", now: Double(t[3])!)
        case "read": status = link.featureRead(t[2] == "nil" ? nil : unhex(t[2]), now: Double(t[3])!)
        case "tick": status = link.tick(now: Double(t[2])!)
        case "rumble": status = link.rumble(low: UInt16(t[2])!, high: UInt16(t[3])!, now: Double(t[4])!)
        default: Issue.record("unknown link step \(k)"); return
        }
        log("link \(k) -> \(statusName(status))")
    }
}

/// Runs `body` on a fresh thread and waits for it without blocking the main actor.
private func onThread(_ body: @escaping @Sendable () -> Void) async {
    _ = await onThreadResult { body(); return true }
}
private func onThreadResult(_ body: @escaping @Sendable () -> Bool) async -> Bool {
    await withCheckedContinuation { c in
        Thread { c.resume(returning: body()) }.start()
    }
}

@Suite(.serialized) @MainActor struct ParityCorpusTests {
    @Test func corpusIsPresent() {
        #expect(scenarios().count >= 20)
        #expect(swiftRows().count + facadeOnlyRows().count == scenarios().count)
    }

    /// Rows with no engine line are not run here: they are reported as cancelled, with the
    /// reason each one states, so the totals above never count them as Swift passes.
    @Test func facadeOnlyRowsAreNotApplicable() throws {
        var reasons: [String] = []
        for name in facadeOnlyRows() {
            let text = try String(contentsOf: corpus.appendingPathComponent(name), encoding: .utf8)
            let reason = text.split(separator: "\n").first { $0.hasPrefix("@swift-not-applicable ") }
            #expect(reason != nil, "\(name) has no engine lines and must say why with @swift-not-applicable")
            reasons.append("\(name): \(reason.map { String($0.dropFirst("@swift-not-applicable ".count)) } ?? "?")")
        }
        guard !reasons.isEmpty else { return }
        try Test.cancel("not applicable to the Swift API (\(reasons.count) C-facade-only rows): \(reasons.joined(separator: "; "))")
    }

    @Test(arguments: swiftRows())
    func swiftRunnerMatchesGolden(_ name: String) async throws {
        let path = corpus.appendingPathComponent(name)
        let golden = engineLines(name)
        let lines = try await SwiftRunner().run(path)
        #expect(lines == golden, "\(name): Swift runner log differs from golden\n--- expected\n\(golden.joined(separator: "\n"))\n--- actual\n\(lines.joined(separator: "\n"))")
    }
}
