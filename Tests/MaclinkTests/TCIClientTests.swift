import XCTest
@testable import Maclink

/// Zbiera polecenia wysyłane przez TCIClient (zamiast WebSocketu).
private final class SentRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ line: String) {
        lock.lock()
        items.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

final class TCIClientTests: XCTestCase {

    // MARK: TCIMessage.split

    func testSplitMultipleCommands() {
        let result = TCIMessage.split("vfo:0,0,14074000;modulation:0,usb;ready;")
        XCTAssertEqual(result.commands, ["vfo:0,0,14074000", "modulation:0,usb", "ready"])
        XCTAssertEqual(result.remainder, "")
    }

    func testSplitKeepsPartialRemainder() {
        let first = TCIMessage.split("trx:0,false;vfo:0,0,140")
        XCTAssertEqual(first.commands, ["trx:0,false"])
        XCTAssertEqual(first.remainder, "vfo:0,0,140")

        let second = TCIMessage.split(first.remainder + "74000;tx_enable:0,true;")
        XCTAssertEqual(second.commands, ["vfo:0,0,14074000", "tx_enable:0,true"])
        XCTAssertEqual(second.remainder, "")
    }

    func testSplitDropsEmptyCommandsAndWhitespace() {
        let result = TCIMessage.split(" ready ;;\n start;")
        XCTAssertEqual(result.commands, ["ready", "start"])
        XCTAssertEqual(result.remainder, "")
    }

    func testSplitWithoutTerminatorIsAllRemainder() {
        let result = TCIMessage.split("protocol:ExpertSDR3,2.0")
        XCTAssertEqual(result.commands, [])
        XCTAssertEqual(result.remainder, "protocol:ExpertSDR3,2.0")
    }

    // MARK: TCIMessage.parse

    func testParseLowercasesNameAndTrimsArgs() {
        let parsed = TCIMessage.parse(" VFO : 0, 0 ,14074000 ")
        XCTAssertEqual(parsed.name, "vfo")
        XCTAssertEqual(parsed.args, ["0", "0", "14074000"])
    }

    func testParseKeepsArgumentCase() {
        let parsed = TCIMessage.parse("Protocol:ExpertSDR3,2.0")
        XCTAssertEqual(parsed.name, "protocol")
        XCTAssertEqual(parsed.args, ["ExpertSDR3", "2.0"])
    }

    func testParseWithoutArgs() {
        let parsed = TCIMessage.parse("READY")
        XCTAssertEqual(parsed.name, "ready")
        XCTAssertEqual(parsed.args, [])
    }

    func testParseToleratesTrailingSemicolonAndEmptyArgs() {
        XCTAssertEqual(TCIMessage.parse("trx:0,true;").args, ["0", "true"])
        XCTAssertEqual(TCIMessage.parse("trx:").args, [])
    }

    // MARK: Mode mapping

