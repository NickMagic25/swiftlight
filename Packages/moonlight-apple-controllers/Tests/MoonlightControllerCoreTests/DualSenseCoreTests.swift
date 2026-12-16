import Testing
import MoonlightControllerCore

/// Literal oracles for the touch surface model and the DualSense trigger effect decoder. The
/// expected values are written out by hand from the layout documented on
/// `AdaptiveTriggerEffect.dualSense(type:payload:)`, not computed by the code under test.
struct DualSenseCoreTests {
    // MARK: Touch

    @Test func readingsMapToTheUnitSquareWithTheCentreAsAPosition() {
        #expect(TouchSurface.position(x: 0, y: 0) == TouchContact(x: 0.5, y: 0.5), "the centre is a place, not a lift")
        #expect(TouchSurface.position(x: -1, y: 1) == TouchContact(x: 0, y: 0), "top left")
        #expect(TouchSurface.position(x: 1, y: -1) == TouchContact(x: 1, y: 1), "bottom right")
        #expect(TouchSurface.position(x: 0.5, y: 0) == TouchContact(x: 0.75, y: 0.5))
        #expect(TouchSurface.position(x: 4, y: -4) == TouchContact(x: 1, y: 1), "clamped")
        #expect(TouchSurface.position(x: .nan, y: 0.5) == nil)
    }

