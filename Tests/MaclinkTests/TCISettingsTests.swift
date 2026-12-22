import XCTest
@testable import Maclink

final class TCISettingsTests: XCTestCase {

    func testOldSavedProfileGetsTCIDefaults() throws {
        // Profil zapisany przed dodaniem TCI: bez pól tciHost/tciPort.
        let old = #"{"name":"Stary","catSource":"hamlib","rigHost":"10.0.0.5","rigPort":4599}"#
        let decoded = try JSONDecoder().decode(RadioProfile.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.catSource, .hamlib)
        XCTAssertEqual(decoded.rigHost, "10.0.0.5")
        XCTAssertEqual(decoded.rigPort, 4599)
        XCTAssertEqual(decoded.tciHost, "127.0.0.1")
        XCTAssertEqual(decoded.tciPort, 50001)
    }

    func testTCIProfileRoundTrips() throws {
        var profile = RadioProfile()
        profile.catSource = .tci
        profile.tciHost = "192.168.1.20"
        profile.tciPort = 40001
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(RadioProfile.self, from: data)
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(decoded.catSource, .tci)
        XCTAssertEqual(decoded.tciHost, "192.168.1.20")
        XCTAssertEqual(decoded.tciPort, 40001)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""catSource":"tci""#))
    }

    func testSettingsWithTCIProfileRoundTrip() throws {
        var settings = Settings()
        settings.profiles[0].catSource = .tci
        settings.profiles[0].tciPort = 40001
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(decoded.profiles[0].catSource, .tci)
        XCTAssertEqual(decoded.profiles[0].tciPort, 40001)
    }

    func testTCIIsComplete() {
        var profile = RadioProfile()
        XCTAssertTrue(profile.tciIsComplete, "domyślnie 127.0.0.1:50001")
        profile.tciHost = "  "
        XCTAssertFalse(profile.tciIsComplete)
        profile.tciHost = "localhost"
        profile.tciPort = 0
        XCTAssertFalse(profile.tciIsComplete)
        profile.tciPort = 70000
        XCTAssertFalse(profile.tciIsComplete)
        profile.tciPort = 40001
        XCTAssertTrue(profile.tciIsComplete)
    }

    func testCATEndpointPerSource() {
        var profile = RadioProfile()
        profile.rigHost = "10.0.0.5"
        profile.rigPort = 4599

        profile.catSource = .external
        var endpoint = profile.catEndpoint(hamlibPort: 5000, tciBridgePort: 6000)
        XCTAssertEqual(endpoint.host, "10.0.0.5")
        XCTAssertEqual(endpoint.port, 4599)

        profile.catSource = .hamlib
        endpoint = profile.catEndpoint(hamlibPort: 5000, tciBridgePort: 6000)
        XCTAssertEqual(endpoint.host, "127.0.0.1")
        XCTAssertEqual(endpoint.port, 5000)

        // TCI: modemy łączą się z mostem rigctld w Maclink, nie z programem SDR.
        profile.catSource = .tci
        profile.tciHost = "192.168.1.20"
        profile.tciPort = 50001
        endpoint = profile.catEndpoint(hamlibPort: 5000, tciBridgePort: 6000)
        XCTAssertEqual(endpoint.host, "127.0.0.1")
        XCTAssertEqual(endpoint.port, 6000)
        XCTAssertEqual(profile.catEndpoint(hamlibPort: 5000, tciBridgePort: nil).port, 0, "most nie działa")
    }

    func testCATSourceRawValues() {
        XCTAssertEqual(CATSource.allCases, [.external, .hamlib, .tci])
        XCTAssertEqual(CATSource(rawValue: "tci"), .tci)
    }
}
