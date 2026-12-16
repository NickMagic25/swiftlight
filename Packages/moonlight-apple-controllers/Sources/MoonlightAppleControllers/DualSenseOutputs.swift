#if canImport(GameController)
import GameController
import MoonlightControllerCore

/// A controller light as the manager drives it: `GCDeviceLight` in production.
@MainActor protocol LightOutput: AnyObject {
    /// Red, green and blue, 0...1 each.
    var rgb: [Float] { get set }
}

/// One adaptive trigger as the manager drives it: `GCDualSenseAdaptiveTrigger` in production.
@MainActor protocol AdaptiveTriggerOutput: AnyObject {
    func apply(_ effect: AdaptiveTriggerEffect)
}

extension GCDeviceLight: LightOutput {
    var rgb: [Float] {
        get { [color.red, color.green, color.blue] }
        set { color = GCColor(red: newValue[0], green: newValue[1], blue: newValue[2]) }
    }
}

extension GCDualSenseAdaptiveTrigger: AdaptiveTriggerOutput {
    func apply(_ effect: AdaptiveTriggerEffect) {
        switch effect {
        case .off:
            setModeOff()
        case .feedback(let strengths):
            let z = strengths
            setModeFeedback(resistiveStrengths: .init(values: (z[0], z[1], z[2], z[3], z[4], z[5], z[6], z[7], z[8], z[9])))
        case .weapon(let start, let end, let strength):
            setModeWeaponWithStartPosition(start, endPosition: end, resistiveStrength: strength)
        case .vibration(let amplitudes, let frequency):
            let z = amplitudes
            setModeVibration(amplitudes: .init(values: (z[0], z[1], z[2], z[3], z[4], z[5], z[6], z[7], z[8], z[9])),
                             frequency: frequency)
        }
    }
}

extension AdaptiveTriggerEffect {
    /// Whether the effect is within the ranges `GCDualSenseAdaptiveTrigger` documents.
    var isValid: Bool {
        let unit: (Float) -> Bool = { $0.isFinite && (0...1).contains($0) }
        switch self {
        case .off: return true
        case .feedback(let strengths): return strengths.count == Self.zoneCount && strengths.allSatisfy(unit)
        case .weapon(let start, let end, let strength): return unit(start) && unit(end) && unit(strength) && start < end
        case .vibration(let amplitudes, let frequency):
            return amplitudes.count == Self.zoneCount && amplitudes.allSatisfy(unit) && unit(frequency)
        }
    }
}
#endif
