import XCTest
@testable import Maclink

/// RigctlClient wobec udawanego rigctld: serwer zapisuje odebrane polecenia
/// i odpowiada według tabeli.
final class RigctlClientTests: XCTestCase {

    /// Udawany rigctld. `replies`: polecenie → pełna odpowiedź (z końcami linii).
    /// Nieznane polecenie dostaje `RPRT -1`, jak w prawdziwym rigctld.
    private func startRig(_ replies: [String: String]) throws -> FakeTCPServer {
        let server = try FakeTCPServer { fd, rig in
            var reader = SocketLineReader(fd: fd)
            while let line = reader.next() {
                rig.record(line)
                FakeTCPServer.sendAll(fd, replies[line] ?? "RPRT -1\n")
            }
        }
        addTeardownBlock { server.stop() }
        return server
    }

    func testSetPTTOffSendsT0() throws {
        let rig = try startRig(["T 0": "RPRT 0\n"])
        let client = RigctlClient(host: "127.0.0.1", port: rig.port, attempts: 1)
        XCTAssertNoThrow(try client.setPTT(false))
        XCTAssertEqual(rig.log, ["T 0"])
    }

    func testSetPTTOnSendsT1() throws {
        let rig = try startRig(["T 1": "RPRT 0\n"])
        let client = RigctlClient(host: "127.0.0.1", port: rig.port, attempts: 1)
        XCTAssertNoThrow(try client.setPTT(true))
        XCTAssertEqual(rig.log, ["T 1"])
    }

    func testReadPTT() throws {
        let on = try startRig(["t": "1\n"])
        XCTAssertTrue(try RigctlClient(host: "127.0.0.1", port: on.port, attempts: 1).readPTT())
        XCTAssertEqual(on.log, ["t"])

        let off = try startRig(["t": "0\n"])
        XCTAssertFalse(try RigctlClient(host: "127.0.0.1", port: off.port, attempts: 1).readPTT())
        XCTAssertEqual(off.log, ["t"])
    }

    /// Odmowa radia (RPRT z kodem błędu) to RigError.rig i nie jest ponawiana,
    /// nawet gdy klient ma zapas prób.
    func testRigRejectionIsNotRetried() throws {
        let rig = try startRig(["T 1": "RPRT -11\n"])
        let client = RigctlClient(host: "127.0.0.1", port: rig.port, attempts: 3)
        XCTAssertThrowsError(try client.setPTT(true)) { error in
            guard let rigError = error as? RigError, case .rig = rigError else {
                return XCTFail("oczekiwano RigError.rig, jest \(error)")
            }
        }
        XCTAssertEqual(rig.acceptCount, 1, "jedno połączenie, bez ponowień")
        XCTAssertEqual(rig.log, ["T 1"])
    }

    /// Najpierw częstotliwość, potem tryb, potem odczyt kontrolny f / m / s jednym połączeniem.
    func testTuneSetsFrequencyThenModeAndReadsBack() throws {
        let rig = try startRig([
            "F 14070000": "RPRT 0\n",
            "M USB 0": "RPRT 0\n",
            "f": "14070000\n",
            "m": "USB\n3000\n",
            "s": "0\nVFOB\n",
        ])
        let client = RigctlClient(host: "127.0.0.1", port: rig.port, attempts: 1)
        let state = try client.tune(mode: "USB", hz: 14_070_000)
        XCTAssertEqual(state, RigState(frequencyHz: 14_070_000, mode: "USB", passband: 3000, split: false))
        XCTAssertEqual(rig.log, ["F 14070000", "M USB 0", "f", "m", "s"])
        XCTAssertEqual(rig.acceptCount, 1)
    }

    func testClosedPortThrowsConnect() throws {
        let port = try FakeTCPServer.freePort()
        let client = RigctlClient(host: "127.0.0.1", port: port, attempts: 1)
        XCTAssertThrowsError(try client.readState()) { error in
            guard let rigError = error as? RigError, case .connect = rigError else {
                return XCTFail("oczekiwano RigError.connect, jest \(error)")
            }
        }
    }
}
