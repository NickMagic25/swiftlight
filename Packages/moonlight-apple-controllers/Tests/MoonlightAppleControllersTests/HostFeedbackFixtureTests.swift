import Foundation
import GameController
import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// Package-owned effect bytes pass through the production core decoder and real sessions.
/// This test envelope is deliberately not a replacement for the transport's wire parser.
@Suite(.serialized) @MainActor struct HostFeedbackFixtureTests {
    @Test func resourceInventoryPinsAllThreeHostsAndPositiveAndNegativeBlocks() throws {
        let fixtures = try HostFeedbackFixtures.load()
        #expect(fixtures.schemaVersion == 1)
        #expect(fixtures.hosts.map(\.family) == ["Sunshine", "Vibepollo", "Rubylight"])
        #expect(fixtures.hosts.map(\.revision) == [
            "62e42f6f6ba3c4c25d4f5e0f6f402f6bec11f67c",
            "227cd5ef792e80fdbaf23a281bd705a392ad67be",
            "b138e533a82fa772e659e86f9a46cf746ed54089"])
        #expect(fixtures.effects.map(\.id) == [
            "stiff01", "constant01", "partial01", "zeroForce01", "off05", "empty00",
            "splitFeedback21", "click02", "short01", "long01", "invalidMask21", "unknown30"])
        for block in fixtures.effects {
            #expect(block.decoded == (try block.expected()), "raw block: \(block.id)")
        }
    }

    @Test func decodedBlocksRouteToIndependentSidesAndExplicitOff() throws {
        let fixtures = try HostFeedbackFixtures.load()
        let stiff = try fixtures.effect("stiff01"), partial = try fixtures.effect("partial01")
        let split = try fixtures.effect("splitFeedback21"), off = try fixtures.effect("off05")
        let zero = try fixtures.effect("zeroForce01")
        let view = DualSenseView()
        let manager = ControllerManager(controllerProvider: { [view] })
        let triggers = OutputRecorder(lit: [], triggered: [view])
        manager.triggerOutputs = { triggers.triggers(for: $0) }
        // Explicitly inert: even transportReady must not start a native source.
        let session = manager.begin(sink: RecordingSink(), nativeSource: { _ in nil })
        defer { session.end() }
        session.transportReady()
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: stiff, right: partial)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: split, right: nil)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: nil, right: zero)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: off, right: off)) == .accepted(.gameController))
        #expect(triggers.triggerLog == [
            "0 left \(stiff)", "0 right \(partial)", "0 left \(split)", "0 right \(zero)",
            "0 left off", "0 right off"])
    }

    @Test func clickAndMalformedBlocksNeverDecodeToAnApplicableEffect() throws {
        let fixtures = try HostFeedbackFixtures.load()
        let click = try fixtures.block("click02")
        #expect(click.decoded == .unsupported(type: 0x02), "Click is not approximated")
        for id in ["short01", "long01", "invalidMask21", "unknown30"] {
            #expect(try fixtures.block(id).decoded == .malformed)
        }
        // The package reports rejection. Clearing an earlier host effect in response to it
        // belongs to the client adapter; do not manufacture that adapter in this test.
    }

    @Test func decodedFeedbackRespectsPauseRetiredAttachmentsAndReplacementSessions() throws {
        let fixtures = try HostFeedbackFixtures.load()
        let stiff = try fixtures.effect("stiff01"), off = try fixtures.effect("empty00")
        let firstView = DualSenseView(), nextView = DualSenseView()
        let roster = HostFeedbackControllerRoster([firstView])
        let lab = OutputRecorder(lit: [], triggered: [firstView, nextView])
        let manager = ControllerManager(controllerProvider: { roster.controllers })
        manager.triggerOutputs = { lab.triggers(for: $0) }
        let old = manager.begin(sink: RecordingSink(), nativeSource: { _ in nil })
        defer { old.end() }
        let retired = try #require(old.attachment(slot: 0))
        #expect(old.feedback(to: retired, .adaptiveTriggers(left: stiff, right: nil)) == .accepted(.gameController))
        old.pause()
        let afterPause = lab.triggerLog.count
        #expect(old.feedback(to: retired, .adaptiveTriggers(left: stiff, right: nil)) == .paused)
        #expect(lab.triggerLog.count == afterPause)
        #expect(old.feedback(to: retired, .adaptiveTriggers(left: off, right: off)) == .accepted(.gameController))
        old.resume()
        roster.controllers = []
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: firstView)
        let afterDeparture = lab.triggerLog.count
        #expect(old.feedback(to: retired, .adaptiveTriggers(left: stiff, right: nil)) == .detached)
        #expect(lab.triggerLog.count == afterDeparture)
        roster.controllers = [nextView]
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: nextView)
        let current = try #require(old.attachment(slot: 0))
        #expect(current != retired)
        #expect(old.feedback(to: current, .adaptiveTriggers(left: nil, right: stiff)) == .accepted(.gameController))
        let replacement = manager.begin(sink: RecordingSink(), nativeSource: { _ in nil })
        defer { replacement.end() }
        let afterReplacement = lab.triggerLog.count
        #expect(old.feedback(to: current, .adaptiveTriggers(left: stiff, right: nil)) == .ended)
        #expect(lab.triggerLog.count == afterReplacement)
        let live = try #require(replacement.attachment(slot: 0))
        #expect(replacement.feedback(to: live, .adaptiveTriggers(left: stiff, right: nil)) == .accepted(.gameController))
        #expect(lab.triggerLog.last == "1 left \(stiff)", "the current session remains a positive control")
    }

    @Test func sourceInformedMotorValuesReachHandlesAndTriggersAndZeroStopsThem() throws {
        let fixtures = try HostFeedbackFixtures.load()
        let rumble = try #require(fixtures.rumble.first { $0.id == "asymmetric" })
        let zero = try #require(fixtures.rumble.first { $0.id == "zero" })
        let trigger = try #require(fixtures.triggerRumble.first { $0.id == "asymmetric" })
        let triggerZero = try #require(fixtures.triggerRumble.first { $0.id == "zero" })
        let haptics = FakeHaptics([.default, .all, .leftHandle, .rightHandle, .leftTrigger, .rightTrigger])
        let view = XboxView(share: false, haptics: haptics), lab = OutputLab(rejecting: [])
        let manager = ControllerManager(controllerProvider: { [view] })
        manager.hapticOutputs = { _, locality in lab.make(locality) }
        let session = manager.begin(sink: RecordingSink(), nativeSource: { _ in nil })
        defer { session.end() }
        #expect(ControllerManager.rumbleActuators(haptics.supportedLocalities, low: rumble.low, high: rumble.high) == [
            .init(locality: .leftHandle, intensity: Float(16384) / 65535, sharpness: 0),
            .init(locality: .rightHandle, intensity: Float(49151) / 65535, sharpness: 1)])
        #expect(ControllerManager.triggerActuators(haptics.supportedLocalities, left: trigger.left, right: trigger.right) == [
            .init(locality: .leftTrigger, intensity: Float(32768) / 65535, sharpness: 1),
            .init(locality: .rightTrigger, intensity: Float(8192) / 65535, sharpness: 1)])
        #expect(session.feedback(slot: 0, .rumble(low: rumble.low, high: rumble.high)) == .accepted(.gameController))
        #expect(lab.plays.map(\.locality) == [.leftHandle, .rightHandle])
        #expect(session.feedback(slot: 0, .triggerRumble(left: trigger.left, right: trigger.right)) == .accepted(.gameController))
        #expect(lab.plays.map(\.locality) == [.leftHandle, .rightHandle, .leftTrigger, .rightTrigger])
        #expect(session.feedback(slot: 0, .rumble(low: zero.low, high: zero.high)) == .accepted(.gameController))
        #expect(session.feedback(slot: 0, .triggerRumble(left: triggerZero.left, right: triggerZero.right)) == .accepted(.gameController))
        #expect(lab.plays.count == 4, "zero starts no replacement effect")
        #expect(lab.outputs.flatMap(\.effects).allSatisfy { $0.stopped }, "both motor pairs stop")
        session.pause()
        let pausedCount = lab.plays.count
        #expect(session.feedback(slot: 0, .rumble(low: rumble.low, high: rumble.high)) == .paused)
        #expect(session.feedback(slot: 0, .triggerRumble(left: trigger.left, right: trigger.right)) == .paused)
        #expect(session.feedback(slot: 0, .rumble(low: zero.low, high: zero.high)) == .accepted(.gameController))
        #expect(lab.plays.count == pausedCount)
    }

    @Test func decodedEffectDoesNotGrantAnUnsupportedRoute() throws {
        let stiff = try HostFeedbackFixtures.load().effect("stiff01")
        let view = XboxView(share: false)
        let manager = ControllerManager(controllerProvider: { [view] })
        let session = manager.begin(sink: RecordingSink(), nativeSource: { _ in nil })
        defer { session.end() }
        #expect(session.feedback(slot: 0, .adaptiveTriggers(left: stiff, right: nil)) == .unsupported)
        #expect(session.feedback(slot: 0, .triggerRumble(left: 1, right: 0)) == .unsupported)
    }
}

