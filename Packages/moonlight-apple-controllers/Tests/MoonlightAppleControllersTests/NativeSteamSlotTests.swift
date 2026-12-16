import Testing
@testable import MoonlightAppleControllers
import MoonlightControllerCore

/// The presentations a client can choose for a native Steam Controller. Swiftlight's profiles
/// map to these (see the app's presentation tests); the slot applies them.
enum SteamPresentations {
    static let supported = SteamControllerReport.supportedButtons
    static let steam = ControllerPresentation(buttons: ControllerButtons(rawValue: supported), touch: .separatePads,
                                              motion: true, battery: true, steamAttributes: true)
    static let combined = ControllerPresentation(buttons: ControllerButtons(rawValue: supported & 0x0030ffff),
                                                 touch: .combinedSurface, motion: true, battery: true)
    static let basic = ControllerPresentation(buttons: ControllerButtons(rawValue: supported & 0x002fffff))
}

@MainActor struct NativeSteamSlotTests {
    private func slot(_ index: UInt8 = 0, _ presentation: ControllerPresentation = SteamPresentations.steam,
                      link: NativeSteamControllerLink? = nil, initial: SteamControllerReport = steamReport()) -> NativeSteamSlot {
        NativeSteamSlot(index: index, device: NativeSteamSlot.device(link), presentation: presentation, initial: initial)
    }

