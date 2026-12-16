import XCTest
import CStreamBridge
import SwiftlightCore
@testable import SwiftlightTransport
import MoonlightControllerCore

final class TransportTests: XCTestCase {
    // The bridge's controller statuses as the controller library's typed delivery: a full input
    // queue (LBQ_BOUND_EXCEEDED) is temporary, a denied or unsupported request is not retried,
    // and anything else (no stream, invalid input) fails.
    func testBridgeRumbleEventsDecodeWithTheirControllerAndMotors() throws {
        guard case .rumble(let controller, let low, let high)? = StreamTransport.event(kind: Int32(SF_RUMBLE), a: 2, b: 0x1234, c: 0xFFFF, message: nil)
        else { return XCTFail("SF_RUMBLE") }
        XCTAssertEqual([controller, low, high], [2, 0x1234, 0xFFFF])
        guard case .triggerRumble(let trigger, let left, let right)? = StreamTransport.event(kind: Int32(SF_RUMBLE_TRIGGERS), a: 3, b: 0, c: 0x8000, message: nil)
        else { return XCTFail("SF_RUMBLE_TRIGGERS") }
        XCTAssertEqual([trigger, left, right], [3, 0, 0x8000])
        XCTAssertNil(StreamTransport.event(kind: 9999, a: 0, b: 0, c: 0, message: nil))
        XCTAssertNil(StreamTransport.event(kind: Int32(SF_MOTION_STATE), a: 0, b: 9, c: 1, message: nil), "unknown sensor")
    }

    func testBridgeLightAndTriggerEffectsDecodeExactly() throws {
        guard case .controllerLight(let controller, let red, let green, let blue)? =
                StreamTransport.event(kind: Int32(SF_CONTROLLER_LED), a: 1, b: 0x1234FE, c: 0, message: nil)
        else { return XCTFail("SF_CONTROLLER_LED") }
        XCTAssertEqual(controller, 1); XCTAssertEqual([red, green, blue], [0x12, 0x34, 0xFE])
        XCTAssertNil(StreamTransport.event(kind: Int32(SF_CONTROLLER_LED), a: 1, b: 0x1000000, c: 0, message: nil))
        let bytes: [UInt8] = [0x25] + Array(1...10) + [0x21] + Array(11...20)
        guard case .adaptiveTriggers(let index, let flags, let leftType, let left, let rightType, let right)? =
                StreamTransport.payloadEvent(kind: Int32(SF_ADAPTIVE_TRIGGERS), controller: 2, command: 0x0C, bytes: bytes)
        else { return XCTFail("SF_ADAPTIVE_TRIGGERS") }
        XCTAssertEqual([index], [2]); XCTAssertEqual([flags, leftType, rightType], [0x0C, 0x25, 0x21])
        XCTAssertEqual(left, Array(1...10)); XCTAssertEqual(right, Array(11...20))
        XCTAssertNil(StreamTransport.payloadEvent(kind: Int32(SF_ADAPTIVE_TRIGGERS), controller: 2, command: 0x0C, bytes: Array(bytes.dropLast())))
        XCTAssertNil(StreamTransport.payloadEvent(kind: 9999, controller: 0, command: 0, bytes: []))
    }

    func testControllerStatusesMapToTypedDelivery() throws {
        XCTAssertEqual(StreamTransport.controllerDelivery(0), .accepted)
        XCTAssertEqual(StreamTransport.controllerDelivery(2), .blocked)
        XCTAssertEqual(StreamTransport.controllerDelivery(-2), .unsupported)
        XCTAssertEqual(StreamTransport.controllerDelivery(-5501), .unsupported)
        XCTAssertEqual(StreamTransport.controllerDelivery(-1), .failed)
        XCTAssertEqual(StreamTransport.controllerDelivery(1), .failed)
        let transport = try StreamTransport(configuration: TransportConfiguration(address: "localhost", appVersion: "7.1.431.0",
            rtspURL: nil, serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1),
            callbacks: .init(setup: { _ in true }, video: { _ in true }, event: { _ in }))
        XCTAssertFalse(transport.controller(index: 0, activeMask: 1, buttons: 0, leftTrigger: 0, rightTrigger: 0,
                                            leftX: 0, leftY: 0, rightX: 0, rightY: 0).isAccepted,
                       "a transport that is not streaming accepts no controller state")
    }

