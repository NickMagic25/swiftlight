#if canImport(GameController)
import GameController
import XCTest
import MoonlightAppleControllers
import MoonlightControllerCore

/// Uses GameController's snapshot gamepads, whose element values a test can set,
/// so the real framework elements feed the adapter without hardware.
final class ExtendedGamepadInputTests: XCTestCase {
    private let allFlags: [ControllerButtons] = [.a, .b, .x, .y, .up, .down, .left, .right,
        .leftShoulder, .rightShoulder, .menu, .options, .guide, .leftStick, .rightStick]

    func testTheMappingCoversEachNormalizedButtonOnce() {
        let pad = GCController.withExtendedGamepad().extendedGamepad!
        let flags = ExtendedGamepadInput.buttonMappings(pad).map(\.1)
        XCTAssertEqual(flags.count, allFlags.count)
        XCTAssertEqual(Set(flags.map(\.rawValue)), Set(allFlags.map(\.rawValue)))
    }

    func testEachPresentButtonSetsExactlyItsFlag() {
        let pad = GCController.withExtendedGamepad().extendedGamepad!
        var present = 0
        for (button, flag) in ExtendedGamepadInput.buttonMappings(pad) {
            guard let button else { continue }
            present += 1
            // D-pad direction buttons derive from the D-pad's axes.
            let dpad: (Float, Float)? = switch flag {
            case .up: (0, 1)
            case .down: (0, -1)
            case .left: (-1, 0)
            case .right: (1, 0)
            default: nil
            }
            if let dpad { pad.dpad.setValueForXAxis(dpad.0, yAxis: dpad.1) } else { button.setValue(1) }
            XCTAssertEqual(ExtendedGamepadInput.state(pad), ControllerInputState(buttons: flag), "\(flag.rawValue)")
            if dpad != nil { pad.dpad.setValueForXAxis(0, yAxis: 0) } else { button.setValue(0) }
        }
        // The required extended-gamepad controls are always present.
        XCTAssertGreaterThanOrEqual(present, 13)
        XCTAssertEqual(ExtendedGamepadInput.state(pad), .neutral)
    }

    func testTriggersAndSticksCarryTheirValues() {
        let pad = GCController.withExtendedGamepad().extendedGamepad!
        pad.leftTrigger.setValue(0.5)
        pad.rightTrigger.setValue(1)
        pad.leftThumbstick.setValueForXAxis(0.5, yAxis: -0.25)
        pad.rightThumbstick.setValueForXAxis(-1, yAxis: 1)
        let state = ExtendedGamepadInput.state(pad)
        XCTAssertEqual(state, ControllerInputState(leftTrigger: 0.5, rightTrigger: 1,
                                                   leftX: 0.5, leftY: -0.25, rightX: -1, rightY: 1))
        XCTAssertEqual(state.leftTrigger, 127); XCTAssertEqual(state.leftX, 16383); XCTAssertEqual(state.leftY, -8191)
        XCTAssertEqual(state.rightX, -32767); XCTAssertEqual(state.rightY, 32767)
    }

    func testGameplayElementsAreTheMappedButtonsAndEveryAnalogElement() {
        let pad = GCController.withExtendedGamepad().extendedGamepad!
        let elements = ExtendedGamepadInput.gameplayElements(pad)
        let buttons = ExtendedGamepadInput.buttonMappings(pad).compactMap(\.0)
        XCTAssertEqual(elements.count, buttons.count + 11)
        let analog: [GCControllerElement] = [pad.leftTrigger, pad.rightTrigger, pad.dpad, pad.leftThumbstick,
            pad.rightThumbstick, pad.leftThumbstick.yAxis, pad.rightThumbstick.xAxis]
        for element in analog + buttons { XCTAssertTrue(elements.contains { $0 === element }) }
    }

    /// What a consumer does when a route is acquired: the controls held at that
    /// moment stay filtered, while a fresh press works immediately.
    func testHeldOnAcquireIsFilteredThroughTheRealAdapter() {
        let pad = GCController.withExtendedGamepad().extendedGamepad!
        pad.buttonA.setValue(1)
        pad.rightTrigger.setValue(1)
        var admission = ControllerInputState.Admission(held: ExtendedGamepadInput.state(pad))
        pad.buttonB.setValue(1)
        XCTAssertEqual(admission.admit(ExtendedGamepadInput.state(pad)), ControllerInputState(buttons: [.b]))
        pad.buttonA.setValue(0); pad.buttonB.setValue(0); pad.rightTrigger.setValue(0)
        XCTAssertEqual(admission.admit(ExtendedGamepadInput.state(pad)), .neutral)
        pad.buttonA.setValue(1)
        XCTAssertEqual(admission.admit(ExtendedGamepadInput.state(pad)), ControllerInputState(buttons: [.a]))
    }
}
#endif
