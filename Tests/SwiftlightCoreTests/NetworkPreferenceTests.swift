import Foundation
import XCTest
@testable import SwiftlightCore

final class NetworkPreferenceTests: XCTestCase {
    func testMissingPreferenceIsAutomaticAndKeepsEveryOtherSavedValue() throws {
        let legacy = Data("""
        {"resolution":"custom","customSize":{"width":3440,"height":1440},"framesPerSecond":165,
         "codec":"hevc","chromaSampling":"yuv444","audioChannels":6,"audioOutput":"systemSpatial"}
        """.utf8)
        let decoded = try JSONDecoder().decode(StreamSettings.self, from: legacy)
        XCTAssertEqual(decoded.networkPreference, .automatic)
        XCTAssertEqual(decoded.resolution, .custom); XCTAssertEqual(decoded.framesPerSecond, 165)
        XCTAssertEqual(decoded.chromaSampling, .yuv444); XCTAssertEqual(decoded.audioOutput, .systemSpatial)
        XCTAssertEqual(StreamSettings().networkPreference, .automatic)
    }

    func testUnknownOrMalformedPreferenceIsAutomaticWithoutFailingTheSettings() throws {
        for value in ["\"preferWiFi\"", "\"\"", "7", "null", "{\"a\":1}", "\"PreferEthernet\""] {
            let data = Data("{\"framesPerSecond\":120,\"networkPreference\":\(value)}".utf8)
            let decoded = try JSONDecoder().decode(StreamSettings.self, from: data)
            XCTAssertEqual(decoded.networkPreference, .automatic, value)
            XCTAssertEqual(decoded.framesPerSecond, 120, value)
        }
    }

    func testEveryPreferenceRoundTripsWithAStableKeyAndLabel() throws {
        let expected: [(NetworkPreference, String, String)] = [
            (.automatic, "automatic", "Automatic"),
            (.preferEthernet, "preferEthernet", "Prefer Ethernet"),
            (.preferIPv4, "preferIPv4", "Prefer IPv4")
        ]
        XCTAssertEqual(NetworkPreference.allCases, expected.map(\.0), "menu order")
        for (preference, raw, label) in expected {
            var settings = StreamSettings(); settings.networkPreference = preference
            let data = try JSONEncoder().encode(settings)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["networkPreference"] as? String, raw)
            XCTAssertEqual(try JSONDecoder().decode(StreamSettings.self, from: data), settings)
            XCTAssertEqual(preference.label, label)
        }
        var changed = StreamSettings(); changed.networkPreference = .preferIPv4
        XCTAssertNotEqual(changed, StreamSettings(), "a change counts as a settings change")
    }
}
