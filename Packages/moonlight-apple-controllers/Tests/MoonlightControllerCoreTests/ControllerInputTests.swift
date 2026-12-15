import XCTest
import MoonlightControllerCore

final class ControllerInputTests: XCTestCase {
    // Moved from Swiftlight's SwiftlightCoreTests with the values they cover.
    func testWireValuesAreBoundedWithoutAddingAStreamingDeadZone() {
        let input = ControllerInputState(buttons: [.a, .menu], leftTrigger: 1, rightTrigger: 0.5,
            leftX: -1, leftY: 1, rightX: 0.001, rightY: -0.001)
        XCTAssertEqual(input.buttons.rawValue, 0x1010)
        XCTAssertEqual(input.leftTrigger, 255); XCTAssertEqual(input.rightTrigger, 127)
        XCTAssertEqual(input.leftX, -32767); XCTAssertEqual(input.leftY, 32767)
        XCTAssertEqual(input.rightX, 32); XCTAssertEqual(input.rightY, -32)
        let bounded = ControllerInputState(leftTrigger: -2, rightTrigger: 3, leftX: -4, leftY: 4,
                                           rightX: .nan, rightY: .infinity)
        XCTAssertEqual(bounded.leftTrigger, 0); XCTAssertEqual(bounded.rightTrigger, 255)
        XCTAssertEqual(bounded.leftX, -32767); XCTAssertEqual(bounded.leftY, 32767)
        XCTAssertEqual(bounded.rightX, 0); XCTAssertEqual(bounded.rightY, 0)
    }

    func testSelectingAGameAndResumingCaptureCannotReplayHeldControls() {
        let held = ControllerInputState(buttons: [.a, .leftShoulder], leftTrigger: 0.7, leftX: 0.8, rightY: -0.8)
        var admission = ControllerInputState.Admission(held: held)
        XCTAssertEqual(admission.admit(held), .neutral)
        // A new control can be used while the launch/capture buttons remain held.
        let next = admission.admit(.init(buttons: [.a, .b], leftTrigger: 1, leftX: 0.5, rightY: -0.5))
        XCTAssertEqual(next.buttons, [.b]); XCTAssertEqual(next.leftTrigger, 0)
        XCTAssertEqual(next.leftX, 0); XCTAssertEqual(next.rightY, 0)
        XCTAssertEqual(admission.admit(.neutral), .neutral)
        XCTAssertEqual(admission.admit(held), held)
    }

    // The raw values are the wire contract a transport relies on.
    func testButtonRawValuesAreTheGameStreamBits() {
        let expected: [(ControllerButtons, UInt32)] = [
            (.up, 0x0001), (.down, 0x0002), (.left, 0x0004), (.right, 0x0008),
            (.menu, 0x0010), (.options, 0x0020), (.leftStick, 0x0040), (.rightStick, 0x0080),
            (.leftShoulder, 0x0100), (.rightShoulder, 0x0200), (.guide, 0x0400),
            (.a, 0x1000), (.b, 0x2000), (.x, 0x4000), (.y, 0x8000)]
        for (button, raw) in expected { XCTAssertEqual(button.rawValue, raw) }
        XCTAssertEqual(ControllerInputState.neutral, ControllerInputState())
        XCTAssertEqual(ControllerInputState.neutral.buttons.rawValue, 0)
    }

    // Quantization truncates toward zero; a change to rounding would move these values.
    func testQuantizationOfIntermediateValues() {
        let input = ControllerInputState(leftTrigger: 0.25, rightTrigger: 0.75,
                                         leftX: 0.5, leftY: -0.25, rightX: -0.5, rightY: 0.25)
        XCTAssertEqual(input.leftTrigger, 63); XCTAssertEqual(input.rightTrigger, 191)
        XCTAssertEqual(input.leftX, 16383); XCTAssertEqual(input.leftY, -8191)
        XCTAssertEqual(input.rightX, -16383); XCTAssertEqual(input.rightY, 8191)
    }

    func testEachHeldControlIsReleasedIndependently() {
        let held = ControllerInputState(buttons: [.a], leftTrigger: 1, rightTrigger: 1, leftX: 1, rightY: 1)
        var admission = ControllerInputState.Admission(held: held)
        // Only the left trigger returns to rest.
        XCTAssertEqual(admission.admit(.init(buttons: [.a], rightTrigger: 1, leftX: 1, rightY: 1)), .neutral)
        let next = admission.admit(.init(buttons: [.a], leftTrigger: 0.5, rightTrigger: 1, leftX: 1, rightY: 1))
        XCTAssertEqual(next, .init(leftTrigger: 0.5))
    }

    func testAStickStaysHeldUntilBothAxesRest() {
        var admission = ControllerInputState.Admission(held: .init(leftX: 0.8))
        // One axis at rest is not a released stick.
        XCTAssertEqual(admission.admit(.init(leftX: 0, leftY: 0.5)), .neutral)
        XCTAssertEqual(admission.admit(.neutral), .neutral)
        XCTAssertEqual(admission.admit(.init(leftY: 0.5)), .init(leftY: 0.5))
    }

    func testAReleasedButtonIsAdmittedOnItsNextPressWhileOthersStayHeld() {
        var admission = ControllerInputState.Admission(held: .init(buttons: [.a, .b]))
        XCTAssertEqual(admission.admit(.init(buttons: [.b])).buttons, [])
        XCTAssertEqual(admission.admit(.init(buttons: [.a, .b])).buttons, [.a])
        XCTAssertEqual(admission.admit(.neutral).buttons, [])
        XCTAssertEqual(admission.admit(.init(buttons: [.a, .b])).buttons, [.a, .b])
    }

    func testExtendedButtonBitsAreHeldLikeNamedButtons() {
        let grip = ControllerButtons(rawValue: 0x010000)
        var admission = ControllerInputState.Admission(held: .init(buttons: [grip, .a]))
        XCTAssertEqual(admission.admit(.init(buttons: [grip, .a])).buttons, [])
        XCTAssertEqual(admission.admit(.init(buttons: [.a])).buttons, [])
        XCTAssertEqual(admission.admit(.init(buttons: [grip, .a])).buttons.rawValue, 0x010000)
    }

    func testNeutralAdmissionAdmitsEveryControl() {
        var admission = ControllerInputState.Admission(held: .neutral)
        let input = ControllerInputState(buttons: [.a, .guide], leftTrigger: 1, rightTrigger: 0.5,
                                         leftX: -1, leftY: 1, rightX: 0.5, rightY: -0.5)
        XCTAssertEqual(admission.admit(input), input)
    }
}
