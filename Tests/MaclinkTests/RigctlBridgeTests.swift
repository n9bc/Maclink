import XCTest
import Darwin
@testable import Maclink

/// Radio na niby: stan w pamięci, zapis wywołań ustawiających.
final class FakeRadioBackend: RadioBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _connected = true
    private var _frequency = 14_074_000
    private var _mode = "PKTUSB"
    private var _transmitting = false
    private var _split: Bool? = false
    private var _swr: Double?
    private var _pttError: RadioBackendError?
    private var _calls = [String]()

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var connected: Bool {
        get { locked { _connected } }
        set { locked { _connected = newValue } }
    }
    var split: Bool? {
        get { locked { _split } }
        set { locked { _split = newValue } }
    }
    var swrValue: Double? {
        get { locked { _swr } }
        set { locked { _swr = newValue } }
    }
    var pttError: RadioBackendError? {
        get { locked { _pttError } }
        set { locked { _pttError = newValue } }
    }
    var transmitting: Bool { locked { _transmitting } }
    var calls: [String] { locked { _calls } }

    func frequencyHz() -> Int? {
        locked { _connected ? _frequency : nil }
    }

    func setFrequency(_ hz: Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard _connected else { throw RadioBackendError.notConnected }
        _calls.append("setFrequency \(hz)")
        _frequency = hz
    }

    func hamlibMode() -> String? {
        locked { _connected ? _mode : nil }
    }

    func setHamlibMode(_ mode: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard _connected else { throw RadioBackendError.notConnected }
        guard ["PKTUSB", "PKTLSB", "USB", "LSB", "FM", "PKTFM", "AM", "CW", "CWR"].contains(mode) else {
            throw RadioBackendError.unsupportedMode(mode)
        }
        _calls.append("setHamlibMode \(mode)")
        _mode = mode
    }

    func isTransmitting() -> Bool {
        locked { _transmitting }
    }

    func setPTT(_ on: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard _connected else { throw RadioBackendError.notConnected }
        if let error = _pttError { throw error }
        _calls.append("setPTT \(on)")
        _transmitting = on
    }

    func splitEnabled() -> Bool? {
        locked { _split }
    }

    func swr() -> Double? {
        locked { _swr }
    }
}

final class RigctlBridgeTests: XCTestCase {

    private var radio: FakeRadioBackend!
    private var bridge: RigctlBridge!
    private var port = 0

    override func setUpWithError() throws {
        radio = FakeRadioBackend()
        bridge = RigctlBridge(backend: radio)
        port = try bridge.start(port: 0)
        XCTAssertGreaterThan(port, 0)
    }

    override func tearDown() {
        bridge.stop()
        bridge = nil
        radio = nil
    }

    private var client: RigctlClient {
        RigctlClient(host: "127.0.0.1", port: port, attempts: 1)
    }

    // MARK: Gniazdo bez pośredników

    private func connect() throws -> Int32 {
        guard let fd = FakeTCPServer.connect(port: port) else {
            XCTFail("brak połączenia z mostkiem")
            throw RigctlBridgeError(message: "connect")
        }
        return fd
    }

    /// Wysyła linię i czyta, aż `done` uzna odpowiedź za pełną (albo minie limit 2 s gniazda).
    private func send(_ fd: Int32, _ line: String, until done: (String) -> Bool = { $0.hasSuffix("\n") }) -> String {
        let out = Array((line + "\n").utf8)
        _ = out.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        var received = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !done(String(decoding: received, as: UTF8.self)) {
            let n = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { break }
            received.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: received, as: UTF8.self)
    }

    private func assertRigError(_ error: Error, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        if case RigError.rig(let message) = error {
            XCTAssertTrue(message.contains(text), "\(message)", file: file, line: line)
        } else {
            XCTFail("oczekiwano RigError.rig, jest \(error)", file: file, line: line)
        }
    }

    // MARK: RigctlClient MacLinka

    func testReadStateThroughRigctlClient() throws {
        let state = try client.readState()
        XCTAssertEqual(state, RigState(frequencyHz: 14_074_000, mode: "PKTUSB", passband: 3000, split: false))
    }

    func testTuneSetsFrequencyThenMode() throws {
        let state = try client.tune(mode: "USB", hz: 7_100_000)
        XCTAssertEqual(state.frequencyHz, 7_100_000)
        XCTAssertEqual(state.mode, "USB")
        XCTAssertEqual(radio.calls, ["setFrequency 7100000", "setHamlibMode USB"])
    }

    func testFMModeReportsWidePassband() throws {
        let state = try client.tune(mode: "FM", hz: 145_500_000)
        XCTAssertEqual(state.mode, "FM")
        XCTAssertEqual(state.passband, 12000)
    }