    @Test(arguments: [SteamPresentations.steam, SteamPresentations.combined, SteamPresentations.basic])
    func routesOnlyPresentedControlsAndLaysOutTouch(presentation: ControllerPresentation) {
        let sink = RecordingSink()
        let bothPadsAndA = steamReport(active: true)
        let slot = slot(2, presentation, initial: bothPadsAndA)
        #expect(slot.announce(sink, mask: 5) == .accepted)
        #expect(sink.arrivals == [.init(slot: 2, slots: 5, device: NativeSteamSlot.device(nil), presentation: presentation)])
        slot.update(bothPadsAndA, sink: sink, mask: 5)
        #expect(sink.frames.last?.state.buttons.isEmpty == true && sink.touches.isEmpty, "held at attach: nothing jumps in")
        slot.update(steamReport(), sink: sink, mask: 5)
        slot.update(bothPadsAndA, sink: sink, mask: 5)
        let steam = presentation.touch == .separatePads
        #expect(sink.frames.last?.state.buttons.rawValue == (steam ? 0x00401000 : 0x1000))
        let hasPads = presentation.touch != .none
        #expect(sink.touches.count == (hasPads ? 2 : 0))
        if hasPads {
            #expect(sink.touches.map(\.touch.phase) == [.began, .began])
            #expect(sink.touches.map(\.touch.surface) == (steam ? [0, 1] : [0, 0]))
            #expect(sink.touches.map(\.touch.finger) == (steam ? [0, 0] : [0, 1]))
            #expect(sink.touches.map(\.touch.x) == (steam ? [0.5, 0.5] : [0.25, 0.75]))
            slot.update(bothPadsAndA, sink: sink, mask: 5)
            #expect(sink.touches.count == 2)
            slot.update(steamReport(active: true, leftPadX: 0x40), sink: sink, mask: 5)
            #expect(sink.touches.map(\.touch.phase) == [.began, .began, .moved])
        }
        slot.release(sink, mask: 1)
        #expect(sink.frames.last == .init(slot: 2, slots: 1, state: .neutral))
        if hasPads { #expect(sink.touches.suffix(2).map(\.touch.phase) == [.ended, .ended]) }
    }

    @Test func deviceNamesTheRouteAndItsFacilities() {
        for link in [SteamControllerAttributes.Transport.usb, .puck, .bluetooth] {
            let device = NativeSteamSlot.device(.init(transport: link, reportsBattery: link != .bluetooth))
            #expect(device.route == .nativeSteam(link) && device.kind == .steamController)
            #expect(device.features.contains(.steamSettings) == (link == .bluetooth), "the settings relay is Bluetooth LE only")
            #expect(device.features.contains(.battery) == (link != .bluetooth))
            #expect(device.buttons.rawValue == SteamPresentations.supported)
        }
        #expect(!NativeSteamSlot.device(nil, offersMotion: false).features.contains(.motion))
    }

    @Test func metadataWaitsForArrivalThenReplaysAndMotionZeroesGyroOnRelease() {
        let sink = RecordingSink()
        let slot = slot(1, link: .init(transport: .puck))
        var attributes = SteamControllerAttributes(transport: .puck)
        attributes.firmwareBuildTime = 7
        slot.attributes(attributes, sink: sink)
        slot.battery(.init(state: .charging, percent: 40), sink: sink)
        slot.motion([.init(sensor: .gyroscope, x: 1, y: 2, z: 3)], sink: sink)
        #expect(sink.log.isEmpty, "nothing before arrival")
        #expect(slot.announce(sink, mask: 2) == .accepted)
        #expect(sink.log == ["attributes 1 puck", "battery 1 3 40"])
        slot.motion([.init(sensor: .accelerometer, x: 0, y: 9.8, z: 0), .init(sensor: .gyroscope, x: 1, y: 2, z: 3)], sink: sink)
        #expect(sink.log.suffix(2) == ["motion 1 1 0.0", "motion 1 2 1.0"])
        slot.release(sink, mask: 0)
        #expect(sink.log.last == "zero-gyro 1")
        let basic = self.slot(0, SteamPresentations.basic)
        let other = RecordingSink()
        basic.attributes(attributes, sink: other); basic.battery(.init(state: .full, percent: 100), sink: other)
        #expect(basic.announce(other, mask: 1) == .accepted)
        basic.motion([.init(sensor: .gyroscope, x: 1, y: 0, z: 0)], sink: other)
        #expect(other.log.isEmpty, "a basic presentation carries none of these")
    }

    @Test func gyroRateZeroSendsOneZeroSampleAndLeavesTheAccelerometerRunning() {
        let sink = RecordingSink()
        let slot = slot()
        #expect(slot.announce(sink, mask: 1) == .accepted)
        slot.stopGyro(sink)
        #expect(sink.log.isEmpty, "no zero sample for a gyro that never moved")
        slot.motion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], sink: sink)
        slot.stopGyro(sink)
        slot.stopGyro(sink)
        #expect(sink.log == ["motion 0 2 3.0", "zero-gyro 0"], "one zero sample, not repeated")
        slot.motion([.init(sensor: .accelerometer, x: 0, y: 9.8, z: 0)], sink: sink)
        #expect(sink.log.last == "motion 0 1 0.0")
        slot.release(sink, mask: 0)
        #expect(sink.log.last == "motion 0 1 0.0", "release after a stopped gyro sends nothing more")
    }

    @Test func sticksTriggersAndPadContactsArriveCompleteAndStayInTheirOwnSlot() throws {
        let sink = RecordingSink()
        let sticks = slot(0), pads = slot(1)
        #expect(sticks.announce(sink, mask: 1) == .accepted && pads.announce(sink, mask: 3) == .accepted)
        var raw = [UInt8](repeating: 0, count: 46)
        raw[0] = 0x45
        func put(_ value: Int16, _ offset: Int) {
            let bits = UInt16(bitPattern: value); raw[offset] = UInt8(bits & 0xff); raw[offset + 1] = UInt8(bits >> 8)
        }
        put(32767, 6); put(0, 8)            // triggers: left full, right released
        put(32767, 10); put(-32767, 12)     // left stick
        put(0, 14); put(32767, 16)          // right stick
        sticks.update(try #require(raw.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))), sink: sink, mask: 3)
        let frame = try #require(sink.frames.last)
        #expect(frame.slot == 0 && frame.slots == 3 && frame.state.buttons.isEmpty)
        #expect(frame.state.leftTrigger == 255 && frame.state.rightTrigger == 0)
        #expect(frame.state.leftX == 32767 && frame.state.leftY == -32767 && frame.state.rightX == 0 && frame.state.rightY == 32767)

        var touch = [UInt8](repeating: 0, count: 46)
        touch[0] = 0x45
        touch[4] = 0x20; touch[5] = 0x02    // right and left pad touch bits
        func put2(_ value: Int16, _ offset: Int) {
            let bits = UInt16(bitPattern: value); touch[offset] = UInt8(bits & 0xff); touch[offset + 1] = UInt8(bits >> 8)
        }
        put2(16384, 18); put2(16384, 20); put2(16384, 22)   // left: x 0.75, y 0.25, pressure 0.5
        put2(-16384, 24); put2(-16384, 26); put2(8192, 28)  // right: x 0.25, y 0.75, pressure 0.25
        pads.update(try #require(touch.withUnsafeBufferPointer(SteamControllerReport.init(bytes:))), sink: sink, mask: 3)
        #expect(sink.touches == [
            .init(slot: 1, touch: .init(phase: .began, surface: 0, finger: 0, x: 0.75, y: 0.25, pressure: 0.5)),
            .init(slot: 1, touch: .init(phase: .began, surface: 1, finger: 0, x: 0.25, y: 0.75, pressure: 0.25)),
        ])
        #expect(sink.frames.filter { $0.slot == 0 }.count == 1, "the pad slot's input does not reach the stick slot")
    }

    // A native sample the source queued before it saw rate 0 arrives after the terminal zero on
    // the main actor; it is dropped, and the accelerometer keeps running.
    @Test func lateNativeGyroSampleAfterRateZeroCannotFollowTheZero() {
        let sink = RecordingSink()
        let slot = slot()
        #expect(slot.announce(sink, mask: 1) == .accepted)
        slot.motion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], sink: sink)
        slot.motionRate(.gyroscope, hz: 0, sink: sink)
        #expect(sink.log == ["motion 0 2 3.0", "zero-gyro 0"])
        slot.motion([.init(sensor: .accelerometer, x: 0, y: 9.8, z: 0), .init(sensor: .gyroscope, x: 4, y: 0, z: 0)], sink: sink)
        #expect(sink.log == ["motion 0 2 3.0", "zero-gyro 0", "motion 0 1 0.0"], "the late gyro sample is dropped")
        slot.motionRate(.gyroscope, hz: 250, sink: sink)
        slot.motion([.init(sensor: .gyroscope, x: 5, y: 0, z: 0)], sink: sink)
        #expect(sink.log.last == "motion 0 2 5.0", "a restarted gyro flows again")
    }

    // A rejected terminal zero keeps its ownership and is retried.
    @Test func rejectedTerminalGyroZeroIsRetriedWithTheNextReport() {
        let sink = RecordingSink()
        let slot = slot()
        #expect(slot.announce(sink, mask: 1) == .accepted)
        slot.motion([.init(sensor: .gyroscope, x: 3, y: 0, z: 0)], sink: sink)
        sink.motionResult = .blocked
        slot.motionRate(.gyroscope, hz: 0, sink: sink)
        #expect(sink.log.last == "rejected 0 2")
        #expect(slot.owesGyroZero)
        sink.motionResult = .accepted
        slot.update(steamReport(), sink: sink, mask: 1)
        #expect(sink.log.last == "zero-gyro 0")
        slot.update(steamReport(), sink: sink, mask: 1)
        #expect(sink.log.filter { $0 == "zero-gyro 0" }.count == 1, "one zero, not one per report")
    }

    // A state the sink did not take is offered again by the next report, not deduplicated away.
    @Test func rejectedStateIsOfferedAgainAndRejectedReleaseStaysOwed() {
        let sink = RecordingSink()
        let slot = slot()
        #expect(slot.announce(sink, mask: 1) == .accepted)
        slot.update(steamButtonReport(pressed: true), sink: sink, mask: 1)
        sink.stateResult = .blocked
        slot.update(steamButtonReport(pressed: false), sink: sink, mask: 1)
        #expect(sink.frames.last?.state.buttons == [.a], "the release was not taken")
        sink.stateResult = .accepted
        slot.update(steamButtonReport(pressed: false), sink: sink, mask: 1)
        #expect(sink.frames.last?.state == .neutral, "the same report offers the release again")

        // Pad contacts the host holds stay owed after a rejected end, and a retry ends them.
        let pads = self.slot(1)
        #expect(pads.announce(sink, mask: 3) == .accepted)
        pads.update(steamReport(), sink: sink, mask: 3)
        pads.update(steamReport(active: true), sink: sink, mask: 3)
        #expect(sink.touches.filter { $0.slot == 1 }.count == 2)
        sink.touchResult = .failed
        sink.stateResult = .blocked
        #expect(pads.pause(sink, mask: 3) == .blocked)
        #expect(pads.owesTouch)
        sink.touchResult = .accepted
        pads.offerTouches(sink)
        #expect(!pads.owesTouch && sink.touches.suffix(2).map(\.touch.phase) == [.ended, .ended])
    }

    // A failed arrival does not consume the once-per-connection attributes and battery.
    @Test func failedArrivalKeepsMetadataForTheRetry() {
        let sink = RecordingSink()
        var metadata = NativeArrivalMetadata()
        metadata.attributes[7] = SteamControllerAttributes(transport: .bluetooth)
        metadata.batteries[7] = .init(state: .discharging, percent: 60)
        sink.arrivalResult = .blocked
        let first = slot(link: .init(transport: .bluetooth))
        metadata.prime(first, id: 7, sink: sink)
        #expect(first.announce(sink, mask: 1) == .blocked)
        #expect(sink.log.isEmpty, "nothing follows a rejected arrival")
        #expect(metadata.attributes[7] != nil && metadata.batteries[7] != nil, "priming consumes nothing")
        sink.arrivalResult = .accepted
        let second = slot(link: .init(transport: .bluetooth))
        metadata.prime(second, id: 7, sink: sink)
        #expect(second.announce(sink, mask: 1) == .accepted)
        #expect(sink.log == ["attributes 0 bluetooth", "battery 0 2 60"])
    }

    // Unknown battery reaches the sink as nil (0xFF on the wire), not 0.
    @Test func unknownBatteryPercentIsNotSentAsZero() {
        let sink = RecordingSink()
        let slot = slot()
        #expect(slot.announce(sink, mask: 1) == .accepted)
        slot.battery(GameControllerSensors.battery(level: 0, stateRawValue: -1), sink: sink)
        slot.battery(GameControllerSensors.battery(level: 0, stateRawValue: 0), sink: sink)
        #expect(sink.log == ["battery 0 0 255", "battery 0 2 0"])
    }
}
