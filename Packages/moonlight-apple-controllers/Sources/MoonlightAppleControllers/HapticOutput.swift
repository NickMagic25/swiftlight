import CoreHaptics
import Foundation

/// How a continuous effect is handed to CoreHaptics. GameController haptics are rendered by a
/// system daemon, and each route crosses to it differently, so one can be refused while
/// another is accepted. The manager tries them in this order and keeps the first that works
/// for a controller.
public enum HapticRoute: Int, Sendable, CaseIterable {
    /// A looping advanced pattern player. The pattern's events are sent to the daemon when the
    /// player is made.
    case patternPlayer = 1
    /// A basic pattern player; its events are sent when it starts. Plays up to
    /// `HapticOutputLimits.effectDuration` per request.
    case eventPlayer = 2
    /// The pattern as AHAP data; no event objects are sent. Plays up to
    /// `HapticOutputLimits.effectDuration` per request, and stopping it stops the engine.
    case patternData = 3

    var next: HapticRoute? { HapticRoute(rawValue: rawValue + 1) }
}

enum HapticOutputLimits {
    /// The longest a non-looping continuous effect plays before the host's next request. A
    /// host normally restates rumble well within this.
    static let effectDuration: TimeInterval = 30
}

/// A running effect on one actuator.
@MainActor protocol HapticEffect: AnyObject {
    func stop()
}

/// One actuator's engine as the manager drives it: `CHHapticEngine` in production. Every
/// call is synchronous and throws when CoreHaptics refuses it.
@MainActor protocol HapticOutput: AnyObject {
    func start() throws
    func stop()
    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect
}

extension CHHapticEngine: HapticOutput {
    func stop() { stop(completionHandler: nil) }

    func play(_ route: HapticRoute, intensity: Float, sharpness: Float) throws -> any HapticEffect {
        switch route {
        case .patternPlayer:
            let player = try makeAdvancedPlayer(with: Self.pattern(intensity, sharpness, duration: 1))
            player.loopEnabled = true
            try player.start(atTime: CHHapticTimeImmediate)
            return PlayerEffect(player)
        case .eventPlayer:
            let player = try makePlayer(with: Self.pattern(intensity, sharpness, duration: HapticOutputLimits.effectDuration))
            try player.start(atTime: CHHapticTimeImmediate)
            return PlayerEffect(player)
        case .patternData:
            try playPattern(from: Self.ahap(intensity, sharpness))
            return EngineEffect(self)
        }
    }

    private static func pattern(_ intensity: Float, _ sharpness: Float, duration: TimeInterval) throws -> CHHapticPattern {
        try CHHapticPattern(events: [CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)],
            relativeTime: 0, duration: duration)], parameters: [])
    }

    /// The same single continuous event, written as AHAP.
    static func ahap(_ intensity: Float, _ sharpness: Float) throws -> Data {
        let event: [String: Any] = [
            "Time": 0, "EventType": "HapticContinuous", "EventDuration": HapticOutputLimits.effectDuration,
            "EventParameters": [["ParameterID": "HapticIntensity", "ParameterValue": intensity],
                                ["ParameterID": "HapticSharpness", "ParameterValue": sharpness]]]
        return try JSONSerialization.data(withJSONObject: ["Version": 1.0, "Pattern": [["Event": event]]])
    }
}

private final class PlayerEffect: HapticEffect {
    private let player: any CHHapticPatternPlayer
    init(_ player: any CHHapticPatternPlayer) { self.player = player }
    func stop() { try? player.stop(atTime: CHHapticTimeImmediate) }
}

/// A pattern played from data has no player; its engine plays nothing else.
private final class EngineEffect: HapticEffect {
    private let engine: CHHapticEngine
    init(_ engine: CHHapticEngine) { self.engine = engine }
    func stop() { engine.stop(completionHandler: nil) }
}