@MainActor private final class HostFeedbackControllerRoster {
    var controllers: [GCController]
    init(_ controllers: [GCController]) { self.controllers = controllers }
}

private struct HostFeedbackFixtures: Decodable {
    struct Host: Decodable { let family: String; let revision: String }
    struct Block: Decodable {
        let id: String
        let type: UInt8
        let payload: [UInt8]
        let result: String
        let strengths: [Float]?
        var decoded: AdaptiveTriggerEffect.DualSenseDecoding {
            AdaptiveTriggerEffect.dualSense(type: type, payload: payload)
        }
        func expected() throws -> AdaptiveTriggerEffect.DualSenseDecoding {
            switch result {
            case "off": return .effect(.off)
            case "feedback": return .effect(.feedback(strengths: try #require(strengths)))
            case "unsupported": return .unsupported(type: type)
            case "malformed": return .malformed
            default: throw FixtureError.invalidExpectation
            }
        }
    }
    struct Rumble: Decodable { let id: String; let low: UInt16; let high: UInt16 }
    struct TriggerRumble: Decodable { let id: String; let left: UInt16; let right: UInt16 }
    let schemaVersion: Int
    let hosts: [Host]
    let effects: [Block]
    let rumble: [Rumble]
    let triggerRumble: [TriggerRumble]
    enum FixtureError: Error { case invalidExpectation, noEffect }

    static func load() throws -> Self {
        let url = try #require(Bundle.module.url(forResource: "shared-host-feedback", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    func block(_ id: String) throws -> Block { try #require(effects.first { $0.id == id }) }
    func effect(_ id: String) throws -> AdaptiveTriggerEffect {
        guard case .effect(let effect) = try block(id).decoded else { throw FixtureError.noEffect }
        return effect
    }
}
