import Foundation
import XCTest
@testable import SwiftlightCore

final class TransportBackendSettingsTests: XCTestCase {
    func testExistingSettingsPreservePreferencesAndDefaultToCommonC() throws {
        XCTAssertEqual(StreamSettings().transportBackend, .commonC)
        XCTAssertEqual(try JSONDecoder().decode(StreamSettings.self, from: Data("{}".utf8)), StreamSettings())
        let legacy = Data("""
        {"resolution":"custom","customSize":{"width":3440,"height":1440},
         "framesPerSecond":120,"bitrateMbps":47.5,"automaticBitrate":false,
         "codec":"av1","hdr":"on","hdrPresentationMode":"linearUnmapped",
         "chromaSampling":"yuv444","scaling":"fill","pointerMode":"absolute",
         "mobileTouchMode":"nativeTouch","launchInFullScreen":false,
         "videoPacing":"displayLink","displaySyncEnabled":true,"maximumDrawableCount":2,
         "audioChannels":8,"audioOutput":"systemSpatial","playAudioOnHost":true}
        """.utf8)
        var expected = StreamSettings()
        expected.resolution = .custom; expected.customSize = PixelSize(3440, 1440)
        expected.framesPerSecond = 120; expected.bitrateMbps = 47.5; expected.automaticBitrate = false
        expected.codec = .av1; expected.hdr = .on; expected.hdrPresentationMode = .linearUnmapped
        expected.chromaSampling = .yuv444; expected.scaling = .fill; expected.pointerMode = .absolute
        expected.mobileTouchMode = .nativeTouch; expected.launchInFullScreen = false
        expected.videoPacing = .displayLink; expected.displaySyncEnabled = true; expected.maximumDrawableCount = 2
        expected.audioChannels = .surround71; expected.audioOutput = .systemSpatial; expected.playAudioOnHost = true

        let decoded = try JSONDecoder().decode(StreamSettings.self, from: legacy).validated()
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.transportBackend, .commonC)
    }

    func testBackendChoicesRoundTripWithoutChangingHostStreamRequest() throws {
        var baseline = StreamSettings()
        baseline.codec = .hevc; baseline.framesPerSecond = 120
        baseline.automaticBitrate = false; baseline.bitrateMbps = 42
        let request = try baseline.request(display: .fallback)

        for backend in TransportBackend.allCases {
            var settings = baseline
            settings.transportBackend = backend
            let data = try JSONEncoder().encode(settings)
            let decoded = try JSONDecoder().decode(StreamSettings.self, from: data).validated()
            XCTAssertEqual(decoded, settings)
            XCTAssertEqual(try decoded.request(display: .fallback), request)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(encoded["transportBackend"] as? String, backend.rawValue)
        }
    }

    func testUnknownBackendAndInvalidStoredTypeAreRejected() {
        for json in [#"{"transportBackend":"futureBackend"}"#, #"{"transportBackend":1}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(StreamSettings.self, from: Data(json.utf8)))
        }
    }
}