    func testPTTOnAndOff() throws {
        try client.setPTT(true)
        XCTAssertTrue(radio.transmitting)
        XCTAssertTrue(try client.readPTT())
        try client.setPTT(false)
        XCTAssertFalse(radio.transmitting)
        XCTAssertFalse(try client.readPTT())
        XCTAssertEqual(radio.calls, ["setPTT true", "setPTT false"])
    }

    func testPTTRefusedByRadioIsRejected() {
        radio.pttError = .transmitNotAllowed
        XCTAssertThrowsError(try client.setPTT(true)) { assertRigError($0, contains: "RPRT -9") }
        XCTAssertFalse(radio.transmitting)
    }

    func testDisconnectedRadioReportsIOError() {
        radio.connected = false
        XCTAssertThrowsError(try client.readState()) { assertRigError($0, contains: "RPRT -6") }
        XCTAssertThrowsError(try client.setPTT(true)) { assertRigError($0, contains: "RPRT -6") }
    }

    func testUnknownSplitLeavesSplitNil() throws {
        radio.split = nil
        let state = try client.readState()
        XCTAssertNil(state.split)
        radio.split = true
        XCTAssertEqual(try client.readState().split, true)
    }

    func testSWRAndALC() throws {
        radio.swrValue = 1.5
        XCTAssertEqual(try client.readSWR(), 1.5)
        radio.swrValue = nil
        XCTAssertThrowsError(try client.readSWR()) { assertRigError($0, contains: "RPRT -11") }
        XCTAssertThrowsError(try client.readALC()) { assertRigError($0, contains: "RPRT -11") }
    }

    /// Polecenia kanału FM są odrzucane pojedynczo, a sesja trwa dalej.
    func testFMChannelCommandsAreRejectedOneByOne() throws {
        let rejected = try client.setChannel(["R +", "O 600000", "C 885", "U TONE 1", "\\set_ctcss_sql 885", "U TSQL 1"])
        XCTAssertEqual(rejected.count, 6)
        XCTAssertTrue(rejected.allSatisfy { $0.contains("RPRT -11") })
        // Połączenie dalej działa.
        XCTAssertEqual(try client.readState().frequencyHz, 14_074_000)
    }

    // MARK: Hamlib NET rigctl (model 2)

