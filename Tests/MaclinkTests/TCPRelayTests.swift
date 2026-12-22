import XCTest
import Darwin
@testable import Maclink

final class TCPRelayTests: XCTestCase {

    /// Sumy bajtów zgłaszanych przez onBytes (wołane z kolejki przekaźnika).
    private final class ByteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _toModem = 0
        private var _fromModem = 0

        func add(_ toModem: Int, _ fromModem: Int) {
            lock.lock(); defer { lock.unlock() }
            _toModem += toModem
            _fromModem += fromModem
        }

        var totals: (toModem: Int, fromModem: Int) {
            lock.lock(); defer { lock.unlock() }
            return (_toModem, _fromModem)
        }
    }

    /// Udawany modem: odsyła każdy odebrany fragment i zapisuje go jako tekst.
    private func startEchoServer() throws -> FakeTCPServer {
        let server = try FakeTCPServer { fd, echo in
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
                if n <= 0 { break }
                let data = Array(chunk[0..<n])
                echo.record(String(decoding: data, as: UTF8.self))
                if !FakeTCPServer.sendAll(fd, data) { break }
            }
        }
        addTeardownBlock { server.stop() }
        return server
    }

    func testRelayForwardsBothWaysCountsBytesAndStopCloses() throws {
        let modem = try startEchoServer()
        let listenPort = try FakeTCPServer.freePort()
        let counter = ByteCounter()
        let relay = TCPRelay(listenPort: UInt16(listenPort), targetPort: UInt16(modem.port),
                             onBytes: { toModem, fromModem in counter.add(toModem, fromModem) })
        try relay.start()
        addTeardownBlock { relay.stop() }

        // start() może wrócić przed gotowością nasłuchu: połączenie jest ponawiane krótko.
        guard let client = FakeTCPServer.connect(port: listenPort, timeout: 2) else {
            return XCTFail("nie udało się połączyć z przekaźnikiem na porcie \(listenPort)")
        }
        defer { _ = Darwin.close(client) }

        let payload = Array("ARQBW 2000MAX\r".utf8)
        XCTAssertTrue(FakeTCPServer.sendAll(client, payload))
        let echoed = FakeTCPServer.read(client, count: payload.count)
        XCTAssertEqual(echoed, payload, "dane przeszły do modemu i wróciły")

        // Modem dostał dokładnie to, co wysłał klient (być może w kilku kawałkach).
        XCTAssertTrue(pollUntil(timeout: 1) { modem.log.joined() == "ARQBW 2000MAX\r" }, "modem odebrał: \(modem.log)")

        let counted = pollUntil(timeout: 1) {
            let totals = counter.totals
            return totals.toModem == payload.count && totals.fromModem == payload.count
        }
        XCTAssertTrue(counted, "onBytes: \(counter.totals), oczekiwano (\(payload.count), \(payload.count))")
        XCTAssertEqual(modem.acceptCount, 1)

        // stop() zamyka obie strony: klient dostaje koniec połączenia, modem też.
        relay.stop()
        var byte: UInt8 = 0
        let n = Darwin.recv(client, &byte, 1, 0)
        let recvErrno = errno
        XCTAssertTrue(n == 0 || (n < 0 && recvErrno != EAGAIN && recvErrno != EWOULDBLOCK),
                      "po stop() oczekiwano zamknięcia połączenia (recv=\(n), errno=\(recvErrno))")
        XCTAssertTrue(pollUntil(timeout: 1) { modem.activeConnections == 0 }, "połączenie do modemu nie zostało zamknięte")
    }
}
