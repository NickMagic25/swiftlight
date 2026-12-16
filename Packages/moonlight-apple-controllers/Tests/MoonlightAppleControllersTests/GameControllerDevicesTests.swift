import GameController
import Testing
import MoonlightAppleControllers
import MoonlightControllerCore

@MainActor struct GameControllerDevicesTests {
    @Test func nativeLinksExcludeOneSteamViewEachAndNeverASecondController() {
        let first = SteamNamedController(), second = SteamNamedController(), other = GCController.withExtendedGamepad()
        let connected: [GCController] = [first, second, other]
        #expect(GameControllerDevices.nativelyOwned(connected, previous: [:], nativeLinks: 0).isEmpty)
        let one = GameControllerDevices.nativelyOwned(connected, previous: [0: other, 1: second], nativeLinks: 1)
        #expect(one.count == 1 && one[0] === second, "the admitted Steam view goes first; the other one keeps playing")
        let two = GameControllerDevices.nativelyOwned(connected, previous: [:], nativeLinks: 2)
        #expect(two.count == 2 && two.contains { $0 === first } && two.contains { $0 === second })
        #expect(!GameControllerDevices.nativelyOwned(connected, previous: [:], nativeLinks: 3).contains { $0 === other },
                "never a non-Steam controller")
    }

    // Physical identity is the device's own, not a host family: a snapshot extended gamepad
    // has no motion or battery, so a complete presentation claims neither.
    @Test func aDeviceDescribesWhatTheControllerOffers() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try #require(controller.extendedGamepad)
        let device = GameControllerDevices.device(controller, pad)
        #expect(device.route == .gameController)
        #expect(device.features.contains(.analogTriggers) && !device.features.contains(.motion))
        #expect(!device.features.contains(.steamHaptics) && !device.features.contains(.steamSettings))
        let presented = ControllerPresentation.complete(device)
        #expect(presented.buttons == device.buttons && !presented.motion && presented.touch == .none)
        #expect(!GameControllerDevices.isSteamController(controller) && GameControllerDevices.isSteamController(SteamNamedController()))
    }
}

private final class SteamNamedController: GCController {
    private let source = GCController.withExtendedGamepad()
    override var vendorName: String? { "Steam Controller" }
    override var extendedGamepad: GCExtendedGamepad? { source.extendedGamepad }
}