    func testChkVFOReportsVFOModeOff() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(send(fd, "\\chk_vfo"), "0\n")
        XCTAssertEqual(send(fd, "\\get_powerstat"), "1\n")
    }

    /// Odczyt jak w netrigctl_open (Hamlib 4.7.2): każda linia musi się dać rozebrać.
    func testDumpStateParsesLikeNetrigctlOpen() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        _ = send(fd, "\\chk_vfo")
        let text = send(fd, "\\dump_state", until: { $0.hasSuffix("done\n") })
        XCTAssertTrue(text.hasSuffix("\ndone\n"))
        XCTAssertFalse(text.contains("RPRT"))

        var lines = text.components(separatedBy: "\n")
        let trailing = lines.removeLast()
        XCTAssertEqual(trailing, "")  // po „done\n”
        var index = 0
        func next() -> String? {
            guard index < lines.count else { return nil }
            defer { index += 1 }
            return lines[index]
        }
        func fields(_ line: String?) -> [String] {
            (line ?? "").split(separator: " ").map(String.init)
        }
        func hex(_ text: String) -> UInt64? {
            text.hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : UInt64(text)
        }

        XCTAssertEqual(next().flatMap { Int($0) }, 1)   // wersja protokołu
        XCTAssertNotNil(next().flatMap { Int($0) })      // model
        XCTAssertNotNil(next().flatMap { Int($0) })      // region ITU

        // Zakresy RX, potem TX: 7 pól, koniec przy start == end == 0.
        for list in ["rx", "tx"] {
            var ranges = 0
            while true {
                let parts = fields(next())
                XCTAssertEqual(parts.count, 7, "\(list) range")
                guard parts.count == 7, let start = Double(parts[0]), let end = Double(parts[1]) else { return }
                XCTAssertNotNil(hex(parts[2]))
                XCTAssertNotNil(Int(parts[3]))
                XCTAssertNotNil(Int(parts[4]))
                XCTAssertNotNil(hex(parts[5]))
                XCTAssertNotNil(hex(parts[6]))
                if start == 0 && end == 0 { break }
                ranges += 1
                if ranges > 30 { XCTFail("no end of \(list) ranges"); return }
            }
            XCTAssertGreaterThan(ranges, 0, list)
        }
        // Kroki strojenia i filtry: 2 pola, koniec przy modes == 0.
        for list in ["tuning steps", "filters"] {
            var count = 0
            while true {
                let parts = fields(next())
                XCTAssertEqual(parts.count, 2, list)
                guard parts.count == 2, let modes = hex(parts[0]), Int(parts[1]) != nil else { return }
                if modes == 0 { break }
                count += 1
                if count > 60 { XCTFail("no end of \(list)"); return }
            }
            XCTAssertGreaterThan(count, 0, list)
        }
        for _ in 0..<4 { XCTAssertNotNil(next().flatMap { Int($0) }) }  // max RIT/XIT/IF shift, announces
        for _ in 0..<2 { XCTAssertNotNil(next()) }                       // przedwzmacniacz, tłumik
        for _ in 0..<6 { XCTAssertNotNil(next().flatMap { hex($0) }) }   // maski has_*

        // Protokół 1: klucz=wartość do „done”.
        var settings = [String: String]()
        while let line = next() {
            if line == "done" { break }
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            XCTAssertEqual(pair.count, 2, line)
            if pair.count == 2 { settings[pair[0]] = pair[1] }
        }
        XCTAssertEqual(index, lines.count, "nic po done")
        XCTAssertEqual(settings["ptt_type"], "0x1")
        XCTAssertEqual(settings["has_get_freq"], "1")
        XCTAssertEqual(settings["has_set_freq"], "1")
    }

    func testLongAndShortPTTCommands() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(send(fd, "\\set_ptt 1"), "RPRT 0\n")
        XCTAssertTrue(radio.transmitting)
        XCTAssertEqual(send(fd, "\\get_ptt"), "1\n")
        // Argument VFO (klient w trybie VFO) jest pomijany.
        XCTAssertEqual(send(fd, "T VFOA 0"), "RPRT 0\n")
        XCTAssertFalse(radio.transmitting)
        XCTAssertEqual(send(fd, "t"), "0\n")
        // Hamlib z PTT MICDATA wysyła 3 (ON_DATA).
        XCTAssertEqual(send(fd, "T 3"), "RPRT 0\n")
        XCTAssertTrue(radio.transmitting)
        XCTAssertEqual(send(fd, "T 0"), "RPRT 0\n")
    }

    func testUnsupportedCommandsReturnNegativeReport() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(send(fd, "\\set_powerstat 0"), "RPRT -11\n")
        XCTAssertEqual(send(fd, "R +"), "RPRT -11\n")
        XCTAssertEqual(send(fd, "\\no_such_command"), "RPRT -11\n")
        XCTAssertEqual(send(fd, "F abc"), "RPRT -1\n")
        XCTAssertEqual(send(fd, "M QAM64 0"), "RPRT -1\n")
        XCTAssertEqual(send(fd, "f"), "14074000\n")
    }

    func testExtendedResponse() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(send(fd, "+f", until: { $0.contains("RPRT") && $0.hasSuffix("\n") }),
                       "get_freq:\nFrequency: 14074000\nRPRT 0\n")
        XCTAssertEqual(send(fd, ";\\get_mode", until: { $0.contains("RPRT") && $0.hasSuffix("\n") }),
                       "get_mode:;Mode: PKTUSB;Passband: 3000;RPRT 0\n")
        XCTAssertEqual(send(fd, "+F 3573000", until: { $0.contains("RPRT") && $0.hasSuffix("\n") }),
                       "set_freq: 3573000\nRPRT 0\n")
    }

    func testQuitClosesConnection() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(send(fd, "q"), "RPRT 0\n")
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.recv(fd, &byte, 1, 0), 0)
    }

    func testStopClosesClientsAndListener() throws {
        let fd = try connect()
        defer { _ = Darwin.close(fd) }
        XCTAssertEqual(send(fd, "f"), "14074000\n")
        bridge.stop()
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.recv(fd, &byte, 1, 0), 0)
        XCTAssertNil(FakeTCPServer.connect(port: port, timeout: 0.2))
    }

    func testParse() {
        XCTAssertEqual(RigctlBridge.parse("\\set_ptt VFOA 1"),
                       RigctlBridge.Command(name: "set_ptt", args: ["1"], extended: false, separator: "\n"))
        XCTAssertEqual(RigctlBridge.parse("M PKTUSB 3000\r"),
                       RigctlBridge.Command(name: "set_mode", args: ["PKTUSB", "3000"], extended: false, separator: "\n"))
        XCTAssertEqual(RigctlBridge.parse("|l SWR"),
                       RigctlBridge.Command(name: "get_level", args: ["SWR"], extended: true, separator: "|"))
        XCTAssertNil(RigctlBridge.parse("   "))
        XCTAssertNil(RigctlBridge.parse("# comment"))
    }
}