    func testHEVCAndAV1ProfilesCreateNativeTransportAndRetainDescription() throws {
        let callbacks = TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in })
        for (format, av1, depth, chroma444): (UInt32, Bool, Int, Bool) in [
            (0x100, false, 8, false), (0x200, false, 10, false),
            (0x400, false, 8, true), (0x800, false, 10, true),
            (0x1000, true, 8, false), (0x2000, true, 10, false),
            (0x4000, true, 8, true), (0x8000, true, 10, true)
        ] {
            let stream = VideoStreamDescription(videoFormat: format, width: 1280, height: 720, fps: 60)
            XCTAssertEqual(stream.isAV1, av1)
            XCTAssertFalse(stream.isPyrowave)
            XCTAssertEqual(stream.bitDepth, depth)
            XCTAssertEqual(stream.isYUV444, chroma444)
            let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
                serverCodecSupport: 0x007B0300, width: 1280, height: 720, fps: 60, bitrateKbps: 20000,
                supportedVideoFormats: format, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1,
                hdr: depth == 10)
            _ = try StreamTransport(configuration: config, callbacks: callbacks)
        }
    }

    func testAudioNegotiationUsesSameMaskForLaunchAndTransport() throws {
        let callbacks = TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in })
        for (channels, expected): (AudioChannelConfiguration, UInt32) in [
            (.stereo, 0x00030002), (.surround51, 0x003F0006), (.surround71, 0x063F0008)
        ] {
            let launch = StreamTransport.surroundAudioInfo(for: channels)
            XCTAssertEqual(launch, expected)
            let native = UInt32(sf_stream_audio_configuration(Int32(channels.rawValue)))
            XCTAssertEqual(native & 0xFFFF0000, launch & 0xFFFF0000)
            XCTAssertEqual((native >> 8) & 0xFF, launch & 0xFFFF)
            XCTAssertEqual(native & 0xFF, 0xCA)
            for mode in AudioOutputMode.allCases {
                let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
                    serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
                    supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1,
                    audioChannels: channels, audioOutput: mode)
                XCTAssertEqual(config.audioOutput, channels == .stereo ? .direct : mode)
                _ = try StreamTransport(configuration: config, callbacks: callbacks)
            }
        }
        for invalid: Int32 in [-1, 0, 1, 3, 4, 5, 7, 9, Int32.max] {
            XCTAssertEqual(sf_stream_audio_configuration(invalid), 0)
            XCTAssertEqual(sf_stream_surround_audio_info(invalid), 0)
        }
    }
    func testMultichannelRingPreservesChannelIsolationAcrossWrapAndRouteDiscard() throws {
        for channels: UInt32 in [6, 8] {
            let ring = try XCTUnwrap(sf_audio_ring_create(4, channels))
            defer { sf_audio_ring_destroy(ring) }
            let frame = (0..<Int(channels)).map { Float($0 + 1) }
            let packet = frame + frame + frame
            XCTAssertTrue(sf_audio_ring_write(ring, packet, 3))
            var first = [Float](repeating: 0, count: Int(channels) * 2)
            XCTAssertEqual(sf_audio_ring_read(ring, &first, 2), 2)
            XCTAssertEqual(first, frame + frame)
            XCTAssertTrue(sf_audio_ring_write(ring, packet, 3))
            var wrapped = [Float](repeating: -1, count: Int(channels) * 5)
            XCTAssertEqual(sf_audio_ring_read(ring, &wrapped, 5), 4)
            XCTAssertEqual(wrapped, frame + frame + frame + frame + Array(repeating: 0, count: Int(channels)))
            XCTAssertTrue(sf_audio_ring_write(ring, packet, 3))
            sf_audio_ring_discard_queued(ring)
            XCTAssertEqual(sf_audio_ring_read(ring, &first, 2), 0)
            XCTAssertTrue(first.allSatisfy { $0 == 0 })
        }
    }
    func testAcquiredFramesAlwaysCompleteExactlyOnce() {
        for scenario: UInt32 in 0...5 {
            var completions: UInt32 = 0, submissions: UInt32 = 0
            let result = sf_stream_validate_frame_ownership(scenario, &completions, &submissions)
            XCTAssertEqual(completions, 1, "scenario \(scenario)")
            XCTAssertEqual(submissions, scenario <= 1 ? 1 : 0)
            XCTAssertEqual(result, scenario == 0 ? 0 : -1)
        }
    }
    func testPyrowavePayloadBoundariesLossZerosAndCriticalPacketCount() {
        XCTAssertTrue(sf_stream_validate_pyrowave_sideband())
    }
    func testHDRControlMetadataPreservesRawProtocolUnits() {
        let raw = SFHDRMetadata(red_x: 32000, red_y: 16500, green_x: 15000, green_y: 30000,
            blue_x: 7500, blue_y: 3000, white_x: 15635, white_y: 16450,
            max_display_luminance: 1000, min_display_luminance: 1,
            max_content_light_level: 1200, max_frame_average_light_level: 400, max_full_frame_luminance: 500)
        let metadata = TransportHDRMetadata(raw)
        XCTAssertEqual([metadata.redX, metadata.redY, metadata.greenX, metadata.greenY, metadata.blueX, metadata.blueY,
            metadata.whiteX, metadata.whiteY], [32000, 16500, 15000, 30000, 7500, 3000, 15635, 16450])
        XCTAssertEqual([metadata.maxDisplayLuminance, metadata.minDisplayLuminance, metadata.maxContentLightLevel,
            metadata.maxFrameAverageLightLevel, metadata.maxFullFrameLuminance], [1000, 1, 1200, 400, 500])
    }
    func testPyrowaveProfilesAndHighBitratesAreAcceptedExplicitly() throws {
        let callbacks = TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in })
        for (format, depth, chroma444): (UInt32, Int, Bool) in [
            (0x10000, 8, false), (0x20000, 8, true), (0x40000, 10, false), (0x80000, 10, true)
        ] {
            let description = VideoStreamDescription(videoFormat: format, width: 3840, height: 2160, fps: 120)
            XCTAssertTrue(description.isPyrowave)
            XCTAssertFalse(description.isAV1)
            XCTAssertEqual(description.bitDepth, depth)
            XCTAssertEqual(description.isYUV444, chroma444)
            let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
                serverCodecSupport: 0x07800000, width: 3840, height: 2160, fps: 120, bitrateKbps: 1_000_000,
                supportedVideoFormats: format, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
            _ = try StreamTransport(configuration: config, callbacks: callbacks)
        }
        let ordinary = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 1_000_000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        XCTAssertThrowsError(try StreamTransport(configuration: ordinary, callbacks: callbacks))
    }
    func testAudioRingWrapOverflowAndSilence() throws {
        let ring = try XCTUnwrap(sf_audio_ring_create(4, 2)); defer { sf_audio_ring_destroy(ring) }
        let input: [Float] = [1, 2, 3, 4, 5, 6]
        XCTAssertTrue(sf_audio_ring_write(ring, input, 3))
        XCTAssertFalse(sf_audio_ring_write(ring, input, 2))
        XCTAssertEqual(sf_audio_ring_overruns(ring), 2)
        var output = [Float](repeating: -1, count: 4)
        XCTAssertEqual(sf_audio_ring_read(ring, &output, 2), 2)
        XCTAssertEqual(output, [1, 2, 3, 4])
        XCTAssertTrue(sf_audio_ring_write(ring, input, 3))
        var wrapped = [Float](repeating: -1, count: 10)
        XCTAssertEqual(sf_audio_ring_read(ring, &wrapped, 5), 4)
        XCTAssertEqual(wrapped, [5, 6, 1, 2, 3, 4, 5, 6, 0, 0])
        XCTAssertEqual(sf_audio_ring_queued(ring), 0)
        XCTAssertEqual(sf_audio_ring_underruns(ring), 1)
    }
    func testVideoTelemetryUnitsWindowsAndConcurrentSnapshots() { XCTAssertTrue(sf_stream_validate_video_telemetry()) }
    func testTelemetrySwiftUnitsAndMissingMeasurements() throws {
        var raw = SFVideoTransportStatistics()
        let absent = VideoTransportStatistics(raw)
        XCTAssertNil(absent.hostProcessingLatency)
        XCTAssertNil(absent.reassemblyTime)
        XCTAssertNil(absent.frameArrivalJitterMilliseconds)
        XCTAssertNil(absent.firstReceiveUptimeNanoseconds)
        XCTAssertEqual(absent.totalFrames, 0)
        raw.received_frames = 98; raw.network_lost_frames = 2
        raw.host_processing_latency = SFTimingSummary(sample_count: 2, minimum_us: 8700, maximum_us: 12300, total_us: 21000)
        raw.reassembly_time = SFTimingSummary(sample_count: 1, minimum_us: 0, maximum_us: 0, total_us: 0)
        raw.frame_arrival_sample_count = 1; raw.frame_arrival_jitter_us = 250
        raw.first_receive_uptime_ns = 1_000_000_000
        let value = VideoTransportStatistics(raw)
        let host = try XCTUnwrap(value.hostProcessingLatency)
        XCTAssertEqual(value.totalFrames, 100)
        XCTAssertEqual(host.sampleCount, 2)
        XCTAssertEqual(host.minimumMilliseconds, 8.7, accuracy: 0.000001)
        XCTAssertEqual(host.maximumMilliseconds, 12.3, accuracy: 0.000001)
        XCTAssertEqual(host.averageMilliseconds, 10.5, accuracy: 0.000001)
        XCTAssertEqual(value.reassemblyTime?.averageMilliseconds, 0) // A measured zero is available.
        XCTAssertEqual(value.frameArrivalJitterMilliseconds, 0.25)
        XCTAssertEqual(value.firstReceiveUptimeNanoseconds, 1_000_000_000)
    }
    func testKeyboardWireMarkerAndHeldRelease() { XCTAssertTrue(sf_stream_validate_keyboard_wire_codes()) }
    func testKeyboardTextAndAtomicStrokesPreserveHeldInputAndRollback() {
        XCTAssertTrue(sf_stream_validate_keyboard_text_and_chords())
    }
    func testKeyboardShortcutSwiftMappingAndInactiveAPI() throws {
        XCTAssertEqual(HostKeyboardShortcut.windows.native, SF_KEY_CHORD_WINDOWS)
        XCTAssertEqual(HostKeyboardShortcut.altTab.native, SF_KEY_CHORD_ALT_TAB)
        XCTAssertEqual(HostKeyboardShortcut.altF4.native, SF_KEY_CHORD_ALT_F4)
        XCTAssertEqual(HostKeyboardShortcut.backspace.native, SF_KEY_CHORD_BACKSPACE)
        XCTAssertEqual(HostKeyboardShortcut.enter.native, SF_KEY_CHORD_ENTER)
        XCTAssertEqual(StreamTransport.maximumTextBytes, 4096)
        let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        let transport = try StreamTransport(configuration: config,
            callbacks: TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in }))
        XCTAssertEqual(transport.sendText(""), -1)
        XCTAssertEqual(transport.sendText("Café 猫 😀"), -1)
        XCTAssertEqual(transport.keyStroke(0x8041, modifiers: 1), -1)
        XCTAssertEqual(transport.keyChord(.altTab), -1)
        transport.releaseAllInputs()
    }
    func testNativeTouchCapabilityPermissionAdmissionAndCleanup() { XCTAssertTrue(sf_stream_validate_native_touch()) }
    func testNativeTouchSwiftPhasesAndInactiveTransport() throws {
        XCTAssertEqual(TouchEventPhase.down.native, SF_TOUCH_DOWN)
        XCTAssertEqual(TouchEventPhase.move.native, SF_TOUCH_MOVE)
        XCTAssertEqual(TouchEventPhase.up.native, SF_TOUCH_UP)
        XCTAssertEqual(TouchEventPhase.cancel.native, SF_TOUCH_CANCEL)
        let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        let transport = try StreamTransport(configuration: config,
            callbacks: TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in }))
        XCTAssertEqual(transport.nativeTouchAvailability, .notStreaming)
        XCTAssertEqual(transport.touch(event: .down, id: 1, x: 0.5, y: 0.5), -1)
        transport.releaseAllInputs()
        XCTAssertEqual(transport.touch(event: .cancel, id: 1, x: 0, y: 0), -1)
    }
    func testCancellationAcrossPublishedLifecycleStates() { XCTAssertTrue(sf_stream_validate_cancel_state_race()) }
    func testCommonClockAndLaunchExtensions() {
        XCTAssertTrue(sf_stream_validate_clock_mapping())
        let query = StreamTransport.launchQueryParameters
        XCTAssertFalse(query.isEmpty)
        let parsed = URLComponents(string: "https://localhost/launch?base=1" + query)
        XCTAssertGreaterThan(parsed?.queryItems?.count ?? 0, 1)
    }
    func testRejectsH264AndInvalidInputKey() {
        let callbacks = TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in })
        for (mask, key) in [(UInt32(1), Data(repeating: 0, count: 16)), (UInt32(0x100), Data())] {
            let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
                serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
                supportedVideoFormats: mask, inputKey: key, inputKeyID: 1)
            XCTAssertThrowsError(try StreamTransport(configuration: config, callbacks: callbacks))
        }
    }
    func testCancelBeforeStartIsTerminalWithoutNetwork() async throws {
        let config = TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1)
        let transport = try StreamTransport(configuration: config,
            callbacks: TransportCallbacks(setup: { _ in true }, video: { _ in true }, event: { _ in }))
        transport.cancelStart()
        do { try await transport.start(); XCTFail("Cancelled transport started") } catch is CancellationError { }
        await transport.stop(); await transport.stop()
        transport.key(0x8041, pressed: true); transport.releaseAllInputs()
    }

    // Route-selection classes through the real bridge and common-c resolution stage. A numeric
    // loopback literal resolves without DNS and is kept untested as the only candidate; the
    // later real RTSP stage is refused locally, so the start fails before streaming.
    private func routeTransport(_ address: String, enabled: Bool, policy: RouteSelectionPolicy = .systemOrder) throws -> StreamTransport {
        try StreamTransport(configuration: TransportConfiguration(address: address, appVersion: "7.1.431.0",
            rtspURL: nil, serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1,
            routeDiagnostics: enabled, routePolicy: policy), callbacks: .init(setup: { _ in true }, video: { _ in true }, event: { _ in }))
    }

    private func routeTransport(_ address: String, bound: BoundInterface?, policy: RouteSelectionPolicy = .systemOrder) throws -> StreamTransport {
        try StreamTransport(configuration: TransportConfiguration(address: address, appVersion: "7.1.431.0",
            rtspURL: nil, serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1,
            routeDiagnostics: true, routePolicy: policy, boundInterface: bound,
            routePreparation: RoutePreparation(preference: .preferEthernet, endpoint: .boundWired, resolverOrder: policy, wiredOutcome: .bound)),
            callbacks: .init(setup: { _ in true }, video: { _ in true }, event: { _ in }))
    }

    func testRoutePlanDefaultsToSystemOrderAndDefinesDebugOverridePrecedence() {
        XCTAssertEqual(TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1).routePolicy, .systemOrder)
        func plan(_ p: NetworkPreference, _ env: [String: String] = [:], debug: Bool = true) -> StreamRoutePlan {
            StreamRoutePlan(preference: p, environment: env, allowsTestOverrides: debug)
        }
        XCTAssertEqual(plan(.automatic).resolverOrder, .systemOrder); XCTAssertFalse(plan(.automatic).bindsWiredInterface)
        XCTAssertEqual(plan(.preferIPv4).resolverOrder, .ipv4First); XCTAssertFalse(plan(.preferIPv4).bindsWiredInterface)
        XCTAssertEqual(plan(.preferEthernet).resolverOrder, .systemOrder); XCTAssertTrue(plan(.preferEthernet).bindsWiredInterface)
        for preference in NetworkPreference.allCases {
            XCTAssertNil(plan(preference).testEndpoint)
            // Debug: the route-policy override replaces only the resolver order.
            XCTAssertEqual(plan(preference, ["SWIFTLIGHT_ROUTE_POLICY": "wired-first"]).resolverOrder, .wiredFirst)
            XCTAssertEqual(plan(preference, ["SWIFTLIGHT_ROUTE_POLICY": "ipv4-first"]).resolverOrder, .ipv4First)
            XCTAssertEqual(plan(preference, ["SWIFTLIGHT_ROUTE_POLICY": "system-order"]).resolverOrder, .systemOrder)
            XCTAssertEqual(plan(preference, ["SWIFTLIGHT_ROUTE_POLICY": "wired"]).resolverOrder, plan(preference).resolverOrder, "unknown values are ignored")
            XCTAssertEqual(plan(preference, ["SWIFTLIGHT_ROUTE_POLICY": "wired-first"]).bindsWiredInterface, preference == .preferEthernet)
            // Debug: the test endpoint wins over every preference and never binds.
            let endpoint = plan(preference, ["SWIFTLIGHT_TEST_STREAM_HOST": " 192.0.2.1:48989 "])
            XCTAssertEqual(endpoint.testEndpoint, "192.0.2.1:48989"); XCTAssertFalse(endpoint.bindsWiredInterface)
            XCTAssertNil(plan(preference, ["SWIFTLIGHT_TEST_STREAM_HOST": "  "]).testEndpoint)
            // Release: both overrides are ignored.
            let release = plan(preference, ["SWIFTLIGHT_ROUTE_POLICY": "wired-first", "SWIFTLIGHT_TEST_STREAM_HOST": "192.0.2.1"], debug: false)
            XCTAssertEqual(release, plan(preference))
        }
        #if DEBUG
        XCTAssertEqual(StreamRoutePlan(preference: .automatic, environment: ["SWIFTLIGHT_ROUTE_POLICY": "wired-first"]).resolverOrder, .wiredFirst)
        #else
        XCTAssertEqual(StreamRoutePlan(preference: .automatic, environment: ["SWIFTLIGHT_ROUTE_POLICY": "wired-first"]).resolverOrder, .systemOrder)
        #endif
    }

    func testBoundInterfaceRejectsEmptyOversizedAndZeroIdentities() {
        XCTAssertNotNil(BoundInterface(index: 1, name: "lo0"))
        XCTAssertNil(BoundInterface(index: 0, name: "lo0"))
        XCTAssertNil(BoundInterface(index: 1, name: ""))
        XCTAssertNil(BoundInterface(index: 1, name: String(repeating: "e", count: 16)))
        XCTAssertNotNil(BoundInterface(index: 1, name: String(repeating: "e", count: 15)))
    }

    // A real start bound to loopback: every common-c socket that the failing start creates
    // is bound (the RTSP TCP connect to 127.0.0.1 is refused locally), the status survives,
    // and the next unbound stream starts with no binding at all.
    func testBoundStartBindsRealSocketsAndTheNextStreamIsUnbound() async throws {
        let index = if_nametoindex("lo0")
        try XCTSkipIf(index == 0, "no loopback interface")
        let bound = try routeTransport("127.0.0.1", bound: XCTUnwrap(BoundInterface(index: index, name: "lo0")))
        XCTAssertEqual(bound.boundInterfaceStatus.state, .notRequested, "nothing before the start")
        do { try await bound.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        let status = bound.boundInterfaceStatus
        XCTAssertEqual(status.state, .active)
        XCTAssertGreaterThan(status.tcpSockets + status.udpSockets, 0, "the start's own sockets were bound")
        XCTAssertEqual(status.failures, 0); XCTAssertNil(status.firstFailure)
        let route = try XCTUnwrap(bound.routeSelection)
        XCTAssertEqual(route.boundInterface, status)
        XCTAssertEqual(route.preparation?.endpoint, .boundWired)
        let json = String(decoding: try JSONEncoder().encode(route), as: UTF8.self)
        for forbidden in ["127.", "lo0", "\"index\"", "en0"] { XCTAssertFalse(json.contains(forbidden), forbidden) }
        await bound.stop()

        let next = try routeTransport("127.0.0.1", enabled: true)
        do { try await next.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        XCTAssertEqual(next.boundInterfaceStatus.state, .notRequested, "no binding inherited")
    }

    // An interface identity that no longer matches (same name, other index) refuses the
    // start rather than connecting unbound.
    func testStaleInterfaceIdentityRefusesTheStartInsteadOfFallingBackUnbound() async throws {
        let index = if_nametoindex("lo0")
        try XCTSkipIf(index == 0, "no loopback interface")
        let stale = try routeTransport("127.0.0.1", bound: XCTUnwrap(BoundInterface(index: index + 977, name: "lo0")))
        do { try await stale.start(); XCTFail("A stale interface started") } catch TransportError.connectionFailed(let code) {
            XCTAssertEqual(code, -20005)
            XCTAssertEqual(TransportError.connectionFailed(code).errorDescription, "The Ethernet connection changed before the stream could start. Try again.")
        }
        XCTAssertEqual(stale.boundInterfaceStatus.state, .refused)
        XCTAssertEqual(stale.routeSelection?.status, .unavailable, "never entered common-c")
        // The global gate was released: the next stream can start.
        let next = try routeTransport("127.0.0.1", enabled: true)
        do { try await next.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed(let code) {
            XCTAssertNotEqual(code, -20001)
        }
    }

    func testIPv4FirstStartRecordsItsPolicyOnTheRealResolutionPass() async throws {
        let transport = try routeTransport("127.0.0.1", enabled: true, policy: .ipv4First)
        do { try await transport.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        let pass = try XCTUnwrap(transport.routeSelection?.passes.first)
        XCTAssertEqual(pass.policy, .ipv4First)
        XCTAssertNil(pass.candidates.first?.egress, "no interface classification for an address-family order")
        XCTAssertNil(transport.routeSelection?.wiredFirstOutcome)
    }

    func testWiredProbeResultsMapWithoutInventingRoutes() throws {
        var raw = SFWiredProbe()
        raw.result = UInt8(SF_WIRED_PROBE_NO_INTERFACE); XCTAssertEqual(try WiredRouteProbe.interpret(raw), .noWiredInterface)
        raw.result = UInt8(SF_WIRED_PROBE_UNREACHABLE); XCTAssertEqual(try WiredRouteProbe.interpret(raw), .unreachable)
        raw.result = UInt8(SF_WIRED_PROBE_RESOLVE_FAILED); XCTAssertEqual(try WiredRouteProbe.interpret(raw), .unreachable)
        raw.result = UInt8(SF_WIRED_PROBE_CANCELLED); XCTAssertThrowsError(try WiredRouteProbe.interpret(raw)) { XCTAssertTrue($0 is CancellationError) }
        raw.result = UInt8(SF_WIRED_PROBE_INVALID); XCTAssertThrowsError(try WiredRouteProbe.interpret(raw))
        raw.result = UInt8(SF_WIRED_PROBE_REACHABLE); XCTAssertEqual(try WiredRouteProbe.interpret(raw), .unreachable, "reachable with no usable route is not a route")
        withUnsafeMutableBytes(of: &raw.routes_found.0.address) { $0.copyBytes(from: Array("fe80::1%en6".utf8)) }
        withUnsafeMutableBytes(of: &raw.routes_found.0.interface_name) { $0.copyBytes(from: Array("en6".utf8)) }
        raw.routes_found.0.interface_index = 12; raw.routes_found.0.family = 6; raw.routes = 1
        XCTAssertEqual(try WiredRouteProbe.interpret(raw), .reachable([WiredRoute(address: "fe80::1%en6",
            interface: BoundInterface(index: 12, name: "en6")!, isIPv6: true)]))
        raw.routes_found.0.interface_index = 0
        XCTAssertEqual(try WiredRouteProbe.interpret(raw), .unreachable, "an invalid interface identity is dropped")
    }

    func testWiredProbeIsBoundedAndCancellableOnThisMachine() async throws {
        // Whatever this machine has, an unroutable documentation address never yields a route.
        let clock = ContinuousClock(), start = clock.now
        let result = try await WiredRouteProbe.run(host: "192.0.2.1", port: 47989, timeout: .milliseconds(300))
        XCTAssertTrue(result == .noWiredInterface || result == .unreachable, "\(result)")
        XCTAssertLessThan(clock.now - start, .seconds(3))
        let task = Task { try await WiredRouteProbe.run(host: "192.0.2.1", port: 47989, timeout: .seconds(20)) }
        task.cancel()
        do { _ = try await task.value; XCTFail("A cancelled probe returned") } catch is CancellationError { }
        do { _ = try await WiredRouteProbe.run(host: "", port: 47989); XCTFail("Empty host") } catch TransportError.invalidConfiguration { }
    }

    // A real start under wiredFirst: the production classifier evaluates the loopback
    // candidate's route (a UDP connect to it that sends nothing) and its interface type.
    func testWiredFirstStartClassifiesTheRealCandidateEgressWithoutChangingTheKeptAddress() async throws {
        let transport = try routeTransport("127.0.0.1", enabled: true, policy: .wiredFirst)
        do { try await transport.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        let route = try XCTUnwrap(transport.routeSelection)
        let pass = try XCTUnwrap(route.passes.first)
        XCTAssertEqual(pass.policy, .wiredFirst)
        XCTAssertEqual(pass.candidates.first?.egress, .other, "loopback is classified, and not wired")
        XCTAssertEqual(pass.candidates.first?.testedOrder, 1)
        XCTAssertEqual(route.selected?.kind, .ipv4Loopback)
        XCTAssertEqual(route.selected?.egress, .other)
        let wired = try XCTUnwrap(route.wiredInterface, "evaluated on this machine")
        XCTAssertEqual(route.wiredFirstOutcome, wired == .present ? .noWiredCandidate : .noWiredInterface)
        let json = String(decoding: try JSONEncoder().encode(route), as: UTF8.self)
        for forbidden in ["127.", "lo0", "en0", "en6", "47984"] { XCTAssertFalse(json.contains(forbidden), forbidden) }

        let plain = try routeTransport("127.0.0.1", enabled: true)
        do { try await plain.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        XCTAssertEqual(plain.routeSelection?.passes.first?.policy, .systemOrder)
        XCTAssertNil(plain.routeSelection?.passes.first?.candidates.first?.egress, "not evaluated without the policy")
        XCTAssertNil(plain.routeSelection?.wiredFirstOutcome)
        XCTAssertEqual(plain.routeSelection?.selected?.kind, route.selected?.kind)
    }

    // The video receive-buffer record keeps unavailable values absent rather than zero.
    func testVideoReceiveBufferMapsMeasuredFailedNotReachedAndUnknownStatesHonestly() throws {
        typealias B = RouteSelectionDiagnostics.ReceiveBuffer
        func map(_ state: Int, accepted: Bool, requested: Int32 = 2_883_584, size: Int32 = 2_883_584, granted: Int32 = 2_883_584) -> B {
            RouteSelectionDiagnostics.receiveBuffer(SFReceiveBuffer(state: UInt8(state), accepted: accepted,
                requested: requested, accepted_size: size, granted: granted))
        }
        XCTAssertEqual(map(SF_RECEIVE_BUFFER_MEASURED, accepted: true, size: 2_818_048, granted: 2_818_048),
            B(state: .measured, requestedBytes: 2_883_584, acceptedBytes: 2_818_048, grantedBytes: 2_818_048))
        XCTAssertEqual(map(SF_RECEIVE_BUFFER_MEASURED, accepted: false, size: 0, granted: 196_724),
            B(state: .measured, requestedBytes: 2_883_584, acceptedBytes: nil, grantedBytes: 196_724), "no accepted size is absent, not zero")
        XCTAssertEqual(map(SF_RECEIVE_BUFFER_QUERY_FAILED, accepted: true, granted: 0),
            B(state: .queryFailed, requestedBytes: 2_883_584, acceptedBytes: 2_883_584, grantedBytes: nil))
        XCTAssertEqual(map(SF_RECEIVE_BUFFER_BIND_FAILED, accepted: false, size: 0, granted: 0),
            B(state: .bindFailed, requestedBytes: 2_883_584, acceptedBytes: nil, grantedBytes: nil))
        XCTAssertEqual(map(SF_RECEIVE_BUFFER_NOT_REACHED, accepted: false, requested: 0, size: 0, granted: 0),
            B(state: .notReached, requestedBytes: nil, acceptedBytes: nil, grantedBytes: nil))
        XCTAssertEqual(map(9, accepted: true).state, .unknown)
        XCTAssertNil(map(9, accepted: true).grantedBytes)
        let json = String(decoding: try JSONEncoder().encode(map(SF_RECEIVE_BUFFER_BIND_FAILED, accepted: false)), as: UTF8.self)
        XCTAssertFalse(json.contains("grantedBytes"), "unavailable values are omitted")
    }

    // The outcome is derived only from what the native record shows.
    func testWiredFirstOutcomeDistinguishesSelectedUntestedFallbackAbsentAndUndetermined() {
        typealias R = RouteSelectionDiagnostics
        func c(_ egress: R.Egress?, _ outcome: R.Outcome) -> R.TestedCandidate {
            .init(family: .ipv6, kind: .ipv6LinkLocal, interface: .unscoped, outcome: outcome, egress: egress)
        }
        func pass(_ candidates: [R.TestedCandidate], selected: Int?, truncated: Bool = false) -> R.Pass {
            .init(portCategory: .standardHTTPS, requestedFamily: .unspecified, result: selected == nil ? .noWorkingAddress : .selected,
                  candidateTotal: candidates.count + (truncated ? 1 : 0), candidates: candidates, candidatesTruncated: truncated,
                  selectedPosition: selected, policy: .wiredFirst)
        }
        func kept(_ egress: R.Egress) -> R.Candidate { .init(family: .ipv6, kind: .ipv6LinkLocal, interface: .unscoped, egress: egress) }
        func outcome(_ passes: [R.Pass], _ selected: R.Candidate?, _ wired: R.WiredInterface? = .present) -> R.WiredFirstOutcome? {
            R.wiredFirstOutcome(passes: passes, passesTruncated: false, selected: selected, wiredInterface: wired)
        }
        XCTAssertEqual(outcome([pass([c(.other, .notReached), c(.wired, .accepted)], selected: 2)], kept(.wired)), .wiredSelected)
        XCTAssertEqual(outcome([pass([c(.wired, .notTested)], selected: 1)], kept(.wired)), .wiredKeptUntested)
        XCTAssertEqual(outcome([pass([c(.other, .accepted), c(.wired, .timedOut)], selected: 1)], kept(.other)), .wiredUnreachableFellBack)
        XCTAssertEqual(outcome([pass([c(.other, .accepted), c(.other, .notReached)], selected: 1)], kept(.other)), .noWiredCandidate)
        XCTAssertEqual(outcome([pass([c(.other, .accepted)], selected: 1)], kept(.other), .absent), .noWiredInterface)
        XCTAssertEqual(outcome([pass([c(.wired, .rejected)], selected: nil)], nil), .noSelection)
        XCTAssertEqual(outcome([pass([c(.other, .accepted)], selected: 1, truncated: true)], kept(.other)), .undetermined)
        XCTAssertEqual(outcome([pass([c(.other, .accepted), c(.unknown, .notReached)], selected: 1)], kept(.other)), .undetermined)
        XCTAssertEqual(outcome([pass([c(.other, .accepted)], selected: 1)], kept(.other), nil), .undetermined)
        var systemPass = pass([c(.other, .accepted)], selected: 1); systemPass.policy = .systemOrder
        XCTAssertNil(outcome([systemPass], kept(.other)))
    }

    func testRouteSelectionIsAbsentWithoutOptInAndUnavailableBeforeAStart() async throws {
        XCTAssertFalse(TransportConfiguration(address: "localhost", appVersion: "7.1.431.0", rtspURL: nil,
            serverCodecSupport: 0x100, width: 1920, height: 1080, fps: 60, bitrateKbps: 20000,
            supportedVideoFormats: 0x100, inputKey: Data(repeating: 1, count: 16), inputKeyID: 1).routeDiagnostics)
        let optedOut = try routeTransport("127.0.0.1", enabled: false)
        do { try await optedOut.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        XCTAssertNil(optedOut.routeSelection, "no opt-in, no record, even after a real start")
        let cancelled = try routeTransport("127.0.0.1", enabled: true)
        cancelled.cancelStart()
        do { try await cancelled.start(); XCTFail("Cancelled transport started") } catch is CancellationError { }
        XCTAssertEqual(cancelled.routeSelection?.status, .unavailable, "no start reached common-c")
        XCTAssertNil(cancelled.routeSelection?.selected)
    }

    func testRouteSelectionRecordsTheRealResolutionStageAndEncodesClassesOnly() async throws {
        let sentinel = "127.0.0.1"
        let transport = try routeTransport(sentinel, enabled: true)
        do { try await transport.start(); XCTFail("Loopback without a host started") } catch TransportError.connectionFailed { }
        let route = try XCTUnwrap(transport.routeSelection)
        XCTAssertEqual(route.status, .collected)
        XCTAssertEqual(route.inputKind, .numericIPv4)
        XCTAssertEqual(route.stage, .selected)
        XCTAssertEqual(route.passTotal, 1); XCTAssertFalse(route.passesTruncated)
        let pass = try XCTUnwrap(route.passes.first)
        XCTAssertEqual(pass.portCategory, .standardHTTPS)
        XCTAssertEqual(pass.requestedFamily, .unspecified)
        XCTAssertEqual(pass.result, .selected)
        XCTAssertEqual(pass.candidateTotal, 1); XCTAssertFalse(pass.candidatesTruncated)
        XCTAssertEqual(pass.selectedPosition, 1)
        XCTAssertEqual(pass.candidates, [.init(family: .ipv4, kind: .ipv4Loopback, interface: .unscoped, outcome: .notTested, testedOrder: 1)])
        XCTAssertEqual(route.selected, .init(family: .ipv4, kind: .ipv4Loopback, interface: .unscoped))

        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(route), as: UTF8.self)
        for forbidden in [sentinel, "127.", "lo0", "en0", "47984", "47989", "48010"] {
            XCTAssertFalse(json.contains(forbidden), "route JSON must not contain \(forbidden)")
        }
        XCTAssertTrue(json.contains("\"kind\":\"ipv4Loopback\""))
        XCTAssertTrue(json.contains("\"interface\":\"unscoped\""))
    }

    // The bridge's three states as the report sees them. An in-progress snapshot carries
    // no stage, passes or selection and encodes as such; a later capture is a new value and
    // leaves a snapshot already taken (as the desktop and mobile reports hold it) unchanged.
    func testRouteSelectionSnapshotsDistinguishInProgressFromNoStartAndCaptured() throws {
        // common-c's LI_ROUTE_* values (Limelight.h is not part of the bridge's Swift module).
        var captured = SFRouteDiagnostics()
        captured.input_kind = 3 /* LI_ROUTE_INPUT_MDNS_NAME */; captured.stage = 1 /* LI_ROUTE_STAGE_SELECTED */
        captured.pass_total = 1; captured.passes_recorded = 1
        captured.passes.0.port_category = 1 /* LI_ROUTE_PORT_STANDARD_HTTPS */
        captured.passes.0.result = 3 /* LI_ROUTE_PASS_SELECTED */
        captured.passes.0.candidate_total = 1; captured.passes.0.candidates_recorded = 1; captured.passes.0.selected_position = 1
        captured.passes.0.candidates.0 = SFRouteCandidate(family: 2 /* LI_ROUTE_FAMILY_IPV6 */,
            kind: 6 /* LI_ROUTE_KIND_IPV6_LINK_LOCAL */, outcome: 4 /* LI_ROUTE_OUTCOME_NOT_TESTED */,
            interface_class: UInt8(SF_ROUTE_INTERFACE_WIFI), egress: UInt8(SF_ROUTE_EGRESS_NOT_EVALUATED), test_order: 1)
        captured.selected_available = true; captured.selected = captured.passes.0.candidates.0

        // A held start's snapshot, then the start completes later.
        let pending = RouteSelectionDiagnostics.snapshot(state: Int32(SF_ROUTE_STATE_IN_PROGRESS), record: captured)
        let completed = RouteSelectionDiagnostics.snapshot(state: Int32(SF_ROUTE_STATE_CAPTURED), record: captured)
        XCTAssertEqual(pending.status, .inProgress)
        XCTAssertNil(pending.inputKind); XCTAssertNil(pending.stage); XCTAssertNil(pending.selected)
        XCTAssertEqual(pending.passTotal, 0); XCTAssertTrue(pending.passes.isEmpty)
        XCTAssertEqual(completed.status, .collected); XCTAssertEqual(completed.stage, .selected)
        XCTAssertEqual(completed.selected, .init(family: .ipv6, kind: .ipv6LinkLocal, interface: .wifi))
        XCTAssertEqual(pending.status, .inProgress, "a finalized snapshot does not revive")

        let none = RouteSelectionDiagnostics.snapshot(state: Int32(SF_ROUTE_STATE_NONE), record: captured)
        XCTAssertEqual(none.status, .unavailable); XCTAssertNil(none.selected)
        XCTAssertEqual(RouteSelectionDiagnostics.snapshot(state: 99, record: captured).status, .unavailable)

        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(pending), as: UTF8.self)
        XCTAssertTrue(json.contains("\"status\":\"inProgress\""))
        for absent in ["\"stage\"", "\"selected\"", "\"inputKind\"", "ipv6", "wifi"] {
            XCTAssertFalse(json.contains(absent), "in-progress JSON must not contain \(absent)")
        }
    }

    func testRouteSelectionOptInIsDebugOnlyAndExplicit() {
        #if DEBUG
        XCTAssertTrue(RouteSelectionDiagnostics.isRequested(environment: ["SWIFTLIGHT_ROUTE_DIAGNOSTICS": "1"]))
        #else
        XCTAssertFalse(RouteSelectionDiagnostics.isRequested(environment: ["SWIFTLIGHT_ROUTE_DIAGNOSTICS": "1"]))
        #endif
        XCTAssertFalse(RouteSelectionDiagnostics.isRequested(environment: [:]))
        XCTAssertFalse(RouteSelectionDiagnostics.isRequested(environment: ["SWIFTLIGHT_ROUTE_DIAGNOSTICS": "true"]))
    }
}
