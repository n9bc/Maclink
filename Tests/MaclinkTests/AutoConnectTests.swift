import XCTest
@testable import Maclink

final class AutoConnectTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return c
    }

    private func date(_ h: Int, _ m: Int, _ s: Int = 0, day: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h, minute: m, second: s))!
    }

    /// Chwila z jawnym przesunięciem względem UTC, np. "2026-10-25T02:30:00+02:00". W dniu zmiany
    /// czasu `date(_:_:_:day:)` nie wystarczy: godzina powtórzona jest dwuznaczna, a pominięta nie istnieje.
    private func instant(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private func next(_ date: Date, _ intervalMinutes: Int) -> Date {
        AutoConnectSettings.nextFire(after: date, intervalMinutes: intervalMinutes, calendar: calendar)
    }

    /// Wskazanie zegara w Warszawie, np. "04:00".
    private func wallClock(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02ld:%02ld", c.hour ?? -1, c.minute ?? -1)
    }

    func testAlignedToInterval() {
        XCTAssertEqual(AutoConnectSettings.nextFire(after: date(22, 56), intervalMinutes: 30, calendar: calendar), date(23, 0))
        XCTAssertEqual(AutoConnectSettings.nextFire(after: date(23, 0), intervalMinutes: 30, calendar: calendar), date(23, 30))
        XCTAssertEqual(AutoConnectSettings.nextFire(after: date(22, 56), intervalMinutes: 60, calendar: calendar), date(23, 0))
        XCTAssertEqual(AutoConnectSettings.nextFire(after: date(13, 5), intervalMinutes: 240, calendar: calendar), date(16, 0))
    }

    func testCrossesMidnight() {
        XCTAssertEqual(AutoConnectSettings.nextFire(after: date(23, 40), intervalMinutes: 30, calendar: calendar), date(0, 0, day: 11))
        // 7 h nie dzieli doby: o północy liczenie zaczyna się od nowa.
        XCTAssertEqual(AutoConnectSettings.nextFire(after: date(22, 0), intervalMinutes: 420, calendar: calendar), date(0, 0, day: 11))
    }

    // 29.03.2026 zegar w Warszawie przeskakuje z 02:00 CET (+01:00) na 03:00 CEST (+02:00): doba ma 23 h.

    func testSpringForwardKeepsWallClock() {
        let fire = next(instant("2026-03-29T01:00:00+01:00"), 240)
        XCTAssertEqual(fire, instant("2026-03-29T04:00:00+02:00"))
        XCTAssertEqual(wallClock(fire), "04:00")
        // Co 2 h po przeskoku nadal parzyste godziny, aż do północy.
        XCTAssertEqual(next(instant("2026-03-29T03:10:00+02:00"), 120), instant("2026-03-29T04:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T04:00:00+02:00"), 120), instant("2026-03-29T06:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T21:30:00+02:00"), 120), instant("2026-03-29T22:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T22:00:00+02:00"), 120), instant("2026-03-30T00:00:00+02:00"))
    }

    func testSpringForwardSkippedHourFiresAfterJump() {
        // 02:00 i 02:30 nie istnieją: termin wypada o 03:00 CEST, następny normalnie.
        XCTAssertEqual(next(instant("2026-03-29T01:50:00+01:00"), 30), instant("2026-03-29T03:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T03:00:00+02:00"), 30), instant("2026-03-29T03:30:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T01:00:00+01:00"), 120), instant("2026-03-29T03:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T03:00:00+02:00"), 120), instant("2026-03-29T04:00:00+02:00"))
    }

    // 25.10.2026 zegar w Warszawie cofa się z 03:00 CEST (+02:00) na 02:00 CET (+01:00): doba ma 25 h.

    func testFallBackKeepsWallClock() {
        let fire = next(instant("2026-10-25T01:00:00+02:00"), 240)
        XCTAssertEqual(fire, instant("2026-10-25T04:00:00+01:00"))
        XCTAssertEqual(wallClock(fire), "04:00")
        XCTAssertEqual(next(instant("2026-10-25T03:10:00+01:00"), 120), instant("2026-10-25T04:00:00+01:00"))
        XCTAssertEqual(next(instant("2026-10-25T21:30:00+01:00"), 120), instant("2026-10-25T22:00:00+01:00"))
        XCTAssertEqual(next(instant("2026-10-25T22:00:00+01:00"), 120), instant("2026-10-26T00:00:00+01:00"))
    }

    func testFallBackRepeatedHourFiresOnce() {
        // 02:00–02:59 jest dwa razy; terminy z tej godziny tylko za pierwszym razem (CEST).
        XCTAssertEqual(next(instant("2026-10-25T01:50:00+02:00"), 30), instant("2026-10-25T02:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-10-25T02:00:00+02:00"), 30), instant("2026-10-25T02:30:00+02:00"))
        XCTAssertEqual(next(instant("2026-10-25T02:30:00+02:00"), 30), instant("2026-10-25T03:00:00+01:00"))
        XCTAssertEqual(next(instant("2026-10-25T02:00:00+02:00"), 60), instant("2026-10-25T03:00:00+01:00"))
        // Za drugim razem (CET) terminy z 02:xx już minęły: czeka do 03:00.
        let fire = next(instant("2026-10-25T02:10:00+01:00"), 30)
        XCTAssertEqual(fire, instant("2026-10-25T03:00:00+01:00"))
        XCTAssertEqual(wallClock(fire), "03:00")
    }

    func testDSTDayNonDivisorRestartsAtMidnight() {
        XCTAssertEqual(next(instant("2026-03-29T01:00:00+01:00"), 420), instant("2026-03-29T07:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-03-29T22:00:00+02:00"), 420), instant("2026-03-30T00:00:00+02:00"))
        XCTAssertEqual(next(instant("2026-10-25T01:00:00+02:00"), 420), instant("2026-10-25T07:00:00+01:00"))
        XCTAssertEqual(next(instant("2026-10-25T22:00:00+01:00"), 420), instant("2026-10-26T00:00:00+01:00"))
    }

    func testDefaultsAndDecoding() throws {
        let settings = AutoConnectSettings()
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.intervalMinutes, 60)
        let decoded = try JSONDecoder().decode(AutoConnectSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }
}
