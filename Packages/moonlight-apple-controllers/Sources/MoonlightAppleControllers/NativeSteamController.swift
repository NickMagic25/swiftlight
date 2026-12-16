import Foundation
import MoonlightControllerCore

/// Facts about one native link, known before its first input.
public struct NativeSteamControllerLink: Sendable, Equatable {
    public var transport: SteamControllerAttributes.Transport
    /// Whether this link delivers the controller's battery report (0x43).
    public var reportsBattery: Bool

    public init(transport: SteamControllerAttributes.Transport, reportsBattery: Bool = true) {
        self.transport = transport
        self.reportsBattery = reportsBattery
    }
}

/// Events from a native 2026 Steam Controller source (macOS IOHID or iOS CoreBluetooth).
/// Connection IDs are local per source; serials in attributes are host protocol data only.
public enum NativeSteamControllerEvent: Sendable, Equatable {
    /// Published once per connection, before its first input.
    case connected(UInt64, NativeSteamControllerLink)
    case input(UInt64, SteamControllerReport)
    /// The link's current report, published on request even if unchanged, so resumed input
    /// starts from what the controller holds now. `epoch` is the request's, not the publisher's.
    case baseline(UInt64, SteamControllerReport, epoch: UInt64)
    /// Samples admitted by the host's requested rates (accelerometer and/or gyroscope).
    case motion(UInt64, [MotionSample])
    /// Published when the controller's battery report changes.
    case battery(UInt64, SteamControllerBattery)
    /// Read once per connection. Never log these values.
    case attributes(UInt64, SteamControllerAttributes)
    case removed(UInt64)
    case accessDenied(inputMonitoringGranted: Bool)
    case accessRestored
}

/// One capture's native controller owner. Every method may be called from the main actor;
/// implementations hop to their own serial queue. Calls for an unknown connection are ignored.
/// After `stop`, no event is published. A source is one-shot: `start` after `stop` does nothing.
public protocol NativeSteamControllerSource: AnyObject, Sendable {
    func start()
    /// Ends the capture: restores each controller's own settings within its bound, then
    /// releases the source's I/O. `completion` runs once, on the source's queue or the
    /// framework's cancellation callback, after that cleanup (the restoration writes have
    /// completed or failed, or their bound passed) and after the last callback this capture can
    /// deliver. It never waits on the caller's executor. A second call adds its completion to
    /// the same cleanup.
    func stop(completion: @escaping @Sendable () -> Void)
    func rumble(id: UInt64, low: UInt16, high: UInt16)
    func haptic(id: UInt64, report: [UInt8])
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8])
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16)
    /// Input resumed for admission `epoch`: on the source's own queue, publish every link's
    /// current report as `.baseline(id, report, epoch:)` (even if unchanged) and forget the last
    /// sample of each sensor so the next one is sent even if unchanged. Rates are kept.
    func resumeInput(epoch: UInt64)
}

extension NativeSteamControllerEvent {
    /// A Bluetooth LE link's event as a native-source event (field for field).
    public init(_ event: SteamControllerLinkEvent) {
        switch event {
        case .connected(let id, let transport, let reportsBattery):
            self = .connected(id, NativeSteamControllerLink(transport: transport, reportsBattery: reportsBattery))
        case .input(let id, let report): self = .input(id, report)
        case .baseline(let id, let report, let epoch): self = .baseline(id, report, epoch: epoch)
        case .motion(let id, let samples): self = .motion(id, samples)
        case .battery(let id, let battery): self = .battery(id, battery)
        case .attributes(let id, let attributes): self = .attributes(id, attributes)
        }
    }
}

/// Safe, structured facts a controller source reports for diagnostics. None carries input
/// values, serials, attributes or device identifiers; the client chooses whether and how to
/// log or export them.
public enum ControllerDiagnostic: Sendable, Equatable {
    /// Whether a rumble request found its native link.
    case nativeRumbleRouted(connection: UInt64, delivered: Bool)
    /// One native rumble output write and its OS status.
    case nativeRumbleWritten(connection: UInt64, nonzero: Bool, status: Int32)
    /// Opening the HID manager returned this status.
    case hidOpenFailed(status: Int32)
    /// macOS denied a Steam Controller interface.
    case hidAccessDenied(inputMonitoringGranted: Bool)
    /// The controller's desktop mapping could not be turned off yet; it is retried.
    case configureFailed
    /// Output writes kept failing; the link was retired and may reconnect.
    case outputRetired
}
