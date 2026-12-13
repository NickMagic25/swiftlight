import Foundation
import SwiftlightCore

/// Facts about one native link, known before its first input.
struct NativeSteamControllerLink: Sendable, Equatable {
    var transport: SteamControllerAttributes.Transport
    /// Whether this link delivers the controller's battery report (0x43).
    var reportsBattery = true
}

/// Events from a native 2026 Steam Controller source (macOS IOHID or iOS CoreBluetooth).
/// Connection IDs are local per source; serials in attributes are host protocol data only.
enum NativeSteamControllerEvent: Sendable {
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

/// One capture's native controller owner. All methods may be called from the main actor;
/// implementations hop to their own serial queue. Calls for an unknown connection are ignored.
protocol NativeSteamControllerSource: AnyObject, Sendable {
    func start()
    func stop()
    func rumble(id: UInt64, low: UInt16, high: UInt16)
    func haptic(id: UInt64, report: [UInt8])
    func hostSettings(id: UInt64, command: UInt8, triples: [UInt8])
    func setMotionRate(id: UInt64, sensor: MotionSensor, hz: UInt16)
    /// Input resumed for admission `epoch`: on the source's own queue, publish every link's
    /// current report as `.baseline(id, report, epoch:)` (even if unchanged) and forget the last
    /// sample of each sensor so the next one is sent even if unchanged. Rates are kept.
    func resumeInput(epoch: UInt64)
}
