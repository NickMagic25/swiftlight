import XCTest
@testable import SwiftlightCore
import MoonlightControllerCore

final class ControllerMenuInputTests: XCTestCase {
    func testGuideUsesHostSpecialFlagAndDoesNotActivateMenuCommands() {
        XCTAssertEqual(ControllerButtons.guide.rawValue, 0x0400)
        let buttons: ControllerButtons = [.a, .menu, .guide]
        XCTAssertEqual(buttons.rawValue, 0x1410)
        var menu = ControllerMenuInputState()
        XCTAssertEqual(menu.consume(.init(buttons: [.guide]), at: 0), [])
        XCTAssertEqual(menu.consume(.neutral, at: 1), [])
        XCTAssertEqual(menu.consume(.init(buttons: [.guide, .menu]), at: 2), [.settings])
        XCTAssertEqual(menu.consume(.init(buttons: [.guide]), at: 3), [])
        XCTAssertEqual(menu.consume(.init(buttons: [.guide, .a]), at: 4), [.activate])
    }

    // Value quantization and held-input admission are tested with the values in
    // Packages/moonlight-apple-controllers (MoonlightControllerCoreTests).

    func testMenuFaceButtonsAreEdgesAndConflictingPressesDoNotActivate() {
        var menu = ControllerMenuInputState()
        XCTAssertEqual(menu.consume(.init(buttons: [.a]), at: 0), [.activate])
        XCTAssertEqual(menu.consume(.init(buttons: [.a], rightTrigger: 1), at: 1), [])
        XCTAssertEqual(menu.consume(.neutral, at: 2), [])
        XCTAssertEqual(menu.consume(.init(buttons: [.a, .b]), at: 3), [.back])
        _ = menu.consume(.neutral, at: 4)
        XCTAssertEqual(menu.consume(.init(buttons: [.menu]), at: 5), [.settings])
    }

    func testNewMenuRouteDoesNotActivateOrRepeatButtonsAlreadyHeld() {
        let held = ControllerInputState(buttons: [.a, .up])
        var menu = ControllerMenuInputState(held: held)
        XCTAssertEqual(menu.consume(held, at: 1), [])
        XCTAssertNil(menu.repeatAction(at: 2))
        XCTAssertFalse(menu.isRepeating)
        _ = menu.consume(.neutral, at: 3)
        XCTAssertEqual(menu.consume(held, at: 4), [.move(.up), .activate])
    }

    func testMenuDirectionRepeatIsBoundedAndStopsAtNeutral() {
        var menu = ControllerMenuInputState()
        XCTAssertEqual(menu.consume(.init(buttons: [.right]), at: 1), [.move(.right)])
        XCTAssertNil(menu.repeatAction(at: 1.39))
        XCTAssertEqual(menu.repeatAction(at: 1.4), .move(.right))
        // A stalled UI produces a single step, never an accumulated burst.
        XCTAssertEqual(menu.repeatAction(at: 10), .move(.right))
        XCTAssertNil(menu.repeatAction(at: 10.01))
        XCTAssertEqual(menu.consume(.neutral, at: 11), [])
        XCTAssertNil(menu.repeatAction(at: 12))
        XCTAssertFalse(menu.isRepeating)
    }

    func testMenuStickHysteresisAndDPadPriority() {
        var menu = ControllerMenuInputState()
        XCTAssertEqual(menu.consume(.init(leftX: 0.3), at: 0), [])
        XCTAssertEqual(menu.consume(.init(leftX: 0.6), at: 1), [.move(.right)])
        XCTAssertEqual(menu.consume(.init(leftX: 0.4), at: 1.1), [])
        XCTAssertEqual(menu.consume(.init(leftX: 0.3), at: 1.2), [])
        XCTAssertFalse(menu.isRepeating)
        XCTAssertEqual(menu.consume(.init(buttons: [.down], leftX: 1), at: 2), [.move(.down)])
        XCTAssertEqual(menu.consume(.init(leftX: -0.8, leftY: 0.2), at: 3), [.move(.left)])
    }
}