    @Test func transitionsBeginMoveAndEndEachFingerInOrder() {
        let a = TouchContact(x: 0.25, y: 0.5), b = TouchContact(x: 0.75, y: 0.5), a2 = TouchContact(x: 0.3, y: 0.5)
        #expect(TouchSurface.transitions(from: [:], to: [0: a, 1: b]) == [
            ControllerTouch(phase: .began, surface: 0, finger: 0, x: 0.25, y: 0.5, pressure: 1),
            ControllerTouch(phase: .began, surface: 0, finger: 1, x: 0.75, y: 0.5, pressure: 1)])
        #expect(TouchSurface.transitions(from: [0: a, 1: b], to: [0: a2, 1: b]) == [
            ControllerTouch(phase: .moved, surface: 0, finger: 0, x: 0.3, y: 0.5, pressure: 1)])
        #expect(TouchSurface.transitions(from: [0: a2, 1: b], to: [1: b]) == [
            ControllerTouch(phase: .ended, surface: 0, finger: 0, x: 0, y: 0, pressure: 0)])
        #expect(TouchSurface.transitions(from: [1: b], to: [1: b]).isEmpty)
    }

    @Test func aContactHeldAtAdmissionIsFilteredUntilItLifts() {
        let a = TouchContact(x: 0.25, y: 0.5), b = TouchContact(x: 0.75, y: 0.5)
        var admission = TouchSurface.Admission(held: [0: a])
        #expect(admission.admit([0: b, 1: b]) == [1: b], "finger 0 is still the held contact, even when it moves")
        #expect(admission.admit([1: b]) == [1: b])
        #expect(admission.admit([0: a, 1: b]) == [0: a, 1: b], "a fresh contact after the lift is admitted")
    }

    // MARK: DualSense trigger effects

    private func payload(_ bytes: [UInt8]) -> [UInt8] { bytes + [UInt8](repeating: 0, count: 10 - bytes.count) }

    @Test func offAndTheEmptyTypeDecodeToOff() {
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x05, payload: payload([])) == .effect(.off))
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x00, payload: payload([])) == .effect(.off))
    }

    /// Feedback from zone 3 onward at strength 8 (level field 7 = 0b111 in zones 3...9).
    @Test func feedbackDecodesEachActiveZonesLevel() {
        // Mask 0b11_1111_1000 = 0x03F8; field: 0b111 at bits 9...29 = 0x3FFFFE00.
        let decoded = AdaptiveTriggerEffect.dualSense(type: 0x21, payload: payload([0xF8, 0x03, 0x00, 0xFE, 0xFF, 0x3F]))
        #expect(decoded == .effect(.feedback(strengths: [0, 0, 0, 1, 1, 1, 1, 1, 1, 1])))
    }

    /// Zones 0 and 9 only, at levels 1 (field 0) and 4 (field 3, bits 27...29 = 0x18000000).
    @Test func feedbackLevelsAreTheFieldPlusOneOverEight() {
        let decoded = AdaptiveTriggerEffect.dualSense(type: 0x21, payload: payload([0x01, 0x02, 0x00, 0x00, 0x00, 0x18]))
        #expect(decoded == .effect(.feedback(strengths: [0.125, 0, 0, 0, 0, 0, 0, 0, 0, 0.5])))
    }

    /// Weapon from zone 2 to zone 6 (mask 0x0044) at strength 5 (byte 2 = 4).
    @Test func weaponDecodesItsStartEndAndStrength() {
        let decoded = AdaptiveTriggerEffect.dualSense(type: 0x25, payload: payload([0x44, 0x00, 0x04]))
        #expect(decoded == .effect(.weapon(start: Float(2) / 9, end: Float(6) / 9, strength: 0.625)))
    }

    @Test func aWeaponMaskMustNameAValidStartAndEnd() {
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x25, payload: payload([0x04, 0x00, 0x04])) == .malformed, "one zone")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x25, payload: payload([0x03, 0x00, 0x04])) == .malformed, "start before 2")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x25, payload: payload([0x04, 0x02, 0x04])) == .malformed, "end after 8")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x25, payload: payload([0x84, 0x00, 0x04])) == .effect(
            .weapon(start: Float(2) / 9, end: Float(7) / 9, strength: 0.625)))
    }

    /// Vibration in zones 5...9 at amplitude 2 (field 1), frequency byte 8 = 51.
    @Test func vibrationDecodesAmplitudesAndFrequency() {
        // Mask 0x03E0; field: 0b001 at bits 15, 18, 21, 24, 27 = 0x09248000.
        let decoded = AdaptiveTriggerEffect.dualSense(type: 0x26, payload: payload([0xE0, 0x03, 0x00, 0x80, 0x24, 0x09, 0, 0, 51]))
        #expect(decoded == .effect(.vibration(amplitudes: [0, 0, 0, 0, 0, 0.25, 0.25, 0.25, 0.25, 0.25], frequency: 0.2)))
    }

    /// Simple feedback (0x01): byte 0 the start along 0...255 of travel, byte 1 the force. The
    /// blocks are ones that independent senders write: ModdedZone's controller tester "Stiff",
    /// SDL's testcontroller and reWASD's "half press" (as Nielk1 transcribes it).
    @Test func simpleFeedbackIsResistanceFromItsStartZoneAtItsForce() {
        let all = { (s: Float) in [Float](repeating: s, count: 10) }
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([0x00, 0xFF])) == .effect(.feedback(strengths: all(1))),
                "tester Stiff: the whole travel at full force")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([0x00, 110])) == .effect(.feedback(strengths: all(Float(110) / 255))),
                "SDL: constant resistance across the entire pull")
        let x = Float(100) / 255
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([0x55, 0x64])) == .effect(.feedback(strengths: [0, 0, 0, x, x, x, x, x, x, x])),
                "85 of 255 is zone 3 exactly")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([14, 0xFF])) == .effect(.feedback(strengths: all(1))),
                "14 of 255 is 0.49 of a zone: zone 0")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([15, 0xFF])) == .effect(.feedback(strengths: [0, 1, 1, 1, 1, 1, 1, 1, 1, 1])),
                "15 of 255 is 0.53 of a zone: zone 1")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([0xFF, 0x80])) == .effect(.feedback(strengths: [0, 0, 0, 0, 0, 0, 0, 0, 0, Float(128) / 255])),
                "the end of travel is the last zone only")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: payload([0x00, 0x00])) == .effect(.feedback(strengths: all(0))),
                "no force is no resistance")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x01, payload: [0x00, 0xFF]) == .malformed, "short payload")
    }

    @Test func effectsWithoutAnEquivalentAreUnsupportedNotApproximated() {
        for type: UInt8 in [0x02, 0x06, 0x11, 0x12, 0x22, 0x23, 0x27, 0xFC, 0xFD, 0xFE] {
            #expect(AdaptiveTriggerEffect.dualSense(type: type, payload: payload([0x44, 0x00, 0x04])) == .unsupported(type: type))
        }
        // ModdedZone's tester "Click": simple weapon from 80 to 160 with a zero third byte, which
        // the independent descriptions read as no force or as an unused byte.
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x02, payload: payload([0x50, 0xA0, 0x00])) == .unsupported(type: 0x02))
    }

    @Test func malformedBlocksAreRejected() {
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x21, payload: [0xF8, 0x03]) == .malformed, "short payload")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x21, payload: payload([0x00, 0x04])) == .malformed, "zone mask past zone 9")
        #expect(AdaptiveTriggerEffect.dualSense(type: 0x30, payload: payload([])) == .malformed, "unknown type")
    }
}
