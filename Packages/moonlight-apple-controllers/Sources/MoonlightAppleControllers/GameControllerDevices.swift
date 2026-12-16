#if canImport(GameController)
import GameController
import MoonlightControllerCore

/// Physical identity for GameController views. Names and categories come from the framework;
/// nothing here is a host controller type.
public enum GameControllerDevices {
    /// A Valve Steam Controller, whatever profile GameController gives it.
    public static func isSteamController(_ controller: GCController) -> Bool {
        [controller.productCategory, controller.vendorName ?? ""].contains {
            $0.localizedCaseInsensitiveContains("Steam Controller")
        }
    }

    public static func kind(_ controller: GCController) -> ControllerDevice.Kind {
        if isSteamController(controller) { return .steamController }
        switch controller.productCategory {
        case GCProductCategoryXboxOne: return .xbox
        case GCProductCategoryDualSense: return .dualSense
        case GCProductCategoryDualShock4: return .dualShock4
        default:
            let name = controller.vendorName ?? controller.productCategory
            return name.localizedCaseInsensitiveContains("Nintendo") || name.localizedCaseInsensitiveContains("Switch Pro") ? .nintendo : .other
        }
    }

    /// The motion profile this route reads, only for a controller with a gyroscope (as SDL's
    /// Apple backend, src/joystick/apple/SDL_mfijoystick.m, offers both sensors only then).
    static func reportedMotion(_ controller: GCController) -> GCMotion? {
        guard let motion = controller.motion, motion.hasRotationRate else { return nil }
        return motion
    }

    /// What this route implements for the controller.
    public static func device(_ controller: GCController, _ pad: GCExtendedGamepad) -> ControllerDevice {
        var features: ControllerDevice.Features = []
        if pad.leftTrigger.isAnalog || pad.rightTrigger.isAnalog { features.insert(.analogTriggers) }
        if let haptics = controller.haptics {
            features.insert(.rumble)
            if haptics.supportedLocalities.isSuperset(of: [.leftTrigger, .rightTrigger]) { features.insert(.triggerRumble) }
        }
        if reportedMotion(controller) != nil { features.insert(.motion) }
        if controller.battery != nil { features.insert(.battery) }
        if !ExtendedGamepadInput.touchpads(pad).isEmpty { features.insert(.touchSurface) }
        if controller.light != nil { features.insert(.light) }
        if pad is GCDualSenseGamepad { features.insert(.adaptiveTriggers) }
        let buttons = ExtendedGamepadInput.buttonMappings(pad).reduce(ControllerButtons()) { bits, pair in
            pair.0 == nil ? bits : bits.union(pair.1)
        }
        return ControllerDevice(route: .gameController, kind: kind(controller), features: features, buttons: buttons)
    }

    /// The GameController views to leave out because a native link owns that physical controller.
    /// GameController exposes no serial to tie a view to its native link, so one view is excluded per
    /// native link, never every Steam device: a second controller seen only by GameController keeps
    /// playing. Admitted views go first (in slot order), since a claimed controller was usually
    /// already playing through GameController. Matching identities beyond this needs device evidence.
    public static func nativelyOwned(_ connected: [GCController], previous: [Int: GCController], nativeLinks: Int) -> [GCController] {
        guard nativeLinks > 0 else { return [] }
        let steam = connected.filter { isSteamController($0) && $0.extendedGamepad != nil }
        let admitted = previous.sorted { $0.key < $1.key }.map(\.value).filter { view in steam.contains { $0 === view } }
        let others = steam.filter { view in !admitted.contains { $0 === view } }
        return Array((admitted + others).prefix(nativeLinks))
    }
}
#endif
