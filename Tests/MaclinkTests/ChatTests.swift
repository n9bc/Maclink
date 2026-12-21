import XCTest
@testable import Maclink

final class ChatTests: XCTestCase {
    func testFrame() {
        XCTAssertEqual(ChatText.frame("Cześć"), Data("Cześć\r".utf8))
        XCTAssertEqual(ChatText.frame("a\nb"), Data("a\rb\r".utf8))
    }

    func testPeerFromConnected() {
        XCTAssertEqual(ChatText.peer(fromConnected: "< CONNECTED SP5XTF SP5BOM NARROW", mycall: "SP5XTF"), "SP5BOM")
        XCTAssertEqual(ChatText.peer(fromConnected: "< CONNECTED SP5BOM SP5XTF 2300", mycall: "sp5xtf"), "SP5BOM")
        XCTAssertEqual(ChatText.peer(fromConnected: "< CONNECTED SP5BOM SP5XTF-7", mycall: "SP5XTF-7"), "SP5BOM")
        XCTAssertNil(ChatText.peer(fromConnected: "< DISCONNECTED", mycall: "SP5XTF"))
    }

    func testReceiveBuffer() {
        var buffer = ChatReceiveBuffer()
        XCTAssertEqual(buffer.feed(Data("Wit".utf8)), [])
        XCTAssertEqual(buffer.feed(Data("aj\rCo sły".utf8)), ["Witaj"])
        XCTAssertEqual(buffer.feed(Data("chać?\r\n".utf8)), ["Co słychać?"])
        XCTAssertEqual(buffer.feed(Data("bez końca".utf8)), [])
        XCTAssertEqual(buffer.flush(), "bez końca")
        XCTAssertNil(buffer.flush())
    }

    // MARK: - Zapis historii w tle (ThrottledSaver)

    @MainActor
    func testSaverCoalescesChangesIntoOneWriteWithLatestValue() {
        let source = SaveSource()
        let probe = SaveProbe()
        let saver = makeSaver(source: source, probe: probe)
        let written = expectation(description: "zapis")
        probe.expectNext(written)
        for value in 1...5 {
            source.value = value
            saver.schedule()
        }
        wait(for: [written], timeout: 5)
        XCTAssertEqual(probe.values, [5], "kilka zmian w oknie → jeden zapis z najnowszym stanem")

        let secondWrite = expectation(description: "drugi zapis")
        secondWrite.isInverted = true
        probe.expectNext(secondWrite)
        wait(for: [secondWrite], timeout: 0.3)
        XCTAssertEqual(probe.values, [5], "bez nowych zmian nie ma drugiego zapisu")
    }

    @MainActor
    func testSaverKeepsWritingDuringSteadyStream() {
        let source = SaveSource()
        let probe = SaveProbe()
        let saver = makeSaver(source: source, probe: probe)
        // Zmiany co 0,02 s przez 0,6 s: zapis odsuwany przy każdej zmianie nie nastąpiłby wcale.
        let start = Date()
        while Date().timeIntervalSince(start) < 0.6 {
            source.value += 1
            saver.schedule()
            spinMainLoop(0.02)
        }
        let last = source.value
        saver.flush()
        XCTAssertGreaterThanOrEqual(probe.values.count, 2, "zapisy już w trakcie zmian, nie dopiero po nich")
        XCTAssertLessThan(probe.values.first ?? last, last)
        XCTAssertEqual(probe.values.last, last)
    }

    @MainActor
    func testFlushWritesAtOnceAndCancelsPendingWrite() {
        let source = SaveSource()
        let probe = SaveProbe()
        let saver = makeSaver(source: source, probe: probe)
        source.value = 1
        saver.schedule()
        source.value = 2
        saver.flush()
        XCTAssertEqual(probe.values, [2], "flush zapisuje od razu najnowszy stan")

        let laterWrite = expectation(description: "zapis po flush")
        laterWrite.isInverted = true
        probe.expectNext(laterWrite)
        wait(for: [laterWrite], timeout: 0.3)
        XCTAssertEqual(probe.values, [2], "zaplanowany zapis odwołany")
    }

    @MainActor
    func testFlushWithoutChangesDoesNotWrite() {
        let source = SaveSource()
        source.value = 7
        let probe = SaveProbe()
        let saver = makeSaver(delay: 0.05, source: source, probe: probe)
        saver.flush()
        XCTAssertEqual(probe.values, [], "nic się nie zmieniło – nie ma czego zapisywać")

        let written = expectation(description: "zapis w tle")
        probe.expectNext(written)
        saver.schedule()
        wait(for: [written], timeout: 5)
        saver.flush()
        XCTAssertEqual(probe.values, [7], "po zapisie w tle flush nie zapisuje drugi raz tego samego")
    }

    @MainActor
    func testScheduledWriteRunsOffMainThread() {
        let source = SaveSource()
        let probe = SaveProbe()
        let saver = makeSaver(delay: 0.05, source: source, probe: probe)
        let written = expectation(description: "zapis w tle")
        probe.expectNext(written)
        saver.schedule()
        wait(for: [written], timeout: 5)
        XCTAssertEqual(probe.onMainThread, [false], "kodowanie i zapis nie blokują głównego wątku")
    }

    @MainActor
    func testFlushWaitsForWriteInProgressAndKeepsOrder() {
        let source = SaveSource()
        source.value = 1
        let probe = SaveProbe()
        let started = expectation(description: "zapis w toku")
        let saver = ThrottledSaver<Int>(delay: 0.05, queue: DispatchQueue(label: "maclink.test.saver"),
                                        snapshot: { source.value },
                                        write: { value in
                                            if value == 1 {
                                                started.fulfill()
                                                Thread.sleep(forTimeInterval: 0.2)
                                            }
                                            probe.write(value)
                                        })
        saver.schedule()
        wait(for: [started], timeout: 5)
        source.value = 2
        saver.schedule()
        saver.flush()
        XCTAssertEqual(probe.values, [1, 2], "flush czeka na zapis w toku, a starszy stan nie nadpisze nowszego")
    }

    @MainActor
    private func makeSaver(delay: TimeInterval = 0.1, source: SaveSource, probe: SaveProbe) -> ThrottledSaver<Int> {
        ThrottledSaver<Int>(delay: delay, queue: DispatchQueue(label: "maclink.test.saver"),
                            snapshot: { source.value },
                            write: { probe.write($0) })
    }

    /// Kręci główną pętlę przez podany czas, żeby zadania głównego aktora mogły się wykonać.
    private func spinMainLoop(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pauza")], timeout: seconds)
    }
}

/// Stan do zapisu w testach: zmieniany i odczytywany na głównym aktorze.
@MainActor
private final class SaveSource {
    var value = 0
}

/// Zapisy wykonane przez `ThrottledSaver` w testach; `write` przychodzi z kolejki w tle.
private final class SaveProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [Int] = []
    private var savedOnMainThread: [Bool] = []
    private var next: XCTestExpectation?

    var values: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return saved
    }

    var onMainThread: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return savedOnMainThread
    }

    /// Najbliższy zapis spełni to oczekiwanie (jednorazowo).
    func expectNext(_ expectation: XCTestExpectation) {
        lock.lock()
        defer { lock.unlock() }
        next = expectation
    }

    func write(_ value: Int) {
        lock.lock()
        saved.append(value)
        savedOnMainThread.append(Thread.isMainThread)
        let expectation = next
        next = nil
        lock.unlock()
        expectation?.fulfill()
    }
}
