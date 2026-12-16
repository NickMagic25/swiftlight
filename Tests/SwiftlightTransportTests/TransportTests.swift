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
}