    func testHamlibToTCIWithStandardList() {
        let list = ["AM", "SAM", "DSB", "LSB", "USB", "NFM", "FM", "DIGL", "DIGU", "CWL", "CWU"]
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "PKTUSB", available: list), "digu")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "USB-D", available: list), "digu")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "usb", available: list), "usb")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "PKTLSB", available: list), "digl")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "LSB", available: list), "lsb")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "FM", available: list), "fm")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "PKTFM", available: list), "fm")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "AM", available: list), "am")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "CW", available: list), "cwu")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "CWR", available: list), "cwl")
    }

    func testFMFallsBackToNFMWhenOnlyNFMListed() {
        let list = ["am", "lsb", "usb", "nfm", "digl", "digu"]
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "FM", available: list), "nfm")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "PKTFM", available: list), "nfm")
    }

    func testEmptyListAllowsStandardNames() {
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "FM", available: []), "fm")
        XCTAssertEqual(TCIMessage.tciMode(forHamlib: "PKTUSB", available: []), "digu")
    }

    func testUnknownOrUnlistedModeIsNil() {
        XCTAssertNil(TCIMessage.tciMode(forHamlib: "RTTY", available: []))
        XCTAssertNil(TCIMessage.tciMode(forHamlib: "", available: []))
        XCTAssertNil(TCIMessage.tciMode(forHamlib: "PKTUSB", available: ["usb", "lsb"]))
    }

    func testTCIToHamlib() {
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "digu"), "PKTUSB")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "DIGL"), "PKTLSB")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "usb"), "USB")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "lsb"), "LSB")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "fm"), "FM")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "nfm"), "FM")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "sam"), "AM")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "dsb"), "AM")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "am"), "AM")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "cwu"), "CW")
        XCTAssertEqual(TCIMessage.hamlibMode(forTCI: "cwl"), "CWR")
        XCTAssertNil(TCIMessage.hamlibMode(forTCI: "drm"))
    }

    // MARK: Client state (no network: outgoing text goes to a recorder)

    private func makeClient() -> (TCIClient, SentRecorder) {
        let client = TCIClient(host: "127.0.0.1", port: 50001)
        let recorder = SentRecorder()
        client.outgoingForTesting = { line in recorder.append(line) }
        return (client, recorder)
    }

    private let handshakePart1 =
        "protocol:ExpertSDR3,2.0;device:SunSDR2PRO;receive_only:false;trx_count:1;channel_count:2;" +
        "vfo_limits:10000,30000000;modulations_list:AM,SAM,LSB,USB,NFM,DIGL,DIGU,CWL,CWU;dds:0,14100000;vfo:0,0,140"
    private let handshakePart2 =
        "74000;vfo:0,1,7074000;MODULATION:0,DIGU;split_enable:0,false;tx_enable:0,true;" +
        "trx:0,false;tune:0,false;drive:0,50;start;ready;"

    func testHandshakeTranscriptSetsState() {
        let (client, recorder) = makeClient()
        client.receive(text: "protocol:ExpertSDR3,2.0;device:SunSDR2PRO;modulations_list:AM,USB;")
        XCTAssertFalse(client.isConnected)
        XCTAssertNil(client.frequencyHz())

        client.receive(text: "vfo:0,1,7074000;dds:0,14100000;")
        XCTAssertFalse(client.isConnected, "VFO B and dds must not count as the handshake")
        XCTAssertNil(client.frequencyHz())

        XCTAssertEqual(recorder.lines, [], "handling pushes must not send anything")

        let (fresh, freshRecorder) = makeClient()
        fresh.receive(text: handshakePart1)
        XCTAssertFalse(fresh.isConnected)
        XCTAssertNil(fresh.frequencyHz())
        fresh.receive(text: handshakePart2)
        XCTAssertTrue(fresh.isConnected)
        XCTAssertEqual(fresh.frequencyHz(), 14_074_000)
        XCTAssertEqual(fresh.hamlibMode(), "PKTUSB")
        XCTAssertEqual(fresh.splitEnabled(), false)
        XCTAssertFalse(fresh.isTransmitting())
        XCTAssertNil(fresh.swr())
        XCTAssertEqual(fresh.serverDescription, "ExpertSDR3 2.0, SunSDR2PRO")
        XCTAssertEqual(freshRecorder.lines, [], "handling pushes (even start;) must not send anything")
    }

    func testFirstVFOPushCountsAsConnectedWithoutReady() {
        let (client, _) = makeClient()
        client.receive(text: "vfo:0,0,7074000;")
        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(client.frequencyHz(), 7_074_000)
    }

    func testSettersThrowWhenNotConnected() {
        let (client, recorder) = makeClient()
        XCTAssertThrowsError(try client.setFrequency(14_074_000)) { error in
            XCTAssertEqual(error as? RadioBackendError, .notConnected)
        }
        XCTAssertThrowsError(try client.setPTT(false)) { error in
            XCTAssertEqual(error as? RadioBackendError, .notConnected)
        }
        XCTAssertThrowsError(try client.setHamlibMode("USB")) { error in
            XCTAssertEqual(error as? RadioBackendError, .notConnected)
        }
        XCTAssertEqual(recorder.lines, [])
    }

    func testSetFrequencySendsVFOAndUpdatesState() throws {
        let (client, recorder) = makeClient()
        client.receive(text: handshakePart1 + handshakePart2)
        try client.setFrequency(3_585_000)
        XCTAssertEqual(recorder.lines, ["vfo:0,0,3585000;"])
        XCTAssertEqual(client.frequencyHz(), 3_585_000)
    }

    func testPTTOnWaitsForPushAndOffIsImmediate() throws {
        let (client, recorder) = makeClient()
        client.receive(text: handshakePart1 + handshakePart2)

        try client.setPTT(true)
        XCTAssertEqual(recorder.lines.last, "trx:0,true;")
        XCTAssertFalse(client.isTransmitting(), "keying is only true once the radio pushes it")

        client.receive(text: "trx:0,true;tx_sensors:0,-10.0,25.0,30.0,1.3;")
        XCTAssertTrue(client.isTransmitting())
        XCTAssertEqual(client.swr(), 1.3)

        try client.setPTT(false)
        XCTAssertEqual(recorder.lines.last, "trx:0,false;")
        XCTAssertFalse(client.isTransmitting())
        XCTAssertNil(client.swr(), "no SWR while not transmitting")
        XCTAssertFalse(recorder.lines.contains("start;"))
        XCTAssertFalse(recorder.lines.contains("stop;"))
    }

    func testPTTRefusedWhenTxNotEnabled() {
        let (client, recorder) = makeClient()
        client.receive(text: "vfo:0,0,14074000;tx_enable:0,false;")
        XCTAssertThrowsError(try client.setPTT(true)) { error in
            XCTAssertEqual(error as? RadioBackendError, .transmitNotAllowed)
        }
        XCTAssertEqual(recorder.lines, [])
    }

    func testModeUsesListAndIsSentTwice() throws {
        let (client, recorder) = makeClient()
        client.modeRepeatDelay = 0.05
        client.receive(text: handshakePart1 + handshakePart2)

        try client.setHamlibMode("FM")
        XCTAssertEqual(recorder.lines, ["modulation:0,nfm;"])
        XCTAssertEqual(client.hamlibMode(), "FM")

        let deadline = Date().addingTimeInterval(2)
        while recorder.lines.count < 2 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(recorder.lines, ["modulation:0,nfm;", "modulation:0,nfm;"])
    }

    func testUnsupportedModeThrows() {
        let (client, recorder) = makeClient()
        client.receive(text: handshakePart1 + handshakePart2)
        XCTAssertThrowsError(try client.setHamlibMode("RTTY")) { error in
            XCTAssertEqual(error as? RadioBackendError, .unsupportedMode("RTTY"))
        }
        XCTAssertEqual(recorder.lines, [])
    }

    func testDisconnectUnkeysIfThisClientKeyed() throws {
        let (client, recorder) = makeClient()
        client.receive(text: handshakePart1 + handshakePart2)
        try client.setPTT(true)
        client.receive(text: "trx:0,true;")

        client.disconnect()
        XCTAssertEqual(recorder.lines, ["trx:0,true;", "trx:0,false;"])
        XCTAssertFalse(client.isConnected)
        XCTAssertFalse(client.isTransmitting())
    }

    func testDisconnectDoesNotUnkeyIfNotKeyed() {
        let (client, recorder) = makeClient()
        client.receive(text: handshakePart1 + handshakePart2)
        client.disconnect()
        XCTAssertEqual(recorder.lines, [])
        XCTAssertFalse(client.isConnected)
    }
}
